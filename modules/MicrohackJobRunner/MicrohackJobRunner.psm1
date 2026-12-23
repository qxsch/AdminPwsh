$script:MhhLockRoot = Join-Path ([IO.Path]::GetTempPath()) 'mhh-locks'
$script:MhhHeldLocks = @{}

function Get-MhhLockOwner {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$OwnerPath)

    try {
        if ([System.IO.File]::Exists($OwnerPath)) {
            $text = [System.IO.File]::ReadAllText($OwnerPath).Trim()
            if (-not [string]::IsNullOrWhiteSpace($text)) { return $text }
        }
    }
    catch { Write-Verbose "Cannot read lock owner: $($_.Exception.Message)" }
    return 'unknown'
}

function Invoke-MhhSynchronized {
    <#
    .SYNOPSIS
        Run a script block under a container-wide exclusive lock, so concurrent
        Start-Job siblings execute it one at a time.

    .DESCRIPTION
        Content deploy-lab.ps1 scripts run in parallel child processes that share a
        subscription, so writes to shared state (a shared VNet, resource provider
        registration, anything ARM serializes on a parent resource) race. Wrapping
        those writes in this cmdlet makes them mutually exclusive across every job in
        the container.

        Locking is by -Name only. There is no subscription or resource-group scoping:
        a given name is one lock for the whole container, so jobs targeting different
        subscriptions still serialize against each other under the same name. Give
        independent critical sections distinct names.

        The script block runs in the caller's scope, so closures work and $using: is
        not needed. Its output, and any exception it throws, pass through unchanged.
        Nested calls under the same name in the same process are counted rather than
        re-acquired, because the OS denies a second exclusive open even to the process
        that already holds it.

    .PARAMETER ScriptBlock
        The critical section. Keep it as short as possible: every other job that wants
        this lock is blocked for its whole duration.

    .PARAMETER Name
        Lock name, matched case-insensitively. 1-64 characters from [A-Za-z0-9._-].
        Default: 'Default'.

    .PARAMETER TimeoutSeconds
        How long to wait for the lock before throwing. Range: 1-86400. Default: 900.

    .PARAMETER MaxSleepDelayMilliseconds
        Maximum random jitter delay applied AFTER the script block has run and the lock
        has been released, and only for a call that actually had to queue.
        Range: 250-1000000. Default: 1000.

    .OUTPUTS
        Whatever the script block emits.

    .EXAMPLE
        Invoke-MhhSynchronized {
            $vnet = Get-AzVirtualNetwork -Name $vnetName -ResourceGroupName $sharedRg
            Add-AzVirtualNetworkSubnetConfig -VirtualNetwork $vnet -Name $subnet -AddressPrefix $cidr | Set-AzVirtualNetwork
        } 'shared-vnet'

        Serializes subnet adds against the shared VNet across all lab jobs.

    .EXAMPLE
        Invoke-MhhSynchronized -Name 'shared-vnet' { Set-AzVirtualNetwork -VirtualNetwork $vnet }

        Same lock, with the name passed by parameter and the block positionally.

    .EXAMPLE
        Invoke-MhhSynchronized { Register-AzResourceProvider -ProviderNamespace Microsoft.Compute }

        Uses the 'default' lock, which every unnamed call in the container shares.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [scriptblock]$ScriptBlock,

        [Parameter(Position = 1)]
        [ValidatePattern('^[A-Za-z0-9._-]{1,64}$')]
        [string]$Name = 'Default',

        [ValidateRange(1, 86400)]
        [int]$TimeoutSeconds = 900,

        [ValidateRange(250, 1000000)]
        [int]$MaxSleepDelayMilliseconds = 1000
    )

    $key = $Name.Trim().ToLowerInvariant()
    if ($key -eq '.' -or $key -eq '..') {
        throw "Invoke-MhhSynchronized: '$Name' is not a usable lock name."
    }

    [void][System.IO.Directory]::CreateDirectory($script:MhhLockRoot)
    $lockPath = Join-Path $script:MhhLockRoot "$key.lock"
    $ownerPath = Join-Path $script:MhhLockRoot "$key.owner"

    if ($script:MhhHeldLocks.ContainsKey($lockPath)) {
        $script:MhhHeldLocks[$lockPath].Depth++
        try { & $ScriptBlock }
        finally { $script:MhhHeldLocks[$lockPath].Depth-- }
        return
    }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $nextNoticeSeconds = 30
    $queued = $false
    $stream = $null

    while ($null -eq $stream) {
        try {
            $stream = [System.IO.File]::Open(
                $lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None)
        }
        catch [System.IO.IOException] {
            $queued = $true
            if ($stopwatch.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                throw "Invoke-MhhSynchronized: timed out after ${TimeoutSeconds}s waiting for lock '$key' (held by $(Get-MhhLockOwner -OwnerPath $ownerPath))."
            }
            if ($stopwatch.Elapsed.TotalSeconds -ge $nextNoticeSeconds) {
                Write-Host "[lock] still waiting for '$key' after $([int]$stopwatch.Elapsed.TotalSeconds)s (held by $(Get-MhhLockOwner -OwnerPath $ownerPath))"
                $nextNoticeSeconds += 30
            }
            Start-Sleep -Milliseconds (Get-Random -Minimum 150 -Maximum 400)
        }
    }

    $script:MhhHeldLocks[$lockPath] = @{ Stream = $stream; Depth = 1 }
    try {
        try { [System.IO.File]::WriteAllText($ownerPath, "pid=$PID acquired=$([datetime]::UtcNow.ToString('o'))") }
        catch { Write-Verbose "Cannot publish lock owner: $($_.Exception.Message)" }
        & $ScriptBlock
    }
    finally {
        $script:MhhHeldLocks.Remove($lockPath)
        $stream.Dispose()
    }

    if ($queued) {
        $jitter = Get-Random -Minimum 100 -Maximum $MaxSleepDelayMilliseconds
        Start-Sleep -Milliseconds $jitter
    }
}

function Set-MhhManagedIdentityRoleMember {
    <#
    .SYNOPSIS
        Grant Entra ID directory roles to the managed identities of Azure resources.

    .DESCRIPTION
        Resolves the system-assigned managed identities of supported Azure resources
        and adds them to supported Entra ID directory roles. All resource IDs collected
        from the parameter and pipeline are processed in one container-wide synchronized
        operation.

        Local testing accepts any top-level provider. All IDs and identities must
        resolve before any changes are made. Connect to Microsoft Graph first with
        Application.Read.All and RoleManagement.ReadWrite.Directory. This makes
        real changes in the signed-in tenant.

    .PARAMETER ResourceId
        Azure resource IDs whose system-assigned managed identity should receive the
        roles. Accepts pipeline input.

    .PARAMETER Role
        Directory roles to grant. Only Directory Readers is currently supported.

    .PARAMETER TimeoutSeconds
        Time budget for the lock and Graph operations, checked between requests.
        Range: 60-3600. Default: 900.

    .OUTPUTS
        Result records containing resourceId, principalId, displayName, role, and status.

    .EXAMPLE
        Set-MhhManagedIdentityRoleMember $sqlMi.Id

        Grants Directory Readers to one SQL Managed Instance identity.

    .EXAMPLE
        Get-AzSqlInstance -ResourceGroupName $rg | Set-MhhManagedIdentityRoleMember

        Collects every instance and grants them all in one synchronized operation.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('Id', 'ResourceIds')]
        [ValidateNotNullOrEmpty()]
        [string[]]$ResourceId,

        [Parameter(Position = 1)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Role = @('Directory Readers'),

        [ValidateRange(60, 3600)]
        [int]$TimeoutSeconds = 900
    )

    begin {
        $collected = [System.Collections.Generic.List[string]]::new()
        $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    }

    process {
        foreach ($currentResourceId in $ResourceId) {
            $id = $currentResourceId.Trim().TrimEnd('/')
            if ($seen.Add($id)) { $collected.Add($id) }
        }
    }

    end {
        if ($collected.Count -eq 0) {
            throw 'Set-MhhManagedIdentityRoleMember: no resource IDs supplied.'
        }

        foreach ($requestedRole in $Role) {
            if ($requestedRole.Trim() -notin 'Directory Readers', 'Directory Reader') {
                throw "Set-MhhManagedIdentityRoleMember: unsupported role '$requestedRole'. Only Directory Readers is supported."
            }
        }
        $roleTemplateId = '88d8e3e3-8f55-4a1e-953a-9b9898b8876b'

        # [DEV COMPILER] Allow any top-level provider, but never assign a partial batch.
        $targets = foreach ($id in $collected) {
            if ($id -notmatch '^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/[^/]+/[^/]+/(?<name>[0-9a-zA-Z_.-]+)$') {
                throw "Set-MhhManagedIdentityRoleMember: '$id' is not a supported top-level Azure resource ID."
            }
            [pscustomobject]@{
                resourceId  = $id
                principalId = $null
                displayName = $Matches['name']
                role        = 'Directory Readers'
                status      = 'Failed'
            }
        }

        if (-not (Get-Command -Name Get-MgContext -ErrorAction SilentlyContinue)) {
            throw 'Set-MhhManagedIdentityRoleMember: Microsoft Graph PowerShell is not installed or available.'
        }

        $graphContext = Get-MgContext
        if ($null -eq $graphContext -or [string]::IsNullOrWhiteSpace($graphContext.TenantId)) {
            throw 'Set-MhhManagedIdentityRoleMember: not connected to Microsoft Graph. Run Connect-MgGraph first.'
        }

        $requiredCommands = @(
            'Get-MgServicePrincipal',
            'Get-MgDirectoryRole',
            'New-MgDirectoryRole',
            'Get-MgDirectoryRoleMember',
            'New-MgDirectoryRoleMemberByRef'
        )
        $missingCommands = @($requiredCommands | Where-Object { -not (Get-Command -Name $_ -ErrorAction SilentlyContinue) })
        if ($missingCommands.Count -gt 0) {
            throw "Set-MhhManagedIdentityRoleMember: required Microsoft Graph commands are unavailable: $($missingCommands -join ', ')."
        }

        $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
        Invoke-MhhSynchronized -Name 'managed-identity-directory-roles' -TimeoutSeconds $TimeoutSeconds -ScriptBlock {
            function Assert-TimeRemaining {
                if ([datetime]::UtcNow -ge $deadline) {
                    throw "Set-MhhManagedIdentityRoleMember: timed out after ${TimeoutSeconds}s."
                }
            }

            foreach ($target in $targets) {
                Assert-TimeRemaining
                $candidates = Get-MgServicePrincipal `
                    -Filter "servicePrincipalType eq 'ManagedIdentity' and displayName eq '$($target.displayName)'" `
                    -Property Id, DisplayName, AlternativeNames -All -ErrorAction Stop
                $matched = @($candidates | Where-Object {
                    $_.AlternativeNames | Where-Object { $_ -and $_.TrimEnd('/') -ieq $target.resourceId }
                })
                if ($matched.Count -ne 1 -or -not $matched[0].Id) {
                    throw "Expected one managed identity for '$($target.resourceId)', found $($matched.Count). No roles assigned."
                }
                $target.principalId = $matched[0].Id
            }

            Assert-TimeRemaining
            $directoryRole = Get-MgDirectoryRole -Filter "roleTemplateId eq '$roleTemplateId'" -ErrorAction Stop
            if (-not $directoryRole) {
                Assert-TimeRemaining
                $directoryRole = New-MgDirectoryRole -RoleTemplateId $roleTemplateId -ErrorAction Stop
            }
            Assert-TimeRemaining
            $existingMemberIds = [System.Collections.Generic.HashSet[string]]::new(
                [string[]]@(Get-MgDirectoryRoleMember -DirectoryRoleId $directoryRole.Id -All -ErrorAction Stop |
                    Select-Object -ExpandProperty Id),
                [StringComparer]::OrdinalIgnoreCase)

            foreach ($target in $targets) {
                if ($existingMemberIds.Contains($target.principalId)) {
                    $target.status = 'AlreadyAssigned'
                }
                else {
                    Assert-TimeRemaining
                    try {
                        New-MgDirectoryRoleMemberByRef -DirectoryRoleId $directoryRole.Id `
                            -OdataId "https://graph.microsoft.com/v1.0/directoryObjects/$($target.principalId)" `
                            -ErrorAction Stop | Out-Null
                        $target.status = 'Assigned'
                        [void]$existingMemberIds.Add($target.principalId)
                    }
                    catch {
                        if ($_.Exception.Message -match 'object references already exist') {
                            $target.status = 'AlreadyAssigned'
                        }
                        else {
                            Write-Warning "Failed to grant Directory Readers to '$($target.displayName)': $($_.Exception.Message)"
                        }
                    }
                }
                $target
            }
        }
    }
}

# [DEV COMPILER] Keep the random default private to this module instance.
$script:MhhLocalSeed = [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))

function New-MhhStablePassword {
    <#
    .SYNOPSIS
        Derive a deterministic alphanumeric password for a lab scope.

    .DESCRIPTION
        A random local seed keeps a password stable while the module is loaded.
        Pass the same private -Secret and scope to repeat it in another session.

        Output is [A-Za-z0-9] only and always includes lowercase, uppercase and numeric
        characters.

    .PARAMETER Purpose
        Distinguishes multiple passwords within one lab.

    .PARAMETER Length
        16 (default) to 128 characters.

    .PARAMETER SubscriptionId
        Optional subscription scope. Defaults to the active Az subscription, if any.

    .PARAMETER ResourceGroupName
        Optional lab group scope. Supply it when testing multiple labs in one subscription.

    .PARAMETER Secret
        Override the seed. Tests and local development only.

    .PARAMETER AsSecureString
        Return a SecureString instead of a plain string.

    .OUTPUTS
        [string] or [securestring]

    .EXAMPLE
        $vmPassword = New-MhhStablePassword -Purpose 'vm-admin'

    .EXAMPLE
        New-MhhStablePassword -Purpose 'sql-admin' -Length 24 -AsSecureString
    #>
    [CmdletBinding()]
    [OutputType([string], [securestring])]
    param(
        [Parameter(Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string]$Purpose = 'default',

        [ValidateRange(16, 128)]
        [int]$Length = 16,

        [AllowEmptyString()]
        [string]$SubscriptionId,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$ResourceGroupName,

        [AllowEmptyString()]
        [string]$Secret,

        [switch]$AsSecureString
    )

    if ([string]::IsNullOrWhiteSpace($Secret)) { $Secret = $script:MhhLocalSeed }
    if ([string]::IsNullOrWhiteSpace($SubscriptionId) -and (Get-Command Get-AzContext -ErrorAction SilentlyContinue)) {
        $SubscriptionId = (Get-AzContext -ErrorAction Stop).Subscription.Id
    }

    $message = (@('local', $Purpose, $SubscriptionId, $ResourceGroupName) -join "`0").ToLowerInvariant()
    $keyBytes = [System.Text.Encoding]::UTF8.GetBytes($Secret)

    $alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
    $chars = [char[]]::new($Length)
    $filled = 0
    $counter = 0
    while ($filled -lt $Length) {
        $hmac = [System.Security.Cryptography.HMACSHA256]::new($keyBytes)
        try { $block = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("$message`0$counter")) }
        finally { $hmac.Dispose() }
        foreach ($byte in $block) {
            if ($filled -ge $Length) { break }
            if ($byte -ge 248) { continue }
            $chars[$filled] = $alphabet[$byte % 62]
            $filled++
        }
        $counter++
    }

    $hmac = [System.Security.Cryptography.HMACSHA256]::new($keyBytes)
    try { $fix = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("$message`0classes")) }
    finally { $hmac.Dispose() }

    $used = [System.Collections.Generic.HashSet[int]]::new()
    $index = 0
    foreach ($set in @('abcdefghijklmnopqrstuvwxyz', 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', '0123456789')) {
        $position = $fix[$index] % $Length
        while (-not $used.Add($position)) { $position = ($position + 1) % $Length }
        $chars[$position] = $set[$fix[$index + 3] % $set.Length]
        $index++
    }

    [Array]::Clear($keyBytes)
    if (-not $AsSecureString) { return -join $chars }

    $password = [securestring]::new()
    foreach ($char in $chars) { $password.AppendChar($char) }
    [Array]::Clear($chars)
    $password.MakeReadOnly()
    return $password
}

function Get-MhhStableHash {
    <#
    .SYNOPSIS
        Compute a deterministic, order-insensitive hex hash of one or more strings.

    .DESCRIPTION
        Lowercases each input string, sorts the set, joins with ',' and returns
        the first N hex chars of the SHA-256 digest. Same set of values (in any
        order or casing) always produces the same hash — useful for naming
        resources by membership (e.g. an Entra group hash for an allow-list).

    .PARAMETER Value
        One or more strings to hash. Accepts pipeline input and positional.

    .PARAMETER Length
        How many hex chars to return (12–64). SHA-256 produces 64 hex chars total.

    .EXAMPLE
        Get-MhhStableHash 'alice@contoso.com'

    .EXAMPLE
        Get-MhhStableHash -Value 'alice@x','bob@x' -Length 16

    .EXAMPLE
        'alice@x','bob@x' | Get-MhhStableHash
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Value,

        [ValidateRange(12, 64)]
        [int]$Length = 24
    )

    begin {
        $collected = [System.Collections.Generic.List[string]]::new()
    }
    process {
        foreach ($v in $Value) {
            if (-not [string]::IsNullOrEmpty($v)) { $collected.Add($v.ToLowerInvariant()) }
        }
    }
    end {
        if ($collected.Count -eq 0) {
            throw 'Get-MhhStableHash: no non-empty values to hash.'
        }
        $joined = (($collected | Sort-Object) -join ',')
        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        try {
            $bytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($joined))
        } finally {
            $sha256.Dispose()
        }
        return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant().Substring(0, $Length)
    }
}

function Update-MhhToken {
    <#
    .SYNOPSIS
        Report that token refresh is unnecessary in local development.

    .DESCRIPTION
        This local-development implementation does not refresh credentials.
        Interactive local authentication should already have a refresh token.

    .PARAMETER Target
        Local clients to check. By default, only installed clients are included.

    .PARAMETER MinimumRemainingMinutes
        Minimum desired credential lifetime. Accepted for contract compatibility.

    .OUTPUTS
        Hashtable with Mode, Rotated, TokenLifetimeSeconds, RemainingSeconds,
        Refreshed and Skipped.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [ValidateSet('AzPowerShell', 'AzureCli', 'OpenTofu')]
        [string[]]$Target = @('AzPowerShell', 'AzureCli', 'OpenTofu'),

        [ValidateRange(0, 1440)]
        [int]$MinimumRemainingMinutes = 0
    )

    # [DEV COMPILER] Interactive clients manage their own credentials.
    $clients = @{ AzPowerShell = 'Get-AzContext'; AzureCli = 'az'; OpenTofu = 'tofu' }
    $skipped = @(foreach ($client in $Target) {
        if (Get-Command $clients[$client] -ErrorAction SilentlyContinue) {
            $client
        }
        elseif ($PSBoundParameters.ContainsKey('Target')) {
            throw "Update-MhhToken: $client is not installed."
        }
    })
    Write-Verbose 'Local sign-ins are managed by each client; no credentials were changed.'
    return @{
        Mode                 = 'LocalDevelopment'
        Rotated              = $false
        TokenLifetimeSeconds = $null
        RemainingSeconds     = $null
        Refreshed             = @()
        Skipped               = $skipped
    }
}

$script:MhhTofuRoot = Join-Path ([IO.Path]::GetTempPath()) 'mhh-tofu'

function Get-MhhTofuWorkspacePath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [AllowNull()][AllowEmptyString()][string]$ResourceGroupName
    )

    if ($SubscriptionId -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
        throw "Invalid SubscriptionId '$SubscriptionId': expected a GUID."
    }

    $rgSegment = '_subscription'
    if (-not [string]::IsNullOrWhiteSpace($ResourceGroupName)) {
        $rg = $ResourceGroupName.Trim()
        if ($rg.EndsWith('.') -or $rg -notmatch '^[A-Za-z0-9._()-]{1,90}$') {
            throw "Invalid ResourceGroupName '$ResourceGroupName': expected 1-90 characters from [A-Za-z0-9._()-]."
        }
        if ($rg -ieq $rgSegment) {
            throw "Invalid ResourceGroupName '$ResourceGroupName': reserved for subscription-scoped labs."
        }
        # Azure resource-group names are unique case-insensitively within a
        # subscription, so lowercasing cannot collapse two distinct groups.
        $rgSegment = $rg.ToLowerInvariant()
    }

    $subscriptionPath = Join-Path $script:MhhTofuRoot $SubscriptionId.ToLowerInvariant()
    $path = Join-Path $subscriptionPath $rgSegment
    foreach ($directory in $script:MhhTofuRoot, $subscriptionPath, $path) {
        if ([IO.DirectoryInfo]::new($directory).LinkTarget) {
            throw "OpenTofu workspace path must not be a link: '$directory'."
        }
    }
    return $path
}

function Get-MhhTofuAuthEnvironment {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowEmptyString()]
        [string]$SubscriptionId,

        [ValidateSet('Auto', 'WorkloadIdentity', 'Msi', 'AzureCli')]
        [string]$AuthMode = 'Auto'
    )

    # [DEV COMPILER] Auto uses the developer's interactive login.
    if ($AuthMode -eq 'Auto') { $AuthMode = 'AzureCli' }
    $map = @{
        ARM_SUBSCRIPTION_ID           = $SubscriptionId
        ARM_USE_AKS_WORKLOAD_IDENTITY = ($AuthMode -eq 'WorkloadIdentity').ToString().ToLowerInvariant()
        ARM_USE_MSI                   = ($AuthMode -eq 'Msi').ToString().ToLowerInvariant()
        ARM_USE_CLI                   = ($AuthMode -eq 'AzureCli').ToString().ToLowerInvariant()
    }
    if ($AuthMode -ne 'AzureCli') {
        if ($env:AZURE_CLIENT_ID) { $map.ARM_CLIENT_ID = $env:AZURE_CLIENT_ID }
        if ($env:AZURE_TENANT_ID) { $map.ARM_TENANT_ID = $env:AZURE_TENANT_ID }
    }
    if ($AuthMode -eq 'WorkloadIdentity') {
        if (-not $env:AZURE_FEDERATED_TOKEN_FILE) {
            throw "WorkloadIdentity requires AZURE_FEDERATED_TOKEN_FILE."
        }
        $map.ARM_OIDC_TOKEN_FILE_PATH = $env:AZURE_FEDERATED_TOKEN_FILE
    }
    return $map
}

function Invoke-MhhTofuCommand {
    <#
    .SYNOPSIS
        Run one OpenTofu command in a working directory isolated by subscription and
        resource group.

    .DESCRIPTION
        Copies the module to a temporary workspace for this lab and reuses the
        workspace on subsequent calls. Variables are stored in a JSON file, not
        passed on the command line. Only the child process receives provider settings.

        Throws on a non-zero exit code unless -IgnoreExitCode is supplied.

    .PARAMETER ArgumentList
        Arguments passed to tofu, e.g. @('init','-input=false') or @('apply','-auto-approve').
        Trailing arguments are also accepted positionally. Use the explicit array form for
        a bare flag that could prefix-match a parameter here (e.g. tofu's -var vs -Variable).

    .PARAMETER SubscriptionId
        Lab subscription GUID, used for the workspace and ARM_SUBSCRIPTION_ID.

    .PARAMETER ResourceGroupName
        Second path segment. Omit for subscription-scoped labs.

    .PARAMETER ModulePath
        Directory holding the .tf files. Copied into the working directory before the
        command runs. Omit on follow-up calls to reuse what is already there.

    .PARAMETER Variable
        Written to mhh.auto.tfvars.json (0600) and picked up automatically by tofu.

    .PARAMETER AuthMode
        Auto (default) uses the local Azure CLI login. Explicit WorkloadIdentity,
        Msi and AzureCli modes are also supported.

    .PARAMETER TimeoutSeconds
        Kill the process tree after this many seconds. 0 (default) waits indefinitely.

    .PARAMETER Clean
        Delete the working directory before running. Use for the first command of a
        deployment so no state survives from an earlier run.

    .PARAMETER IgnoreExitCode
        Return the result instead of throwing when tofu exits non-zero.

    .PARAMETER SkipCredentialRefresh
        Skip the local Update-MhhToken check before starting OpenTofu.

    .OUTPUTS
        [hashtable] @{ Success; ExitCode; WorkingDirectory; Output; DurationSeconds; TimedOut }

    .EXAMPLE
        Invoke-MhhTofuCommand -SubscriptionId $SubscriptionId -ResourceGroupName $rg `
            -ModulePath (Join-Path $scriptPath 'tofu') -Clean init -input=false

    .EXAMPLE
        Invoke-MhhTofuCommand -SubscriptionId $SubscriptionId -ResourceGroupName $rg `
            -Variable @{ location = 'swedencentral' } -TimeoutSeconds 3600 `
            apply -auto-approve
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromRemainingArguments)]
        [ValidateNotNullOrEmpty()]
        [string[]]$ArgumentList,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SubscriptionId,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$ResourceGroupName,

        [ValidateScript({ -not $_ -or (Test-Path -LiteralPath $_ -PathType Container) })]
        [string]$ModulePath = '',

        [hashtable]$Variable,

        [ValidateSet('Auto', 'WorkloadIdentity', 'Msi', 'AzureCli')]
        [string]$AuthMode = 'Auto',

        [ValidateRange(0, 86400)]
        [int]$TimeoutSeconds = 0,

        [switch]$Clean,
        [switch]$IgnoreExitCode,
        [switch]$SkipCredentialRefresh
    )

    $tofu = Get-Command tofu -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $tofu) {
        throw "Invoke-MhhTofuCommand: install OpenTofu and make 'tofu' available on PATH."
    }

    $workDir = Get-MhhTofuWorkspacePath -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName
    $auth = Get-MhhTofuAuthEnvironment -SubscriptionId $SubscriptionId -AuthMode $AuthMode
    if (-not $ModulePath -and ($Clean -or -not (Test-Path -LiteralPath $workDir -PathType Container))) {
        throw 'Invoke-MhhTofuCommand: supply -ModulePath on the first call and with -Clean.'
    }
    if ($ModulePath) {
        $source = (Resolve-Path -LiteralPath $ModulePath -ErrorAction Stop).ProviderPath
        $separator = [IO.Path]::DirectorySeparatorChar
        $sourcePrefix = $source.TrimEnd($separator, [IO.Path]::AltDirectorySeparatorChar) + $separator
        if (($workDir + $separator).StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase) -or
            $sourcePrefix.StartsWith($workDir + $separator, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Invoke-MhhTofuCommand: the module source and workspace must be separate directories.'
        }
    }

    if ($Clean -and (Test-Path -LiteralPath $workDir)) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction Stop
    }
    if ($IsWindows) { [void][IO.Directory]::CreateDirectory($workDir) }
    else {
        $privateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute
        [void][IO.Directory]::CreateDirectory($workDir, $privateMode)
    }

    if ($ModulePath) {
        # A developer's working copy may already contain another lab's state.
        Get-ChildItem -LiteralPath $source -Force -ErrorAction Stop |
            Where-Object { $_.Name -notin '.terraform', '.tofu-data', 'mhh.auto.tfvars.json' -and $_.Name -notlike '*.tfstate*' } |
            Copy-Item -Destination $workDir -Recurse -Force -ErrorAction Stop
    }

    if ($PSBoundParameters.ContainsKey('Variable')) {
        $varFile = Join-Path $workDir 'mhh.auto.tfvars.json'
        if ([IO.FileInfo]::new($varFile).LinkTarget) { throw "Variable file must not be a link: '$varFile'." }
        ConvertTo-Json -InputObject ($Variable ?? @{}) -Depth 100 -WarningAction Stop |
            Set-Content -LiteralPath $varFile -Encoding utf8 -NoNewline -ErrorAction Stop
        if (-not $IsWindows) { [IO.File]::SetUnixFileMode($varFile, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite) }
    }

    if (-not $SkipCredentialRefresh) {
        try { Update-MhhToken -Target OpenTofu | Out-Null }
        catch {
            Write-Warning "[tofu] Credential refresh failed, continuing with the existing login: $($_.Exception.Message)"
        }
    }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $tofu.Source
    foreach ($a in $ArgumentList) { [void]$psi.ArgumentList.Add($a) }
    $psi.WorkingDirectory = $workDir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($kv in $auth.GetEnumerator()) { $psi.Environment[$kv.Key] = [string]$kv.Value }
    $psi.Environment['TF_DATA_DIR'] = (Join-Path $workDir '.tofu-data')
    $psi.Environment['TMPDIR'] = $workDir
    $psi.Environment['TF_IN_AUTOMATION'] = '1'
    $psi.Environment['TF_INPUT'] = '0'
    $psi.Environment['CHECKPOINT_DISABLE'] = '1'

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    $timedOut = $false
    try {
        [void]$proc.Start()
        # Read both pipes concurrently; sequential ReadToEnd deadlocks when the
        # other pipe's buffer fills.
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()

        if ($TimeoutSeconds -gt 0) {
            if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
                $timedOut = $true
                if (-not $proc.HasExited) { $proc.Kill($true) }
                $proc.WaitForExit()
            }
        }
        else {
            $proc.WaitForExit()
        }

        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $exitCode = $proc.ExitCode
    }
    finally {
        $stopwatch.Stop()
        $proc.Dispose()
    }

    $output = @(($stdout, $stderr -split '\r?\n') | Where-Object { $_ -ne '' })
    foreach ($line in $output) { Write-Host $line }

    $result = @{
        Success          = ($exitCode -eq 0 -and -not $timedOut)
        ExitCode         = $exitCode
        WorkingDirectory = $workDir
        Output           = @($output)
        DurationSeconds  = [int]$stopwatch.Elapsed.TotalSeconds
        TimedOut         = $timedOut
    }

    if (-not $result.Success -and -not $IgnoreExitCode) {
        $reason = if ($timedOut) { "timed out after ${TimeoutSeconds}s" } else { "exited with code $exitCode" }
        throw "Invoke-MhhTofuCommand: 'tofu' $reason in '$workDir'."
    }
    return $result
}

function Remove-MhhTofuWorkspace {
    <#
    .SYNOPSIS
        Delete the isolated OpenTofu working directory for a subscription/resource group.

    .DESCRIPTION
        Tofu state describes resources that exist. Once a deployment script deletes the
        resource group (or the lab is torn down) the state is stale, and reusing it
        would make the next apply believe resources are already present. Call this after
        removing the resource group, or before a redeploy that must start clean.

        The state file also holds every variable and output in plaintext — including
        generated lab passwords — so removing it promptly limits how long secrets sit on
        the node's disk.

        Only the "<subscriptionid>/<resourcegroup>" leaf is deleted; the shared
        "<subscriptionid>" parent is left alone because concurrent siblings deploying
        other resource groups in the same subscription live under it.

        Missing directories are not an error.

    .PARAMETER SubscriptionId
        Subscription GUID used to build the path.

    .PARAMETER ResourceGroupName
        Resource group. Omit for subscription-scoped labs.

    .PARAMETER IncludeAzCliContext
        Accepted for compatibility. Local testing never deletes your Azure CLI profile.

    .OUTPUTS
        [hashtable] @{ WorkspacePath; Removed; AzCliConfigPath; AzCliRemoved; Errors }

    .EXAMPLE
        Remove-MhhResourceGroup -ResourceGroupName $rg | Out-Null
        Remove-MhhTofuWorkspace -SubscriptionId $SubscriptionId -ResourceGroupName $rg
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string]$SubscriptionId,

        [Parameter(Position = 1)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ResourceGroupName,

        [switch]$IncludeAzCliContext
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    $workDir = Get-MhhTofuWorkspacePath -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName
    $removed = $false

    if (Test-Path -LiteralPath $workDir) {
        if ($PSCmdlet.ShouldProcess($workDir, 'Remove OpenTofu workspace')) {
            try {
                Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction Stop
                $removed = $true
                Write-Host "[tofu] Removed workspace $workDir" -ForegroundColor DarkGray
            }
            catch { $errors.Add("Remove workspace ${workDir}: $($_.Exception.Message)") }
        }
    }

    if ($IncludeAzCliContext) {
        Write-Verbose 'No isolated Azure CLI profile exists for local testing.'
    }

    return @{
        WorkspacePath   = $workDir
        Removed         = $removed
        AzCliConfigPath = $null
        AzCliRemoved    = $false
        Errors          = @($errors)
    }
}

function Get-MhhFailedDeploymentOperation {
    param([string]$ResourceGroupName, [string]$DeploymentName)

    $pending = [System.Collections.Generic.Queue[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $pending.Enqueue($DeploymentName)
    while ($pending.Count) {
        $currentName = $pending.Dequeue()
        if (-not $seen.Add($currentName)) { continue }
        try {
            $operations = Invoke-MhhDeploymentRead -Name "read operations for '$currentName'" -ScriptBlock {
                Get-AzResourceGroupDeploymentOperation -ResourceGroupName $ResourceGroupName -DeploymentName $currentName -ErrorAction Stop
            }
        }
        catch {
            # ARM can reject a deployment before creating its history.
            if ($currentName -eq $DeploymentName -and ($_.Exception.Message -match '\bDeploymentNotFound\b' -or (Get-MhhAzErrorKind $_) -eq 'NotFound')) { return }
            throw
        }
        foreach ($op in $operations) {
            if ($op.ProvisioningState -ne 'Failed') { continue }
            $op
            $target = $op.TargetResource
            if ($target.ResourceType -ne 'Microsoft.Resources/deployments' -or -not $target.ResourceName) { continue }
            if ($target.Id) {
                $sub = (Get-AzContext -ErrorAction Stop).Subscription.Id
                if ($target.Id -ne "/subscriptions/$sub/resourceGroups/$ResourceGroupName/providers/Microsoft.Resources/deployments/$($target.ResourceName)") { continue }
            }
            $pending.Enqueue($target.ResourceName)
        }
    }
}

function Get-MhhDeploymentErrorCode {
    param([string]$Text)

    foreach ($match in [regex]::Matches($Text, '(?i)(?:\bCode\s*[:=]\s*|"(?:error)?code"\s*:\s*")([a-z][a-z0-9]+)')) {
        $match.Groups[1].Value
    }
}

function Test-MhhDeploymentFailureRetryable {
    <#
    .SYNOPSIS
        Classify a deployment failure as fatal, retryable across regions, or
        transient (same-region retry).

    .DESCRIPTION
        Classifier used by Invoke-MhhDeploymentWithRegionFallback. Inspects the supplied
        ErrorRecord, follows failed deployments in the same resource group, and — for a
        preflight rejection (no failed operations) whose text names no code the tables
        below recognise — re-runs Test-AzResourceGroupDeployment to recover the inner
        errors. The discovered ARM codes map to one of:

        - Fatal           Do not retry anywhere (template bug, RBAC, policy,
                          globally-unique name collision, …).
        - RetryNextRegion A regional block rules out the whole region. On a SKU or
                          quota failure, TryNextVariation allows another choice first.
        - SameRegionRetry Transient throttling / 5xx, a serialization conflict on a
                          parent resource, or a soft-deleted name that has not been
                          released yet — resubmit the same template into the same
                          resource group, then rotate.

        Decision precedence:
            1. ANY code in deny-list           → Fatal (one bad code taints all)
            2. else regional failures take precedence over variation-specific failures
            3. else ANY code in transient-list → SameRegionRetry
            4. else ANY code in conflict-list  → SameRegionRetry (ResourceConflict)
            5. else ANY code soft-delete-held  → SameRegionRetry (SoftDeletedNameInUse)
            6. else ONLY opaque wrappers       → OpaqueNoEvidence, retry next region
            7. else                            → Unknown
                                                  • Fatal by default (safer)
                                                  • Retryable if -AssumeRetryableOnUnknown

        Rule 6 exists because 'InvalidTemplateDeployment' is a PREFLIGHT rejection: it
        comes back in seconds with nothing provisioned, so the "fatal on unknown avoids
        burning quota across every region" rationale behind rule 7 simply does not apply.

    .PARAMETER ErrorRecord
        The terminating error caught from New-AzResourceGroupDeployment.

    .PARAMETER ResourceGroupName
        Required for drill-in when the outer exception is an opaque wrapper
        (DeploymentFailed / InvalidTemplateDeployment).

    .PARAMETER DeploymentName
        Required for drill-in.

    .PARAMETER TemplateFile
        Enables the re-validation source. Without it a wrapper-only failure stays blind.

    .PARAMETER TemplateParameterObject
        Passed to the re-validation. Mutually exclusive with TemplateParameterFile.

    .PARAMETER TemplateParameterFile
        Passed to the re-validation. Mutually exclusive with TemplateParameterObject.

    .PARAMETER AssumeRetryableOnUnknown
        When set, codes that match neither list are treated as retryable.
        Default is fatal-on-unknown so real bugs surface fast instead of burning
        quota across every region.

    .OUTPUTS
        Hashtable:
            IsRetryable        [bool]
            SameRegionRetry    [bool]      $true → retry in same region first
            Classification     [string]    'Fatal' | 'CapacityShortage' | 'QuotaExceeded' |
                                           'RegionUnsupported' | 'ResourceProviderUnavailable' |
                                           'RegionalFailure' | 'TransientThrottle' |
                                           'ResourceConflict' | 'SoftDeletedNameInUse' |
                                           'OpaqueNoEvidence' |
                                           'UnknownAssumedFatal' | 'UnknownAssumedRetryable'
            MatchedCode        [string]    the ARM code that drove the decision
            TryNextVariation   [bool]      a different variation may resolve the failure
            FailedResourceType [string]    target of a regional failure, when known
            Reason             [string]    surface error message
            AllCodes           [string[]]  every code discovered (for diagnostics)
            RetryAfterSeconds  [int]       suggested backoff for transient retries
            FailedAccounts     [string[]]  Cognitive Services targets in failed operations
            AccountRestoreConflict [bool]  account evidence, not just generic soft-delete text
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord,

        [string]$ResourceGroupName,
        [string]$DeploymentName,

        [string]$TemplateFile,
        [hashtable]$TemplateParameterObject,
        [string]$TemplateParameterFile,

        [switch]$AssumeRetryableOnUnknown
    )

    if ($TemplateParameterObject -and $TemplateParameterFile) {
        throw 'Test-MhhDeploymentFailureRetryable: specify -TemplateParameterObject OR -TemplateParameterFile, not both.'
    }

    $regionalFailures = @{
        ManagedEnvironmentCapacityHeavyUsageError = 'CapacityShortage'
        AKSCapacityHeavyUsage                     = 'CapacityShortage'
        LocationNotAvailableForResourceType       = 'RegionUnsupported'
        NoRegisteredProviderFound                 = 'RegionUnsupported'
        RegionDoesNotAllowProvisioning            = 'RegionUnsupported'
        SubscriptionNotRegistered                 = 'RegionUnsupported'
        ResourceProviderUnavailable               = 'ResourceProviderUnavailable'
    }
    $variationFailures = @(
        'SkuNotAvailable', 'AllocationFailed', 'ZonalAllocationFailed',
        'OverconstrainedAllocationRequest', 'ZoneNotAvailable',
        'InsufficientResourcesAvailable', 'QuotaExceeded', 'NotAvailableForSubscription'
    )
    $sameRegionTransient = @(
        'TooManyRequests', 'OperationTimedOut', 'ServiceUnavailable',
        'RetryableError', 'InternalServerError', 'GatewayTimeout',
        'ResourceNotFound', 'NotFound', 'ParentResourceNotFound'
    )
    $sameRegionConflict = @(
        'Conflict', 'AnotherOperationInProgress', 'ConflictingOperation',
        'CanceledAndSupersededDueToAnotherOperation', 'ResourceUpdateConflict'
    )
    $sameRegionSoftDeleted = @('FlagMustBeSetForRestore')
    $denyFatal = @(
        'InvalidTemplate', 'InvalidTemplateVariable',
        'InvalidTemplateFunctionExpression', 'PreflightValidationCheckFailed',
        'InvalidParameter', 'MissingRequiredParameter', 'InvalidParameterValue',
        'InvalidRequestPropertyValue', 'InvalidRequestContent',
        'Unauthorized', 'Forbidden', 'AuthorizationFailed',
        'RequestDisallowedByPolicy', 'StorageAccountAlreadyTaken',
        'ResourceNameInvalid', 'DeploymentNameInvalid', 'LinkedAuthorizationFailed',
        'AccountNameInvalid', 'SpecialFeatureOrQuotaIdRequired', 'UnsupportedForInternalSubscription'
    )
    $opaqueWrappers = @('DeploymentFailed', 'InvalidTemplateDeployment')

    $ex      = $ErrorRecord.Exception
    $codes   = [System.Collections.Generic.List[string]]::new()
    $blobs   = [System.Collections.Generic.List[string]]::new()

    if ($ex.Message)                                  { $blobs.Add([string]$ex.Message) }
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        $blobs.Add([string]$ErrorRecord.ErrorDetails.Message)
    }
    if ($ex.InnerException -and $ex.InnerException.Message) {
        $blobs.Add([string]$ex.InnerException.Message)
    }

    foreach ($propName in @('ErrorCode', 'Code')) {
        $p = $ex.PSObject.Properties[$propName]
        if ($p -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) {
            $codes.Add([string]$p.Value)
        }
    }
    if ($ex.PSObject.Properties['Body'] -and $ex.Body) {
        try { $blobs.Add(($ex.Body | ConvertTo-Json -Depth 10 -Compress)) }
        catch { Write-Verbose "Cannot read deployment error body: $($_.Exception.Message)" }
    }

    $failedOperationFound = $false
    $failedAccounts = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $regionalTargets = @{}
    if ($ResourceGroupName -and $DeploymentName) {
        $ops = Get-MhhFailedDeploymentOperation -ResourceGroupName $ResourceGroupName -DeploymentName $DeploymentName
        foreach ($op in $ops) {
            $failedOperationFound = $true
            $type = $op.TargetResource.ResourceType
            if ($type -eq 'Microsoft.CognitiveServices/accounts' -and $op.TargetResource.ResourceName) {
                [void]$failedAccounts.Add($op.TargetResource.ResourceName)
            }
            if ($op.StatusCode) { $blobs.Add("StatusCode=$($op.StatusCode)") }
            $sm = $op.StatusMessage
            if ($null -eq $sm) { continue }
            if ($sm -isnot [string]) { $sm = $sm | ConvertTo-Json -Depth 10 -Compress -ErrorAction Stop }
            $blobs.Add($sm)
            if (-not $type -or $type -eq 'Microsoft.Resources/deployments') { continue }
            foreach ($code in (Get-MhhDeploymentErrorCode $sm)) {
                if ($regionalFailures.ContainsKey($code) -or
                    ($code -eq 'InsufficientResourcesAvailable' -and $type -eq 'Microsoft.Search/searchServices')) {
                    $regionalTargets[$code] = $type
                }
            }
        }
    }

    $recognisedCodes = $denyFatal + @($regionalFailures.Keys) + $variationFailures + $sameRegionTransient + $sameRegionConflict + $sameRegionSoftDeleted
    $codesSoFar = @($codes) + @(Get-MhhDeploymentErrorCode ($blobs -join "`n"))
    $recognisedSoFar = @($codesSoFar | Where-Object { $recognisedCodes -contains $_ })
    $needsRevalidation = (-not $failedOperationFound) -and $recognisedSoFar.Count -eq 0
    if ($needsRevalidation -and $ResourceGroupName -and $TemplateFile -and (Test-Path -LiteralPath $TemplateFile -PathType Leaf)) {
        try {
            $validateSplat = @{
                ResourceGroupName = $ResourceGroupName
                TemplateFile      = $TemplateFile
                ErrorAction       = 'Stop'
            }
            if ($TemplateParameterObject) { $validateSplat['TemplateParameterObject'] = $TemplateParameterObject }
            if ($TemplateParameterFile) { $validateSplat['TemplateParameterFile'] = $TemplateParameterFile }

            $pending = [System.Collections.Generic.Queue[object]]::new()
            foreach ($v in @(Test-AzResourceGroupDeployment @validateSplat)) { if ($v) { $pending.Enqueue($v) } }
            $visited = 0
            while ($pending.Count -gt 0 -and $visited -lt 200) {
                $visited++
                $node = $pending.Dequeue()
                $c = Get-MhhResourceProperty -InputObject $node -Name @('Code')
                if ($c) { $codes.Add($c) }
                $m = Get-MhhResourceProperty -InputObject $node -Name @('Message')
                if ($m) { $blobs.Add($m) }
                $d = $node.PSObject.Properties['Details']
                if ($d -and $d.Value) { foreach ($child in @($d.Value)) { if ($child) { $pending.Enqueue($child) } } }
            }
        } catch {
            Write-Verbose "Cannot revalidate deployment: $($_.Exception.Message)"
        }
    }

    $joined = ($blobs -join "`n")
    if ($ResourceGroupName) {
        $targetPattern = '/resourceGroups/([^/]+)/providers/Microsoft\.CognitiveServices/accounts/([A-Za-z0-9_-]+)'
        foreach ($match in [regex]::Matches($joined, $targetPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
            if ($match.Groups[1].Value -ieq $ResourceGroupName) {
                [void]$failedAccounts.Add($match.Groups[2].Value)
            }
        }
    }

    foreach ($code in (Get-MhhDeploymentErrorCode $joined)) { $codes.Add($code) }

    $accountRestoreConflict = $codes -contains 'FlagMustBeSetForRestore' -or $joined -match '\bFlagMustBeSetForRestore\b'
    $regionalOverride = $false
    $heuristics = @(
        @{ Pattern = '(?i)policy violation';                                     Code = 'RequestDisallowedByPolicy'; Override = $false },
        @{ Pattern = '(?i)disallowed by policy';                                 Code = 'RequestDisallowedByPolicy'; Override = $false },
        @{ Pattern = '(?i)not allowed for property';                             Code = 'InvalidRequestPropertyValue'; Override = $false },
        @{ Pattern = '(?i)quota.*exceed|exceed.*quota';                          Code = 'QuotaExceeded'; Override = $true },
        @{ Pattern = '(?i)vCPUs?.*quota|quota.*vCPUs?';                          Code = 'QuotaExceeded'; Override = $true },
        @{ Pattern = '(?i)operation could not be completed.*quota';              Code = 'QuotaExceeded'; Override = $true },
        @{ Pattern = '(?i)provided for the VM size is not valid';                Code = 'SkuNotAvailable'; Override = $true },
        @{ Pattern = '(?i)valid sizes in (the )?current region';                 Code = 'SkuNotAvailable'; Override = $true },
        @{ Pattern = '(?i)requested VM size .* is not available in (the )?current region'; Code = 'SkuNotAvailable'; Override = $true },
        @{ Pattern = '(?i)not available in (the )?(location|region|current region)'; Code = 'SkuNotAvailable'; Override = $true },
        @{ Pattern = '(?i)available VM sizes in each region';                    Code = 'SkuNotAvailable'; Override = $true },
        @{ Pattern = '(?i)not available for subscription';                       Code = 'NotAvailableForSubscription'; Override = $true },
        @{ Pattern = '(?i)allocation failed';                                    Code = 'AllocationFailed'; Override = $true },
        @{ Pattern = '(?i)capacity.*available|currently unavailable in this region'; Code = 'AllocationFailed'; Override = $true },
        @{ Pattern = '(?i)out of the resources required|try .{0,60}in another region|high demand in .*region'; Code = 'InsufficientResourcesAvailable'; Override = $true },
        @{ Pattern = '(?i)the requested size for resource.*not available';       Code = 'SkuNotAvailable'; Override = $true },
        @{ Pattern = '(?i)another operation .*(in progress|being performed)';    Code = 'AnotherOperationInProgress'; Override = $false },
        @{ Pattern = '(?i)conflicting operation';                               Code = 'ConflictingOperation'; Override = $false },
        @{ Pattern = '(?i)FlagMustBeSetForRestore|soft.?deleted';               Code = 'FlagMustBeSetForRestore'; Override = $false },
        @{ Pattern = '(?i)SpecialFeatureOrQuotaIdRequired';                     Code = 'SpecialFeatureOrQuotaIdRequired'; Override = $false },
        @{ Pattern = '(?i)InvalidApiSetId';                                     Code = 'LocationNotAvailableForResourceType'; Override = $true }
    )
    foreach ($h in $heuristics) {
        if ($joined -match $h.Pattern) {
            $codes.Add($h.Code)
            if ($h.Override) { $regionalOverride = $true }
        }
    }
    if ($regionalTargets.ContainsKey('InsufficientResourcesAvailable') -or
        $joined -match 'region [^\r\n]*out of the resources required to provision new services|high demand in [^\r\n]*region') {
        $regionalFailures['InsufficientResourcesAvailable'] = 'CapacityShortage'
    }

    $codesArray = @($codes | Where-Object { $_ } | Select-Object -Unique)
    $hasSpecific = $codesArray | Where-Object { $opaqueWrappers -notcontains $_ }
    if ($hasSpecific) {
        $codesArray = @($hasSpecific)
    }

    if ($regionalOverride) {
        $suppressed = @('InvalidParameter', 'InvalidParameterValue')
        $codesArray = @($codesArray | Where-Object { $suppressed -notcontains $_ })
    }

    $reasonText = if ($ex.Message) { $ex.Message } else { 'Unknown failure' }
    if ($reasonText.Length -gt 500) { $reasonText = $reasonText.Substring(0, 499) + '…' }

    $result = @{
        IsRetryable        = $false
        SameRegionRetry    = $false
        Classification     = 'Unknown'
        MatchedCode        = $null
        TryNextVariation   = $false
        FailedResourceType = $null
        Reason             = $reasonText
        AllCodes           = $codesArray
        RetryAfterSeconds  = 30
        FailedAccounts     = @($failedAccounts)
        AccountRestoreConflict = $accountRestoreConflict -or
            ($codesArray -contains 'FlagMustBeSetForRestore' -and ($failedAccounts.Count -gt 0 -or $joined -match 'Microsoft\.CognitiveServices/accounts'))
    }

    foreach ($c in $codesArray) {
        if ($denyFatal -contains $c) {
            $result.Classification = 'Fatal'
            $result.MatchedCode    = $c
            return $result
        }
    }
    foreach ($c in $codesArray) {
        if ($regionalFailures.ContainsKey($c)) {
            $result.IsRetryable = $true
            $result.Classification = $regionalFailures[$c]
            $result.MatchedCode = $c
            $result.FailedResourceType = $regionalTargets[$c]
            return $result
        }
    }
    foreach ($c in $codesArray) {
        if ($variationFailures -contains $c) {
            $result.IsRetryable = $true
            $result.TryNextVariation = $true
            $result.Classification = if ($c -eq 'QuotaExceeded') { 'QuotaExceeded' } else { 'CapacityShortage' }
            $result.MatchedCode = $c
            return $result
        }
    }
    foreach ($c in $codesArray) {
        if ($sameRegionTransient -contains $c) {
            $result.IsRetryable     = $true
            $result.SameRegionRetry = $true
            $result.Classification  = 'TransientThrottle'
            $result.MatchedCode     = $c
            return $result
        }
    }
    foreach ($c in $codesArray) {
        if ($sameRegionConflict -contains $c) {
            $result.IsRetryable       = $true
            $result.SameRegionRetry   = $true
            $result.Classification    = 'ResourceConflict'
            $result.MatchedCode       = $c
            $result.RetryAfterSeconds = 60
            return $result
        }
    }
    foreach ($c in $codesArray) {
        if ($sameRegionSoftDeleted -contains $c) {
            $result.IsRetryable       = $true
            $result.SameRegionRetry   = $true
            $result.Classification    = 'SoftDeletedNameInUse'
            $result.MatchedCode       = $c
            $result.RetryAfterSeconds = 120
            return $result
        }
    }

    $wrapperOnly = @($codesArray | Where-Object { $opaqueWrappers -contains $_ })
    if ($codesArray.Count -gt 0 -and $wrapperOnly.Count -eq $codesArray.Count) {
        $result.IsRetryable     = $true
        $result.SameRegionRetry = $false
        $result.Classification  = 'OpaqueNoEvidence'
        $result.MatchedCode     = $wrapperOnly[0]
        return $result
    }

    $result.MatchedCode = @($codesArray | Where-Object { $opaqueWrappers -notcontains $_ }) | Select-Object -First 1
    if ($AssumeRetryableOnUnknown.IsPresent) {
        $result.IsRetryable    = $true
        $result.Classification = 'UnknownAssumedRetryable'
    } else {
        $result.IsRetryable    = $false
        $result.Classification = 'UnknownAssumedFatal'
    }
    return $result
}

function Get-MhhAzErrorKind {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $blobs = [System.Collections.Generic.List[string]]::new()

    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        $blobs.Add([string]$ErrorRecord.ErrorDetails.Message)
    }

    $ex = $ErrorRecord.Exception
    $depth = 0
    while ($ex -and $depth -lt 6) {
        if ($ex.Message) { $blobs.Add([string]$ex.Message) }
        foreach ($propName in @('ErrorCode', 'Code', 'Status', 'StatusCode', 'ReasonPhrase')) {
            $p = $ex.PSObject.Properties[$propName]
            if ($p -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) {
                $blobs.Add("StatusCode=$([string]$p.Value)")
            }
        }
        $resp = $ex.PSObject.Properties['Response']
        if ($resp -and $resp.Value) {
            $sc = $resp.Value.PSObject.Properties['StatusCode']
            if ($sc -and $null -ne $sc.Value) { $blobs.Add("StatusCode=$([string]$sc.Value)") }
        }
        if ($ex.PSObject.Properties['Body'] -and $ex.Body) {
            try { $blobs.Add(($ex.Body | ConvertTo-Json -Depth 10 -Compress)) }
            catch { Write-Verbose "Cannot read Azure error body: $($_.Exception.Message)" }
        }
        $ex = $ex.InnerException
        $depth++
    }

    $joined = ($blobs -join "`n")
    $status = '(?:StatusCode|HttpStatus|Status)\s*[:=]\s*'

    if ($joined -match "(?i)\bTooManyRequests\b|\bRequestThrottled\b|\bthrottl|${status}429\b") { return 'Throttled' }
    if ($joined -match "(?i)\bConflict\b|\bScopeLocked\b|\bRoleAssignmentExists\b|\balready exists\b|OperationInProgress|${status}409\b") { return 'Conflict' }
    if ($joined -match "(?i)\bForbidden\b|AuthorizationFailed|AuthorizationPermissionMismatch|InsufficientPrivileges|does not have authorization to perform action|${status}403\b") { return 'Forbidden' }
    if ($joined -match "(?i)\bNotFound\b|ResourceNotFound|SubscriptionNotFound|(?:could not|cannot|was not) be found|\bnot found\b|does not exist|${status}404\b") { return 'NotFound' }
    if ($joined -match "(?i)InternalServerError|ServiceUnavailable|GatewayTimeout|OperationTimedOut|RequestTimeout|ServerTimeout|RetryableError|${status}(?:408|500|502|503|504)\b") { return 'Transient' }

    return 'Other'
}

function Invoke-MhhDeploymentRead {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [scriptblock]$ScriptBlock,

        [Parameter(Position = 1)]
        [string]$Name
    )

    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    $delay = 15
    $attempt = 0

    while ($true) {
        $attempt++
        try {
            return & $ScriptBlock
        }
        catch {
            $kind = Get-MhhAzErrorKind -ErrorRecord $_
            if ($kind -notin 'Throttled', 'Transient') { throw }
            if ([DateTime]::UtcNow.AddSeconds($delay) -ge $deadline) {
                Write-Warning ("[arm-retry] {0}: giving up after {1} attempt(s), still {2}." -f $Name, $attempt, $kind)
                throw
            }

            Write-Warning ("[arm-retry] {0}: attempt {1} failed ({2}), retrying in {3}s. {4}" -f `
                $Name, $attempt, $kind, $delay, $_.Exception.Message)

            Start-Sleep -Seconds $delay
            $delay = [int]($delay * 1.5) + 1
        }
    }
}

function Get-MhhDeploymentCheckpoint {
    [CmdletBinding()]
    param(
        [string]$ResourceGroupName,
        [string]$DeploymentName,
        [int]$CleanupTimeoutSeconds
    )

    $started = Get-MhhUtcNow
    $active = $false
    $lastNotice = $null
    do {
        $state = Invoke-MhhDeploymentRead -Name "read deployment '$DeploymentName'" -ScriptBlock {
                $group = Get-MhhExistingResourceGroup -Name $ResourceGroupName
                $record = $null
                if ($group -and $group.ProvisioningState -ne 'Deleting') {
                    try {
                        $record = Get-AzResourceGroupDeployment -ResourceGroupName $ResourceGroupName -Name $DeploymentName -ErrorAction Stop
                    }
                    catch {
                        if ($_.Exception.Message -notmatch '\bDeploymentNotFound\b' -and (Get-MhhAzErrorKind $_) -ne 'NotFound') { throw }
                    }
                    if (-not $record -and ((Get-AzResourceGroupDeployment -ResourceGroupName $ResourceGroupName -ErrorAction Stop) -or
                            (Get-AzResource -ResourceGroupName $ResourceGroupName -ErrorAction Stop))) {
                        throw "DeploymentStateUnknown: '$ResourceGroupName' is not empty and has no '$DeploymentName' checkpoint."
                    }
                }
                @{ Group = $group; Deployment = $record }
            }

        if ($state.Group -and $state.Group.ProvisioningState -eq 'Deleting') {
            $limit = $CleanupTimeoutSeconds
            $waitingFor = "resource group '$ResourceGroupName' deletion"
        }
        elseif (-not $state.Deployment) {
            if ($active) { throw "DeploymentStateUnknown: active deployment '$DeploymentName' disappeared." }
            return $state
        }
        else {
            $status = $state.Deployment.ProvisioningState
            if ($status -in 'Succeeded', 'Failed', 'Canceled') { return $state }
            if ($status -notin 'Accepted', 'Running', 'Creating', 'Updating', 'Canceling', 'Ready', 'Deploying') {
                throw "DeploymentStateUnknown: '$DeploymentName' has unexpected state '$status'."
            }
            $active = $true
            $limit = 1800
            $waitingFor = "deployment '$DeploymentName' ($status)"
        }
        $remaining = $limit - ((Get-MhhUtcNow) - $started).TotalSeconds
        if ($remaining -le 0) { throw "RegionFallbackWaitTimeout: timed out waiting for $waitingFor." }
        if ($waitingFor -ne $lastNotice) {
            Write-Host "[fallback] Waiting for $waitingFor."
            $lastNotice = $waitingFor
        }
        Start-Sleep -Seconds ([Math]::Min(15, [Math]::Ceiling($remaining)))
    } while ($true)
}

function Get-MhhRecordedVariation {
    param($Deployment, [string[]]$Keys)

    $values = @{}
    foreach ($key in $Keys) {
        $parameters = $Deployment.Parameters
        $recordedKey = $parameters.psbase.Keys | Where-Object { $_ -eq $key }
        if (-not $recordedKey -or $recordedKey -is [array]) {
            throw "DeploymentStateUnknown: cannot recover variation parameter '$key'."
        }
        $parameter = $parameters[$recordedKey]
        if ((Get-MhhObjectProperty $parameter 'Type') -like 'Secure*' -or $null -eq $parameter.Value) {
            throw "DeploymentStateUnknown: '$key' is secure or unavailable; supply secrets as common parameters."
        }
        $value = $parameter.Value
        # Az.Resources returns JArray/JObject values; ConvertTo-Json writes scalar JArray items as empty arrays.
        if ($value -is [Newtonsoft.Json.Linq.JContainer]) {
            $value = ConvertFrom-Json -InputObject $value.ToString() -AsHashtable -NoEnumerate -ErrorAction Stop
        }
        $values[$key] = $value
    }
    return $values
}

function Get-MhhDeploymentVariations {
    param(
        [object]$Variations,
        [string[]]$Keys,
        [string]$Location,
        [hashtable]$Exclude,
        [int]$Limit
    )

    $ErrorActionPreference = 'Stop'
    $items = if ($Variations -is [scriptblock]) { & $Variations $Location } else { $Variations }
    if ($null -ne $Exclude) {
        $previous = [Newtonsoft.Json.Linq.JToken]::Parse((ConvertTo-Json -InputObject $Exclude -Depth 100 -Compress))
    }
    $count = 0
    foreach ($item in $items) {
        if ($item -isnot [System.Collections.IDictionary] -or $item.psbase.Count -ne $Keys.Count) {
            throw "Invalid deployment variation: expected a dictionary with keys [$($Keys -join ', ')]."
        }
        $values = @{}
        foreach ($key in $Keys) {
            $value = $item[$key]
            if ($null -eq $value -or $value -is [securestring] -or $value -is [pscredential]) {
                throw "Invalid deployment variation: '$key' is missing, null or secure."
            }
            if ($Location -and $key -eq 'location' -and $value -ne $Location) {
                throw "Invalid deployment variation: location must match '$Location'."
            }
            $values[$key] = $value
        }
        if ($null -ne $Exclude) {
            $candidate = [Newtonsoft.Json.Linq.JToken]::Parse((ConvertTo-Json -InputObject $values -Depth 100 -Compress))
            if ([Newtonsoft.Json.Linq.JToken]::DeepEquals($previous, $candidate)) { continue }
        }
        if ($Limit -eq 0 -or $count -lt $Limit) {
            $count++
            $values
        }
    }
}

function Invoke-MhhDeploymentWithRegionFallback {
    <#
    .SYNOPSIS
        Run an RG-scoped ARM/Bicep deployment with automatic regional failover
        on capacity / quota / region-unavailable errors.

    .DESCRIPTION
        Wraps New-AzResourceGroupDeployment with a fallback loop across the
        supplied PreferredLocations.

        The caller must provide one dedicated resource group per job, with no concurrent
        writers. This helper owns the whole group, including any resources created outside
        the root template. Nested Bicep modules are fine. There is no deployment lock.

        With -DeploymentName the ARM record is a checkpoint. Succeeded returns its outputs
        without a write, even outside PreferredLocations. Active deployments are waited on
        for up to 30 minutes. Failed or canceled deployments resume in place with recorded
        variation values BEFORE any quota query. Missing history in a populated group stops
        the run. A different variation or region requires a clean group. Regional capacity
        failures skip all remaining variations; SKU and quota failures try the next choice.

        Without -DeploymentName, a region rotation or a Recycle phase wipes the group.

        That makes a restart after a partial run cheap. If the group already exists in a
        region that is in PreferredLocations, it is REUSED: its region is tried first and
        the template is redeployed into it incrementally, so re-running a batch where
        four of five participants succeeded does not destroy and rebuild the four that
        worked. A group left in 'Deleting' state by an earlier run is never reused. To
        force a clean slate, call Remove-MhhResourceGroup before this helper.

        Each region is attempted in phases:

            Reuse    deploy into the existing group, no teardown (first attempt only)
            Recycle  that reuse failed retryably, so wipe and retry in the SAME region
                     before spending a region slot (only follows Reuse). Skipped when
                     the Reuse verdict was region-level (capacity, quota, region or RP
                     unsupported): a wipe cannot change those, so go to the next region.
            Fresh    wipe if needed, create an empty group, deploy

        On failure, Test-MhhDeploymentFailureRetryable classifies the error:
            • Fatal           → rethrow original error immediately
            • RetryNextRegion → try another variation only if TryNextVariation is set,
              otherwise rotate to the next region
            • SameRegionRetry → bounded resubmit into the same group, then next phase.
              On a soft-delete conflict, release deleted Cognitive Services accounts
              belonging to this lab group before resubmitting.

        Requires an active Az subscription context — call
        Set-AzContext -SubscriptionId <id> -Scope Process before invocation.

        Local tests use the current interactive Az login. The helper does not switch
        subscriptions or authenticate on your behalf.

    .PARAMETER PreferredLocations
        Priority-ordered list of Azure regions. Deduplicated and lowercased. An existing
        group's region is promoted to the front when it appears here.

    .PARAMETER ResourceGroupName
        Resource group name. The helper owns the full lifecycle.

    .PARAMETER RgOwnerEntraObjectIds
        Entra object IDs that receive RG-scoped Owner role on every attempt (idempotent).

    .PARAMETER TemplateFile
        Path to the ARM/Bicep template file. Must exist.

    .PARAMETER TemplateParameterObject
        Hashtable of template parameters. Mutually exclusive with TemplateParameterFile.

    .PARAMETER TemplateParameterFile
        Path to a parameter file. Mutually exclusive with TemplateParameterObject.

    .PARAMETER DeploymentNamePrefix
        Prefix for the ARM deployment name. Final name is
        "{prefix}-{location}-{utcTs}-{retry}", truncated to 64 chars.

    .PARAMETER DeploymentName
        Stable name for the single root deployment. Opts into resumable behaviour instead
        of DeploymentNamePrefix. A completed deployment is not updated on reruns.

    .PARAMETER Variations
        Ordered parameter dictionaries or a scriptblock receiving the region and returning
        dictionaries. Empty skips a region; errors abort. Only use non-secret values. Common
        parameters, including stable secrets, go in TemplateParameterObject. Parameter files
        cannot be combined with variations. After a failed resume, use fresh quota reads.

    .PARAMETER VariationKeys
        Parameter names to recover from ARM without invoking the provider. Required for
        scriptblocks; inferred for static dictionaries. All variations must have exactly these keys.

    .PARAMETER MaxVariationsPerRegion
        Maximum fresh variations in each region. Zero means all. Resume and transient
        resubmissions do not count against this limit.

    .PARAMETER MaxAttempts
        Hard cap on REGION attempts. 0 (default) = PreferredLocations.Count, and it is
        always clamped to that. Same-region phases and retries do not consume it.

    .PARAMETER CleanupTimeoutSeconds
        Poll timeout per delete round for "RG deleted?" (default 600).

    .PARAMETER CleanupRetryBudget
        Extra delete-and-poll rounds passed to Remove-MhhResourceGroup (default 2). A
        slow teardown is not a regional problem, so it re-polls in place instead of
        consuming a region attempt.

    .PARAMETER PurgeVerifyTimeoutSeconds
        Time to verify name release after a purge during teardown or a Cognitive Services
        restore conflict (default 900 seconds). A timeout stops fallback before reuse.

    .PARAMETER SameRegionRetryBudget
        Extra resubmits of the same template into the same group for transient
        throttling / 5xx / conflict / soft-delete codes. Default 1 (so up to 2 tries per
        phase before advancing).

    .PARAMETER Tag
        Tags applied to the RG on creation or merged into an existing group's tags.

    .PARAMETER PreDeployHook
        Scriptblock invoked after RG setup, before deployment. Receives the
        chosen location as a single positional argument. Exceptions are
        logged but do not abort the attempt.

    .PARAMETER AssumeRetryableOnUnknown
        When set, unknown ARM codes are treated as retryable. Default: fatal.

    .PARAMETER SkipCredentialRefresh
        Skip local Update-MhhToken checks before attempts and deployments.

    .OUTPUTS
        Hashtable on success:
            Success                     $true
            LocationUsed                region where deployment succeeded
            DeploymentName              ARM deployment name
            DeploymentResult            raw PSResourceGroupDeployment object
            Outputs                     hashtable of output values (name → value)
            Attempts                    per-attempt diagnostic records
            ReusedExistingResourceGroup $true when the winning deployment went into a
                                        pre-existing group rather than a fresh one
            Skipped, Resumed, Values    named mode only: returned an existing success,
                                        succeeded on resume, and non-secret variation values

        Throws on failure:
            • Original ErrorRecord                — when classified Fatal
            • "RegionFallbackExhausted: …"        — all regions failed retryably
            • "RegionFallbackCleanupTimeout: …"   — RG delete poll rounds exhausted

    .EXAMPLE
        Invoke-MhhDeploymentWithRegionFallback -PreferredLocations $PreferredLocation `
            -ResourceGroupName $ResourceGroupName -RgOwnerEntraObjectIds $AllowedEntraUserIds `
            -TemplateFile (Join-Path $PSScriptRoot 'main.bicep') -DeploymentName lab `
            -VariationKeys location, vmSize, vmCount, zones -Variations {
                param($Location)
                $sizes = Get-MhhVmSizes -Location $Location -Sizes 'Standard_D4s_v5','Standard_D4as_v5' `
                    -Count 3 -Order Headroom -Refresh
                foreach ($size in $sizes) {
                    @{ location = $Location; vmSize = $size.VmSize; vmCount = $size.VmCount; zones = @($size.Placement.Zones) }
                }
            }

    .EXAMPLE
        Set-AzContext -SubscriptionId $subId -Scope Process | Out-Null

        $r = Invoke-MhhDeploymentWithRegionFallback `
                -PreferredLocations      @('swedencentral','westeurope','northeurope') `
                -ResourceGroupName       "rg-$user" `
                -RgOwnerEntraObjectIds   @($userObjectId) `
                -TemplateFile            (Join-Path $PSScriptRoot 'main.bicep') `
                -TemplateParameterObject @{
                    parDeploymentPrefix = $parPrefix
                    vmAdminPassword     = ConvertTo-SecureString $pwd -AsPlainText -Force
                } `
                -DeploymentNamePrefix    "lab-$parPrefix" `
                -PreDeployHook           { param($loc) Register-Providers }

        Write-Host "Deployed in $($r.LocationUsed). Outputs: $($r.Outputs.Keys -join ', ')"
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]]$PreferredLocations,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [ValidatePattern('^[\p{L}\p{M}\p{N}._()-]{1,90}(?<!\.)$')]
        [string]$ResourceGroupName,

        [string[]]$RgOwnerEntraObjectIds = @(),

        [Parameter(Mandatory)]
        [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
        [string]$TemplateFile,

        [hashtable]$TemplateParameterObject,

        [ValidateScript({ -not $_ -or (Test-Path -LiteralPath $_ -PathType Leaf) })]
        [string]$TemplateParameterFile = '',

        [ValidatePattern('^[a-zA-Z0-9._\-()]{1,40}$')]
        [string]$DeploymentNamePrefix = 'mhh',

        [ValidateRange(0, 50)]
        [int]$MaxAttempts = 0,

        [ValidateRange(60, 3600)]
        [int]$CleanupTimeoutSeconds = 600,

        [ValidateRange(0, 5)]
        [int]$SameRegionRetryBudget = 1,

        [hashtable]$Tag = @{},

        [scriptblock]$PreDeployHook,

        [ValidateRange(0, 5)]
        [int]$CleanupRetryBudget = 2,

        [switch]$AssumeRetryableOnUnknown,

        [switch]$SkipCredentialRefresh,

        [ValidatePattern('^[a-zA-Z0-9._\-()]{1,64}$')]
        [string]$DeploymentName,

        [ValidateNotNull()]
        [object]$Variations,

        [ValidateNotNullOrEmpty()]
        [string[]]$VariationKeys,

        [ValidateRange(0, 10000)]
        [int]$MaxVariationsPerRegion = 0,

        [ValidateRange(1, 1800)]
        [int]$PurgeVerifyTimeoutSeconds = 900
    )

    if ($TemplateParameterObject -and $TemplateParameterFile) {
        throw "Invoke-MhhDeploymentWithRegionFallback: specify -TemplateParameterObject OR -TemplateParameterFile, not both."
    }
    if ($DeploymentName -and $PSBoundParameters.ContainsKey('DeploymentNamePrefix')) {
        throw 'Specify -DeploymentName OR -DeploymentNamePrefix, not both.'
    }
    if ($null -ne $Variations) {
        if (-not $DeploymentName -or $TemplateParameterFile) {
            throw '-Variations requires -DeploymentName and cannot be used with -TemplateParameterFile.'
        }
        if ($Variations -is [scriptblock]) {
            if (-not $VariationKeys) { throw 'A variation provider requires -VariationKeys.' }
        }
        else {
            $first = @($Variations)[0]
            if ($first -isnot [System.Collections.IDictionary] -or -not $first.psbase.Count) {
                throw '-Variations must be a non-empty array of parameter dictionaries or a scriptblock.'
            }
            if (-not $VariationKeys) { $VariationKeys = @($first.psbase.Keys) }
            $Variations = @(Get-MhhDeploymentVariations -Variations $Variations -Keys $VariationKeys)
        }
        $seenKeys = @{}
        foreach ($key in $VariationKeys) {
            if ([string]::IsNullOrWhiteSpace($key) -or $seenKeys.ContainsKey($key) -or
                ($TemplateParameterObject -and $TemplateParameterObject.ContainsKey($key))) {
                throw "Invalid or duplicate parameter '$key': variation keys must be distinct from common parameters."
            }
            $seenKeys[$key] = $true
        }
    }
    elseif ($VariationKeys -or $PSBoundParameters.ContainsKey('MaxVariationsPerRegion')) {
        throw '-VariationKeys and -MaxVariationsPerRegion require -Variations.'
    }
    $ctx = Get-AzContext -ErrorAction Stop
    if (-not $ctx -or -not $ctx.Subscription -or -not $ctx.Subscription.Id) {
        throw "Invoke-MhhDeploymentWithRegionFallback: no active Az subscription context. Call Set-AzContext -Scope Process first."
    }
    $subscriptionId = $ctx.Subscription.Id

    $locations = @(
        $PreferredLocations |
            ForEach-Object { ($_ -as [string]).Trim().ToLowerInvariant() } |
            Where-Object { $_ } |
            Select-Object -Unique
    )
    if ($locations.Count -eq 0) {
        throw "Invoke-MhhDeploymentWithRegionFallback: PreferredLocations must contain at least one non-empty value."
    }

    $attempts = [System.Collections.Generic.List[hashtable]]::new()
    function New-DeploymentResult {
        param($Record, $Name, $Region, $Reused, $Values, $Phase)
        $outputs = @{}
        if ($Record.Outputs) {
            foreach ($k in $Record.Outputs.Keys) { $outputs[$k] = $Record.Outputs[$k].Value }
        }
        $result = @{
            Success                     = $true
            LocationUsed                = $Region
            DeploymentName              = $Name
            DeploymentResult            = $Record
            Outputs                     = $outputs
            Attempts                    = @($attempts)
            ReusedExistingResourceGroup = $Reused
        }
        if ($DeploymentName) {
            $result.Skipped = $Phase -eq 'Skip'
            $result.Resumed = $Phase -eq 'Resume'
            $result.Values = $Values
        }
        return $result
    }

    $resumeValues = $null
    if ($DeploymentName) {
        $checkpointArgs = @{
            ResourceGroupName = $ResourceGroupName
            DeploymentName = $DeploymentName
            CleanupTimeoutSeconds = $CleanupTimeoutSeconds
        }
        $checkpoint = Get-MhhDeploymentCheckpoint @checkpointArgs
        $existingRg = $checkpoint.Group
        if ($checkpoint.Deployment) {
            $resumeValues = Get-MhhRecordedVariation -Deployment $checkpoint.Deployment -Keys $VariationKeys
            if ($checkpoint.Deployment.ProvisioningState -eq 'Succeeded') {
                Write-Host "[fallback] SKIP '$DeploymentName' already succeeded in '$($existingRg.Location)'."
                return New-DeploymentResult $checkpoint.Deployment $DeploymentName $existingRg.Location $true $resumeValues 'Skip'
            }
            if ($locations -notcontains $existingRg.Location) {
                throw "DeploymentStateUnknown: incomplete deployment '$DeploymentName' in '$($existingRg.Location)' is outside PreferredLocations."
            }
            if ($resumeValues.ContainsKey('location') -and $resumeValues.location -ne $existingRg.Location) {
                throw "DeploymentStateUnknown: recorded location does not match '$($existingRg.Location)'."
            }
        }
    }
    else {
        $existingRg = Get-MhhExistingResourceGroup -Name $ResourceGroupName
    }
    $existingLocation = if ($existingRg) { ([string]$existingRg.Location).Trim().ToLowerInvariant() } else { '' }
    $existingIsDeleting = [bool]($existingRg -and ([string]$existingRg.ProvisioningState) -eq 'Deleting')
    $reuseFirst = $false

    if ($existingRg) {
        if (-not $existingIsDeleting -and $locations -contains $existingLocation) {
            $reuseFirst = $true
            $locations = @($existingLocation) + @($locations | Where-Object { $_ -ne $existingLocation })
            Write-Host "[fallback] RG '$ResourceGroupName' already exists in '$existingLocation' — reusing it and deploying in place first." -ForegroundColor Cyan
        }
        else {
            $why = if ($existingIsDeleting) { 'an earlier run is still deleting it' }
            else { "its location '$existingLocation' is not in PreferredLocations" }
            Write-Host "[fallback] RG '$ResourceGroupName' exists but will be recreated: $why." -ForegroundColor DarkYellow
        }
    }

    $maxAttemptsEffective = if ($MaxAttempts -le 0) { $locations.Count } else { [Math]::Min($MaxAttempts, $locations.Count) }

    Write-Host "[fallback] RG='$ResourceGroupName' sub=$subscriptionId regions=[$($locations -join ',')] max=$maxAttemptsEffective reuse=$reuseFirst" -ForegroundColor Cyan

    function Set-RgOwners {
        param([string]$Name, [string[]]$ObjectIds, [string]$SubId)
        if (-not $ObjectIds -or $ObjectIds.Count -eq 0) { return }
        $scope = "/subscriptions/$SubId/resourceGroups/$Name"
        foreach ($oid in $ObjectIds) {
            if ([string]::IsNullOrWhiteSpace($oid)) { continue }
            $existing = Get-AzRoleAssignment -ObjectId $oid -Scope $scope `
                            -RoleDefinitionName 'Owner' -ErrorAction Stop
            if ($existing) { continue }
            try {
                New-AzRoleAssignment -ObjectId $oid -RoleDefinitionName 'Owner' `
                    -Scope $scope -ErrorAction Stop | Out-Null
                Write-Host "  [fallback] Granted Owner to $oid on RG '$Name'." -ForegroundColor DarkYellow
            } catch {
                if ($_.Exception.Message -match 'already\s+exist|RoleAssignmentExists|Conflict') {
                    continue
                }
                throw
            }
        }
    }

    $baseSplat = @{
        ResourceGroupName = $ResourceGroupName
        TemplateFile      = $TemplateFile
        Mode              = 'Incremental'
        ErrorAction       = 'Stop'
    }
    if ($TemplateParameterObject) { $baseSplat['TemplateParameterObject'] = $TemplateParameterObject }
    if ($TemplateParameterFile)   { $baseSplat['TemplateParameterFile']   = $TemplateParameterFile }

    $attemptPlan = [System.Collections.Generic.List[hashtable]]::new()
    for ($i = 0; $i -lt $maxAttemptsEffective; $i++) {
        if ($DeploymentName) {
            if ($i -eq 0 -and $null -ne $resumeValues) {
                $attemptPlan.Add(@{ Location = $locations[$i]; Phase = 'Resume'; RegionNo = 1; Values = $resumeValues; VariationNo = 0 })
            }
            $phase = if ($i -eq 0 -and $null -ne $resumeValues) { 'Recycle' } else { 'Fresh' }
            $attemptPlan.Add(@{ Location = $locations[$i]; Phase = $phase; RegionNo = $i + 1 })
        }
        elseif ($i -eq 0 -and $reuseFirst) {
            $attemptPlan.Add(@{ Location = $locations[$i]; Phase = 'Reuse'; RegionNo = $i + 1 })
            $attemptPlan.Add(@{ Location = $locations[$i]; Phase = 'Recycle'; RegionNo = $i + 1 })
        }
        else {
            $attemptPlan.Add(@{ Location = $locations[$i]; Phase = 'Fresh'; RegionNo = $i + 1 })
        }
    }

    $stopwatch = [System.Diagnostics.Stopwatch]::new()
    $reusedExisting = $false
    $regionLevelClassifications = @('CapacityShortage', 'QuotaExceeded', 'RegionUnsupported',
        'ResourceProviderUnavailable', 'RegionalFailure')
    $regionRuledOut = ''
    $exclude = $null
    $attemptNo = 0

    for ($step = 0; $step -lt $attemptPlan.Count; $step++) {
        $entry     = $attemptPlan[$step]
        $location  = $entry.Location
        $phase     = $entry.Phase
        $regionNo  = $entry.RegionNo
        if ($regionRuledOut -eq $location) { continue }
        if (-not $DeploymentName) {
            $attemptNo = $step + 1
            Write-Host "[fallback] === Attempt $attemptNo/$($attemptPlan.Count) in '$location' (region $regionNo/$maxAttemptsEffective, phase=$phase) ===" -ForegroundColor Cyan
        }

        if (-not $SkipCredentialRefresh) {
            try {
                Update-MhhToken -Target AzPowerShell | Out-Null
            }
            catch {
                Write-Warning "  [fallback] Credential refresh failed, continuing with the existing login: $($_.Exception.Message)"
            }
        }

        $teardownPerformed = $false
        $teardownInProgress = $false
        try {
            if ($DeploymentName) {
                if ($step -gt 0) {
                    $checkpoint = Get-MhhDeploymentCheckpoint @checkpointArgs
                    if ($checkpoint.Deployment -and $checkpoint.Deployment.ProvisioningState -eq 'Succeeded') {
                        $values = Get-MhhRecordedVariation -Deployment $checkpoint.Deployment -Keys $VariationKeys
                        return New-DeploymentResult $checkpoint.Deployment $DeploymentName $checkpoint.Group.Location $true $values 'Skip'
                    }
                }
                $rg = $checkpoint.Group
            }
            else {
                $rg = Get-MhhExistingResourceGroup -Name $ResourceGroupName
            }
            $needsTeardown = [bool]($rg -and (
                    $phase -eq 'Recycle' -or
                    ([string]$rg.ProvisioningState) -eq 'Deleting' -or
                    ([string]$rg.Location) -ine $location))

            $resolve = $DeploymentName -and -not $entry.ContainsKey('Values')
            $choices = $null
            $resolveAfterDelete = $resolve -and $needsTeardown -and $phase -eq 'Recycle' -and $Variations -is [scriptblock]
            if ($resolve -and -not $resolveAfterDelete) {
                if ($null -eq $Variations) { $choices = @(@{}) }
                else {
                    $choices = @(Get-MhhDeploymentVariations -Variations $Variations -Keys $VariationKeys `
                        -Location $location -Exclude $exclude -Limit $MaxVariationsPerRegion)
                }
                if (-not $choices.Count) {
                    Write-Host "[fallback] No eligible variations in '$location'."
                    $exclude = $null
                    continue
                }
            }

            if ($needsTeardown) {
                $teardownInProgress = $true
                $teardown = Remove-MhhResourceGroup `
                    -ResourceGroupName     $ResourceGroupName `
                    -SubscriptionId        $subscriptionId `
                    -CleanupTimeoutSeconds $CleanupTimeoutSeconds `
                    -CleanupRetryBudget    $CleanupRetryBudget `
                    -PurgeVerifyTimeoutSeconds $PurgeVerifyTimeoutSeconds `
                    -ErrorAction Stop
                $teardownInProgress = $false
                $teardownPerformed = $true
                $rg = $null

                if ($DeploymentName -and (-not $teardown.ManifestCaptured -or $teardown.SoftDeletedResidual.Count -or $teardown.Errors.Count)) {
                    throw "RegionFallbackCleanupFailed: unsafe to reuse '$ResourceGroupName'. $($teardown.Errors -join '; ') $($teardown.SoftDeletedResidual -join ', ')"
                }
                if ($teardown.VaultsDrained -or $teardown.WorkspacesPurged -or $teardown.SoftDeletedPurged) {
                    Write-Host ("  [fallback] Teardown released names: vaults={0} workspaces={1} softDeleted={2}" -f `
                            $teardown.VaultsDrained, $teardown.WorkspacesPurged, $teardown.SoftDeletedPurged) -ForegroundColor DarkYellow
                }
                if ($teardown.Errors -and $teardown.Errors.Count -gt 0) {
                    Write-Warning "  [fallback] Teardown of '$ResourceGroupName' reported $($teardown.Errors.Count) non-fatal error(s):"
                    foreach ($te in $teardown.Errors) { Write-Warning "    - $te" }
                }
            }

            if ($resolve) {
                if ($resolveAfterDelete) {
                    $choices = @(Get-MhhDeploymentVariations -Variations $Variations -Keys $VariationKeys `
                        -Location $location -Exclude $exclude -Limit $MaxVariationsPerRegion)
                }
                $exclude = $null
                if (-not $choices.Count) {
                    Write-Host "[fallback] No eligible variations in '$location'."
                    continue
                }
                $entry.Values = $choices[0]
                $entry.VariationNo = 1
                for ($v = 1; $v -lt $choices.Count; $v++) {
                    $attemptPlan.Insert($step + $v, @{
                        Location = $location; Phase = 'Recycle'; RegionNo = $regionNo
                        Values = $choices[$v]; VariationNo = $v + 1
                    })
                }
            }
            $effectiveParameters = $TemplateParameterObject
            if ($DeploymentName) {
                $attemptNo++
                if ($entry.Values.psbase.Count) {
                    $effectiveParameters = if ($TemplateParameterObject) { $TemplateParameterObject.Clone() } else { @{} }
                    foreach ($key in $VariationKeys) { $effectiveParameters[$key] = $entry.Values[$key] }
                }
                Write-Host "[fallback] Attempt $attemptNo in '$location' (region $regionNo/$maxAttemptsEffective, phase=$phase, variation=$($entry.VariationNo))" -ForegroundColor Cyan
            }

            if ($rg) {
                Write-Host "  [fallback] Reusing existing RG '$ResourceGroupName' in '$location' — deploying in place." -ForegroundColor DarkYellow
                $reusedExisting = $true
                # New-AzResourceGroup -Force REPLACES the tag set, so merge instead.
                if ($Tag.Count) {
                    try {
                        Update-AzTag -ResourceId "/subscriptions/$subscriptionId/resourceGroups/$ResourceGroupName" `
                            -Tag $Tag -Operation Merge -ErrorAction Stop | Out-Null
                    }
                    catch {
                        Write-Warning "  [fallback] Could not merge tags onto the reused RG: $($_.Exception.Message)"
                    }
                }
            }
            else {
                $reusedExisting = $false
                Write-Host "  [fallback] Creating empty RG '$ResourceGroupName' in '$location'." -ForegroundColor DarkYellow
                New-AzResourceGroup -Name $ResourceGroupName -Location $location -Tag $Tag -Force -ErrorAction Stop | Out-Null
            }

            Set-RgOwners -Name $ResourceGroupName -ObjectIds $RgOwnerEntraObjectIds -SubId $subscriptionId
        } catch {
            $msg = $_.Exception.Message
            $attempts.Add(@{
                AttemptNo         = $attemptNo
                Location          = $location
                Phase             = $phase
                TeardownPerformed = $teardownPerformed
                Outcome           = 'SetupFailed'
                Classification    = 'SetupError'
                MatchedCode       = $null
                Reason            = $msg
                DurationSeconds   = 0
                DeploymentName    = $null
                SameRegionRetry   = $false
            })
            Write-Warning "[fallback] Setup failed in '$location' (phase=$phase): $msg"
            if ($teardownInProgress -or $DeploymentName) {
                $_.Exception.Data['MhhAttempts'] = @($attempts)
                throw
            }
            continue
        }

        if ($PreDeployHook) {
            try {
                Write-Host "  [fallback] Running PreDeployHook for '$location'." -ForegroundColor DarkYellow
                & $PreDeployHook $location | Out-Null
            } catch {
                Write-Warning "  [fallback] PreDeployHook threw (continuing): $($_.Exception.Message)"
            }
        }

        $sameRegionTries = 0
        $advancePhase    = $false

        while (-not $advancePhase) {
            $depName = $DeploymentName
            if (-not $depName) {
                $tsPart  = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
                $depName = "$DeploymentNamePrefix-$location-$tsPart-$sameRegionTries"
                if ($depName.Length -gt 64) { $depName = $depName.Substring(0, 64) }
            }

            $splat         = $baseSplat.Clone()
            $splat['Name'] = $depName
            if ($effectiveParameters) { $splat.TemplateParameterObject = $effectiveParameters }

            if (-not $SkipCredentialRefresh) {
                try {
                    Update-MhhToken -Target AzPowerShell | Out-Null
                }
                catch {
                    Write-Warning "  [fallback] Credential refresh failed, continuing with the existing login: $($_.Exception.Message)"
                }
            }

            $attempt = @{
                AttemptNo         = $attemptNo
                Location          = $location
                Phase             = $phase
                TeardownPerformed = $teardownPerformed
                DeploymentName    = $depName
            }
            if ($DeploymentName) {
                $attempt.VariationNo = $entry.VariationNo
                $attempt.VariationValues = $entry.Values
            }
            Write-Host "  [fallback] Submitting deployment '$depName' ..." -ForegroundColor DarkYellow
            $stopwatch.Restart()
            try {
                $deployment = New-AzResourceGroupDeployment @splat
                $stopwatch.Stop()

                if ($deployment.ProvisioningState -ne 'Succeeded') {
                    throw "Deployment '$depName' completed with state '$($deployment.ProvisioningState)'."
                }

                $attempts.Add($attempt + @{
                    Outcome           = 'Success'
                    Classification    = $null
                    MatchedCode       = $null
                    Reason            = $null
                    DurationSeconds   = [int]$stopwatch.Elapsed.TotalSeconds
                    SameRegionRetry   = ($sameRegionTries -gt 0)
                })
                Write-Host "[fallback] SUCCESS in '$location' (phase=$phase) after $attemptNo attempt(s), $($sameRegionTries + 1) submission(s) in this phase." -ForegroundColor Green

                return New-DeploymentResult $deployment $depName $location $reusedExisting $entry.Values $phase
            }
            catch {
                $stopwatch.Stop()
                $verdict = Test-MhhDeploymentFailureRetryable `
                    -ErrorRecord             $_ `
                    -ResourceGroupName       $ResourceGroupName `
                    -DeploymentName          $depName `
                    -TemplateFile            $TemplateFile `
                    -TemplateParameterObject $effectiveParameters `
                    -TemplateParameterFile   $TemplateParameterFile `
                    -AssumeRetryableOnUnknown:$AssumeRetryableOnUnknown.IsPresent

                if ($DeploymentName -and $verdict.Classification -eq 'OpaqueNoEvidence') {
                    $verdict.IsRetryable = $false
                }
                $attempts.Add($attempt + @{
                    Outcome           = if ($verdict.IsRetryable) { 'RetryableFailure' } else { 'FatalFailure' }
                    Classification    = $verdict.Classification
                    MatchedCode       = $verdict.MatchedCode
                    TryNextVariation  = $verdict.TryNextVariation
                    FailedResourceType = $verdict.FailedResourceType
                    Reason            = $verdict.Reason
                    DurationSeconds   = [int]$stopwatch.Elapsed.TotalSeconds
                    SameRegionRetry   = [bool]$verdict.SameRegionRetry
                })
                Write-Warning ("[fallback] Attempt {0} in '{1}' (phase={2}) failed: classification={3}, code={4}, codes=[{5}]" -f `
                        $attemptNo, $location, $phase, $verdict.Classification, $verdict.MatchedCode, ($verdict.AllCodes -join ','))

                if (-not $verdict.IsRetryable) {
                    Write-Host "[fallback] Failure classified FATAL — aborting, will NOT try other regions." -ForegroundColor Red
                    foreach ($a in $attempts) {
                        Write-Host ("  - #{0} '{1}' [{2}] → {3} [{4}] {5}" -f `
                                $a.AttemptNo, $a.Location, $a.Phase, $a.Outcome, $a.Classification, $a.MatchedCode) -ForegroundColor Red
                    }
                    $_.Exception.Data['MhhAttempts'] = @($attempts)
                    throw
                }

                if ($DeploymentName -and $verdict.SameRegionRetry) {
                    $checkpoint = Get-MhhDeploymentCheckpoint @checkpointArgs
                    if ($checkpoint.Deployment -and $checkpoint.Deployment.ProvisioningState -eq 'Succeeded') {
                        return New-DeploymentResult $checkpoint.Deployment $depName $location $reusedExisting $entry.Values $phase
                    }
                }
                $retryInPlace = $verdict.SameRegionRetry -and $sameRegionTries -lt $SameRegionRetryBudget
                if ($verdict.AccountRestoreConflict -and ($retryInPlace -or $step + 1 -lt $attemptPlan.Count)) {
                    if ($verdict.FailedAccounts.Count -eq 0) {
                        throw "Cannot safely retry a soft-deleted Cognitive Services conflict: failed account identity for '$ResourceGroupName' is unavailable."
                    }
                    try {
                        $released = Clear-MhhDeletedCognitiveAccount -SubscriptionId $subscriptionId -ResourceGroupName $ResourceGroupName `
                            -NameFilter $verdict.FailedAccounts -DiscoveryTimeoutSeconds 300 -VerifyTimeoutSeconds $PurgeVerifyTimeoutSeconds
                        if ($released -gt 0) {
                            Write-Host "  [fallback] Verified release of $released deleted account(s) in '$ResourceGroupName'."
                        }
                        else { Write-Warning "[fallback] No matching deleted account found in '$ResourceGroupName' during the retry wait." }
                        if ($retryInPlace) { $sameRegionTries++; continue }
                    }
                    catch {
                        $_.Exception.Data['MhhAttempts'] = @($attempts)
                        throw
                    }
                }
                if ($retryInPlace) {
                    $sameRegionTries++
                    $sleepSec = [Math]::Max(15, [int]$verdict.RetryAfterSeconds)
                    Write-Host "  [fallback] $($verdict.Classification) — resubmitting into the same RG, try $sameRegionTries/$SameRegionRetryBudget after ${sleepSec}s." -ForegroundColor DarkYellow
                    Start-Sleep -Seconds $sleepSec
                    continue
                }

                $advancePhase = $true
                if ($DeploymentName -and $null -ne $Variations -and $verdict.TryNextVariation) {
                    if ($phase -eq 'Resume') { $exclude = $entry.Values }
                }
                elseif ($regionLevelClassifications -contains $verdict.Classification -or ($DeploymentName -and $phase -ne 'Resume')) {
                    $regionRuledOut = $location
                    $target = if ($verdict.FailedResourceType) { " on $($verdict.FailedResourceType)" } else { '' }
                    Write-Host "[fallback] Skipping remaining attempts in '$location': $($verdict.Classification) ($($verdict.MatchedCode))$target." -ForegroundColor DarkYellow
                }
            }
        }
    }

    $summary = ($attempts | ForEach-Object {
            $firstLine = if ($_.Reason) { " — $((([string]$_.Reason) -split "`n")[0])" } else { '' }
            "  - #$($_.AttemptNo) '$($_.Location)' [$($_.Phase)] → $($_.Outcome) [$($_.Classification)] $($_.MatchedCode) ($($_.DurationSeconds)s)$firstLine"
        }) -join "`n"
    $exhausted = [System.InvalidOperationException]::new(
        "RegionFallbackExhausted: deployment failed in all $maxAttemptsEffective region(s) for RG '$ResourceGroupName':`n$summary")
    $exhausted.Data['MhhAttempts'] = @($attempts)
    throw $exhausted
}

$script:MhhLabUsers = @{}

function Get-MhhLabUser {
    <#
    .SYNOPSIS
        Resolve an Entra object ID to a lab-user record.

    .DESCRIPTION
        Resolves each ID with Get-AzADUser and caches successful lookups in
        this module for subsequent calls.

    .PARAMETER UserId
        One or more Entra object ids (GUIDs). Also accepts -ObjectId / -Id.
        Accepts pipeline input.

    .OUTPUTS
        PSCustomObject with Id, UserPrincipalName, ShortName for each input id.

    .EXAMPLE
        $me = Get-MhhLabUser $AllowedEntraUserIds[0]
        Write-Host "Deploying for $($me.UserPrincipalName) ($($me.ShortName))"

    .EXAMPLE
        $AllowedEntraUserIds | Get-MhhLabUser | ForEach-Object { $_.ShortName }
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('ObjectId', 'Id')]
        [ValidateNotNullOrEmpty()]
        [string[]]$UserId
    )

    process {
        foreach ($oid in $UserId) {
            $key = [string]$oid
            if ($script:MhhLabUsers.ContainsKey($key)) {
                $script:MhhLabUsers[$key]
                continue
            }
            $adUser    = Get-AzADUser -ObjectId $key -ErrorAction Stop
            if (-not $adUser.UserPrincipalName) { throw "Get-MhhLabUser: no user principal name found for '$key'." }
            $shortName = ($adUser.UserPrincipalName -split '@')[0].ToLowerInvariant()
            $record    = [PSCustomObject]@{
                Id                = $key
                UserPrincipalName = $adUser.UserPrincipalName
                ShortName         = $shortName
            }
            $script:MhhLabUsers[$key] = $record
            $record
        }
    }
}

function Get-MhhResourceProperty {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string[]]$Name
    )
    if ($null -eq $InputObject) { return $null }
    foreach ($n in $Name) {
        $p = $InputObject.PSObject.Properties[$n]
        if ($p -and $null -ne $p.Value -and -not [string]::IsNullOrEmpty([string]$p.Value)) {
            return [string]$p.Value
        }
    }
    return $null
}

function Get-MhhExistingResourceGroup {
    param([Parameter(Mandatory)][string]$Name)
    try {
        Get-AzResourceGroup -Name $Name -ErrorAction Stop
    }
    catch {
        if ((Get-MhhAzErrorKind -ErrorRecord $_) -eq 'NotFound') { return }
        throw
    }
}

function Get-MhhResourceGroupTeardownPlan {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(ValueFromPipeline)]
        [AllowNull()]
        [object[]]$Resource
    )
    begin {
        $liveDrainMap = @{
            'microsoft.recoveryservices/vaults'        = 'RecoveryServicesVault'
            'microsoft.dataprotection/backupvaults'    = 'BackupVault'
            'microsoft.operationalinsights/workspaces' = 'LogAnalyticsWorkspace'
            'microsoft.fabric/capacities'              = 'FabricCapacity'
        }
        $softDeleteMap = @{
            'microsoft.keyvault/vaults'                      = 'KeyVault'
            'microsoft.keyvault/managedhsms'                 = 'ManagedHsm'
            'microsoft.cognitiveservices/accounts'           = 'CognitiveServices'
            'microsoft.appconfiguration/configurationstores' = 'AppConfiguration'
            'microsoft.apimanagement/service'                = 'ApiManagement'
            'microsoft.machinelearningservices/workspaces'   = 'MLWorkspace'
        }
        $rsv = [System.Collections.Generic.List[object]]::new()
        $bkv = [System.Collections.Generic.List[object]]::new()
        $law = [System.Collections.Generic.List[object]]::new()
        $fab = [System.Collections.Generic.List[object]]::new()
        $sdp = [System.Collections.Generic.List[object]]::new()
        $unhandled = 0
        $collected = [System.Collections.Generic.List[object]]::new()
    }
    process {
        if ($Resource) { foreach ($r in $Resource) { if ($r) { $collected.Add($r) } } }
    }
    end {
        foreach ($r in $collected) {
            $type = Get-MhhResourceProperty -InputObject $r -Name @('ResourceType', 'Type')
            if (-not $type) { $unhandled++; continue }
            $typeKey = $type.ToLowerInvariant()

            $descriptor = [pscustomobject]@{
                Kind              = $null
                Name              = Get-MhhResourceProperty -InputObject $r -Name @('Name', 'ResourceName')
                Location          = Get-MhhResourceProperty -InputObject $r -Name @('Location')
                ResourceGroupName = Get-MhhResourceProperty -InputObject $r -Name @('ResourceGroupName')
                ResourceId        = Get-MhhResourceProperty -InputObject $r -Name @('ResourceId', 'Id')
                ResourceType      = $type
            }

            if ($liveDrainMap.ContainsKey($typeKey)) {
                $descriptor.Kind = $liveDrainMap[$typeKey]
                switch ($descriptor.Kind) {
                    'RecoveryServicesVault' { $rsv.Add($descriptor) }
                    'BackupVault' { $bkv.Add($descriptor) }
                    'LogAnalyticsWorkspace' { $law.Add($descriptor) }
                    'FabricCapacity' { $fab.Add($descriptor) }
                }
            }
            elseif ($softDeleteMap.ContainsKey($typeKey)) {
                $descriptor.Kind = $softDeleteMap[$typeKey]
                $sdp.Add($descriptor)
            }
            else {
                $unhandled++
            }
        }
        return [pscustomobject]@{
            RecoveryServicesVaults = @($rsv)
            BackupVaults           = @($bkv)
            LogAnalyticsWorkspaces = @($law)
            FabricCapacities       = @($fab)
            SoftDeletePurgeTargets = @($sdp)
            UnhandledCount         = $unhandled
        }
    }
}

function Get-MhhArmAsyncOperationPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Response)
    $headers = if ($Response) { $Response.PSObject.Properties['Headers'] } else { $null }
    if (-not $headers -or -not $headers.Value) { return $null }
    foreach ($name in 'Azure-AsyncOperation', 'Location') {
        $value = $null
        if ($headers.Value -is [System.Collections.IDictionary]) {
            if ($headers.Value.Contains($name)) { $value = $headers.Value[$name] }
        }
        else {
            $found = $null
            if ($headers.Value.TryGetValues($name, [ref]$found)) { $value = $found }
        }
        $url = @($value | Where-Object { $_ })[0]
        if ($url) { return ([string]$url) -replace '^https?://[^/]+', '' }
    }
    return $null
}

function Remove-MhhArmResourceSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Resource,
        [Parameter(Mandatory)][string]$ApiVersion,
        [Parameter(Mandatory)][datetime]$Deadline,
        [ValidateRange(1, 300)][int]$PollSeconds = 15
    )
    $pending = [ordered]@{}
    foreach ($r in $Resource) {
        $resp = Invoke-AzRestMethod -Method DELETE -Path "$($r.id)?api-version=$ApiVersion" -ErrorAction Stop
        $status = [int]$resp.StatusCode
        if ($status -eq 404) { continue }
        if ($status -ge 400) { throw "${Label} $($r.name): DELETE returned ${status}: $($resp.Content)" }
        $pending[[string]$r.id] = [pscustomobject]@{ Name = [string]$r.name; Operation = (Get-MhhArmAsyncOperationPath -Response $resp) }
    }
    while ($pending.Count -gt 0) {
        foreach ($id in @($pending.Keys)) {
            $entry = $pending[$id]
            $get = Invoke-AzRestMethod -Method GET -Path "${id}?api-version=$ApiVersion" -ErrorAction Stop
            if ([int]$get.StatusCode -eq 404) { $pending.Remove($id); continue }
            if (-not $entry.Operation) { continue }
            $op = Invoke-AzRestMethod -Method GET -Path $entry.Operation -ErrorAction Stop
            $state = $null
            if ($op.Content) { try { $state = [string]($op.Content | ConvertFrom-Json).status } catch { $state = $null } }
            if ($state -in 'Failed', 'Canceled') { throw "${Label} $($entry.Name): Azure reported ${state}: $($op.Content)" }
        }
        if ($pending.Count -eq 0) { break }
        if ([datetime]::UtcNow -ge $Deadline) {
            throw "${Label}(s) still present when the time budget ran out: $(@($pending.Values | ForEach-Object { $_.Name }) -join ', '). Azure keeps processing the started deletes; the next cleanup run continues from there."
        }
        Start-Sleep -Seconds $PollSeconds
    }
}

function Clear-MhhSiteRecovery {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$VaultId,

        [ValidateRange(60, 7200)]
        [int]$TimeoutSeconds = 900,

        [ValidateRange(1, 300)]
        [int]$PollSeconds = 15
    )
    $apiVersion = '2023-08-01'
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    $stages = [ordered]@{
        'recovery plan'                  = 'replicationRecoveryPlans'
        'replicated item'                = 'replicationProtectedItems'
        'migration item'                 = 'replicationMigrationItems'
        'protection container mapping'   = 'replicationProtectionContainerMappings'
        'network mapping'                = 'replicationNetworkMappings'
        'storage classification mapping' = 'replicationStorageClassificationMappings'
        'recovery services provider'     = 'replicationRecoveryServicesProviders'
        'vCenter'                        = 'replicationvCenters'
        'fabric'                         = 'replicationFabrics'
        'replication policy'             = 'replicationPolicies'
    }
    $removed = 0
    foreach ($stage in $stages.GetEnumerator()) {
        $list = Get-MhhArmPagedValue -Path "$VaultId/$($stage.Value)?api-version=$apiVersion"
        if (-not $list.Ok) {
            $detail = [string]$list.Detail
            if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
            throw "Cannot list $($stage.Key)s (HTTP $($list.Status), page $($list.Pages)): $detail"
        }
        if ($list.Items.Count -eq 0) { continue }
        Write-Host "      Site Recovery: removing $($list.Items.Count) $($stage.Key)(s)..."
        Remove-MhhArmResourceSet -Label $stage.Key -Resource $list.Items -ApiVersion $apiVersion -Deadline $deadline -PollSeconds $PollSeconds
        $removed += $list.Items.Count
    }
    return $removed
}

function Remove-MhhRecoveryServicesVault {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object]$Vault,

        [ValidateRange(60, 7200)]
        [int]$SiteRecoveryTimeoutSeconds = 900
    )
    $drained = 0
    $errors = [System.Collections.Generic.List[string]]::new()
    $vaultName = Get-MhhResourceProperty -InputObject $Vault -Name @('Name')
    $security = @{}
    try {
        Set-AzRecoveryServicesVaultContext -Vault $Vault | Out-Null

        # Unlocked immutability blocks stopping protection with recovery-point removal.
        $security = Get-MhhVaultSecurityState -VaultId $Vault.ID -ApiVersion '2024-04-01' -DisableUnlockedImmutability
        foreach ($e in $security.Errors) { $errors.Add($e) }

        try {
            Set-AzRecoveryServicesVaultProperty -VaultId $Vault.ID -SoftDeleteFeatureState Disable -DisableHybridBackupSecurityFeature $true -ErrorAction Stop | Out-Null
        }
        catch [System.Management.Automation.ParameterBindingException] {
            Set-AzRecoveryServicesVaultProperty -VaultId $Vault.ID -SoftDeleteFeatureState Disable -ErrorAction Stop | Out-Null
        }

        # Windows (MARS) containers have no per-item stop: unregistering deletes their data.
        $workloads = [ordered]@{
            AzureVM = @('AzureVM'); AzureStorage = @('AzureFiles')
            AzureVMAppContainer = @('MSSQL', 'SAPHanaDatabase'); Windows = @()
        }
        foreach ($containerType in $workloads.Keys) {
            $query = @{ ContainerType = $containerType; VaultId = $Vault.ID }
            if ($containerType -eq 'Windows') { $query.BackupManagementType = 'MAB' }
            try {
                $containers = Get-AzRecoveryServicesBackupContainer @query -ErrorAction Stop
            }
            catch {
                $errors.Add("List RSV containers ($containerType) in ${vaultName}: $($_.Exception.Message)")
                continue
            }
            foreach ($c in $containers) {
                foreach ($wlType in $workloads[$containerType]) {
                    try {
                        $items = @(Get-AzRecoveryServicesBackupItem -Container $c -WorkloadType $wlType -VaultId $Vault.ID -ErrorAction Stop)
                    }
                    catch {
                        $errors.Add("List $wlType items in $($c.FriendlyName): $($_.Exception.Message)")
                        continue
                    }
                    foreach ($item in $items) {
                        try {
                            if ($item.DeleteState -eq 'ToBeDeleted') {
                                Undo-AzRecoveryServicesBackupItemDeletion -Item $item -VaultId $Vault.ID -Force -ErrorAction Stop | Out-Null
                            }
                            Disable-AzRecoveryServicesBackupProtection -Item $item -VaultId $Vault.ID -RemoveRecoveryPoints -Force -ErrorAction Stop | Out-Null
                        }
                        catch {
                            $errors.Add("RSV item drain $($item.Name): $($_.Exception.Message)")
                        }
                    }
                }
                try {
                    Unregister-AzRecoveryServicesBackupContainer -Container $c -VaultId $Vault.ID -Force -ErrorAction Stop | Out-Null
                }
                catch {
                    $errors.Add("RSV unregister $($c.FriendlyName): $($_.Exception.Message)")
                }
            }
        }

        try {
            Clear-MhhSiteRecovery -VaultId $Vault.ID -TimeoutSeconds $SiteRecoveryTimeoutSeconds | Out-Null
        }
        catch {
            $errors.Add("Site Recovery teardown of ${vaultName}: $($_.Exception.Message)")
        }

        try {
            Remove-AzRecoveryServicesVault -Vault $Vault -ErrorAction Stop | Out-Null
            $drained = 1
        }
        catch {
            $errors.Add("Remove RSV ${vaultName}: $($_.Exception.Message)")
        }
    }
    catch {
        $errors.Add("RSV drain ${vaultName}: $($_.Exception.Message)")
    }
    if ($drained -eq 0) {
        $retainedItems = $false
        if ($security.SoftDeleteState -eq 'AlwaysOn') {
            try {
                $backups = Get-MhhArmPagedValue -Path "$($Vault.ID)/backupProtectedItems?api-version=2024-04-01"
                if (-not $backups.Ok) { $errors.Add("Backup item inventory incomplete (HTTP $($backups.Status), page $($backups.Pages)).") }
                $retainedItems = @($backups.Items | Where-Object { $_.properties.isScheduledForDeferredDelete -eq $true }).Count -gt 0
            }
            catch { $errors.Add("Cannot verify retained backup items: $($_.Exception.Message)") }
        }
        foreach ($reason in (Get-MhhVaultBlockingReason -Kind 'Recovery Services vault' -VaultName $vaultName -SecurityState $security -HasRetainedItems $retainedItems)) {
            $errors.Add($reason)
        }
        throw "Cannot delete Recovery Services vault ${vaultName}: $($errors -join '; ')"
    }
    return @{ Drained = $drained; Errors = @($errors); Blocking = @() }
}

function Remove-MhhDataProtectionBackupVault {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object]$Vault
    )
    $drained = 0
    $errors = [System.Collections.Generic.List[string]]::new()
    $vaultName = Get-MhhResourceProperty -InputObject $Vault -Name @('Name')
    $vaultId = Get-MhhResourceProperty -InputObject $Vault -Name @('Id', 'ResourceId')
    $security = @{}
    try {
        if ([string]::IsNullOrWhiteSpace($vaultId) -or $vaultId -notmatch '/resourceGroups/') {
            throw "cannot derive resource group from vault id '$vaultId'"
        }
        $rgName = ($vaultId -split '/resourceGroups/')[1].Split('/')[0]

        # Unlocked immutability blocks stopping protection and deleting backup data.
        $security = Get-MhhVaultSecurityState -VaultId $vaultId -ApiVersion '2024-04-01' -DisableUnlockedImmutability
        foreach ($e in $security.Errors) { $errors.Add($e) }

        try {
            Update-AzDataProtectionBackupVault -ResourceGroupName $rgName -VaultName $vaultName -SoftDeleteState Off -ErrorAction Stop | Out-Null
        }
        catch {
            $errors.Add("BackupVault soft-delete off ${vaultName}: $($_.Exception.Message)")
        }

        $instances = Get-AzDataProtectionBackupInstance -ResourceGroupName $rgName -VaultName $vaultName -ErrorAction Stop
        foreach ($bi in $instances) {
            try {
                Stop-AzDataProtectionBackupInstanceProtection -ResourceGroupName $rgName -VaultName $vaultName -BackupInstanceName $bi.Name -ErrorAction Stop | Out-Null
                Remove-AzDataProtectionBackupInstance -ResourceGroupName $rgName -VaultName $vaultName -Name $bi.Name -ErrorAction Stop | Out-Null
            }
            catch {
                $errors.Add("BackupInstance $($bi.Name): $($_.Exception.Message)")
            }
        }

        try {
            Remove-AzDataProtectionBackupVault -ResourceGroupName $rgName -VaultName $vaultName -ErrorAction Stop | Out-Null
            $drained = 1
        }
        catch {
            $errors.Add("Remove BackupVault ${vaultName}: $($_.Exception.Message)")
        }
    }
    catch {
        $errors.Add("BackupVault drain ${vaultName}: $($_.Exception.Message)")
    }
    $blocking = [System.Collections.Generic.List[string]]::new()
    if ($drained -eq 0 -and $security.Count -gt 0) {
        foreach ($reason in (Get-MhhVaultBlockingReason -Kind 'Backup vault' -VaultName $vaultName -SecurityState $security)) { $blocking.Add($reason) }
    }
    return @{ Drained = $drained; Errors = @($errors); Blocking = @($blocking) }
}

function Remove-MhhLogAnalyticsWorkspace {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object]$Workspace
    )
    $purged = 0
    $errors = [System.Collections.Generic.List[string]]::new()
    $name = Get-MhhResourceProperty -InputObject $Workspace -Name @('Name')
    $rg = Get-MhhResourceProperty -InputObject $Workspace -Name @('ResourceGroupName')
    $id = Get-MhhResourceProperty -InputObject $Workspace -Name @('ResourceId', 'Id')
    try {
        $supportsForce = [bool]((Get-Command Remove-AzOperationalInsightsWorkspace -ErrorAction SilentlyContinue).Parameters.ContainsKey('ForceDelete'))
        if ($supportsForce) {
            Remove-AzOperationalInsightsWorkspace -ResourceGroupName $rg -Name $name -ForceDelete -Force -Confirm:$false -ErrorAction Stop | Out-Null
        }
        elseif ($id) {
            $resp = Invoke-AzRestMethod -Method DELETE -Path ("$id" + "?api-version=2023-09-01&force=true") -ErrorAction Stop
            if ($resp.StatusCode -ge 400) { throw "REST force-delete returned $($resp.StatusCode): $($resp.Content)" }
        }
        else {
            Remove-AzOperationalInsightsWorkspace -ResourceGroupName $rg -Name $name -Force -Confirm:$false -ErrorAction Stop | Out-Null
        }
        $purged = 1
    }
    catch {
        $errors.Add("Force-delete LA workspace ${name}: $($_.Exception.Message)")
    }
    return @{ Purged = $purged; Errors = @($errors) }
}

function Get-MhhVaultSecurityState {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$VaultId,
        [Parameter(Mandatory)][string]$ApiVersion,
        [switch]$DisableUnlockedImmutability
    )
    $state = @{
        ImmutabilityState       = $null
        SoftDeleteState         = $null
        SoftDeleteRetentionDays = $null
        ImmutabilityDisabled    = $false
        Errors                  = @()
    }
    $errors = [System.Collections.Generic.List[string]]::new()
    $vaultName = ($VaultId -split '/')[-1]
    $path = $VaultId + "?api-version=$ApiVersion"
    try {
        $resp = Invoke-AzRestMethod -Method GET -Path $path -ErrorAction Stop
        if ($resp.StatusCode -ge 400) { throw "GET returned $($resp.StatusCode): $($resp.Content)" }
        $props = ($resp.Content | ConvertFrom-Json).properties
        $sec = if ($props -and $props.PSObject.Properties['securitySettings']) { $props.securitySettings } else { $null }
        if ($sec) {
            $imm = if ($sec.PSObject.Properties['immutabilitySettings']) { $sec.immutabilitySettings } else { $null }
            $state.ImmutabilityState = Get-MhhResourceProperty -InputObject $imm -Name @('state')
            $sd = if ($sec.PSObject.Properties['softDeleteSettings']) { $sec.softDeleteSettings } else { $null }
            $state.SoftDeleteState = Get-MhhResourceProperty -InputObject $sd -Name @('softDeleteState', 'state')
            $days = Get-MhhResourceProperty -InputObject $sd -Name @('softDeleteRetentionPeriodInDays', 'retentionDurationInDays')
            if ($days) { $state.SoftDeleteRetentionDays = [int][double]$days }
        }

        if ($DisableUnlockedImmutability -and $state.ImmutabilityState -eq 'Unlocked') {
            $payload = @{ properties = @{ securitySettings = @{ immutabilitySettings = @{ state = 'Disabled' } } } } | ConvertTo-Json -Depth 6
            $patch = Invoke-AzRestMethod -Method PATCH -Path $path -Payload $payload -WaitForCompletion -ErrorAction Stop
            if ($patch.StatusCode -ge 400) { throw "disabling unlocked immutability returned $($patch.StatusCode): $($patch.Content)" }
            $state.ImmutabilityDisabled = $true
            $state.ImmutabilityState = 'Disabled'
        }
    }
    catch {
        $errors.Add("Vault security settings ${vaultName}: $($_.Exception.Message)")
    }
    $state.Errors = @($errors)
    return $state
}

function Get-MhhVaultBlockingReason {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][hashtable]$SecurityState,
        [bool]$HasRetainedItems = $true
    )
    $reasons = [System.Collections.Generic.List[string]]::new()
    if ($SecurityState.ImmutabilityState -eq 'Locked') {
        $reasons.Add("$Kind $VaultName has LOCKED immutability: its recovery points are kept until they expire under the backup policy, and the vault cannot be deleted before that.")
    }
    if ($HasRetainedItems -and $SecurityState.SoftDeleteState -eq 'AlwaysOn') {
        $days = if ($SecurityState.SoftDeleteRetentionDays) { "$($SecurityState.SoftDeleteRetentionDays) days" } else { 'the soft-delete retention period' }
        $reasons.Add("$Kind $VaultName has always-on soft delete: soft-deleted backup items are kept for $days and block deleting the vault until then.")
    }
    return @($reasons)
}

function Get-MhhArmPagedValue {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateRange(1, 1000)][int]$MaxPages = 200,
        [switch]$RequireValue
    )
    $items = [System.Collections.Generic.List[object]]::new()
    $next = $Path
    $pages = 0
    $status = 0
    while ($next -and $pages -lt $MaxPages) {
        $resp = Invoke-AzRestMethod -Method GET -Path $next -ErrorAction Stop
        $pages++
        $status = [int]$resp.StatusCode
        if ($status -lt 200 -or $status -ge 300) {
            return @{ Items = @($items); Ok = $false; Status = $status; Pages = $pages; Detail = [string]$resp.Content; RetryAfterSeconds = (Get-MhhRetryAfterSeconds -Response $resp) }
        }
        if (-not $resp.Content -and -not $RequireValue) { $next = $null; break }
        $body = $resp.Content | ConvertFrom-Json -ErrorAction Stop
        if ($RequireValue -and $body.value -isnot [array]) {
            throw "Invalid inventory response for $Path (HTTP $status, page $pages): expected a value array."
        }
        foreach ($entry in $body.value) { $items.Add($entry) }
        $link = $body.PSObject.Properties['nextLink']
        # nextLink is an absolute URL; Invoke-AzRestMethod -Path wants host-relative.
        $next = if ($link -and $link.Value) { ([string]$link.Value) -replace '^https?://[^/]+', '' } else { $null }
    }
    return @{ Items = @($items); Ok = (-not $next); Status = $status; Pages = $pages }
}

function Get-MhhDeletedAccountId {
    param([string]$SubscriptionId, [object]$Account, [string]$ResourceGroupName)

    # List responses can carry either the original account id or the deleted-account id.
    $id = [string]$Account.Id
    if (-not $id) { $id = [string]$Account.ResourceId }
    $location = [string]$Account.Location
    if ($id -match '^/subscriptions/([^/]+)/providers/Microsoft\.CognitiveServices/locations/([^/]+)/resourceGroups/([^/]+)/deletedAccounts/([^/]+)$') {
        $sub, $location, $group, $name = $Matches[1], $Matches[2], $Matches[3], $Matches[4]
    }
    elseif ($id -match '^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/Microsoft\.CognitiveServices/accounts/([^/]+)$') {
        $sub, $group, $name = $Matches[1], $Matches[2], $Matches[3]
    }
    elseif (-not $id) {
        $sub = $SubscriptionId
        $group = $Account.ResourceGroupName
        $name = if ($Account.AccountName) { $Account.AccountName } else { $Account.Name }
    }
    else { throw "Unexpected Cognitive Services account id: '$id'." }
    if ($sub -ne $SubscriptionId -or -not $group -or -not $location -or -not $name -or
        $group -match '[/\\?#]' -or $location -match '[/\\?#]' -or $name -match '[/\\?#]') {
        throw "Cannot verify deleted Cognitive Services account identity in subscription '$SubscriptionId': '$id' ($($Account.Name))."
    }
    if ($ResourceGroupName -and $group -ne $ResourceGroupName) { return }
    return "/subscriptions/$SubscriptionId/providers/Microsoft.CognitiveServices/locations/$location/resourceGroups/$group/deletedAccounts/$name"
}

function Get-MhhSoftDeleteTargetKey {
    param([Parameter(Mandatory)][object]$Resource)
    if (-not $Resource.Kind -or -not $Resource.Name) {
        throw 'A soft-delete target must have a resource Kind and Name.'
    }
    return "$($Resource.Kind)/$($Resource.Name)"
}

function Get-MhhUtcNow {
    return [datetime]::UtcNow
}

function Test-MhhResourceGroupDeleted {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [AllowEmptyString()][string]$ResourceGroupName
    )
    if (-not $ResourceGroupName -or $ResourceGroupName -match '[/\\?#]') { return $false }
    $response = Invoke-AzRestMethod -Method GET -Path "/subscriptions/$SubscriptionId/resourcegroups/${ResourceGroupName}?api-version=2021-04-01" -ErrorAction Stop
    if ($response.StatusCode -eq 404) { return $true }
    if ($response.StatusCode -eq 200) { return $false }
    throw "Cannot check whether resource group '$ResourceGroupName' is deleted (HTTP $($response.StatusCode))."
}

function Get-MhhSoftDeletedInventoryWithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][object[]]$Resource
    )

    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            return @(Get-MhhSoftDeletedInventory -SubscriptionId $SubscriptionId -Resource $Resource)
        }
        catch {
            $message = "$($_.Exception.Message) $($_.ErrorDetails.Message)"
            $transient = $message -match '(?i)HTTP (408|429|500|502|503|504)\b|TooManyRequests|ServiceUnavailable|GatewayTimeout|OperationTimedOut|connection.*(reset|closed|timed out)'
            if (-not $transient -or $attempt -eq 5) { throw }
            $retryAfter = 0
            if ($message -match '(?i)Retry-After:\s*(\d+)') { $retryAfter = [int]$Matches[1] }
            $delay = if ($retryAfter -gt 0) { [Math]::Min($retryAfter, 60) } else { [Math]::Min(5 * [Math]::Pow(2, $attempt - 1), 60) }
            Start-Sleep -Seconds $delay
        }
    }
}

function Clear-MhhCapturedSoftDeletedResources {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][object[]]$Resource,
        [ValidateRange(1, 1800)][int]$DiscoveryTimeoutSeconds = 300,
        [ValidateRange(0, 1800)][int]$VerifyTimeoutSeconds = 180
    )
    $targets = @($Resource | Where-Object { $_ -and $_.Kind -and $_.Name })
    if ($targets.Count -eq 0) { return 0 }

    $cognitiveAccounts = @($targets | Where-Object Kind -eq 'CognitiveServices')
    $otherTargets = @($targets | Where-Object Kind -ne 'CognitiveServices')
    $pending = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($target in $otherTargets) {
        $key = Get-MhhSoftDeleteTargetKey $target
        if ($target.ResourceId) { $key += "/$($target.ResourceId)" }
        $pending[$key] = $target
    }
    $purged = 0
    if ($cognitiveAccounts.Count -gt 0) {
        $purged += Clear-MhhDeletedCognitiveAccount -SubscriptionId $SubscriptionId -Account $cognitiveAccounts `
            -DiscoveryTimeoutSeconds $DiscoveryTimeoutSeconds -VerifyTimeoutSeconds $VerifyTimeoutSeconds
    }
    $discoveryDeadline = (Get-MhhUtcNow).AddSeconds($DiscoveryTimeoutSeconds)

    while ($pending.Count -gt 0) {
        $inventory = @(Get-MhhSoftDeletedInventoryWithRetry -SubscriptionId $SubscriptionId -Resource $otherTargets)
        $visibleByKind = @{}
        foreach ($key in @($pending.Keys)) {
            $target = $pending[$key]
            if ($inventory -notcontains (Get-MhhSoftDeleteTargetKey $target)) { continue }
            if (-not $visibleByKind.ContainsKey($target.Kind)) {
                $visibleByKind[$target.Kind] = [System.Collections.Generic.List[object]]::new()
            }
            $visibleByKind[$target.Kind].Add($target)
            [void]$pending.Remove($key)
        }

        foreach ($kind in $visibleByKind.Keys) {
            $batch = @($visibleByKind[$kind])
            $names = @($batch | ForEach-Object { [string]$_.Name } | Select-Object -Unique)
            $resourceIds = @()
            if ($kind -eq 'MLWorkspace') {
                $resourceIds = @($batch | ForEach-Object { [string]$_.ResourceId } | Where-Object { $_ })
                if ($resourceIds.Count -ne $batch.Count) {
                    throw "Cannot safely purge captured $kind resources without every resource ID."
                }
            }
            $result = Clear-MhhSoftDeletedResources -SubscriptionId $SubscriptionId -NameFilter $names `
                -Kind $kind -ResourceIdFilter $resourceIds
            if ($result.Errors.Count -gt 0) {
                throw "Purge of captured $kind resources failed: $($result.Errors -join '; ')"
            }
            $purged += $result.Purged
        }

        if ($pending.Count -eq 0) { break }
        $remaining = ($discoveryDeadline - (Get-MhhUtcNow)).TotalSeconds
        if ($remaining -le 0) {
            # Some stores are never soft-deleted (App Configuration Free/Developer tier).
            foreach ($key in @($pending.Keys)) {
                $group = [string]$pending[$key].ResourceGroupName
                if (Test-MhhResourceGroupDeleted -SubscriptionId $SubscriptionId -ResourceGroupName $group) {
                    Write-Warning "$(Get-MhhSoftDeleteTargetKey $pending[$key]) never appeared as soft-deleted and resource group '$group' is gone; treating it as released."
                    [void]$pending.Remove($key)
                }
            }
            if ($pending.Count -eq 0) { break }
            throw "Captured soft-deleted resources did not appear within ${DiscoveryTimeoutSeconds}s: $($pending.Keys -join ', ')."
        }
        Start-Sleep -Seconds ([Math]::Min(15, [int][Math]::Ceiling($remaining)))
    }

    if ($VerifyTimeoutSeconds -eq 0) { return $purged }
    $expected = @($otherTargets | ForEach-Object { Get-MhhSoftDeleteTargetKey $_ })
    if ($expected.Count -eq 0) { return $purged }
    $verifyDeadline = (Get-MhhUtcNow).AddSeconds($VerifyTimeoutSeconds)
    $cleanReads = 0
    while ($cleanReads -lt 2) {
        Start-Sleep -Seconds 15
        $inventory = @(Get-MhhSoftDeletedInventoryWithRetry -SubscriptionId $SubscriptionId -Resource $otherTargets)
        $remainingTargets = @($expected | Where-Object { $inventory -contains $_ })
        if ($remainingTargets.Count -gt 0) {
            $cleanReads = 0
            Write-Host "  Captured resources remain soft-deleted; checking again: $($remainingTargets -join ', ')" -ForegroundColor DarkYellow
        }
        else {
            $cleanReads++
        }
        if ($cleanReads -eq 2) { return $purged }
        if ((Get-MhhUtcNow) -ge $verifyDeadline) {
            throw "Cannot verify release of captured resources within ${VerifyTimeoutSeconds}s: $($remainingTargets -join ', ')."
        }
    }
    return $purged
}

function Invoke-MhhSoftDeletePurgeRequest {
    param([Parameter(Mandatory)][string]$Path)
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $response = Invoke-AzRestMethod -Method DELETE -Path $Path -ErrorAction Stop
        if ($attempt -eq 3 -or ($response.StatusCode -lt 500 -and $response.StatusCode -ne 429)) { return $response }
        Start-Sleep -Seconds (10 * $attempt)
    }
}

function Clear-MhhDeletedCognitiveAccount {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [string]$ResourceGroupName,
        [object[]]$Account = @(),
        [string[]]$NameFilter,
        [ValidateRange(0, 1800)][int]$DiscoveryTimeoutSeconds = 300,
        [ValidateRange(0, 1800)][int]$VerifyTimeoutSeconds = 180
    )
    if (-not $Account.Count -and (-not $ResourceGroupName -or -not $NameFilter)) {
        throw 'A captured account or a specific resource group and account name are required for purge.'
    }
    $api = 'api-version=2021-04-30'
    $path = "/subscriptions/$SubscriptionId/providers/Microsoft.CognitiveServices/deletedAccounts?$api"
    $known = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $submitted = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Account) {
        $id = Get-MhhDeletedAccountId -SubscriptionId $SubscriptionId -Account $item -ResourceGroupName $ResourceGroupName
        if (-not $id) { throw "Captured account '$($item.Name)' is not in '$ResourceGroupName'." }
        if ($NameFilter -and $id.Split('/')[-1] -notin $NameFilter) { continue }
        [void]$known.Add($id)
    }

    $discovered = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $notSoftDeleted = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $expectedNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($ResourceGroupName -and $NameFilter) { foreach ($name in $NameFilter) { [void]$expectedNames.Add($name) } }
    $discoveryDeadline = (Get-MhhUtcNow).AddSeconds($DiscoveryTimeoutSeconds)
    $verificationDeadline = $null
    $clean = 0
    while ($true) {
        $list = Get-MhhArmPagedValue -Path $path -RequireValue
        if (-not $list.Ok) {
            $deadline = $verificationDeadline ?? $discoveryDeadline
            $transient = $list.Status -in 408, 429, 500, 502, 503, 504
            if (-not $transient -or (Get-MhhUtcNow) -ge $deadline) {
                throw "CognitiveServices deleted-resource inventory incomplete (HTTP $($list.Status), page $($list.Pages))."
            }
            $clean = 0
            $retryAfter = if ($list.RetryAfterSeconds) { [int]$list.RetryAfterSeconds } else { 5 }
            Start-Sleep -Seconds ([Math]::Min($retryAfter, [Math]::Max(1, [int][Math]::Ceiling(($deadline - (Get-MhhUtcNow)).TotalSeconds))))
            continue
        }
        $removed = @(Get-AzCognitiveServicesAccount -InRemovedState -ErrorAction Stop)
        $present = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in ($list.Items + $removed)) {
            $id = Get-MhhDeletedAccountId -SubscriptionId $SubscriptionId -Account $item -ResourceGroupName $ResourceGroupName
            if (-not $id -or ($NameFilter -and $id.Split('/')[-1] -notin $NameFilter)) { continue }
            if ($Account.Count -gt 0 -and -not $known.Contains($id)) { continue }
            [void]$known.Add($id)
            [void]$discovered.Add($id)
            [void]$present.Add($id)
        }
        if ($ResourceGroupName -and -not $NameFilter -and $known.Count -gt 1) {
            throw "Cannot identify the conflicting account in '$ResourceGroupName'; refusing to purge multiple candidates: $($known -join ', ')."
        }
        if (-not $ResourceGroupName -and $known.Count -eq 0) { return 0 }
        foreach ($id in $known) {
            if ($present.Contains($id)) { continue }
            $response = Invoke-AzRestMethod -Method GET -Path "${id}?$api" -ErrorAction Stop
            if ($response.StatusCode -eq 404) { continue }
            if ($response.StatusCode -ne 200) { throw "Cannot verify $id (HTTP $($response.StatusCode))." }
            [void]$discovered.Add($id)
            [void]$present.Add($id)
        }
        foreach ($id in $present) {
            if ($submitted.Contains($id)) { continue }
            Write-Host "  Purging deleted account: $id"
            $response = Invoke-MhhSoftDeletePurgeRequest -Path "${id}?$api"
            if ($response.StatusCode -eq 404) { continue }
            if ($response.StatusCode -notin 200, 202, 204) {
                throw "Cannot purge $id (HTTP $($response.StatusCode)): $($response.Content)"
            }
            [void]$submitted.Add($id)
        }
        $unseen = @($known | Where-Object { -not $discovered.Contains($_) -and -not $notSoftDeleted.Contains($_) })
        $foundNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($id in $discovered) { [void]$foundNames.Add($id.Split('/')[-1]) }
        $missingNames = @($expectedNames | Where-Object { -not $foundNames.Contains($_) })
        if ($unseen.Count -gt 0 -or $missingNames.Count -gt 0) {
            $remaining = ($discoveryDeadline - (Get-MhhUtcNow)).TotalSeconds
            if ($remaining -gt 0) {
                Start-Sleep -Seconds ([Math]::Min(15, [int][Math]::Ceiling($remaining)))
                continue
            }
            foreach ($id in $unseen) {
                $group = $id.Split('/')[8]
                if (Test-MhhResourceGroupDeleted -SubscriptionId $SubscriptionId -ResourceGroupName $group) {
                    Write-Warning "Captured account $id never appeared as soft-deleted and resource group '$group' is gone; treating it as released."
                    [void]$notSoftDeleted.Add($id)
                }
            }
            $missing = @($unseen | Where-Object { -not $notSoftDeleted.Contains($_) }) + @($missingNames)
            if ($missing.Count -gt 0) {
                throw "Captured deleted account did not appear within ${DiscoveryTimeoutSeconds}s: $($missing -join ', ')."
            }
        }
        if ($null -eq $verificationDeadline) { $verificationDeadline = (Get-MhhUtcNow).AddSeconds($VerifyTimeoutSeconds) }
        if ($VerifyTimeoutSeconds -eq 0) { return $submitted.Count }
        if ($present.Count -gt 0 -or $known.Count -eq 0) { $clean = 0 } else { $clean++ }
        if ($clean -ge 2) { return $submitted.Count }
        $remaining = ($verificationDeadline - (Get-MhhUtcNow)).TotalSeconds
        if ($remaining -le 0) {
            if ($known.Count -eq 0) { return 0 }
            throw "Cannot verify deleted account release after ${VerifyTimeoutSeconds}s: $($known -join ', ')."
        }
        $delay = [Math]::Min(15, [int][Math]::Ceiling($remaining))
        Start-Sleep -Seconds $delay
    }
}

function Invoke-MhhSoftDeleteRestPurge {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$ListPath,
        [Parameter(Mandatory)][string]$PurgeQuery,
        [Parameter(Mandatory)][string[]]$NameFilter,
        [string[]]$ResourceIdFilter
    )
    $purged = 0
    $errors = [System.Collections.Generic.List[string]]::new()
    try {
        $list = Get-MhhArmPagedValue -Path $ListPath
        if (-not $list.Ok) {
            throw "$Label list incomplete (HTTP $($list.Status) on page $($list.Pages))."
        }
        foreach ($item in $list.Items) {
            $name = if ($item.name) { [string]$item.name } else { ([string]$item.id -split '/')[-1] }
            if ($name -notin $NameFilter) { continue }
            if ($ResourceIdFilter -and $item.id -notin $ResourceIdFilter) { continue }
            try {
                $purgePath = "$($item.id)" + "?$PurgeQuery"
                $purgeResp = Invoke-MhhSoftDeletePurgeRequest -Path $purgePath
                $lastStatus = [int]$purgeResp.StatusCode
                $lastBody = [string]$purgeResp.Content
                $ok = $lastStatus -lt 400 -or $lastStatus -eq 404
                if (-not $ok) {
                    $recheck = Get-MhhArmPagedValue -Path $ListPath
                    if ($recheck -and $recheck.Ok) {
                        $ok = -not @($recheck.Items | Where-Object { $_.id -eq $item.id })
                    }
                }
                if (-not $ok) {
                    if ($lastBody.Length -gt 500) { $lastBody = $lastBody.Substring(0, 500) }
                    throw "purge returned ${lastStatus}: $lastBody"
                }
                $purged++
            }
            catch {
                $errors.Add("Purge $Label ${name}: $($_.Exception.Message)")
            }
        }
    }
    catch {
        $errors.Add("$Label purge enumeration: $($_.Exception.Message)")
    }
    return @{ Purged = $purged; Errors = @($errors) }
}

function Clear-MhhSoftDeletedResources {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SubscriptionId,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]]$NameFilter,

        [Parameter(Mandatory)][string]$Kind,
        [string[]]$ResourceIdFilter
    )

    $purged = 0
    $errors = [System.Collections.Generic.List[string]]::new()
    if ($Kind -eq 'KeyVault') {
        foreach ($kv in (Get-AzKeyVault -InRemovedState -ErrorAction Stop)) {
            if ($kv.VaultName -notin $NameFilter) { continue }
            if ($kv.EnablePurgeProtection -and $kv.ScheduledPurgeDate -and $kv.ScheduledPurgeDate -gt [datetime]::UtcNow) {
                $until = ([datetime]$kv.ScheduledPurgeDate).ToUniversalTime()
                $errors.Add("Key Vault $($kv.VaultName) is purge-protected until $($until.ToString('u')).")
                continue
            }
            try {
                Remove-AzKeyVault -VaultName $kv.VaultName -Location $kv.Location -InRemovedState -Force -ErrorAction Stop | Out-Null
                $purged++
            }
            catch { $errors.Add("Purge KV $($kv.VaultName): $($_.Exception.Message)") }
        }
    }
    elseif ($Kind -eq 'ManagedHSM') {
        foreach ($hsm in (Get-AzKeyVaultManagedHsm -InRemovedState -ErrorAction Stop)) {
            if ($hsm.Name -notin $NameFilter) { continue }
            try {
                Remove-AzKeyVaultManagedHsm -Name $hsm.Name -Location $hsm.Location -InRemovedState -Force -ErrorAction Stop | Out-Null
                $purged++
            }
            catch { $errors.Add("Purge Managed HSM $($hsm.Name): $($_.Exception.Message)") }
        }
    }
    elseif ($Kind -eq 'AppConfiguration') {
        foreach ($s in (Get-AzAppConfigurationDeletedStore -ErrorAction Stop)) {
            if ($s.Name -notin $NameFilter) { continue }
            try {
                Clear-AzAppConfigurationDeletedStore -Location $s.Location -Name $s.Name -PassThru -ErrorAction Stop | Out-Null
                $purged++
            }
            catch { $errors.Add("Purge AppConfig $($s.Name): $($_.Exception.Message)") }
        }
    }
    else {
        $restSpecs = @(
            @{
                Label      = 'API Management'
                Kind       = 'ApiManagement'
                ListPath   = "/subscriptions/$SubscriptionId/providers/Microsoft.ApiManagement/deletedservices?api-version=2022-08-01"
                PurgeQuery = 'api-version=2022-08-01'
            },
            @{
                Label      = 'ML/Foundry (hub) workspace'
                Kind       = 'MLWorkspace'
                ListPath   = "/subscriptions/$SubscriptionId/providers/Microsoft.MachineLearningServices/workspaces?api-version=2024-04-01&%24filter=deleted%20eq%20true"
                PurgeQuery = 'api-version=2024-04-01&forceToPurge=true'
            }
        )
        foreach ($spec in $restSpecs) {
            if ($Kind -ne $spec.Kind) { continue }
            $r = Invoke-MhhSoftDeleteRestPurge -Label $spec.Label -ListPath $spec.ListPath -PurgeQuery $spec.PurgeQuery `
                -NameFilter $NameFilter -ResourceIdFilter $ResourceIdFilter
            $purged += $r.Purged
            foreach ($e in $r.Errors) { $errors.Add($e) }
        }
    }

    return @{ Purged = $purged; Errors = @($errors) }
}

function Get-MhhSoftDeletedInventory {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SubscriptionId,

        [Parameter(Mandatory)][object[]]$Resource
    )

    $kinds = $Resource.Kind
    $residual = [System.Collections.Generic.List[string]]::new()
    if ($kinds -contains 'KeyVault') {
        foreach ($x in (Get-AzKeyVault -InRemovedState -ErrorAction Stop)) { $residual.Add("KeyVault/$($x.VaultName)") }
    }
    if ($kinds -contains 'ManagedHSM') {
        foreach ($x in (Get-AzKeyVaultManagedHsm -InRemovedState -ErrorAction Stop)) { $residual.Add("ManagedHSM/$($x.Name)") }
    }
    if ($kinds -contains 'AppConfiguration') {
        foreach ($x in (Get-AzAppConfigurationDeletedStore -ErrorAction Stop)) { $residual.Add("AppConfiguration/$($x.Name)") }
    }

    $restLists = @(
        @{ Kind = 'ApiManagement'; Path = "/subscriptions/$SubscriptionId/providers/Microsoft.ApiManagement/deletedservices?api-version=2022-08-01" }
        @{ Kind = 'CognitiveServices'; Path = "/subscriptions/$SubscriptionId/providers/Microsoft.CognitiveServices/deletedAccounts?api-version=2021-04-30" }
        @{ Kind = 'MLWorkspace'; Path = "/subscriptions/$SubscriptionId/providers/Microsoft.MachineLearningServices/workspaces?api-version=2024-04-01&%24filter=deleted%20eq%20true" }
    )
    foreach ($spec in $restLists) {
        if ($kinds -notcontains $spec.Kind) { continue }
        $list = Get-MhhArmPagedValue -Path $spec.Path -RequireValue:($spec.Kind -eq 'CognitiveServices')
        if (-not $list.Ok) {
            throw "$($spec.Kind) deleted-resource inventory incomplete (HTTP $($list.Status), page $($list.Pages))."
        }
        foreach ($item in $list.Items) {
            $n = if ($item.name) { [string]$item.name } else { ([string]$item.id -split '/')[-1] }
            if ($spec.Kind -eq 'MLWorkspace' -and $item.id -notin $Resource.ResourceId) { continue }
            $residual.Add("$($spec.Kind)/$n")
        }
    }

    return @($residual | Select-Object -Unique)
}

function Remove-MhhResourceGroup {
    <#
    .SYNOPSIS
        Delete a dedicated lab resource group and attempt to release its reserved names.

    .DESCRIPTION
        The complete, RG-scoped teardown used by Invoke-MhhDeploymentWithRegionFallback
        (and any caller that must wipe an RG so the SAME template can be redeployed
        with the SAME names). Unlike a plain RG delete — which fast-kills compute but
        leaves vaults blocking deletion and soft-deleted resources reserving their
        names — this:

            1. Captures the RG resource manifest (needed to purge soft-deletes by
               name after the RG is gone).
            2. Removes RG-scoped resource locks (a CanNotDelete lock blocks delete).
            3. Drains Recovery Services and DataProtection backup vaults.
            4. Force-deletes Log Analytics workspaces (else they only soft-delete).
            5. Reports Fabric capacities. Local cleanup never grants Fabric admin
               rights or removes tenant workspaces, pipelines or gateways. Remove
               these separately before deleting their Azure resources.
            6. Deletes the Azure RG with forceDeletionTypes only for captured VMs/VMSS and
               polls until it is gone, re-issuing the DELETE up to
               -CleanupRetryBudget extra times.
            7. Purges the captured soft-deletable names (Key Vault, Cognitive
               Services, Managed HSM, App Configuration, APIM, ML) so a same-name
               redeploy does not collide with its own leftovers, then VERIFIES the
               purge actually landed.

        The delete poll retries INSIDE this function on purpose. The manifest from step
        [1] is captured once and reused across every round, so an RG that only clears on
        the third poll still gets its names purged; a caller re-invoking the function
        would re-capture an empty manifest and silently skip step [7].

        Requires an active Az context matching the target subscription.
        Throws 'RegionFallbackCleanupTimeout: ...' once every poll round is spent.
        Vault-drain and RG-delete failures surface. Incomplete cleanup is reported
        in Errors and SoftDeletedResidual. Use -ErrorAction Stop to stop on a failed
        purge instead of continuing with unverified names.

    .PARAMETER ResourceGroupName
        The resource group to tear down. Owned entirely by this function.

    .PARAMETER SubscriptionId
        Subscription ID. Must match the current Az context; defaults to it.

    .PARAMETER CleanupTimeoutSeconds
        Poll timeout for "RG deleted?" per round (default 600).

    .PARAMETER CleanupRetryBudget
        Extra delete-and-poll rounds after the first (default 2, so up to 3 x
        CleanupTimeoutSeconds). Each round re-issues the DELETE, which recovers a lost
        request or a resource that has only just become deletable.

    .PARAMETER PurgeVerifyTimeoutSeconds
        How long to wait for the soft-delete purge to actually release the names
        (default 180). The Cognitive Services purge answers 202 Accepted, so a clean
        status code does NOT mean the name is free. 0 disables verification.

    .PARAMETER SoftDeleteDiscoveryTimeoutSeconds
        How long to wait for captured resources to appear in soft-deleted inventory
        after their resource group is deleted (default 300). A resource that never
        appears counts as released only when its resource group returns 404.

    .PARAMETER SkipSoftDeletePurge
        Skip step 7 (leave soft-deleted names reserved). Off by default.

    .OUTPUTS
        [hashtable] with ResourceGroupName, Existed, ManifestCaptured, LocksRemoved,
        VaultsDrained, WorkspacesPurged, SoftDeletedPurged, SoftDeletedResidual,
        FabricWorkspacesDeleted, FabricPipelinesDeleted, FabricGatewaysDeleted, Errors.
        ManifestCaptured is $false when the pre-delete resource enumeration failed (so
        the soft-delete purge may be incomplete). SoftDeletedResidual lists names still
        reserved when the function returned, which WILL collide on a same-name redeploy.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [ValidatePattern('^[\p{L}\p{M}\p{N}._()-]{1,90}(?<!\.)$')]
        [string]$ResourceGroupName,

        [string]$SubscriptionId,

        [ValidateRange(60, 3600)]
        [int]$CleanupTimeoutSeconds = 600,

        [ValidateRange(0, 5)]
        [int]$CleanupRetryBudget = 2,

        [ValidateRange(1, 1800)]
        [int]$SoftDeleteDiscoveryTimeoutSeconds = 300,

        [ValidateRange(0, 1800)]
        [int]$PurgeVerifyTimeoutSeconds = 180,

        [switch]$SkipSoftDeletePurge
    )

    $ctx = Get-AzContext -ErrorAction Stop
    if (-not $ctx.Subscription.Id) {
        throw 'Remove-MhhResourceGroup: select an Az subscription with Set-AzContext -Scope Process first.'
    }
    if ($SubscriptionId -and $SubscriptionId -ne $ctx.Subscription.Id) {
        throw 'Remove-MhhResourceGroup: SubscriptionId must match the active Az subscription. Select it with Set-AzContext first.'
    }
    $SubscriptionId = $ctx.Subscription.Id

    $locksRemoved = 0
    $vaultsDrained = 0
    $workspacesPurged = 0
    $softDeletedPurged = 0
    $errors = [System.Collections.Generic.List[string]]::new()

    $existing = Get-MhhExistingResourceGroup -Name $ResourceGroupName
    if (-not $existing) {
        Write-Host "  [teardown] RG '$ResourceGroupName' does not exist — nothing to remove." -ForegroundColor DarkYellow
        return @{
            ResourceGroupName = $ResourceGroupName; Existed = $false; ManifestCaptured = $true; LocksRemoved = 0
            VaultsDrained = 0; WorkspacesPurged = 0; SoftDeletedPurged = 0; SoftDeletedResidual = @()
            FabricWorkspacesDeleted = 0; FabricPipelinesDeleted = 0; FabricGatewaysDeleted = 0; Errors = @()
        }
    }
    Write-Host "  [teardown] RG '$ResourceGroupName' (location: $($existing.Location)) — capturing manifest..." -ForegroundColor DarkYellow

    $manifest = @()
    $manifestCaptured = $false
    for ($mAttempt = 1; $mAttempt -le 3; $mAttempt++) {
        try {
            $manifest = @(Get-AzResource -ResourceGroupName $ResourceGroupName -ErrorAction Stop)
            $manifestCaptured = $true
            break
        }
        catch {
            if ($mAttempt -lt 3) {
                Write-Warning "  [teardown] Manifest enumeration attempt $mAttempt/3 failed, retrying: $($_.Exception.Message)"
                Start-Sleep -Seconds (5 * $mAttempt)
            }
            else {
                $errors.Add("Manifest enumeration failed after $mAttempt attempts (soft-delete purge will be incomplete): $($_.Exception.Message)")
            }
        }
    }
    $plan = Get-MhhResourceGroupTeardownPlan -Resource $manifest
    if ($plan.FabricCapacities.Count) {
        $message = "Local cleanup removes Azure resources only. Check Fabric workspaces, pipelines and gateways separately for: $($plan.FabricCapacities.Name -join ', ')."
        Write-Warning $message
        $errors.Add($message)
    }

    try {
        foreach ($lock in (Get-AzResourceLock -ResourceGroupName $ResourceGroupName -ErrorAction Stop)) {
            if ($lock.LockId -and -not $lock.LockId.StartsWith("/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/", [StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            try {
                $lock | Remove-AzResourceLock -Force -Confirm:$false -ErrorAction Stop | Out-Null
                $locksRemoved++
            }
            catch { $errors.Add("Remove lock $($lock.Name): $($_.Exception.Message)") }
        }
    }
    catch { $errors.Add("Lock enumeration: $($_.Exception.Message)") }

    if ($plan.RecoveryServicesVaults.Count -gt 0) {
        foreach ($v in (Get-AzRecoveryServicesVault -ResourceGroupName $ResourceGroupName -ErrorAction Stop)) {
            try {
                $r = Remove-MhhRecoveryServicesVault -Vault $v
                $vaultsDrained += $r.Drained
                foreach ($e in $r.Errors) { $errors.Add($e) }
            }
            catch {
                throw "RG '$ResourceGroupName' cannot be deleted: $($_.Exception.Message)"
            }
        }
    }

    if ($plan.BackupVaults.Count -gt 0) {
        foreach ($v in (Get-AzDataProtectionBackupVault -ResourceGroupName $ResourceGroupName -ErrorAction Stop)) {
            $r = Remove-MhhDataProtectionBackupVault -Vault $v
            $vaultsDrained += $r.Drained
            foreach ($e in $r.Errors) { $errors.Add($e) }
            foreach ($e in $r.Blocking) { $errors.Add($e) }
        }
    }

    if ($plan.LogAnalyticsWorkspaces.Count -gt 0) {
        foreach ($ws in (Get-AzOperationalInsightsWorkspace -ResourceGroupName $ResourceGroupName -ErrorAction Stop)) {
            $r = Remove-MhhLogAnalyticsWorkspace -Workspace $ws
            $workspacesPurged += $r.Purged
            foreach ($e in $r.Errors) { $errors.Add($e) }
        }
    }

    $escaped = [uri]::EscapeDataString($ResourceGroupName)
    $path = "/subscriptions/$SubscriptionId/resourcegroups/${escaped}?api-version=2021-04-01"
    $forceTypes = @('Microsoft.Compute/virtualMachines', 'Microsoft.Compute/virtualMachineScaleSets') |
        Where-Object { $_ -in $manifest.ResourceType }
    if ($forceTypes) { $path += "&forceDeletionTypes=$([uri]::EscapeDataString($forceTypes -join ','))" }

    $gone = $false
    for ($round = 0; $round -le $CleanupRetryBudget -and -not $gone; $round++) {
        $roundLabel = if ($round -eq 0) { '' } else { " (round $($round + 1)/$($CleanupRetryBudget + 1))" }
        Write-Host "  [teardown] Deleting RG '$ResourceGroupName'$roundLabel ..." -ForegroundColor DarkYellow
        try {
            $resp = Invoke-AzRestMethod -Method DELETE -Path $path -ErrorAction Stop
            if ($resp.StatusCode -notin 200, 202, 204, 404) {
                throw "REST DELETE returned $($resp.StatusCode): $($resp.Content)"
            }
        }
        catch {
            Write-Warning "  [teardown] REST DELETE failed: $($_.Exception.Message). Falling back to a normal resource group delete."
            Remove-AzResourceGroup -Name $ResourceGroupName -Force -ErrorAction Stop | Out-Null
        }

        $deadline = [DateTime]::UtcNow.AddSeconds($CleanupTimeoutSeconds)
        while ([DateTime]::UtcNow -lt $deadline) {
            Start-Sleep -Seconds 15
            if (-not (Get-MhhExistingResourceGroup -Name $ResourceGroupName)) {
                $gone = $true
                break
            }
        }
        if (-not $gone) {
            Write-Warning "  [teardown] RG '$ResourceGroupName' still present after ${CleanupTimeoutSeconds}s$roundLabel."
        }
    }
    if (-not $gone) {
        throw "RegionFallbackCleanupTimeout: RG '$ResourceGroupName' still present after $($CleanupRetryBudget + 1) x ${CleanupTimeoutSeconds}s. $($errors -join '; ')"
    }
    Write-Host "  [teardown] RG '$ResourceGroupName' deleted." -ForegroundColor DarkYellow

    $softDeletedResidual = @()
    if (-not $SkipSoftDeletePurge -and $plan.SoftDeletePurgeTargets.Count -gt 0) {
        Write-Host "  [teardown] Waiting up to ${SoftDeleteDiscoveryTimeoutSeconds}s for $($plan.SoftDeletePurgeTargets.Count) captured soft-deleted resource(s)..." -ForegroundColor DarkYellow
        try {
            $softDeletedPurged = Clear-MhhCapturedSoftDeletedResources -SubscriptionId $SubscriptionId `
                -Resource $plan.SoftDeletePurgeTargets -DiscoveryTimeoutSeconds $SoftDeleteDiscoveryTimeoutSeconds `
                -VerifyTimeoutSeconds $PurgeVerifyTimeoutSeconds
        }
        catch {
            $errors.Add("Name release incomplete: $($_.Exception.Message)")
            Write-Error -ErrorRecord $_
            $captured = $plan.SoftDeletePurgeTargets
            try {
                $inventory = @(Get-MhhSoftDeletedInventoryWithRetry -SubscriptionId $SubscriptionId -Resource $captured)
                $softDeletedResidual = @($captured | ForEach-Object { Get-MhhSoftDeleteTargetKey $_ } |
                    Where-Object { $inventory -contains $_ })
            }
            catch { $errors.Add("Cannot verify remaining names: $($_.Exception.Message)") }
        }
    }
    return @{
        ResourceGroupName       = $ResourceGroupName
        Existed                 = $true
        ManifestCaptured        = $manifestCaptured
        LocksRemoved            = $locksRemoved
        VaultsDrained           = $vaultsDrained
        WorkspacesPurged        = $workspacesPurged
        SoftDeletedPurged       = $softDeletedPurged
        SoftDeletedResidual     = @($softDeletedResidual)
        FabricWorkspacesDeleted = 0
        FabricPipelinesDeleted  = 0
        FabricGatewaysDeleted   = 0
        Errors                  = @($errors)
    }
}

function Get-MhhGroupName {
    <#
    .SYNOPSIS
        Derive stable management-group names for a microhack event.

    .DESCRIPTION
        Returns a GroupName containing the full SHA-256 digest of the event ID encoded
        as lowercase Base36, and a sanitized DisplayName. When EventId is omitted or empty, the
        value is read from MHH_EVENTID. The function throws if neither source provides
        a non-empty value.

    .PARAMETER EventId
        Unique identifier for the microhack event. Defaults to MHH_EVENTID when empty.

    .OUTPUTS
        PSCustomObject with GroupName and DisplayName properties.

    .EXAMPLE
        Get-MhhGroupName -EventId 'BCDR 2026'
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Position = 0)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$EventId
    )

    if ([string]::IsNullOrWhiteSpace($EventId)) {
        $EventId = $env:MHH_EVENTID
    }
    if ([string]::IsNullOrWhiteSpace($EventId)) {
        throw 'Get-MhhGroupName: EventId is required and MHH_EVENTID is not set.'
    }
    $EventId = $EventId.Trim()

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($EventId))
    }
    finally {
        $sha256.Dispose()
    }

    $alphabet = '0123456789abcdefghijklmnopqrstuvwxyz'
    $number = [System.Numerics.BigInteger]::new($hash, $true, $true)
    $encoded = [System.Text.StringBuilder]::new()
    if ($number.IsZero) {
        [void]$encoded.Append('0')
    }
    while ($number -gt 0) {
        $remainder = [System.Numerics.BigInteger]::Zero
        $number = [System.Numerics.BigInteger]::DivRem($number, 36, [ref]$remainder)
        [void]$encoded.Insert(0, $alphabet[[int]$remainder])
    }

    $sanitizedEventId = ([regex]::Replace($EventId, '[^A-Za-z0-9 _-]', '')).Trim()
    $displayName = "MHH $sanitizedEventId".Trim()
    if ($displayName.Length -gt 180) {
        $displayName = $displayName.Substring(0, 180).TrimEnd()
    }

    return [PSCustomObject]@{
        GroupName   = "gmhh-$encoded"
        DisplayName = $displayName
    }
}

$script:MhhLabGroupCache = @{}

function Get-MhhDefaultLabGroup {
    <#
    .SYNOPSIS
        Resolve this event's Entra security group, cached for the life of the process.

    .DESCRIPTION
        Takes no arguments: the event comes from Get-MhhGroupName, which reads
        MHH_EVENTID. The lookup is read-only and throws when the group is absent.

        The lookup is by mailNickname, not display name: mailNickname carries the full
        hash of the event id, while the display name is sanitized and truncated and can
        therefore repeat across distinct events.

        Results are cached per derived GroupName, so repeated calls in one process (and
        in a content deploy-lab.ps1 invoked via '&' inside it) cost one Graph call total.
        A negative result is never cached — a group created after the first miss is
        picked up by the next call.

        Requires an Az login with permission to read the group.

    .OUTPUTS
        PSCustomObject with ObjectId, GroupName and DisplayName.

    .EXAMPLE
        $group = Get-MhhDefaultLabGroup
        Write-Host "ObjectId: $($group.ObjectId)"
        Write-Host "GroupName: $($group.GroupName)"
        Write-Host "DisplayName: $($group.DisplayName)"
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param()

    $names = Get-MhhGroupName

    if ($script:MhhLabGroupCache.ContainsKey($names.GroupName)) {
        return $script:MhhLabGroupCache[$names.GroupName]
    }

    $escaped = $names.GroupName.Replace("'", "''")
    $group = @(Get-AzADGroup -Filter "mailNickname eq '$escaped'" -ErrorAction Stop) | Select-Object -First 1
    if (-not $group) {
        throw "Get-MhhDefaultLabGroup: no Entra group with mailNickname '$($names.GroupName)' exists."
    }

    $record = [PSCustomObject]@{
        ObjectId    = [string]$group.Id
        GroupName   = $names.GroupName
        DisplayName = if ($group.DisplayName) { [string]$group.DisplayName } else { $names.DisplayName }
    }
    $script:MhhLabGroupCache[$names.GroupName] = $record
    return $record
}

$script:MhhQuotaCache = @{}
$script:MhhQuotaCacheMaxEntries = 12
$script:MhhQuotaCacheTtlSeconds = @{ Usage = 60; Sku = 900; Models = 900; Locations = 3600 }
$script:MhhQuotaReadAttempts = 4
$script:MhhQuotaDataAttempts = 3
$script:MhhSkuRestrictionAttempts = 4
$script:MhhQuotaConfirmReads = 2

function Get-MhhObjectProperty {
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function ConvertTo-MhhArray {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return @() }
    return @($Value)
}

function ConvertTo-MhhQuotaLocation {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Location)
    $normalized = ($Location -replace '\s', '').ToLowerInvariant()
    if ($normalized -notmatch '^[a-z0-9]+$') {
        throw "Location '$Location' is not an Azure region name (letters and digits, for example 'swedencentral')."
    }
    return $normalized
}

function Resolve-MhhQuotaSubscriptionId {
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$SubscriptionId)
    if ([string]::IsNullOrWhiteSpace($SubscriptionId)) {
        $context = Get-AzContext -ErrorAction SilentlyContinue
        $current = Get-MhhObjectProperty (Get-MhhObjectProperty $context 'Subscription') 'Id'
        if ([string]::IsNullOrWhiteSpace([string]$current)) {
            throw 'No -SubscriptionId was given and the current Azure context has no subscription.'
        }
        $SubscriptionId = [string]$current
    }
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($SubscriptionId, [ref]$parsed)) { throw "SubscriptionId '$SubscriptionId' is not a GUID." }
    return $parsed.ToString()
}

function Get-MhhRetryAfterSeconds {
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Response)

    $headers = $null
    if ($Response -is [System.Collections.IDictionary]) {
        if ($Response.Contains('Headers')) { $headers = $Response['Headers'] }
    }
    elseif ($null -ne $Response) {
        $property = $Response.PSObject.Properties['Headers']
        if ($property) { $headers = $property.Value }
    }
    if ($null -eq $headers) { return $null }
    $raw = $null
    if ($headers -is [System.Collections.IDictionary]) {
        foreach ($name in $headers.Keys) {
            if ([string]$name -ieq 'Retry-After') { $raw = @($headers[$name])[0]; break }
        }
    }
    elseif ($headers -is [System.Net.Http.Headers.HttpHeaders]) {
        $values = $null
        if ($headers.TryGetValues('Retry-After', [ref]$values)) { $raw = @($values)[0] }
    }
    $text = ([string]$raw).Trim()
    if (-not $text) { return $null }

    $seconds = 0
    if ([int]::TryParse($text, [ref]$seconds)) { return [math]::Min([math]::Max($seconds, 0), 120) }
    $when = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse($text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$when)) {
        return [int][math]::Min([math]::Max(($when - [datetimeoffset]::UtcNow).TotalSeconds, 0), 120)
    }
    return $null
}

function Get-MhhQuotaReadKind {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][bool]$Ok,
        [Parameter(Mandatory)][int]$Status,
        [AllowNull()][AllowEmptyString()][string]$Detail
    )
    if ($Ok) { return 'Ok' }
    if ($Status -ge 200 -and $Status -lt 300) { return 'Incomplete' }
    if ($Detail -match '"code"\s*:\s*"MissingSubscriptionRegistration"') { return 'ProviderNotRegistered' }
    if ($Detail -match '"code"\s*:\s*"(NoRegisteredProviderFound|LocationNotAvailableForResourceType)"') { return 'RegionNotSupported' }
    if ($Status -eq 429) { return 'Throttled' }
    if ($Status -in 0, 408, 500, 502, 503, 504) { return 'Transient' }
    if ($Status -in 401, 403) { return 'Forbidden' }
    if ($Status -eq 404) { return 'NotFound' }
    return 'Error'
}

function Invoke-MhhQuotaRead {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateRange(1, 200)][int]$MaxPages = 20,
        [ValidateRange(1, 10)][int]$Attempts = $script:MhhQuotaReadAttempts
    )

    $result = $null
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            $page = Get-MhhArmPagedValue -Path $Path -MaxPages $MaxPages
        }
        catch {
            $page = @{ Items = @(); Ok = $false; Status = 0; Pages = 0; Detail = $_.Exception.Message }
        }
        $detail = if ($page.ContainsKey('Detail')) { [string]$page.Detail } else { '' }
        $kind = Get-MhhQuotaReadKind -Ok ([bool]$page.Ok) -Status ([int]$page.Status) -Detail $detail
        if ($detail.Length -gt 500) { $detail = $detail.Substring(0, 500) }
        $result = @{
            Ok       = ($kind -eq 'Ok')
            Kind     = $kind
            Items    = @($page.Items | Where-Object { $null -ne $_ })
            Status   = [int]$page.Status
            Pages    = [int]$page.Pages
            Detail   = $detail
        }
        if (($kind -notin 'Throttled', 'Transient') -or $attempt -eq $Attempts) { break }

        $retryAfter = if ($page.ContainsKey('RetryAfterSeconds')) { $page.RetryAfterSeconds } else { $null }
        $delay = if ($retryAfter) { [math]::Min([int]$retryAfter, 60) } else { [math]::Min([math]::Pow(2, $attempt - 1), 30) }
        Write-Verbose "Read of $Path returned $kind (status $($page.Status)); retrying in ${delay}s (attempt $attempt of $Attempts)."
        Start-Sleep -Milliseconds ([int](($delay + (Get-Random -Minimum 0.0 -Maximum 1.0)) * 1000))
    }
    return $result
}

function Get-MhhQuotaCacheValue {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Key,
        [switch]$Refresh
    )
    if ($Refresh -or -not $script:MhhQuotaCache.ContainsKey($Key)) { return $null }
    $entry = $script:MhhQuotaCache[$Key]
    if ($entry.Expires -le [datetime]::UtcNow) {
        $script:MhhQuotaCache.Remove($Key)
        return $null
    }
    $copy = $entry.Value.Clone()
    $copy.FromCache = $true
    return $copy
}

function Set-MhhQuotaCacheValue {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][hashtable]$Value,
        [Parameter(Mandatory)][int]$TtlSeconds
    )
    $now = [datetime]::UtcNow
    foreach ($stale in @($script:MhhQuotaCache.Keys | Where-Object { $script:MhhQuotaCache[$_].Expires -le $now })) {
        $script:MhhQuotaCache.Remove($stale)
    }
    while ($script:MhhQuotaCache.Count -ge $script:MhhQuotaCacheMaxEntries) {
        $oldest = $script:MhhQuotaCache.Keys | Sort-Object { $script:MhhQuotaCache[$_].Expires } | Select-Object -First 1
        $script:MhhQuotaCache.Remove($oldest)
    }
    $script:MhhQuotaCache[$Key] = @{ Expires = $now.AddSeconds($TtlSeconds); Value = $Value }
}

function ConvertTo-MhhUsageBuckets {
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, object]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items)

    $buckets = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $Items) {
        $name = [string](Get-MhhObjectProperty (Get-MhhObjectProperty $item 'name') 'value')
        if ([string]::IsNullOrEmpty($name)) { continue }
        $current = ConvertTo-MhhNullableLong (Get-MhhObjectProperty $item 'currentValue')
        $limit = ConvertTo-MhhNullableLong (Get-MhhObjectProperty $item 'limit')
        if ($null -eq $current -or $null -eq $limit -or $current -lt 0 -or $limit -lt 0) {
            Write-Verbose "Usage counter '$name' has no readable currentValue/limit and is treated as missing."
            continue
        }
        $buckets[$name] = @{
            Name    = $name
            Current = $current
            Limit   = $limit
            Unit    = [string](Get-MhhObjectProperty $item 'unit')
        }
    }
    return , $buckets
}

function Get-MhhUsageBucket {
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [AllowNull()][object]$Buckets,
        [AllowNull()][AllowEmptyString()][string]$Name
    )
    if ($null -eq $Buckets -or [string]::IsNullOrEmpty($Name)) { return $null }
    $bucket = $null
    if ($Buckets.TryGetValue($Name, [ref]$bucket)) { return $bucket }
    return $null
}

function Get-MhhUsageSnapshot {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][ValidateSet('Microsoft.Compute', 'Microsoft.CognitiveServices')][string]$Provider,
        [Parameter(Mandatory)][string]$Location,
        [Parameter(Mandatory)][string]$ApiVersion,
        [string[]]$RequiredBucket = @(),
        [switch]$Refresh
    )

    $key = "usage|$Provider|$SubscriptionId|$Location"
    $cached = Get-MhhQuotaCacheValue -Key $key -Refresh:$Refresh
    if ($cached -and -not (@($RequiredBucket | Where-Object { -not $cached.Buckets.ContainsKey($_) }).Count)) { return $cached }

    $path = "/subscriptions/$SubscriptionId/providers/$Provider/locations/$Location/usages?api-version=$ApiVersion"
    $snapshot = @{ Ok = $false; Kind = 'Unavailable'; Buckets = $null; Detail = ''; Cacheable = $false }
    for ($attempt = 1; $attempt -le $script:MhhQuotaDataAttempts; $attempt++) {
        $read = Invoke-MhhQuotaRead -Path $path
        $snapshot.Kind = $read.Kind
        $snapshot.Detail = $read.Detail
        if (-not $read.Ok) { break }

        $buckets = ConvertTo-MhhUsageBuckets -Items $read.Items
        $missing = @($RequiredBucket | Where-Object { -not $buckets.ContainsKey($_) })
        $complete = if ($RequiredBucket.Count -gt 0) { $missing.Count -eq 0 } else { $buckets.Count -gt 0 }
        if ($complete) {
            $snapshot.Ok = $true
            $snapshot.Buckets = $buckets
            $snapshot.Cacheable = $true
            break
        }
        $snapshot.Kind = 'Incomplete'
        $snapshot.Detail = if ($missing.Count -gt 0) { 'missing or unreadable counters: ' + ($missing -join ', ') } else { 'the usage list has no readable counter' }
        if ($attempt -lt $script:MhhQuotaDataAttempts) { Start-Sleep -Seconds $attempt }
    }
    if ($snapshot.Cacheable) { Set-MhhQuotaCacheValue -Key $key -Value $snapshot -TtlSeconds $script:MhhQuotaCacheTtlSeconds.Usage }
    return $snapshot
}

function Get-MhhComputeSkuSnapshot {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Location,
        [switch]$SuppressUnknown,
        [switch]$Refresh
    )

    $key = "compute-sku|$SubscriptionId|$Location|$(if ($SuppressUnknown) { 'allow-missing-restrictions' } else { 'strict' })"
    $cached = Get-MhhQuotaCacheValue -Key $key -Refresh:$Refresh
    if ($cached) { return $cached }

    $filter = [uri]::EscapeDataString("location eq '$Location'")
    $path = '/subscriptions/{0}/providers/Microsoft.Compute/skus?api-version=2021-07-01&$filter={1}' -f $SubscriptionId, $filter

    $sizes = $null
    $confirmed = $false
    $kind = 'Unavailable'
    $detail = ''
    for ($attempt = 1; $attempt -le $script:MhhSkuRestrictionAttempts; $attempt++) {
        $read = Invoke-MhhQuotaRead -Path $path
        if (-not $read.Ok) {
            if ($null -eq $sizes) { $kind = $read.Kind; $detail = $read.Detail }
            break
        }

        $found = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $restricted = 0
        foreach ($item in $read.Items) {
            if ((Get-MhhObjectProperty $item 'resourceType') -ne 'virtualMachines') { continue }
            $name = [string](Get-MhhObjectProperty $item 'name')
            if ([string]::IsNullOrEmpty($name) -or $found.ContainsKey($name)) { continue }
            $found[$name] = $item
            if (@(ConvertTo-MhhArray (Get-MhhObjectProperty $item 'restrictions')).Count -gt 0) { $restricted++ }
        }

        if ($found.Count -eq 0) {
            if ($null -eq $sizes) { $kind = 'Empty' }
        }
        else {
            $sizes = $found
            $kind = 'Ok'
            if ($restricted -gt 0) { $confirmed = $true; break }
        }
        if ($attempt -lt $script:MhhSkuRestrictionAttempts) { Start-Sleep -Seconds $attempt }
    }

    if ($null -ne $sizes -and $SuppressUnknown) { $confirmed = $true }
    $snapshot = @{
        Ok                    = ($null -ne $sizes)
        Kind                  = $kind
        Skus                  = $sizes
        RestrictionsConfirmed = $confirmed
        Detail                = $detail
        Cacheable             = ($null -ne $sizes -and $confirmed)
    }
    if ($snapshot.Cacheable) { Set-MhhQuotaCacheValue -Key $key -Value $snapshot -TtlSeconds $script:MhhQuotaCacheTtlSeconds.Sku }
    return $snapshot
}

function Get-MhhLocationZoneSnapshot {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [switch]$Refresh
    )

    $key = "locations|$SubscriptionId"
    $cached = Get-MhhQuotaCacheValue -Key $key -Refresh:$Refresh
    if ($cached) { return $cached }

    $read = Invoke-MhhQuotaRead -Path "/subscriptions/$SubscriptionId/locations?api-version=2022-12-01" -MaxPages 5
    $snapshot = @{ Ok = $false; Kind = $read.Kind; Regions = $null; Detail = $read.Detail; Cacheable = $false; FromCache = $false }
    if ($read.Ok) {
        $regions = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($item in $read.Items) {
            $name = [string](Get-MhhObjectProperty $item 'name')
            if ([string]::IsNullOrEmpty($name)) { continue }
            $mappings = [ordered]@{}
            foreach ($mapping in @(ConvertTo-MhhArray (Get-MhhObjectProperty $item 'availabilityZoneMappings'))) {
                $logical = [string](Get-MhhObjectProperty $mapping 'logicalZone')
                if ($logical) { $mappings[$logical] = [string](Get-MhhObjectProperty $mapping 'physicalZone') }
            }
            $regions[$name] = @{
                Name       = $name
                RegionType = [string](Get-MhhObjectProperty (Get-MhhObjectProperty $item 'metadata') 'regionType')
                Mappings   = $mappings
            }
        }
        $snapshot.Ok = ($regions.Count -gt 0)
        $snapshot.Regions = $regions
        $snapshot.Cacheable = $snapshot.Ok
        if (-not $snapshot.Ok) { $snapshot.Kind = 'Empty' }
    }
    if ($snapshot.Cacheable) { Set-MhhQuotaCacheValue -Key $key -Value $snapshot -TtlSeconds $script:MhhQuotaCacheTtlSeconds.Locations }
    return $snapshot
}

function ConvertTo-MhhInvariantUtcDate {
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    $parsed = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParse($text, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed }
    return $null
}

function Test-MhhCapabilityValue {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$Actual,
        [Parameter(Mandatory)][object]$Wanted
    )
    $actualText = if ($null -eq $Actual) { $null } else { [string]$Actual }
    foreach ($want in @($Wanted)) {
        $text = ([string]$want).Trim()
        if ($null -eq $actualText) {
            if ($text -eq 'False') { return $true }
            continue
        }
        foreach ($part in ($actualText -split ',')) {
            if ($part.Trim() -eq $text) { return $true }
        }
    }
    return $false
}

function ConvertTo-MhhVmSkuRecord {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][object]$Sku,
        [Parameter(Mandatory)][string]$Location
    )

    $capabilities = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($capability in @(ConvertTo-MhhArray (Get-MhhObjectProperty $Sku 'capabilities'))) {
        $capabilityName = [string](Get-MhhObjectProperty $capability 'name')
        if ($capabilityName) { $capabilities[$capabilityName] = [string](Get-MhhObjectProperty $capability 'value') }
    }
    $vcpus = $null
    $parsedVcpus = 0
    if ($capabilities.ContainsKey('vCPUs') -and [int]::TryParse($capabilities['vCPUs'], [ref]$parsedVcpus) -and $parsedVcpus -gt 0) { $vcpus = $parsedVcpus }

    $offered = [System.Collections.Generic.List[string]]::new()
    $zoneCapabilities = @{}
    foreach ($info in @(ConvertTo-MhhArray (Get-MhhObjectProperty $Sku 'locationInfo'))) {
        $infoLocation = ([string](Get-MhhObjectProperty $info 'location') -replace '\s', '').ToLowerInvariant()
        if ($infoLocation -ne $Location) { continue }
        foreach ($zone in @(ConvertTo-MhhArray (Get-MhhObjectProperty $info 'zones'))) {
            if (-not $offered.Contains([string]$zone)) { $offered.Add([string]$zone) }
        }
        foreach ($detail in @(ConvertTo-MhhArray (Get-MhhObjectProperty $info 'zoneDetails'))) {
            $detailZones = @(ConvertTo-MhhArray (Get-MhhObjectProperty $detail 'Name'))
            foreach ($capability in @(ConvertTo-MhhArray (Get-MhhObjectProperty $detail 'capabilities'))) {
                foreach ($detailZone in $detailZones) {
                    if (-not $zoneCapabilities.ContainsKey([string]$detailZone)) { $zoneCapabilities[[string]$detailZone] = @{} }
                    $zoneCapabilities[[string]$detailZone][[string](Get-MhhObjectProperty $capability 'name')] = [string](Get-MhhObjectProperty $capability 'value')
                }
            }
        }
    }

    $restrictions = [System.Collections.Generic.List[object]]::new()
    foreach ($restriction in @(ConvertTo-MhhArray (Get-MhhObjectProperty $Sku 'restrictions'))) {
        $restrictionInfo = Get-MhhObjectProperty $restriction 'restrictionInfo'
        $source = Get-MhhObjectProperty $restrictionInfo 'locations'
        if ($null -eq $source) { $source = Get-MhhObjectProperty $restriction 'values' }
        $restrictedLocations = @(ConvertTo-MhhArray $source | ForEach-Object { ([string]$_ -replace '\s', '').ToLowerInvariant() })
        if ($restrictedLocations.Count -gt 0 -and $restrictedLocations -notcontains $Location) { continue }
        $restrictions.Add([ordered]@{
                Type       = [string](Get-MhhObjectProperty $restriction 'type')
                ReasonCode = [string](Get-MhhObjectProperty $restriction 'reasonCode')
                Locations  = $restrictedLocations
                Zones      = @(ConvertTo-MhhArray (Get-MhhObjectProperty $restrictionInfo 'zones') | ForEach-Object { [string]$_ })
            })
    }

    return @{
        Name             = [string](Get-MhhObjectProperty $Sku 'name')
        Family           = [string](Get-MhhObjectProperty $Sku 'family')
        Tier             = [string](Get-MhhObjectProperty $Sku 'tier')
        VCpus            = $vcpus
        Capabilities     = $capabilities
        OfferedZones     = @($offered | Sort-Object)
        ZoneCapabilities = $zoneCapabilities
        Restrictions     = @($restrictions)
    }
}

function ConvertTo-MhhQuotaSummary {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [AllowNull()][object]$Bucket,
        [int]$Reserved = 0
    )
    $current = Get-MhhObjectProperty $Bucket 'Current'
    $limit = Get-MhhObjectProperty $Bucket 'Limit'
    if ($null -eq $current -or $null -eq $limit) { return $null }
    return [ordered]@{
        Name     = [string](Get-MhhObjectProperty $Bucket 'Name')
        Current  = [long]$current
        Limit    = [long]$limit
        Reserved = $Reserved
        Headroom = [long][math]::Max([decimal][long]::MinValue, [decimal]$limit - [decimal]$current - $Reserved)
    }
}

function Get-MhhVmPlacement {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [AllowNull()][hashtable]$Record,
        [AllowNull()][AllowEmptyString()][string]$Unplaceable,
        [Parameter(Mandatory)][bool]$RestrictionsConfirmed,
        [string[]]$RequestedZones = @(),
        [hashtable]$ZoneFeatures = @{},
        [AllowNull()][System.Collections.IDictionary]$ZoneMap
    )

    $offered = @(if ($Record) { $Record.OfferedZones })
    $restricted = [System.Collections.Generic.List[string]]::new()
    if ($Record) {
        foreach ($restriction in $Record.Restrictions) {
            if ($restriction.Type -ne 'Zone') { continue }
            foreach ($zone in $restriction.Zones) {
                if (-not $restricted.Contains($zone)) { $restricted.Add($zone) }
            }
        }
    }
    $restrictedOffered = @($offered | Where-Object { $restricted.Contains($_) })
    $usable = @(if (-not $Unplaceable) { $offered | Where-Object { -not $restricted.Contains($_) } })

    $featureZones = @($usable | Where-Object {
            $zoneCapabilities = if ($Record.ZoneCapabilities.ContainsKey($_)) { $Record.ZoneCapabilities[$_] } else { @{} }
            foreach ($featureName in $ZoneFeatures.Keys) {
                $actual = if ($zoneCapabilities.ContainsKey($featureName)) { $zoneCapabilities[$featureName] } else { $null }
                if (-not (Test-MhhCapabilityValue -Actual $actual -Wanted $ZoneFeatures[$featureName])) { return $false }
            }
            $true
        })

    $problems = [System.Collections.Generic.List[object]]::new()
    if ($Record -and -not $Unplaceable) {
        $notUsable = @($RequestedZones | Where-Object { $usable -notcontains $_ })
        $lacking = @($RequestedZones | Where-Object { ($usable -contains $_) -and ($featureZones -notcontains $_) })
        if ($notUsable.Count -gt 0) {
            $problems.Add(@{
                    Code    = 'ZoneNotUsable'
                    Message = "Zone(s) $($notUsable -join ',') cannot be used (offered: $(if ($offered.Count) { $offered -join ',' } else { 'none' }); restricted: $(if ($restrictedOffered.Count) { $restrictedOffered -join ',' } else { 'none' }))."
                })
        }
        if ($lacking.Count -gt 0) {
            $problems.Add(@{ Code = 'CapabilityMismatch'; Message = "Zone(s) $($lacking -join ',') lack the required zone feature(s): $($ZoneFeatures.Keys -join ', ')." })
        }
        if ($ZoneFeatures.Count -gt 0 -and $RequestedZones.Count -eq 0 -and $featureZones.Count -eq 0) {
            $problems.Add(@{ Code = 'CapabilityMismatch'; Message = "No usable zone offers the required zone feature(s): $($ZoneFeatures.Keys -join ', ')." })
        }
    }

    $mode = 'Regional'
    $zones = @()
    $why = 'NoConstraint'
    $confidence = 'Confirmed'
    if ($Unplaceable) { $mode = 'None'; $why = $Unplaceable }
    elseif (-not $Record) { $mode = 'Unknown'; $zones = @($RequestedZones); $why = 'SkuDataUnavailable'; $confidence = 'Unconfirmed' }
    elseif ($RequestedZones.Count -gt 0) { $mode = 'Zonal'; $zones = @($RequestedZones); $why = 'ZonesRequested' }
    elseif ($ZoneFeatures.Count -gt 0) { $mode = 'Zonal'; $zones = $featureZones; $why = 'ZoneFeatureRequired' }
    elseif ($offered.Count -eq 0) { $why = 'NoZonesOffered' }
    elseif ($usable.Count -eq 0) { $why = 'AllZonesRestricted'; $confidence = 'Inferred' }
    elseif ($restrictedOffered.Count -gt 0) { $why = 'PartialZoneRestriction'; $confidence = 'Inferred' }
    if (($mode -in @('Regional', 'Zonal')) -and -not $RestrictionsConfirmed) { $confidence = 'Unconfirmed' }

    $physical = [ordered]@{}
    foreach ($zone in $offered) {
        $physical[[string]$zone] = if ($ZoneMap -and $ZoneMap.Contains([string]$zone)) { [string]$ZoneMap[[string]$zone] } else { $null }
    }

    return @{
        Placement = [ordered]@{
            Mode               = $mode
            Zones              = @($zones)
            Why                = $why
            Confidence         = $confidence
            ZonalCapable       = ($usable.Count -gt 0)
            OfferedZones       = @($offered)
            RestrictedZones    = @($restrictedOffered)
            UsableZones        = @($usable)
            Physical           = $physical
            RestrictedPhysical = @($restrictedOffered | ForEach-Object { $physical[[string]$_] } | Where-Object { $_ })
            ZoneCapabilities   = if ($Record) { $Record.ZoneCapabilities } else { @{} }
        }
        Problems  = @($problems)
    }
}

function New-MhhQuotaReason {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)][ValidateSet('Blocked', 'Unknown')][string]$Severity,
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Message,
        [AllowNull()][object]$RegionChangeHelps = $null
    )
    return [ordered]@{ Severity = $Severity; Code = $Code; Message = $Message; RegionChangeHelps = $RegionChangeHelps }
}

function ConvertTo-MhhSnapshotReason {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$FallbackCode,
        [Parameter(Mandatory)][string]$What,
        [AllowNull()][AllowEmptyString()][string]$Detail
    )
    $text = if ($Detail) { ': ' + $Detail.Substring(0, [math]::Min($Detail.Length, 200)) } else { '' }
    switch ($Kind) {
        'RegionNotSupported' {
            return New-MhhQuotaReason -Severity Blocked -Code RegionNotSupported -RegionChangeHelps $true `
                -Message "The region is not available to this subscription ($What)$text"
        }
        'ProviderNotRegistered' {
            return New-MhhQuotaReason -Severity Unknown -Code ProviderNotRegistered -RegionChangeHelps $false `
                -Message "The resource provider behind $What is not registered on the subscription$text"
        }
        'Forbidden' {
            return New-MhhQuotaReason -Severity Unknown -Code AccessDenied -RegionChangeHelps $false `
                -Message "Access to $What was denied$text"
        }
        'Throttled' {
            return New-MhhQuotaReason -Severity Unknown -Code Throttled `
                -Message "Reading $What was throttled on every attempt$text"
        }
        default {
            return New-MhhQuotaReason -Severity Unknown -Code $FallbackCode `
                -Message "Could not read $What ($Kind)$text"
        }
    }
}

function Get-MhhRecordCapability {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][hashtable]$Record,
        [Parameter(Mandatory)][string]$Name
    )
    if ($Record -and $Record.Capabilities.ContainsKey($Name)) { return $Record.Capabilities[$Name] }
    return $null
}

function Resolve-MhhVmSizeCandidate {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][int]$Index,
        [AllowNull()][hashtable]$Record,
        [Parameter(Mandatory)][hashtable]$Context
    )

    $reasons = [System.Collections.Generic.List[object]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    foreach ($snapshotReason in $Context.SnapshotReasons) { $reasons.Add($snapshotReason) }

    $location = $Context.Location
    $skus = $Context.Skus
    $skuDataOk = ($null -ne $skus) -and [bool]$skus.Ok
    $restrictionsConfirmed = $skuDataOk -and [bool]$skus.RestrictionsConfirmed
    $displayName = $Name
    $unplaceable = $null

    if ($Context.RegionNotSupported) { $unplaceable = 'RegionNotSupported' }
    elseif ($Record) {
        $displayName = $Record.Name
        $locationRestrictions = @($Record.Restrictions | Where-Object { $_.Type -eq 'Location' })
        if ($locationRestrictions.Count -gt 0) {
            $unplaceable = 'SizeRestricted'
            $restrictionCodes = @($locationRestrictions | ForEach-Object { $_.ReasonCode } | Where-Object { $_ } | Select-Object -Unique)
            $suffix = if ($restrictionCodes.Count -gt 0) { ' (' + ($restrictionCodes -join ', ') + ')' } else { '' }
            $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code SizeRestricted -RegionChangeHelps $true `
                        -Message "$displayName is restricted for this subscription in $location$suffix."))
        }
        elseif (-not $restrictionsConfirmed) {
            $reasons.Add((New-MhhQuotaReason -Severity Unknown -Code RestrictionsUnconfirmed `
                        -Message "Azure returned no restrictions for any VM size after retries, so availability of $displayName is unknown. Use -SuppressUnknown only if this subscription really has no restrictions in $location."))
        }
    }
    elseif ($skuDataOk) {
        $unplaceable = 'SizeNotOffered'
        $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code SizeNotOffered -RegionChangeHelps $true `
                    -Message "$Name is not offered in $location."))
    }

    $zoneFeatures = @{}
    $regularWanted = @{}
    $retirement = $null
    if ($Record) {
        foreach ($capabilityName in @($Context.RequiredCapabilities.Keys)) {
            $wanted = $Context.RequiredCapabilities[$capabilityName]
            $zoneLevel = (-not $Record.Capabilities.ContainsKey($capabilityName)) -and
            (@($Record.ZoneCapabilities.Values | Where-Object { $_.ContainsKey($capabilityName) }).Count -gt 0)
            if ($zoneLevel) { $zoneFeatures[$capabilityName] = $wanted } else { $regularWanted[$capabilityName] = $wanted }
        }
    }

    $placed = Get-MhhVmPlacement -Record $Record -Unplaceable $unplaceable -RestrictionsConfirmed $restrictionsConfirmed `
        -RequestedZones @($Context.Zones) -ZoneFeatures $zoneFeatures -ZoneMap $Context.ZoneMap
    foreach ($problem in $placed.Problems) {
        $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code $problem.Code -Message $problem.Message -RegionChangeHelps $true))
    }

    if ($Record -and -not $unplaceable) {
        foreach ($capabilityName in @($regularWanted.Keys)) {
            $actual = Get-MhhRecordCapability -Record $Record -Name $capabilityName
            if (-not (Test-MhhCapabilityValue -Actual $actual -Wanted $regularWanted[$capabilityName])) {
                $shown = if ($null -eq $actual) { 'absent' } else { "'$actual'" }
                $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code CapabilityMismatch -RegionChangeHelps $false `
                            -Message "$displayName reports capability $capabilityName as $shown, but $(@($regularWanted[$capabilityName]) -join ' or ') is required."))
            }
        }

        $retirementText = Get-MhhRecordCapability -Record $Record -Name 'RetirementDateUtc'
        $retirement = ConvertTo-MhhInvariantUtcDate -Value $retirementText
        if ($retirement) {
            if ($retirement -le [datetime]::UtcNow) {
                $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code SizeRetired -RegionChangeHelps $false `
                            -Message "$displayName was retired on $($retirement.ToString('yyyy-MM-dd'))."))
            }
            elseif ($Context.RequireAvailableUntil -and $retirement -lt $Context.RequireAvailableUntil) {
                $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code SizeRetiresTooSoon -RegionChangeHelps $false `
                            -Message "$displayName retires on $($retirement.ToString('yyyy-MM-dd')), before the required $($Context.RequireAvailableUntil.ToString('yyyy-MM-dd'))."))
            }
            else { $warnings.Add("$displayName retires on $($retirement.ToString('yyyy-MM-dd')).") }
        }
        elseif ($retirementText) { $warnings.Add("RetirementDateUtc '$retirementText' could not be parsed.") }

        if ($Context.Priority -eq 'Spot' -and (Get-MhhRecordCapability -Record $Record -Name 'LowPriorityCapable') -ne 'True') {
            $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code SpotNotSupported -RegionChangeHelps $false `
                        -Message "$displayName does not support Spot (LowPriorityCapable is not True)."))
        }
    }

    $quota = [ordered]@{ Family = $null; Regional = $null; Spot = $null; VmCount = $null }
    $needed = $null
    $headroom = $null
    $units = $null
    if ($Record -and -not $unplaceable) {
        if ($null -eq $Record.VCpus) {
            $reasons.Add((New-MhhQuotaReason -Severity Unknown -Code SkuDataUnavailable -Message "$displayName has no usable vCPUs capability, so its quota need cannot be computed."))
        }
        elseif ($Context.Usage.Ok) {
            $needed = [long]$Context.VmCount * $Record.VCpus
            $reserved = [int]$Context.ReservedVCpus
            $buckets = $Context.Usage.Buckets
            $quota.Family = ConvertTo-MhhQuotaSummary -Bucket (Get-MhhUsageBucket -Buckets $buckets -Name $Record.Family) -Reserved $reserved
            $quota.Regional = ConvertTo-MhhQuotaSummary -Bucket (Get-MhhUsageBucket -Buckets $buckets -Name 'cores') -Reserved $reserved
            $quota.Spot = ConvertTo-MhhQuotaSummary -Bucket (Get-MhhUsageBucket -Buckets $buckets -Name 'lowPriorityCores') -Reserved $reserved
            $applicable = [System.Collections.Generic.List[long]]::new()

            if ($Context.Priority -eq 'Regular') {
                if (-not $quota.Family) {
                    $reasons.Add((New-MhhQuotaReason -Severity Unknown -Code FamilyBucketMissing `
                                -Message "The usages list has no readable counter for family '$($Record.Family)', so the family quota of $displayName cannot be checked."))
                }
                else {
                    $applicable.Add($quota.Family.Headroom)
                    if ($quota.Family.Limit -le 0) {
                        $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code FamilyQuotaZero -RegionChangeHelps $true `
                                    -Message "The vCPU quota of family $($Record.Family) is 0 in $location."))
                    }
                    elseif ($quota.Family.Headroom -lt $needed) {
                        $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code FamilyQuotaExceeded -RegionChangeHelps $true `
                                    -Message "Family $($Record.Family) has $($quota.Family.Headroom) vCPUs of headroom ($($quota.Family.Current) of $($quota.Family.Limit) used, $reserved reserved) but $needed are needed."))
                    }
                }
                $applicable.Add($quota.Regional.Headroom)
                if ($quota.Regional.Headroom -lt $needed) {
                    $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code RegionalQuotaExceeded -RegionChangeHelps $true `
                                -Message "The regional vCPU quota has $($quota.Regional.Headroom) vCPUs of headroom ($($quota.Regional.Current) of $($quota.Regional.Limit) used, $reserved reserved) but $needed are needed."))
                }
            }
            else {
                $applicable.Add($quota.Spot.Headroom)
                if ($quota.Spot.Limit -le 0) {
                    $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code SpotQuotaZero -RegionChangeHelps $true -Message "The Spot vCPU quota is 0 in $location."))
                }
                elseif ($quota.Spot.Headroom -lt $needed) {
                    $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code SpotQuotaExceeded -RegionChangeHelps $true `
                                -Message "The Spot vCPU quota has $($quota.Spot.Headroom) vCPUs of headroom ($($quota.Spot.Current) of $($quota.Spot.Limit) used, $reserved reserved) but $needed are needed."))
                }
            }

            if ($applicable.Count -gt 0) {
                $headroom = [long]($applicable | Sort-Object | Select-Object -First 1)
                if ($Record.VCpus -gt 0) { $units = [math]::Max([long]0, [long][math]::Floor([decimal]$headroom / [decimal]$Record.VCpus)) }
            }

            $quota.VmCount = ConvertTo-MhhQuotaSummary -Bucket (Get-MhhUsageBucket -Buckets $buckets -Name 'virtualMachines')
            if ($quota.VmCount.Headroom -lt $Context.VmCount) {
                $reasons.Add((New-MhhQuotaReason -Severity Blocked -Code VmCountQuotaExceeded -RegionChangeHelps $true `
                            -Message "The regional virtual machine count has $($quota.VmCount.Headroom) of headroom ($($quota.VmCount.Current) of $($quota.VmCount.Limit) used) but $($Context.VmCount) are needed."))
            }
        }
    }

    $hints = $null
    if ($Record) {
        $hints = [ordered]@{
            MemoryGB              = Get-MhhRecordCapability -Record $Record -Name 'MemoryGB'
            CpuArchitecture       = Get-MhhRecordCapability -Record $Record -Name 'CpuArchitectureType'
            HyperVGenerations     = Get-MhhRecordCapability -Record $Record -Name 'HyperVGenerations'
            AcceleratedNetworking = Get-MhhRecordCapability -Record $Record -Name 'AcceleratedNetworkingEnabled'
            EncryptionAtHost      = Get-MhhRecordCapability -Record $Record -Name 'EncryptionAtHostSupported'
            PremiumIO             = Get-MhhRecordCapability -Record $Record -Name 'PremiumIO'
            LowPriorityCapable    = Get-MhhRecordCapability -Record $Record -Name 'LowPriorityCapable'
            TrustedLaunchDisabled = Get-MhhRecordCapability -Record $Record -Name 'TrustedLaunchDisabled'
            DiskControllerTypes   = Get-MhhRecordCapability -Record $Record -Name 'DiskControllerTypes'
            UltraSsdZones         = @($Record.ZoneCapabilities.Keys | Where-Object { $Record.ZoneCapabilities[$_]['UltraSSDAvailable'] -eq 'True' } | Sort-Object)
        }
    }

    $status = 'Fits'
    if (@($reasons | Where-Object { $_.Severity -eq 'Blocked' }).Count -gt 0) { $status = 'Blocked' }
    elseif ($reasons.Count -gt 0) { $status = 'Unknown' }

    return [ordered]@{
        VmSize         = $displayName
        Status         = $status
        Reason         = if ($status -eq 'Fits') {
            "Quota covers $($Context.VmCount) x $displayName in ${location}: $needed vCPUs needed, $headroom available."
        }
        else { ($reasons | ForEach-Object { $_.Message }) -join '; ' }
        Location       = $location
        Index          = $Index
        VCpus          = if ($Record) { $Record.VCpus } else { $null }
        Needed         = $needed
        HeadroomVCpus  = $headroom
        HeadroomUnits  = $units
        Reasons        = @($reasons)
        Warnings       = @($warnings)
        Quota          = $quota
        Placement      = $placed.Placement
        Capabilities   = if ($Record) { $Record.Capabilities } else { $null }
        Hints          = $hints
        Restrictions   = @(if ($Record) { $Record.Restrictions })
        RetirementDate = $retirement
    }
}

function Get-MhhVmSizes {
    <#
    .SYNOPSIS
        Return a ranked array of VM sizes to try in a region (read-only).

    .DESCRIPTION
        Checks every requested size against everything that can block a deployment in a region:
          * the Compute SKUs API: size offered, Location restriction (NotAvailableForSubscription and
            friends), Zone restrictions, required capabilities, retirement date, Spot support;
          * the regional Compute usages: the family vCPU counter, the regional 'cores' counter and, for
            Spot, 'lowPriorityCores' (limit minus current value, minus -ReservedVCpus), plus the regional
            virtual machine count;
          * placement: which zones are offered and usable, and whether the size should be deployed
            Regional or Zonal.

        Returns all Fits sizes, or only when none fit, all Unknown sizes in preference order.
        Blocked sizes are never returned. If all are blocked the result is an empty array, or with
        -ThrowWhenEmpty an AllVmSizesBlocked error. Use -Verbose to see why sizes were blocked.

        The Compute SKUs API sometimes answers HTTP 200 with every restriction missing. If retries
        still show none, otherwise fitting sizes remain Unknown unless you specify -SuppressUnknown.

        Regional placement is the recommendation whenever it is possible, because a regional deployment
        lets Azure pick any usable zone. Placement.Mode is Zonal only when -Zones or a zone-only
        capability (for example UltraSSDAvailable) demands it. Placement.Zones are the zones to deploy into:
        empty for Regional, the requested or capable zones for Zonal, and the requested zones when the SKU
        data could not be read (Mode Unknown). Placement also carries the raw constraint
        data (offered, restricted and usable zones, the physical zones behind them and the per-zone
        capabilities) so the caller can decide differently.

        Logical zone numbers are per subscription. Placement.Physical maps each offered logical zone to the
        physical zone, which is what matters when two subscriptions must land in the same datacenter.

        Quota is read per subscription and region. Azure exposes no usage counter across regions, so
        'overall' limits (quota groups, total regional vCPUs of other offers) are not part of the verdict.

    .PARAMETER Location
        Azure region name, for example 'swedencentral'.

    .PARAMETER Sizes
        VM sizes in order of preference. Duplicates are ignored.

    .PARAMETER Count
        Number of VMs of the size that must fit together. Default 1.

    .PARAMETER Order
        Preference keeps the order of -Sizes among the sizes that fit. Headroom ranks them by the vCPU
        headroom of their tightest counter, highest first (ties keep the -Sizes order).

    .PARAMETER Priority
        Regular (default) is checked against the family and regional vCPU counters, Spot only against the
        Spot counter and needs the size to support Spot.

    .PARAMETER SubscriptionId
        Subscription to inspect. Defaults to the current Az context.

    .PARAMETER Zones
        Logical zones (1, 2, 3) the deployment must be able to use. A size that is restricted in one of
        them is Blocked (ZoneNotUsable).

    .PARAMETER RequiredCapabilities
        Capabilities the size must report, for example @{ AcceleratedNetworkingEnabled = 'True';
        HyperVGenerations = 'V2' }. A value can be an array (any of). Capabilities that exist only per
        zone (UltraSSDAvailable) are matched against the zones and make the placement Zonal.

    .PARAMETER ReservedVCpus
        vCPUs that other deployments in the same region are going to use and that the usages do not count
        yet. They are subtracted from every counter that applies (family and regional, or Spot), which is
        the safe choice when the other deployments use the same family.

    .PARAMETER RequireAvailableUntil
        Blocks sizes whose retirement date is earlier than this.

    .PARAMETER SuppressUnknown
        Suppress only the RestrictionsUnconfirmed reason for Unknown when the regional VM SKU list
        contains sizes but no restrictions after retries. Use only if you know there are none.

    .PARAMETER ThrowWhenEmpty
        Throw instead of returning an empty array when every size is blocked. The InvalidOperationException
        message starts with 'AllVmSizesBlocked:' and lists each size with its reason codes and reasons;
        Exception.Data['MhhBlockedVmSizes'] holds the blocked candidates (same fields as the result, Status
        Blocked). Unknown-only results are still returned.

    .PARAMETER Refresh
        Ignore cached reads.

    .OUTPUTS
        Array of ordered dictionaries, including for zero or one result. Each has VmSize, Status (Fits or
        Unknown), Reason (readable summary), Reasons (structured details), VCpus, Needed, HeadroomVCpus,
        HeadroomUnits, Quota (Family, Regional, Spot,
        VmCount), Placement, Capabilities, Hints, Restrictions, RetirementDate, Warnings, Location,
        SubscriptionId, Priority, Order, VmCount and Region (Cores, LowPriorityCores, ZoneMap).

    .NOTES
        Every reason has Severity (Blocked or Unknown), Code, Message and RegionChangeHelps ($true: another
        region may fix it, $false: it cannot, $null: not known). A Blocked reason outranks an Unknown one.
        Blocked: RegionNotSupported, SizeNotOffered, SizeRestricted, ZoneNotUsable, CapabilityMismatch,
        SizeRetired, SizeRetiresTooSoon, SpotNotSupported, FamilyQuotaZero, FamilyQuotaExceeded,
        RegionalQuotaExceeded, SpotQuotaZero, SpotQuotaExceeded, VmCountQuotaExceeded.
        Unknown (could not be read or confirmed after the retries): RestrictionsUnconfirmed,
        SkuDataUnavailable, UsageUnavailable (also when a counter the verdict needs is missing or has no
        readable value: cores, virtualMachines and, for Spot, lowPriorityCores), FamilyBucketMissing,
        ProviderNotRegistered, AccessDenied, Throttled.

    .EXAMPLE
        $sizes = Get-MhhVmSizes -Location swedencentral -Sizes 'Standard_D4s_v5', 'Standard_D4as_v5' -Count 3 -ThrowWhenEmpty
        foreach ($candidate in $sizes) { "$($candidate.VmSize): $($candidate.Status) - $($candidate.Reason)" }
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary[]])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Location,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [ValidatePattern('^[A-Za-z0-9_-]+$')]
        [string[]]$Sizes,

        [ValidateRange(1, 10000)]
        [int]$Count = 1,

        [ValidateSet('Preference', 'Headroom')]
        [string]$Order = 'Preference',

        [ValidateSet('Regular', 'Spot')]
        [string]$Priority = 'Regular',

        [string]$SubscriptionId,

        [ValidateSet('1', '2', '3')]
        [string[]]$Zones = @(),

        [hashtable]$RequiredCapabilities = @{},

        [ValidateRange(0, 1000000)]
        [int]$ReservedVCpus = 0,

        [datetime]$RequireAvailableUntil,

        [switch]$SuppressUnknown,

        [switch]$ThrowWhenEmpty,

        [switch]$Refresh
    )

    $locationName = ConvertTo-MhhQuotaLocation -Location $Location
    $subscription = Resolve-MhhQuotaSubscriptionId -SubscriptionId $SubscriptionId
    $until = if ($PSBoundParameters.ContainsKey('RequireAvailableUntil')) { $RequireAvailableUntil.ToUniversalTime() } else { $null }

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $wanted = [System.Collections.Generic.List[string]]::new()
    foreach ($size in $Sizes) { if ($seen.Add($size)) { $wanted.Add($size) } }

    $warnings = [System.Collections.Generic.List[string]]::new()
    $snapshotReasons = [System.Collections.Generic.List[object]]::new()

    $requiredBuckets = @('cores', 'virtualMachines')
    if ($Priority -eq 'Spot') { $requiredBuckets += 'lowPriorityCores' }
    $usage = Get-MhhUsageSnapshot -SubscriptionId $subscription -Provider Microsoft.Compute -Location $locationName `
        -ApiVersion '2024-07-01' -RequiredBucket $requiredBuckets -Refresh:$Refresh
    if (-not $usage.Ok) {
        $snapshotReasons.Add((ConvertTo-MhhSnapshotReason -Kind $usage.Kind -FallbackCode UsageUnavailable -What 'the Compute usages' -Detail $usage.Detail))
    }
    $regionNotSupported = ($usage.Kind -eq 'RegionNotSupported')

    $skus = $null
    if (-not $regionNotSupported) {
        $skus = Get-MhhComputeSkuSnapshot -SubscriptionId $subscription -Location $locationName `
            -SuppressUnknown:$SuppressUnknown -Refresh:$Refresh
        if (-not $skus.Ok) {
            $snapshotReasons.Add((ConvertTo-MhhSnapshotReason -Kind $skus.Kind -FallbackCode SkuDataUnavailable -What 'the Compute SKU list' -Detail $skus.Detail))
        }
    }

    $records = @{}
    $anyZones = $false
    if ($skus -and $skus.Ok) {
        foreach ($size in $wanted) {
            if ($skus.Skus.ContainsKey($size)) {
                $record = ConvertTo-MhhVmSkuRecord -Sku $skus.Skus[$size] -Location $locationName
                $records[$size] = $record
                if ($record.OfferedZones.Count -gt 0) { $anyZones = $true }
            }
        }
    }

    $zoneMap = $null
    if ($anyZones) {
        $zoneSnapshot = Get-MhhLocationZoneSnapshot -SubscriptionId $subscription -Refresh:$Refresh
        if ($zoneSnapshot.Ok) {
            if ($zoneSnapshot.Regions.ContainsKey($locationName)) { $zoneMap = $zoneSnapshot.Regions[$locationName].Mappings }
        }
        else { $warnings.Add("ZoneMapUnavailable: the physical zones behind the logical zones could not be read ($($zoneSnapshot.Kind)).") }
    }

    $context = @{
        Location             = $locationName
        Priority             = $Priority
        VmCount              = $Count
        ReservedVCpus        = $ReservedVCpus
        Zones                = @($Zones)
        RequiredCapabilities = $RequiredCapabilities
        RequireAvailableUntil = $until
        Usage                = $usage
        Skus                 = $skus
        ZoneMap              = $zoneMap
        SnapshotReasons      = @($snapshotReasons)
        RegionNotSupported   = $regionNotSupported
    }
    $fitting = [System.Collections.Generic.List[System.Collections.IDictionary]]::new()
    $unknown = [System.Collections.Generic.List[System.Collections.IDictionary]]::new()
    $blocked = [System.Collections.Generic.List[System.Collections.IDictionary]]::new()
    for ($i = 0; $i -lt $wanted.Count; $i++) {
        $candidate = Resolve-MhhVmSizeCandidate -Name $wanted[$i] -Index $i -Record $records[$wanted[$i]] -Context $context
        switch ($candidate.Status) {
            'Fits' { $fitting.Add($candidate) }
            'Unknown' { $unknown.Add($candidate) }
            'Blocked' {
                $blocked.Add($candidate)
                foreach ($reason in $candidate.Reasons) {
                    Write-Verbose "Get-MhhVmSizes ${locationName}: $($candidate.VmSize) excluded [$($reason.Code)] $($reason.Message)"
                }
            }
        }
    }

    Write-Verbose "Get-MhhVmSizes ${locationName}: $($fitting.Count) fit, $($unknown.Count) unknown, $($wanted.Count - $fitting.Count - $unknown.Count) blocked."
    $ranked = $fitting.ToArray()
    if ($ranked.Count -eq 0) {
        $ranked = $unknown.ToArray()
    }
    elseif ($Order -eq 'Headroom') {
        $ranked = [System.Collections.IDictionary[]]@($ranked | Sort-Object -Property @{ Expression = { $_.HeadroomVCpus }; Descending = $true }, @{ Expression = { $_.Index }; Descending = $false })
    }

    $region = [ordered]@{
        Cores            = if ($usage.Ok) { ConvertTo-MhhQuotaSummary -Bucket (Get-MhhUsageBucket -Buckets $usage.Buckets -Name 'cores') } else { $null }
        LowPriorityCores = if ($usage.Ok) { ConvertTo-MhhQuotaSummary -Bucket (Get-MhhUsageBucket -Buckets $usage.Buckets -Name 'lowPriorityCores') } else { $null }
        ZoneMap          = $zoneMap
    }

    $empty = ($ThrowWhenEmpty -and $ranked.Count -eq 0)
    foreach ($candidate in @($ranked) + @(if ($empty) { $blocked })) {
        $candidate.SubscriptionId = $subscription
        $candidate.Priority = $Priority
        $candidate.Order = $Order
        $candidate.VmCount = $Count
        $candidate.Region = $region
        $candidate.Warnings += @($warnings)
    }
    if ($empty) {
        $summary = @(foreach ($candidate in $blocked) {
                "  - $($candidate.VmSize) [$(@($candidate.Reasons | ForEach-Object { $_.Code }) -join ', ')]: $($candidate.Reason)"
            }) -join "`n"
        $failure = [System.InvalidOperationException]::new(
            "AllVmSizesBlocked: all $($blocked.Count) requested VM size(s) are blocked in ${locationName}:`n$summary")
        $failure.Data['MhhBlockedVmSizes'] = $blocked.ToArray()
        throw $failure
    }
    return , $ranked
}

function ConvertTo-MhhNullableLong {
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    $parsed = 0L
    if ([long]::TryParse([string]$Value, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) { return $parsed }
    return $null
}

function ConvertTo-MhhFoundryOffer {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][object]$Item)

    $model = Get-MhhObjectProperty $Item 'model'
    $skus = foreach ($sku in @(ConvertTo-MhhArray (Get-MhhObjectProperty $model 'skus'))) {
        $capacity = Get-MhhObjectProperty $sku 'capacity'
        @{
            Name            = [string](Get-MhhObjectProperty $sku 'name')
            UsageName       = [string](Get-MhhObjectProperty $sku 'usageName')
            DeprecationDate = Get-MhhObjectProperty $sku 'deprecationDate'
            Minimum         = ConvertTo-MhhNullableLong (Get-MhhObjectProperty $capacity 'minimum')
            Maximum         = ConvertTo-MhhNullableLong (Get-MhhObjectProperty $capacity 'maximum')
            Step            = ConvertTo-MhhNullableLong (Get-MhhObjectProperty $capacity 'step')
            Default         = ConvertTo-MhhNullableLong (Get-MhhObjectProperty $capacity 'default')
        }
    }
    return @{
        Kind                 = [string](Get-MhhObjectProperty $Item 'kind')
        AccountSku           = [string](Get-MhhObjectProperty $Item 'skuName')
        Format               = [string](Get-MhhObjectProperty $model 'format')
        Name                 = [string](Get-MhhObjectProperty $model 'name')
        Version              = [string](Get-MhhObjectProperty $model 'version')
        IsDefaultVersion     = [bool](Get-MhhObjectProperty $model 'isDefaultVersion')
        Lifecycle            = [string](Get-MhhObjectProperty $model 'lifecycleStatus')
        InferenceDeprecation = Get-MhhObjectProperty (Get-MhhObjectProperty $model 'deprecation') 'inference'
        Skus                 = @($skus)
    }
}

function Get-MhhFoundryModelSnapshot {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Location,
        [switch]$Refresh
    )

    $key = "foundry-models|$SubscriptionId|$Location"
    $cached = Get-MhhQuotaCacheValue -Key $key -Refresh:$Refresh
    if ($cached) { return $cached }

    $path = "/subscriptions/$SubscriptionId/providers/Microsoft.CognitiveServices/locations/$Location/models?api-version=2024-10-01"
    $snapshot = @{ Ok = $false; Kind = 'Unavailable'; Offers = @(); Detail = ''; Cacheable = $false; FromCache = $false }
    for ($attempt = 1; $attempt -le $script:MhhQuotaDataAttempts; $attempt++) {
        $read = Invoke-MhhQuotaRead -Path $path
        $snapshot.Kind = $read.Kind
        $snapshot.Detail = $read.Detail
        if (-not $read.Ok) { break }

        $offers = @($read.Items | ForEach-Object { ConvertTo-MhhFoundryOffer -Item $_ })
        if ($offers.Count -gt 0) {
            $snapshot.Ok = $true
            $snapshot.Offers = $offers
            $snapshot.Cacheable = $true
            break
        }
        $snapshot.Kind = 'Empty'
        if ($attempt -lt $script:MhhQuotaDataAttempts) { Start-Sleep -Seconds $attempt }
    }
    if ($snapshot.Cacheable) { Set-MhhQuotaCacheValue -Key $key -Value $snapshot -TtlSeconds $script:MhhQuotaCacheTtlSeconds.Models }
    return $snapshot
}

function Find-MhhFoundryOffer {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Offers,
        [Parameter(Mandatory)][string]$Format,
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Sku,
        [AllowNull()][AllowEmptyString()][string]$Kind
    )

    $named = @($Offers | Where-Object { $_.Format -ieq $Format -and $_.Name -ieq $Model })
    if ($named.Count -eq 0) {
        return @{ Found = $false; Code = 'ModelNotOffered'; Message = "The model $Format/$Model is not offered in this region." }
    }
    $versioned = @($named | Where-Object { $_.Version -ieq $Version })
    if ($versioned.Count -eq 0) {
        $versions = @($named | ForEach-Object { $_.Version } | Select-Object -Unique) -join ', '
        return @{ Found = $false; Code = 'ModelVersionNotOffered'; Message = "$Format/$Model has no version $Version in this region (offered: $versions)." }
    }
    if ($Kind) {
        $versioned = @($versioned | Where-Object { $_.Kind -ieq $Kind })
        if ($versioned.Count -eq 0) {
            return @{ Found = $false; Code = 'ModelNotOffered'; Message = "$Format/$Model $Version is not offered for account kind $Kind in this region." }
        }
    }
    $withSku = @($versioned | Where-Object { @($_.Skus | Where-Object { $_.Name -ieq $Sku }).Count -gt 0 })
    if ($withSku.Count -eq 0) {
        $skuNames = @($versioned | ForEach-Object { $_.Skus } | ForEach-Object { $_.Name } | Select-Object -Unique) -join ', '
        return @{ Found = $false; Code = 'SkuNotOffered'; Message = "$Format/$Model $Version is not offered with SKU $Sku in this region (offered: $skuNames)." }
    }
    $offer = $withSku[0]
    return @{
        Found = $true
        Offer = $offer
        Sku   = @($offer.Skus | Where-Object { $_.Name -ieq $Sku })[0]
        Kinds = @($withSku | ForEach-Object { $_.Kind } | Where-Object { $_ } | Select-Object -Unique)
    }
}

function Get-MhhFoundryReportedCapacity {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Location,
        [Parameter(Mandatory)][string]$ModelFormat,
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Sku
    )

    $path = '/subscriptions/{0}/providers/Microsoft.CognitiveServices/locations/{1}/modelCapacities?api-version=2024-10-01&modelFormat={2}&modelName={3}&modelVersion={4}' -f
    $SubscriptionId, $Location, [uri]::EscapeDataString($ModelFormat), [uri]::EscapeDataString($Model), [uri]::EscapeDataString($Version)
    $read = Invoke-MhhQuotaRead -Path $path -MaxPages 5
    $result = @{ Ok = $false; Kind = $read.Kind; Available = $null }
    if (-not $read.Ok) { return $result }

    $values = @(foreach ($item in $read.Items) {
            $properties = Get-MhhObjectProperty $item 'properties'
            if ([string](Get-MhhObjectProperty $properties 'skuName') -ine $Sku) { continue }
            $available = ConvertTo-MhhNullableLong (Get-MhhObjectProperty $properties 'availableCapacity')
            if ($null -ne $available) { $available }
        })
    if ($values.Count -eq 0) { $result.Kind = 'NoRow'; return $result }
    $result.Ok = $true
    $result.Available = [long]($values | Sort-Object | Select-Object -First 1)
    return $result
}

function Get-MhhFoundryUsageForSku {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Location,
        [AllowNull()][AllowEmptyString()][string]$UsageName,
        [switch]$Refresh
    )

    $snapshot = $null
    $bucket = $null
    $tries = 0
    while ($tries -lt $script:MhhQuotaDataAttempts) {
        $tries++
        $snapshot = Get-MhhUsageSnapshot -SubscriptionId $SubscriptionId -Provider Microsoft.CognitiveServices -Location $Location `
            -ApiVersion '2024-10-01' -Refresh:($Refresh -or $tries -gt 1)
        if (-not $snapshot.Ok) { break }
        $bucket = Get-MhhUsageBucket -Buckets $snapshot.Buckets -Name $UsageName
        if ($bucket -or [string]::IsNullOrEmpty($UsageName)) { break }
        if ($tries -lt $script:MhhQuotaDataAttempts) { Start-Sleep -Seconds $tries }
    }
    return @{ Ok = [bool]$snapshot.Ok; Kind = $snapshot.Kind; Detail = $snapshot.Detail; Buckets = $snapshot.Buckets; Bucket = $bucket }
}

function Complete-MhhFoundryResult {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Result,
        [Parameter(Mandatory)][ValidateSet('Fits', 'Blocked', 'Unknown')][string]$Status,
        [AllowNull()][object]$Capacity = $null,
        [string]$Code,
        [string]$Message,
        [AllowNull()][object]$RegionChangeHelps = $null,
        [AllowNull()][System.Collections.IDictionary]$Details,
        [AllowNull()][System.Collections.IDictionary]$Quota,
        [string]$Confidence = 'None',
        [AllowNull()][System.Collections.Generic.List[string]]$Warnings
    )
    $Result.Status = $Status
    $Result.Ok = ($Status -eq 'Fits')
    $Result.Capacity = switch ($Status) { 'Fits' { $Capacity } 'Blocked' { 0 } default { $null } }
    $Result.Reason = if ($Status -eq 'Fits') { $null } else {
        [ordered]@{ Code = $Code; Message = $Message; RegionChangeHelps = $RegionChangeHelps; Details = $Details }
    }
    if ($Quota) { $Result.Quota = $Quota }
    $Result.Confidence = $Confidence
    $Result.Warnings = @(if ($null -ne $Warnings) { $Warnings })
    return $Result
}

function Get-MhhFoundryModelCapacity {
    <#
    .SYNOPSIS
        How much capacity of a Foundry / Azure OpenAI model deployment fits in a region, or why none does (read-only).

    .DESCRIPTION
        Combines three reads of the Microsoft.CognitiveServices provider:
          * the model catalog of the region (is the model, version and SKU offered, capacity minimum /
            maximum / step, deprecation date, and the exact usage counter name of the SKU);
          * the usages of the region (limit and current value of that counter, the account counters);
          * modelCapacities (available capacity reported by Azure), used as a cross-check: when
            it disagrees with the usages the lower value wins and the confidence drops.

        Capacity is the largest valid value (minimum + k * step) that is not above -Target, the quota
        headroom or the SKU maximum. It is only returned when it reaches -Minimum, otherwise the result
        says why: NoValidCapacity when no valid value lies between -Minimum and -Target (decided by the
        model catalog alone, no region can fix it), QuotaZero or QuotaExhausted when the quota is short
        (Details.Required is the smallest valid capacity from -Minimum, Details.Available the headroom).
        A model that is missing from the catalog is only reported as not offered after fresh reads
        confirmed it.

        What can and cannot be measured: the quota counters are exact for Standard, GlobalStandard,
        DataZoneStandard and the batch SKUs. Quota is not physical capacity, so a deployment can still fail
        in a busy region. Provisioned (PTU) SKUs are reported with Confidence Low because their
        physical availability is not exposed at all.

        The scope of a counter matters when the answer is 'no quota': Global* counters are one subscription-wide
        pool and DataZone* counters one pool per data zone, so another region cannot help (Reason.RegionChangeHelps
        is false). Provisioned counters are shared by every model of the SKU (Quota.SharedAcrossModels).

    .PARAMETER Location
        Azure region name, for example 'swedencentral'.

    .PARAMETER Model
        Model name, for example 'gpt-4.1-mini'.

    .PARAMETER Version
        Model version, for example '2025-04-14'.

    .PARAMETER Sku
        Deployment SKU, for example 'GlobalStandard', 'Standard' or 'DataZoneStandard'.

    .PARAMETER Target
        The capacity the lab wants (thousands of tokens per minute, or PTUs for provisioned SKUs).

    .PARAMETER Minimum
        The lowest capacity the lab can live with. Default 1. Must not exceed -Target.

    .PARAMETER SubscriptionId
        Subscription to inspect. Defaults to the current Az context.

    .PARAMETER ModelFormat
        Model format of the catalog. Default 'OpenAI'.

    .PARAMETER AccountKind
        Only consider catalog entries of this account kind ('AIServices' or 'OpenAI').

    .PARAMETER RequireAvailableUntil
        Blocks models whose SKU is deprecated before this date.

    .PARAMETER Refresh
        Ignore cached reads.

    .OUTPUTS
        Ordered dictionary: Ok, Status (Fits|Blocked|Unknown), Capacity (value, 0 when Blocked, $null when
        Unknown), Location, SubscriptionId, Model, Version, Sku, Target, Minimum, Reason ($null when Fits;
        Code, Message, RegionChangeHelps, Details), Quota (UsageName, Limit, Current, Headroom, Scope,
        SharedAcrossRegions, SharedAcrossModels, AccountCount), Offer (Lifecycle, DeprecationDate, capacity
        rules, AccountKinds), Confidence (High|Medium|Low|None) and Warnings.

    .NOTES
        Every reason has Code, Message, RegionChangeHelps ($true: another region may fix it, $false: it
        cannot, $null: not known) and Details.
        Blocked: RegionNotSupported, ModelNotOffered, ModelVersionNotOffered, SkuNotOffered, ModelRetired,
        ModelRetiresTooSoon, QuotaZero, QuotaExhausted, NoValidCapacity.
        Unknown (could not be read or confirmed after the retries): ModelCatalogUnavailable,
        UsageUnavailable, QuotaBucketMissing, ProviderNotRegistered, AccessDenied, Throttled.
        Warnings carry the codes AccountLimitReached, CapacityBelowTarget, HeadroomMismatch and
        ModelCapacitiesUnavailable, plus lifecycle and retirement notes.

    .EXAMPLE
        $c = Get-MhhFoundryModelCapacity -Location swedencentral -Model gpt-4.1-mini -Version 2025-04-14 `
            -Sku GlobalStandard -Target 50 -Minimum 10
        if ($c.Ok) { $c.Capacity } else { $c.Reason.Code; $c.Reason.RegionChangeHelps }
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Location,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Model,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Version,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Sku,

        [Parameter(Mandatory)]
        [ValidateRange(1, 100000000)]
        [long]$Target,

        [ValidateRange(1, 100000000)]
        [long]$Minimum = 1,

        [string]$SubscriptionId,

        [ValidateNotNullOrEmpty()]
        [string]$ModelFormat = 'OpenAI',

        [string]$AccountKind,

        [datetime]$RequireAvailableUntil,

        [switch]$Refresh
    )

    if ($Minimum -gt $Target) { throw "-Minimum ($Minimum) must not exceed -Target ($Target)." }
    $locationName = ConvertTo-MhhQuotaLocation -Location $Location
    $subscription = Resolve-MhhQuotaSubscriptionId -SubscriptionId $SubscriptionId
    $until = if ($PSBoundParameters.ContainsKey('RequireAvailableUntil')) { $RequireAvailableUntil.ToUniversalTime() } else { $null }
    $warnings = [System.Collections.Generic.List[string]]::new()
    $result = [ordered]@{
        Ok             = $false
        Status         = 'Unknown'
        Capacity       = $null
        Location       = $locationName
        SubscriptionId = $subscription
        Model          = $Model
        Version        = $Version
        Sku            = $Sku
        Target         = $Target
        Minimum        = $Minimum
        Reason         = $null
        Quota          = $null
        Offer          = $null
        Confidence     = 'None'
        Warnings       = @()
    }

    $confirmedMisses = 0
    $snapshot = Get-MhhFoundryModelSnapshot -SubscriptionId $subscription -Location $locationName -Refresh:$Refresh
    while ($true) {
        if (-not $snapshot.Ok) {
            $why = ConvertTo-MhhSnapshotReason -Kind $snapshot.Kind -FallbackCode ModelCatalogUnavailable -What 'the Foundry model catalog' -Detail $snapshot.Detail
            return Complete-MhhFoundryResult -Result $result -Status $why.Severity -Code $why.Code -Message $why.Message -RegionChangeHelps $why.RegionChangeHelps -Warnings $warnings
        }
        $match = Find-MhhFoundryOffer -Offers $snapshot.Offers -Format $ModelFormat -Model $Model -Version $Version -Sku $Sku -Kind $AccountKind
        if ($match.Found) { break }
        if (-not $snapshot.FromCache) { $confirmedMisses++ }
        if ($confirmedMisses -ge $script:MhhQuotaConfirmReads) {
            return Complete-MhhFoundryResult -Result $result -Status Blocked -Code $match.Code -Message $match.Message -RegionChangeHelps $true -Confidence High -Warnings $warnings
        }
        $snapshot = Get-MhhFoundryModelSnapshot -SubscriptionId $subscription -Location $locationName -Refresh
    }

    $offer = $match.Offer
    $skuInfo = $match.Sku
    $deprecation = ConvertTo-MhhInvariantUtcDate -Value $skuInfo.DeprecationDate
    if (-not $deprecation) { $deprecation = ConvertTo-MhhInvariantUtcDate -Value $offer.InferenceDeprecation }
    $result.Offer = [ordered]@{
        Lifecycle        = $offer.Lifecycle
        DeprecationDate  = $deprecation
        IsDefaultVersion = $offer.IsDefaultVersion
        CapacityMinimum  = $skuInfo.Minimum
        CapacityMaximum  = $skuInfo.Maximum
        CapacityStep     = $skuInfo.Step
        CapacityDefault  = $skuInfo.Default
        AccountKinds     = @($match.Kinds)
    }

    if ($deprecation -and $deprecation -le [datetime]::UtcNow) {
        return Complete-MhhFoundryResult -Result $result -Status Blocked -Code ModelRetired -RegionChangeHelps $false -Confidence High -Warnings $warnings `
            -Message "$Model $Version with SKU $Sku was retired on $($deprecation.ToString('yyyy-MM-dd'))."
    }
    if ($deprecation -and $until -and $deprecation -lt $until) {
        return Complete-MhhFoundryResult -Result $result -Status Blocked -Code ModelRetiresTooSoon -RegionChangeHelps $false -Confidence High -Warnings $warnings `
            -Message "$Model $Version with SKU $Sku retires on $($deprecation.ToString('yyyy-MM-dd')), before the required $($until.ToString('yyyy-MM-dd'))."
    }
    if ($deprecation) { $warnings.Add("$Model $Version with SKU $Sku retires on $($deprecation.ToString('yyyy-MM-dd')).") }
    elseif ($offer.Lifecycle -in @('Legacy', 'Deprecating', 'Deprecated')) { $warnings.Add("The model lifecycle is $($offer.Lifecycle).") }

    $floor = if ($null -ne $skuInfo.Minimum) { $skuInfo.Minimum } else { 1 }
    $step = if ($skuInfo.Step -gt 0) { $skuInfo.Step } else { 1 }
    $askMaximum = $Target
    if ($null -ne $skuInfo.Maximum) { $askMaximum = [math]::Min($askMaximum, $skuInfo.Maximum) }
    $needed = $floor
    if ($Minimum -gt $floor) {
        $overStep = ($Minimum - $floor) % $step
        $needed = if ($overStep -eq 0) { $Minimum } else { $Minimum + $step - $overStep }
    }
    if ($needed -gt $askMaximum) {
        $maximumText = if ($null -ne $skuInfo.Maximum) { ", maximum $($skuInfo.Maximum)" } else { '' }
        return Complete-MhhFoundryResult -Result $result -Status Blocked -Code NoValidCapacity -RegionChangeHelps $false -Confidence High -Warnings $warnings `
            -Details ([ordered]@{ Required = $needed; Step = $step; CapacityMinimum = $floor; CapacityMaximum = $skuInfo.Maximum }) `
            -Message "No deployable capacity lies between $Minimum and ${askMaximum}: $Sku deploys from $floor in steps of $step$maximumText."
    }

    $scope = if ($Sku -like 'Global*') { 'Global' } elseif ($Sku -like 'DataZone*') { 'DataZone' } else { 'Regional' }
    $regionHelps = ($scope -eq 'Regional')

    $usage = Get-MhhFoundryUsageForSku -SubscriptionId $subscription -Location $locationName -UsageName $skuInfo.UsageName -Refresh:$Refresh
    if (-not $usage.Ok) {
        $why = ConvertTo-MhhSnapshotReason -Kind $usage.Kind -FallbackCode UsageUnavailable -What 'the Foundry usages' -Detail $usage.Detail
        return Complete-MhhFoundryResult -Result $result -Status $why.Severity -Code $why.Code -Message $why.Message -RegionChangeHelps $why.RegionChangeHelps -Warnings $warnings
    }
    if (-not $usage.Bucket) {
        $missingText = if ($skuInfo.UsageName) { "The usages list of the region has no readable counter '$($skuInfo.UsageName)' for SKU $Sku" } else { "The model catalog names no usage counter for SKU $Sku" }
        return Complete-MhhFoundryResult -Result $result -Status Unknown -Code QuotaBucketMissing -Warnings $warnings `
            -Message "$missingText, so the quota cannot be measured."
    }

    $limit = [long]$usage.Bucket.Limit
    $current = [long]$usage.Bucket.Current
    $usageHeadroom = $limit - $current
    $headroom = $usageHeadroom
    $confidence = 'High'
    $reported = Get-MhhFoundryReportedCapacity -SubscriptionId $subscription -Location $locationName -ModelFormat $ModelFormat -Model $Model -Version $Version -Sku $Sku
    if ($reported.Ok) {
        if ($reported.Available -ne $usageHeadroom) {
            $warnings.Add("HeadroomMismatch: the usages leave $usageHeadroom but modelCapacities reports $($reported.Available); the lower value is used.")
            $headroom = [math]::Min($usageHeadroom, $reported.Available)
            $confidence = 'Medium'
        }
    }
    else {
        $warnings.Add("ModelCapacitiesUnavailable: the cross-check could not be read ($($reported.Kind)); the verdict rests on the usages counter alone.")
        $confidence = 'Medium'
    }
    if ($Sku -match 'Provisioned') {
        $confidence = 'Low'
        $warnings.Add('Provisioned capacity is quota only: the physical availability of PTUs is not exposed, so a deployment can still be refused.')
    }

    $accountCounters = [ordered]@{}
    foreach ($kind in @($match.Kinds)) {
        $counter = Get-MhhUsageBucket -Buckets $usage.Buckets -Name "$kind.$($match.Offer.AccountSku).AccountCount"
        $summary = ConvertTo-MhhQuotaSummary -Bucket $counter
        $accountCounters[$kind] = $summary
        if ($summary -and $summary.Headroom -le 0) { $warnings.Add("AccountLimitReached: no more $kind accounts can be created in $locationName ($($summary.Current) of $($summary.Limit)); reuse an existing account.") }
    }
    $quota = [ordered]@{
        UsageName                 = $skuInfo.UsageName
        Limit                     = $limit
        Current                   = $current
        Headroom                  = $headroom
        HeadroomByUsages          = $usageHeadroom
        HeadroomByModelCapacities = if ($reported.Ok) { $reported.Available } else { $null }
        Scope                     = $scope
        SharedAcrossRegions       = ($scope -ne 'Regional')
        SharedAcrossModels        = ($Sku -match 'Provisioned')
        AccountCount              = $accountCounters
    }

    if ($limit -le 0) {
        return Complete-MhhFoundryResult -Result $result -Status Blocked -Code QuotaZero -RegionChangeHelps $regionHelps -Quota $quota -Confidence $confidence -Warnings $warnings `
            -Message "The subscription has no quota for $($skuInfo.UsageName) in $locationName (limit 0)."
    }
    if ($headroom -lt $needed) {
        $neededText = if ($needed -ne $Minimum) { "$needed (the smallest valid capacity of $Sku from $Minimum)" } else { "$needed" }
        return Complete-MhhFoundryResult -Result $result -Status Blocked -Code QuotaExhausted -RegionChangeHelps $regionHelps -Quota $quota -Confidence $confidence -Warnings $warnings `
            -Details ([ordered]@{ Required = $needed; Available = $headroom }) `
            -Message "$($skuInfo.UsageName) has $headroom capacity left ($current of $limit used) but at least $neededText is required."
    }

    $ceiling = [math]::Min($askMaximum, $headroom)
    $capacity = $floor + [long][math]::Floor(($ceiling - $floor) / $step) * $step
    if ($capacity -lt $Target) { $warnings.Add("CapacityBelowTarget: $capacity of the wanted $Target fits.") }
    return Complete-MhhFoundryResult -Result $result -Status Fits -Capacity $capacity -Quota $quota -Confidence $confidence -Warnings $warnings
}

Export-ModuleMember -Function 'Get-MhhGroupName'
Export-ModuleMember -Function 'Get-MhhDefaultLabGroup'
Export-ModuleMember -Function 'New-MhhStablePassword'
Export-ModuleMember -Function 'Get-MhhStableHash'
Export-ModuleMember -Function 'Get-MhhLabUser'
Export-ModuleMember -Function 'Update-MhhToken'
Export-ModuleMember -Function 'Invoke-MhhSynchronized'
Export-ModuleMember -Function 'Set-MhhManagedIdentityRoleMember'
Export-ModuleMember -Function 'Invoke-MhhTofuCommand'
Export-ModuleMember -Function 'Remove-MhhTofuWorkspace'
Export-ModuleMember -Function 'Invoke-MhhDeploymentWithRegionFallback'
Export-ModuleMember -Function 'Test-MhhDeploymentFailureRetryable'
Export-ModuleMember -Function 'Remove-MhhResourceGroup'
Export-ModuleMember -Function 'Get-MhhVmSizes'
Export-ModuleMember -Function 'Get-MhhFoundryModelCapacity'
