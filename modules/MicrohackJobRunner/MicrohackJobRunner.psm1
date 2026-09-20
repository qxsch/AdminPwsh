# MicrohackJobRunner.psm1 — shared cmdlets for job-runner scripts.
#
# Auto-loaded by pwsh on first call to any exported function (no Import-Module
# required in caller scripts) because the module lives on the default AllUsers
# PSModulePath (/usr/local/share/powershell/Modules/) inside the container.
#
# This also means cmdlets are available inside Start-Job script blocks — pwsh
# forwards PSModulePath to every child runspace. NOTE: local variables from
# the parent scope still need $using: or -ArgumentList to cross the boundary;
# only the module itself is auto-imported.

# ----------------------------------------------------------------
# [DEV COMPILER] EXPORTED JUST FOR LOCAL DEVELOPMENT TO AVOID EXCEPTIONS.
if ([string]::IsNullOrWhiteSpace($env:MHH_PASSWORD_SEED)) {
    Write-Warning '[dev] MHH_PASSWORD_SEED is not set. Autogenerating a random seed for this process.'
    $seedBytes = [byte[]]::new(32)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($seedBytes)
    $env:MHH_PASSWORD_SEED = [Convert]::ToBase64String($seedBytes)
}
# ----------------------------------------------------------------

$script:MhhLockRoot = '/tmp/mhh-locks'
$script:MhhHeldLocks = @{}

function Get-MhhLockOwner {
    # Best-effort holder description for logs. Internal.
    # The lock file itself is unreadable while held (FileShare.None denies even readers),
    # so the holder publishes its identity to a sidecar instead.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$OwnerPath)

    try {
        if ([System.IO.File]::Exists($OwnerPath)) {
            $text = [System.IO.File]::ReadAllText($OwnerPath).Trim()
            if (-not [string]::IsNullOrWhiteSpace($text)) { return $text }
        }
    }
    catch { }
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

    # The name becomes a path component, so '.' and '..' have to go even though the
    # ValidatePattern charset admits them.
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
            # Surface contention in the pod log; a silently blocked job looks hung.
            if ($stopwatch.Elapsed.TotalSeconds -ge $nextNoticeSeconds) {
                Write-Host "[lock] still waiting for '$key' after $([int]$stopwatch.Elapsed.TotalSeconds)s (held by $(Get-MhhLockOwner -OwnerPath $ownerPath))"
                $nextNoticeSeconds += 30
            }
            Start-Sleep -Milliseconds (Get-Random -Minimum 150 -Maximum 400)
        }
    }

    $script:MhhHeldLocks[$lockPath] = @{ Stream = $stream; Depth = 1 }
    try {
        try { [System.IO.File]::WriteAllText($ownerPath, "pid=$PID acquired=$([datetime]::UtcNow.ToString('o'))") } catch { }
        & $ScriptBlock
    }
    finally {
        $script:MhhHeldLocks.Remove($lockPath)
        $stream.Dispose()
    }

    # Outside the lock on purpose: everyone still queued behind us would pay for this.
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

        Any resource provider is accepted; invalid resource IDs are returned with a
        Skipped status. The caller must already be connected to Microsoft Graph with
        permissions to read service principals and manage directory roles.

    .PARAMETER ResourceId
        Azure resource IDs whose system-assigned managed identity should receive the
        roles. Accepts pipeline input.

    .PARAMETER Role
        Directory roles to grant. Only Directory Readers is currently supported.

    .PARAMETER TimeoutSeconds
        How long to wait for the container-wide lock. Range: 60-3600. Default: 900.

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
    }

    process {
        foreach ($currentResourceId in $ResourceId) {
            if (-not [string]::IsNullOrWhiteSpace($currentResourceId)) {
                $collected.Add($currentResourceId.Trim())
            }
        }
    }

    end {
        $resourceIds = @($collected | Select-Object -Unique)
        if ($resourceIds.Count -eq 0) {
            throw 'Set-MhhManagedIdentityRoleMember: no resource IDs supplied.'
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

        $supportedRoles = @{
            'directory readers' = @{ DisplayName = 'Directory Readers'; RoleTemplateId = '88d8e3e3-8f55-4a1e-953a-9b9898b8876b' }
            'directory reader'  = @{ DisplayName = 'Directory Readers'; RoleTemplateId = '88d8e3e3-8f55-4a1e-953a-9b9898b8876b' }
        }
        $requestedRoles = @{}
        foreach ($requestedRole in @($Role | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)) {
            $roleKey = $requestedRole.ToLowerInvariant()
            if (-not $supportedRoles.ContainsKey($roleKey)) {
                throw "Set-MhhManagedIdentityRoleMember: unsupported role '$requestedRole'. Only Directory Readers is supported."
            }
            $resolvedRole = $supportedRoles[$roleKey]
            $requestedRoles[$resolvedRole.RoleTemplateId] = $resolvedRole
        }
        if ($requestedRoles.Count -eq 0) {
            throw 'Set-MhhManagedIdentityRoleMember: no roles supplied.'
        }

        # [DEV COMPILER] Local operation that simulates the hosted runner's gated role assignment.
        $operation = {
            # [DEV COMPILER] No provider whitelist in local development: every provider is accepted.
            $resourceIdPattern = '^/subscriptions/(?<sub>[^/]+)/resourceGroups/(?<rg>[^/]+)/providers/(?<namespace>[^/]+)/(?<type>[^/]+)/(?<name>.+)$'
            $targets = [System.Collections.Generic.List[object]]::new()
            $results = [System.Collections.Generic.List[object]]::new()

            foreach ($currentResourceId in @($resourceIds | ForEach-Object { $_.Trim().TrimEnd('/') } | Select-Object -Unique)) {
                if ($currentResourceId -notmatch $resourceIdPattern) {
                    $results.Add([pscustomobject]@{
                            resourceId = $currentResourceId; principalId = $null; displayName = $null
                            role = $null; status = 'Skipped'
                        })
                    Write-Warning "Ignoring '$currentResourceId': not a subscription-scoped Azure resource ID."
                    continue
                }

                $provider = "$($Matches['namespace'])/$($Matches['type'])"
                $resourceName = $Matches['name']

                # The charset check also guards the OData $filter below against injection.
                if ($resourceName -match '/' -or $resourceName -notmatch '^[0-9a-zA-Z_.-]+$') {
                    $results.Add([pscustomobject]@{
                            resourceId = $currentResourceId; principalId = $null; displayName = $resourceName
                            role = $null; status = 'Skipped'
                        })
                    Write-Warning "Ignoring '$currentResourceId': resource name is not supported."
                    continue
                }

                $targets.Add([pscustomobject]@{
                        ResourceId  = $currentResourceId
                        Provider    = $provider
                        Name        = $resourceName
                        PrincipalId = $null
                    })
            }

            foreach ($target in $targets) {
                Write-Host "Resolving managed identity for '$($target.ResourceId)'..."
                try {
                    $candidates = @(Get-MgServicePrincipal `
                            -Filter "servicePrincipalType eq 'ManagedIdentity' and displayName eq '$($target.Name)'" `
                            -Property Id, DisplayName, AlternativeNames -All -ErrorAction Stop)
                    $matched = @($candidates | Where-Object {
                            @($_.AlternativeNames | Where-Object { $_.TrimEnd('/') -ieq $target.ResourceId }).Count -gt 0
                        })
                }
                catch {
                    Write-Warning "Failed to query Entra ID for '$($target.ResourceId)': $($_.Exception.Message)"
                    foreach ($resolvedRole in $requestedRoles.Values) {
                        $results.Add([pscustomobject]@{
                                resourceId = $target.ResourceId; principalId = $null; displayName = $target.Name
                                role = $resolvedRole.DisplayName; status = 'Failed'
                            })
                    }
                    continue
                }

                if ($matched.Count -ne 1) {
                    Write-Warning "Expected one managed identity for '$($target.ResourceId)', found $($matched.Count)."
                    foreach ($resolvedRole in $requestedRoles.Values) {
                        $results.Add([pscustomobject]@{
                                resourceId = $target.ResourceId; principalId = $null; displayName = $target.Name
                                role = $resolvedRole.DisplayName; status = 'Failed'
                            })
                    }
                    continue
                }

                $target.PrincipalId = $matched[0].Id
            }

            $resolvedTargets = @($targets | Where-Object { $_.PrincipalId })
            foreach ($resolvedRole in $requestedRoles.Values) {
                $directoryRole = Get-MgDirectoryRole -Filter "roleTemplateId eq '$($resolvedRole.RoleTemplateId)'" -ErrorAction Stop
                if (-not $directoryRole) {
                    $directoryRole = New-MgDirectoryRole -RoleTemplateId $resolvedRole.RoleTemplateId -ErrorAction Stop
                }

                $existingMemberIds = [System.Collections.Generic.HashSet[string]]::new(
                    [string[]]@(Get-MgDirectoryRoleMember -DirectoryRoleId $directoryRole.Id -All -ErrorAction Stop |
                        Select-Object -ExpandProperty Id),
                    [System.StringComparer]::OrdinalIgnoreCase)

                foreach ($target in $resolvedTargets) {
                    $status = 'Failed'
                    if ($existingMemberIds.Contains($target.PrincipalId)) {
                        $status = 'AlreadyAssigned'
                    }
                    else {
                        try {
                            New-MgDirectoryRoleMemberByRef -DirectoryRoleId $directoryRole.Id `
                                -OdataId "https://graph.microsoft.com/v1.0/directoryObjects/$($target.PrincipalId)" `
                                -ErrorAction Stop | Out-Null
                            $status = 'Assigned'
                            [void]$existingMemberIds.Add($target.PrincipalId)
                        }
                        catch {
                            if ($_.Exception.Message -match 'object references already exist') {
                                $status = 'AlreadyAssigned'
                            }
                            else {
                                Write-Warning "Failed to grant '$($resolvedRole.DisplayName)' to '$($target.Name)': $($_.Exception.Message)"
                            }
                        }
                    }

                    $results.Add([pscustomobject]@{
                            resourceId = $target.ResourceId; principalId = $target.PrincipalId
                            displayName = $target.Name; role = $resolvedRole.DisplayName; status = $status
                        })
                }
            }

            return @($results)
        }

        Invoke-MhhSynchronized -Name 'managed-identity-directory-roles' `
            -TimeoutSeconds $TimeoutSeconds -ScriptBlock $operation
    }
}

function New-MhhSecurePassword {
    <#
    .SYNOPSIS
        Generate a secure password.

    .DESCRIPTION
        Generates a password containing lowercase, uppercase, and numeric characters plus an
        exact number of safe special characters. Special characters are placed at unique random
        positions excluding the first and last characters.

    .PARAMETER Length
        Total password length. The default is 16.

    .PARAMETER SpecialCharacterCount
        Exact number of special characters to include. The default is 1.

    .PARAMETER AsSecureString
        Return the generated password as a SecureString instead of a plain string.

    .EXAMPLE
        New-MhhSecurePassword -Length 16 -SpecialCharacterCount 4

    .EXAMPLE
        New-MhhSecurePassword -AsSecureString
    #>
    [CmdletBinding()]
    [OutputType([string], [securestring])]
    param(
        [ValidateRange(12, 256)]
        [int]$Length = 16,

        [ValidateRange(1, 253)]
        [int]$SpecialCharacterCount = 1,

        [switch]$AsSecureString
    )

    if ($SpecialCharacterCount -gt $Length - 6) {
        throw 'SpecialCharacterCount must leave room for lowercase, uppercase, and numeric characters.'
    }

    $lowercaseCharacters = 'abcdefghijklmnopqrstuvwxyz'
    $uppercaseCharacters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'
    $numericCharacters = '123456789'
    $specialCharacters = '!@#%_-.:?'
    $alphaNumericCharacters = $lowercaseCharacters + $uppercaseCharacters + $numericCharacters
    $characters = [char[]]::new($Length)

    for ($index = 0; $index -lt $Length; $index++) {
        $characters[$index] = $alphaNumericCharacters[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($alphaNumericCharacters.Length)]
    }

    $specialIndexes = [System.Collections.Generic.HashSet[int]]::new()
    while ($specialIndexes.Count -lt $SpecialCharacterCount) {
        $index = [System.Security.Cryptography.RandomNumberGenerator]::GetInt32(1, $Length - 1)
        if ($specialIndexes.Add($index)) {
            $characters[$index] = $specialCharacters[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($specialCharacters.Length)]
        }
    }

    $requiredCharacterSets = @($lowercaseCharacters, $uppercaseCharacters, $numericCharacters)
    $requiredIndexes = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($characterSet in $requiredCharacterSets) {
        do {
            $index = [System.Security.Cryptography.RandomNumberGenerator]::GetInt32($Length)
        } while ($specialIndexes.Contains($index) -or -not $requiredIndexes.Add($index))
        $characters[$index] = $characterSet[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($characterSet.Length)]
    }

    $password = -join $characters
    if ($AsSecureString) {
        return ConvertTo-SecureString -String $password -AsPlainText -Force
    }

    return $password
}


function New-MhhStablePassword {
    <#
    .SYNOPSIS
        Derive a deterministic alphanumeric password for a lab scope.

    .DESCRIPTION
        The same scope always yields the same password, so an idempotent redeploy or a
        region-fallback retry that wipes and recreates the resource group keeps the
        credential already shown to the participant valid. Use New-MhhSecurePassword
        instead for anything that does not need to survive a redeploy.

        Output is [A-Za-z0-9] only and always includes lowercase, uppercase and numeric
        characters.

    .PARAMETER Purpose
        Distinguishes multiple passwords within one lab.

    .PARAMETER Length
        16 (default) to 128 characters.

    .PARAMETER SubscriptionId
        Scope. Defaults to $env:MHH_LAB_SUBSCRIPTION_ID.

    .PARAMETER ResourceGroupName
        Scope. Defaults to $env:MHH_LAB_RESOURCE_GROUP; empty for subscription-scoped labs.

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

    if ([string]::IsNullOrWhiteSpace($Secret)) { $Secret = $env:MHH_PASSWORD_SEED }
    if ([string]::IsNullOrWhiteSpace($Secret)) {
        throw "New-MhhStablePassword: MHH_PASSWORD_SEED environment variable is not set. Without it the password would be derivable from the subscription id and resource group, which every participant already knows. It is injected from the 'microhack-password-seed' Kubernetes secret; pass -Secret for local development."
    }

    # [DEV COMPILER] EXPORTED JUST FOR LOCAL DEVELOPMENT TO AVOID EXCEPTIONS.
    Write-Warning "Local Dev hashing active - This is not a production-safe password derivation."
    $message = $Purpose.ToLowerInvariant()
    if(-not [string]::IsNullOrWhiteSpace($SubscriptionId)) { $message += "$SubscriptionId" }
    if(-not [string]::IsNullOrWhiteSpace($ResourceGroupName)) { $message += "$ResourceGroupName" }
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

    $password = -join $chars
    if ($AsSecureString) {
        return ConvertTo-SecureString -String $password -AsPlainText -Force
    }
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
        Clients whose credentials would be refreshed by the hosted runner.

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

    Write-Verbose 'Thanks for invoking. You are running in local development so this is a no-op.'
    return @{
        Mode                 = 'LocalDevelopment'
        Rotated              = $false
        TokenLifetimeSeconds = $null
        RemainingSeconds     = $null
        Refreshed             = @()
        Skipped               = @($Target)
    }
}

function Invoke-MhhTofuCommand {
    <#
    .SYNOPSIS
        Invoke OpenTofu directly.

    .DESCRIPTION
        This local-development implementation forwards every supplied argument
        directly to the tofu executable without workspace or credential handling.

    .PARAMETER ArgumentList
        Arguments passed directly to tofu.

    .PARAMETER SubscriptionId
        Lab subscription identifier. Accepted for contract compatibility.

    .PARAMETER ResourceGroupName
        Optional lab resource group. Accepted for contract compatibility.

    .PARAMETER ModulePath
        Local module directory copied into /tmp/tofu before tofu runs. The
        destination is wiped before every copy. Defaults to the current directory.

    .PARAMETER Variable
        Variables forwarded to tofu as -var name=value arguments.

    .PARAMETER AuthMode
        Authentication mode. Accepted for contract compatibility.

    .PARAMETER TimeoutSeconds
        Timeout requested by the caller. Accepted by this direct local wrapper.

    .PARAMETER Clean
        Accepted for contract compatibility; local files are not removed.

    .PARAMETER IgnoreExitCode
        Return a failed result instead of throwing when tofu exits non-zero.

    .PARAMETER SkipCredentialRefresh
        Accepted for contract compatibility; local credentials are never refreshed.

    .OUTPUTS
        Hashtable with Success, ExitCode, WorkingDirectory, Output,
        DurationSeconds and TimedOut.

    .EXAMPLE
        Invoke-MhhTofuCommand -SubscriptionId $SubscriptionId -ModulePath $PSScriptRoot init -input=false
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromRemainingArguments)]
        [ValidateNotNullOrEmpty()]
        [string[]]$ArgumentList,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SubscriptionId,

        [string]$ResourceGroupName = '',

        [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
        [string]$ModulePath,

        [hashtable]$Variable = @{},

        [ValidateSet('Auto', 'WorkloadIdentity', 'Msi', 'AzureCli')]
        [string]$AuthMode = 'Auto',

        [ValidateRange(0, 86400)]
        [int]$TimeoutSeconds = 0,

        [switch]$Clean,
        [switch]$IgnoreExitCode,
        [switch]$SkipCredentialRefresh
    )
    # [DEV COMPILER] EXPORTED JUST FOR LOCAL DEVELOPMENT.

    $workingDirectory = (Get-Location).Path
    if ($ModulePath) {
        $sourceDirectory = (Resolve-Path -LiteralPath $ModulePath -ErrorAction Stop).Path
        $workingDirectory = [System.IO.Path]::GetFullPath('/tmp/tofu')
        if ($sourceDirectory -eq $workingDirectory) {
            throw 'Invoke-MhhTofuCommand: ModulePath cannot be /tmp/tofu because that directory is wiped before use.'
        }
        if (Test-Path -LiteralPath $workingDirectory) {
            Remove-Item -LiteralPath $workingDirectory -Recurse -Force -ErrorAction Stop
        }
        New-Item -ItemType Directory -Path $workingDirectory -Force -ErrorAction Stop | Out-Null
        Get-ChildItem -LiteralPath $sourceDirectory -Force | Copy-Item -Destination $workingDirectory -Recurse -Force -ErrorAction Stop
    }
    $tofuArguments = [System.Collections.Generic.List[string]]::new()
    foreach ($argument in $ArgumentList) { $tofuArguments.Add($argument) }
    foreach ($name in @($Variable.Keys | Sort-Object)) {
        $tofuArguments.Add('-var')
        $tofuArguments.Add("$name=$($Variable[$name])")
    }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $outputLines = @()
    Push-Location -LiteralPath $workingDirectory
    try {
        $outputLines = @(& tofu @tofuArguments 2>&1 | ForEach-Object { [string]$_ })
        $exitCode = $LASTEXITCODE
    }
    finally {
        Pop-Location
        $stopwatch.Stop()
    }

    $result = @{
        Success          = ($exitCode -eq 0)
        ExitCode         = $exitCode
        WorkingDirectory = $workingDirectory
        Output           = $outputLines -join [Environment]::NewLine
        DurationSeconds  = [int][Math]::Ceiling($stopwatch.Elapsed.TotalSeconds)
        TimedOut         = $false
    }
    if (-not $result.Success -and -not $IgnoreExitCode) {
        throw "OpenTofu exited with code $exitCode`: $($result.Output)"
    }
    return $result
}

function Remove-MhhTofuWorkspace {
    <#
    .SYNOPSIS
        Remove the local OpenTofu workspace.

    .DESCRIPTION
        Removes /tmp/tofu when it exists. The local Azure CLI context is not
        modified, even when IncludeAzCliContext is supplied.

    .PARAMETER SubscriptionId
        Lab subscription identifier.

    .PARAMETER ResourceGroupName
        Optional lab resource group name.

    .PARAMETER IncludeAzCliContext
        Accepted for contract compatibility; no local Azure CLI files are removed.

    .OUTPUTS
        Hashtable with WorkspacePath, Removed, AzCliConfigPath, AzCliRemoved and Errors.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string]$SubscriptionId,

        [Parameter(Position = 1)]
        [string]$ResourceGroupName = '',

        [switch]$IncludeAzCliContext
    )
    # [DEV COMPILER] EXPORTED JUST FOR LOCAL DEVELOPMENT.

    $workspacePath = [System.IO.Path]::GetFullPath('/tmp/tofu')
    $removed = $false
    $errors = [System.Collections.Generic.List[string]]::new()
    if (Test-Path -LiteralPath $workspacePath) {
        try {
            Remove-Item -LiteralPath $workspacePath -Recurse -Force -ErrorAction Stop
            $removed = $true
        }
        catch {
            $errors.Add($_.Exception.Message)
        }
    }
    return @{
        WorkspacePath   = $workspacePath
        Removed         = $removed
        AzCliConfigPath = $null
        AzCliRemoved    = $false
        Errors          = @($errors)
    }
}

#endregion

function ConvertTo-MhhUtcDateTime {
    <#
    .SYNOPSIS
        Parse an ISO 8601 datetime string into a Kind=Utc [DateTime], or return $null.

    .DESCRIPTION
        Job-runner scripts receive hackathon dates from the API as ISO 8601 strings (e.g.
        "2026-06-01T07:00:00Z"). PowerShell's implicit [datetime] parameter coercion produces
        Kind=Local on Linux containers, which would silently shift values if the container TZ
        ever drifts from UTC. This cmdlet bypasses that path:

        - Uses [DateTimeOffset]::Parse with InvariantCulture so locale never matters.
        - AssumeUniversal: missing offset is treated as UTC (consistent with the API contract).
        - AdjustToUniversal: any offset is normalized to UTC before stripping.

        Returns $null for empty/whitespace input so callers can apply their own default
        (e.g. (Get-Date).ToUniversalTime()).

    .PARAMETER Value
        The ISO 8601 string to parse. $null / '' / whitespace return $null.

    .EXAMPLE
        ConvertTo-MhhUtcDateTime '2026-06-01T07:00:00Z'
        # Kind=Utc, instant = 2026-06-01 07:00:00 UTC

    .EXAMPLE
        ConvertTo-MhhUtcDateTime '2026-06-01T09:00:00+02:00'
        # Kind=Utc, instant = 2026-06-01 07:00:00 UTC (offset stripped)
    #>
    [CmdletBinding()]
    [OutputType([Nullable[datetime]])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }

    try {
        $dto = [System.DateTimeOffset]::Parse(
            $Value,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal -bor
            [System.Globalization.DateTimeStyles]::AdjustToUniversal
        )
        return $dto.UtcDateTime
    }
    catch {
        throw "Failed to parse '$Value' as an ISO 8601 datetime: $($_.Exception.Message)"
    }
}

function Test-MhhDeploymentFailureRetryable {
    <#
    .SYNOPSIS
        Classify a deployment failure as fatal, retryable across regions, or
        transient (same-region retry).

    .DESCRIPTION
        Pure classifier used by Invoke-MhhDeploymentWithRegionFallback. Inspects
        the supplied ErrorRecord (and, if the outer code is an opaque wrapper,
        drills into Get-AzResourceGroupDeploymentOperation) for ARM error codes,
        then maps them to one of:

        - Fatal           Do not retry anywhere (template bug, RBAC, policy,
                          globally-unique name collision, …).
        - RetryNextRegion Capacity / quota / region-unavailable / RP gap — try
                          the next region.
        - SameRegionRetry Transient throttling / timeout / 5xx — bounded retry
                          inside the same region first, then rotate.

        Decision precedence:
            1. ANY code in deny-list           → Fatal (one bad code taints all)
            2. else ANY code in retry-list     → RetryNextRegion
            3. else ANY code in transient-list → SameRegionRetry
            4. else                            → Unknown
                                                  • Fatal by default (safer)
                                                  • Retryable if -AssumeRetryableOnUnknown

    .PARAMETER ErrorRecord
        The terminating error caught from New-AzResourceGroupDeployment.

    .PARAMETER ResourceGroupName
        Required for drill-in when the outer exception is an opaque wrapper
        (DeploymentFailed / InvalidTemplateDeployment).

    .PARAMETER DeploymentName
        Required for drill-in.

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
                                           'UnknownAssumedFatal' | 'UnknownAssumedRetryable'
            MatchedCode        [string]    the ARM code that drove the decision
            Reason             [string]    surface error message
            AllCodes           [string[]]  every code discovered (for diagnostics)
            RetryAfterSeconds  [int]       suggested backoff for transient retries
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord,

        [string]$ResourceGroupName,
        [string]$DeploymentName,
        [switch]$AssumeRetryableOnUnknown
    )

    # ── Classification tables ─────────────────────────────────────────────
    $retryNextRegion = @(
        'SkuNotAvailable', 'AllocationFailed', 'ZonalAllocationFailed',
        'OverconstrainedAllocationRequest', 'ZoneNotAvailable',
        'LocationNotAvailableForResourceType', 'NoRegisteredProviderFound',
        'RegionDoesNotAllowProvisioning', 'ResourceProviderUnavailable',
        'QuotaExceeded', 'SubscriptionNotRegistered',
        'NotAvailableForSubscription'
    )
    $sameRegionTransient = @(
        'TooManyRequests', 'OperationTimedOut', 'ServiceUnavailable',
        'RetryableError', 'InternalServerError', 'GatewayTimeout',
        # Cascade artefacts: when a primary resource fails inside a deployment,
        # ARM emits ResourceNotFound / NotFound for every dependent resource
        # that referenced it. Those are symptoms, not root causes, so retry
        # rather than aborting on the false signal.
        'ResourceNotFound', 'NotFound', 'ParentResourceNotFound'
    )
    $denyFatal = @(
        'InvalidTemplate', 'InvalidTemplateVariable',
        'InvalidTemplateFunctionExpression', 'PreflightValidationCheckFailed',
        'InvalidParameter', 'MissingRequiredParameter', 'InvalidParameterValue',
        'InvalidRequestPropertyValue', 'InvalidRequestContent',
        'Unauthorized', 'Forbidden', 'AuthorizationFailed',
        'RequestDisallowedByPolicy', 'StorageAccountAlreadyTaken',
        'ResourceNameInvalid', 'DeploymentNameInvalid', 'LinkedAuthorizationFailed',
        'AccountNameInvalid'
    )
    # Codes that are wrappers — when seen alone, drill in / pattern-match further
    $opaqueWrappers = @('DeploymentFailed', 'InvalidTemplateDeployment')

    $ex      = $ErrorRecord.Exception
    $codes   = [System.Collections.Generic.List[string]]::new()
    $blobs   = [System.Collections.Generic.List[string]]::new()

    # ── Source A: ErrorRecord text ────────────────────────────────────────
    if ($ex.Message)                                  { $blobs.Add([string]$ex.Message) }
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        $blobs.Add([string]$ErrorRecord.ErrorDetails.Message)
    }
    if ($ex.InnerException -and $ex.InnerException.Message) {
        $blobs.Add([string]$ex.InnerException.Message)
    }

    # ── Source B: Structured props (forward-compat with CloudException) ───
    foreach ($propName in @('ErrorCode', 'Code')) {
        $p = $ex.PSObject.Properties[$propName]
        if ($p -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) {
            $codes.Add([string]$p.Value)
        }
    }
    if ($ex.PSObject.Properties['Body'] -and $ex.Body) {
        try { $blobs.Add(($ex.Body | ConvertTo-Json -Depth 10 -Compress)) } catch { }
    }

    # ── Source C: Drill into deployment operations ────────────────────────
    # StatusMessage is usually a plain string with embedded human-readable text,
    # NOT a structured object. We capture it as text and extract codes via regex.
    if ($ResourceGroupName -and $DeploymentName) {
        try {
            $ops = Get-AzResourceGroupDeploymentOperation `
                -ResourceGroupName $ResourceGroupName `
                -DeploymentName    $DeploymentName `
                -ErrorAction Stop
            foreach ($op in $ops) {
                if ($op.ProvisioningState -ne 'Failed') { continue }
                if ($op.StatusCode) { $blobs.Add("StatusCode=$($op.StatusCode)") }
                $sm = $op.StatusMessage
                if ($null -eq $sm) { continue }
                if ($sm -is [string]) {
                    $blobs.Add($sm)
                } else {
                    try { $blobs.Add(($sm | ConvertTo-Json -Depth 10 -Compress)) } catch { $blobs.Add([string]$sm) }
                }
            }
        } catch {
            # Drill failed (deployment never registered, throttled, RBAC, etc.)
        }
    }

    $joined = ($blobs -join "`n")

    # ── Extract codes via regex patterns ──────────────────────────────────
    # Patterns seen in the wild:
    #   • "(Code:InvalidRequestPropertyValue)"           — operation StatusMessage suffix
    #   • "Code=InvalidTemplateDeployment"               — exception message prefix
    #   • '"code":"SkuNotAvailable"'                     — JSON-shaped error bodies
    #   • '"errorCode":"AllocationFailed"'               — alternative JSON shape
    foreach ($pattern in @(
        '\(Code:([A-Za-z][A-Za-z0-9]+)\)',
        '\bCode=([A-Za-z][A-Za-z0-9]+)',
        '"code"\s*:\s*"([A-Za-z][A-Za-z0-9]+)"',
        '"errorCode"\s*:\s*"([A-Za-z][A-Za-z0-9]+)"'
    )) {
        foreach ($m in [regex]::Matches($joined, $pattern)) {
            $codes.Add($m.Groups[1].Value)
        }
    }

    # ── Heuristic free-text patterns (only used to enrich) ────────────────
    # Many ARM errors surface as opaque "InvalidTemplateDeployment" wrappers or
    # raw BadRequest strings with no explicit (Code:XYZ) marker. These patterns
    # recover the real classification from human-readable text.
    #
    # Regional overrides: if the message clearly indicates a region-specific
    # constraint (SKU not in this region, capacity in this region, etc.) we
    # treat the failure as retryable even when ARM also surfaces a generic
    # InvalidParameter/InvalidParameterValue code (which would otherwise be
    # deny-listed as Fatal). The override is recorded so we can suppress
    # conflicting deny-list codes below.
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
        @{ Pattern = '(?i)the requested size for resource.*not available';       Code = 'SkuNotAvailable'; Override = $true }
    )
    foreach ($h in $heuristics) {
        if ($joined -match $h.Pattern) {
            $codes.Add($h.Code)
            if ($h.Override) { $regionalOverride = $true }
        }
    }

    # Remove the opaque wrappers if we discovered something more specific
    $codesArray = @($codes | Where-Object { $_ } | Select-Object -Unique)
    $hasSpecific = $codesArray | Where-Object { $opaqueWrappers -notcontains $_ }
    if ($hasSpecific) {
        $codesArray = @($hasSpecific)
    }

    # Regional override: a heuristic clearly identified this as a region-specific
    # failure, so suppress any generic InvalidParameter / InvalidParameterValue
    # codes that ARM also emitted — those would otherwise win the deny-list scan
    # and turn a retryable regional miss into a fatal abort.
    if ($regionalOverride) {
        $suppressed = @('InvalidParameter', 'InvalidParameterValue')
        $codesArray = @($codesArray | Where-Object { $suppressed -notcontains $_ })
    }

    # ── Decision: deny wins → retry → transient → unknown ─────────────────
    $reasonText = if ($ex.Message) { $ex.Message } else { 'Unknown failure' }
    if ($reasonText.Length -gt 500) { $reasonText = $reasonText.Substring(0, 500) + '…' }

    $result = @{
        IsRetryable        = $false
        SameRegionRetry    = $false
        Classification     = 'Unknown'
        MatchedCode        = $null
        Reason             = $reasonText
        AllCodes           = $codesArray
        RetryAfterSeconds  = 30
    }

    foreach ($c in $codesArray) {
        if ($denyFatal -contains $c) {
            $result.Classification = 'Fatal'
            $result.MatchedCode    = $c
            return $result
        }
    }
    foreach ($c in $codesArray) {
        if ($retryNextRegion -contains $c) {
            $result.IsRetryable     = $true
            $result.SameRegionRetry = $false
            $result.Classification  = switch -Regex ($c) {
                '^(SkuNotAvailable|AllocationFailed|ZonalAllocationFailed|OverconstrainedAllocationRequest|ZoneNotAvailable|NotAvailableForSubscription)$' { 'CapacityShortage' }
                '^QuotaExceeded$' { 'QuotaExceeded' }
                '^(LocationNotAvailableForResourceType|NoRegisteredProviderFound|RegionDoesNotAllowProvisioning|SubscriptionNotRegistered)$' { 'RegionUnsupported' }
                '^ResourceProviderUnavailable$' { 'ResourceProviderUnavailable' }
                default { 'RegionalFailure' }
            }
            $result.MatchedCode     = $c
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

    if ($AssumeRetryableOnUnknown.IsPresent) {
        $result.IsRetryable    = $true
        $result.Classification = 'UnknownAssumedRetryable'
    } else {
        $result.IsRetryable    = $false
        $result.Classification = 'UnknownAssumedFatal'
    }
    return $result
}

function Invoke-MhhDeploymentWithRegionFallback {
    <#
    .SYNOPSIS
        Run an RG-scoped ARM/Bicep deployment with automatic regional failover
        on capacity / quota / region-unavailable errors.

    .DESCRIPTION
        Wraps New-AzResourceGroupDeployment with a fallback loop across the
        supplied PreferredLocations. On EACH attempt the helper:

        1. Force-deletes any existing resource group of the same name
           (synchronous REST DELETE with forceDeletionTypes for fast VM/VMSS
           teardown, falling back to Remove-AzResourceGroup; polls until gone).
        2. Creates a fresh, empty RG in the current attempt's region.
        3. Re-grants Owner on the RG to every $RgOwnerEntraObjectIds entry.
        4. Optionally invokes $PreDeployHook with the location as positional arg
           (typical use: register resource providers in the target region).
        5. Calls New-AzResourceGroupDeployment with the provided template.

        On failure, Test-MhhDeploymentFailureRetryable classifies the error:
            • Fatal           → rethrow original error immediately
            • RetryNextRegion → rotate to next region
            • SameRegionRetry → bounded retry in same region first, then rotate

        ALWAYS wipes & recreates the RG between attempts — no in-place retry.
        Caller templates must be self-contained (no implicit dependency on
        pre-existing resources inside the RG).

        Requires an active Az subscription context — call
        Set-AzContext -SubscriptionId <id> -Scope Process before invocation.

    .PARAMETER PreferredLocations
        Priority-ordered list of Azure regions. Deduplicated and lowercased.

    .PARAMETER ResourceGroupName
        Resource group name. The helper owns the full lifecycle.

    .PARAMETER RgOwnerEntraObjectIds
        Entra object IDs that receive RG-scoped Owner role after each recreate.

    .PARAMETER TemplateFile
        Path to the ARM/Bicep template file. Must exist.

    .PARAMETER TemplateParameterObject
        Hashtable of template parameters. Mutually exclusive with TemplateParameterFile.

    .PARAMETER TemplateParameterFile
        Path to a parameter file. Mutually exclusive with TemplateParameterObject.

    .PARAMETER DeploymentNamePrefix
        Prefix for the ARM deployment name. Final name is
        "{prefix}-{location}-{utcTs}-{retry}", truncated to 64 chars.

    .PARAMETER MaxAttempts
        Hard cap on attempts. 0 (default) = PreferredLocations.Count.

    .PARAMETER CleanupTimeoutSeconds
        Per-attempt poll timeout for "RG deleted?" (default 600).

    .PARAMETER SameRegionRetryBudget
        Extra retries inside the same region for transient throttling / 5xx
        / OperationTimedOut codes. Default 1 (so up to 2 tries per region on
        transient codes before rotating).

    .PARAMETER Tag
        Tags applied to the RG on creation. Caller keys win over the helper's
        automatic 'microhack-*' tags.

    .PARAMETER PreDeployHook
        Scriptblock invoked after RG create, before deployment. Receives the
        chosen location as a single positional argument. Exceptions are
        logged but do not abort the attempt.

    .PARAMETER AssumeRetryableOnUnknown
        When set, unknown ARM codes are treated as retryable. Default: fatal.

    .OUTPUTS
        Hashtable on success:
            Success            $true
            LocationUsed       region where deployment succeeded
            DeploymentName     ARM deployment name
            DeploymentResult   raw PSResourceGroupDeployment object
            Outputs            hashtable of output values (name → value)
            Attempts           per-attempt diagnostic records

        Throws on failure:
            • Original ErrorRecord                — when classified Fatal
            • "RegionFallbackExhausted: …"        — all regions failed retryably
            • "RegionFallbackCleanupTimeout: …"   — RG delete poll timed out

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

        [switch]$AssumeRetryableOnUnknown
    )

    # ── Validate inputs / context ─────────────────────────────────────────
    if ($TemplateParameterObject -and $TemplateParameterFile) {
        throw "Invoke-MhhDeploymentWithRegionFallback: specify -TemplateParameterObject OR -TemplateParameterFile, not both."
    }
    $ctx = Get-AzContext -ErrorAction SilentlyContinue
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
    $maxAttemptsEffective = if ($MaxAttempts -le 0) { $locations.Count } else { [Math]::Min($MaxAttempts, $locations.Count) }

    Write-Host "[fallback] RG='$ResourceGroupName' sub=$subscriptionId regions=[$($locations -join ',')] max=$maxAttemptsEffective" -ForegroundColor Cyan

    # ── Local helpers ─────────────────────────────────────────────────────
    function Set-RgOwners {
        param([string]$Name, [string[]]$ObjectIds, [string]$SubId)
        if (-not $ObjectIds -or $ObjectIds.Count -eq 0) { return }
        $scope = "/subscriptions/$SubId/resourceGroups/$Name"
        foreach ($oid in $ObjectIds) {
            if ([string]::IsNullOrWhiteSpace($oid)) { continue }
            $existing = Get-AzRoleAssignment -ObjectId $oid -Scope $scope `
                            -RoleDefinitionName 'Owner' -ErrorAction SilentlyContinue
            if ($existing) { continue }
            try {
                New-AzRoleAssignment -ObjectId $oid -RoleDefinitionName 'Owner' `
                    -Scope $scope -ErrorAction Stop | Out-Null
                Write-Host "  [fallback] Granted Owner to $oid on RG '$Name'." -ForegroundColor DarkYellow
            } catch {
                if ($_.Exception.Message -match 'already\s+exist|RoleAssignmentExists|Conflict') {
                    continue  # benign race
                }
                throw
            }
        }
    }

    # ── Build base deployment splat ───────────────────────────────────────
    $baseSplat = @{
        ResourceGroupName = $ResourceGroupName
        TemplateFile      = $TemplateFile
        Mode              = 'Incremental'
        ErrorAction       = 'Stop'
    }
    if ($TemplateParameterObject) { $baseSplat['TemplateParameterObject'] = $TemplateParameterObject }
    if ($TemplateParameterFile)   { $baseSplat['TemplateParameterFile']   = $TemplateParameterFile }

    # ── Fallback loop ─────────────────────────────────────────────────────
    $attempts  = [System.Collections.Generic.List[hashtable]]::new()
    $stopwatch = [System.Diagnostics.Stopwatch]::new()

    for ($i = 0; $i -lt $maxAttemptsEffective; $i++) {
        $location  = $locations[$i]
        $attemptNo = $i + 1
        Write-Host "[fallback] === Attempt $attemptNo/$maxAttemptsEffective in '$location' ===" -ForegroundColor Cyan

        # [a] Wipe + create empty RG, then re-grant owners
        try {
            # Full hard teardown: drains vaults, force-deletes LA workspaces, deletes
            # the RG, and purges soft-deleted names so this attempt's retry (or the
            # next region) can redeploy the SAME template with the SAME names.
            $teardown = Remove-MhhResourceGroup `
                -ResourceGroupName     $ResourceGroupName `
                -SubscriptionId        $subscriptionId `
                -CleanupTimeoutSeconds $CleanupTimeoutSeconds
            if ($teardown.VaultsDrained -or $teardown.WorkspacesPurged -or $teardown.SoftDeletedPurged) {
                Write-Host ("  [fallback] Teardown released names: vaults={0} workspaces={1} softDeleted={2}" -f `
                        $teardown.VaultsDrained, $teardown.WorkspacesPurged, $teardown.SoftDeletedPurged) -ForegroundColor DarkYellow
            }
            # Teardown is best-effort and never throws on individual drain/purge
            # failures — but a failed purge can leave a soft-deleted name reserved and
            # collide with this template's redeploy. Surface those so the retry is not
            # flying blind (they do not abort the attempt).
            if (-not $teardown.ManifestCaptured) {
                Write-Warning "  [fallback] Could not enumerate RG '$ResourceGroupName' before delete — soft-deleted names may not have been purged and could collide on redeploy."
            }
            if ($teardown.Errors -and $teardown.Errors.Count -gt 0) {
                Write-Warning "  [fallback] Teardown of '$ResourceGroupName' reported $($teardown.Errors.Count) non-fatal error(s):"
                foreach ($te in $teardown.Errors) { Write-Warning "    - $te" }
            }

            $tagsForCreate = if ($Tag) { $Tag.Clone() } else { @{} }
            $tagsForCreate['microhack-deployed-by']    = 'Invoke-MhhDeploymentWithRegionFallback'
            $tagsForCreate['microhack-attempt-region'] = $location
            $tagsForCreate['microhack-attempt-number'] = "$attemptNo"

            Write-Host "  [fallback] Creating empty RG '$ResourceGroupName' in '$location'." -ForegroundColor DarkYellow
            New-AzResourceGroup -Name $ResourceGroupName -Location $location -Tag $tagsForCreate -Force -ErrorAction Stop | Out-Null

            Set-RgOwners -Name $ResourceGroupName -ObjectIds $RgOwnerEntraObjectIds -SubId $subscriptionId
        } catch {
            $msg = $_.Exception.Message
            $attempts.Add(@{
                AttemptNo       = $attemptNo
                Location        = $location
                Outcome         = 'SetupFailed'
                Classification  = 'SetupError'
                MatchedCode     = $null
                Reason          = $msg
                DurationSeconds = 0
                DeploymentName  = $null
                SameRegionRetry = $false
            })
            Write-Warning "[fallback] Setup failed in '$location': $msg"
            if ($attemptNo -ge $maxAttemptsEffective) {
                throw "RegionFallbackExhausted: setup failed in last region '$location' for RG '$ResourceGroupName'. Last error: $msg"
            }
            continue
        }

        # [b] Pre-deploy hook (best-effort)
        if ($PreDeployHook) {
            try {
                Write-Host "  [fallback] Running PreDeployHook for '$location'." -ForegroundColor DarkYellow
                & $PreDeployHook $location | Out-Null
            } catch {
                Write-Warning "  [fallback] PreDeployHook threw (continuing): $($_.Exception.Message)"
            }
        }

        # [c] Deploy with bounded same-region retry budget for transient codes
        $sameRegionTries = 0
        $rotateRegion    = $false

        while (-not $rotateRegion) {
            $tsPart  = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
            $depName = "$DeploymentNamePrefix-$location-$tsPart-$sameRegionTries"
            if ($depName.Length -gt 64) { $depName = $depName.Substring(0, 64) }

            $splat         = $baseSplat.Clone()
            $splat['Name'] = $depName

            Write-Host "  [fallback] Submitting deployment '$depName' ..." -ForegroundColor DarkYellow
            $stopwatch.Restart()
            try {
                $deployment = New-AzResourceGroupDeployment @splat
                $stopwatch.Stop()

                if ($deployment.ProvisioningState -ne 'Succeeded') {
                    throw "Deployment '$depName' completed with state '$($deployment.ProvisioningState)'."
                }

                $attempts.Add(@{
                    AttemptNo       = $attemptNo
                    Location        = $location
                    Outcome         = 'Success'
                    Classification  = $null
                    MatchedCode     = $null
                    Reason          = $null
                    DurationSeconds = [int]$stopwatch.Elapsed.TotalSeconds
                    DeploymentName  = $depName
                    SameRegionRetry = ($sameRegionTries -gt 0)
                })
                Write-Host "[fallback] SUCCESS in '$location' after $attemptNo region attempt(s), $($sameRegionTries + 1) try(s) in this region." -ForegroundColor Green

                # Flatten outputs for caller convenience
                $outputs = @{}
                if ($deployment.Outputs) {
                    foreach ($k in $deployment.Outputs.Keys) {
                        $outputs[$k] = $deployment.Outputs[$k].Value
                    }
                }

                return @{
                    Success          = $true
                    LocationUsed     = $location
                    DeploymentName   = $depName
                    DeploymentResult = $deployment
                    Outputs          = $outputs
                    Attempts         = @($attempts)
                }
            }
            catch {
                $stopwatch.Stop()
                $verdict = Test-MhhDeploymentFailureRetryable `
                    -ErrorRecord       $_ `
                    -ResourceGroupName $ResourceGroupName `
                    -DeploymentName    $depName `
                    -AssumeRetryableOnUnknown:$AssumeRetryableOnUnknown.IsPresent

                $attempts.Add(@{
                    AttemptNo       = $attemptNo
                    Location        = $location
                    Outcome         = if ($verdict.IsRetryable) { 'RetryableFailure' } else { 'FatalFailure' }
                    Classification  = $verdict.Classification
                    MatchedCode     = $verdict.MatchedCode
                    Reason          = $verdict.Reason
                    DurationSeconds = [int]$stopwatch.Elapsed.TotalSeconds
                    DeploymentName  = $depName
                    SameRegionRetry = [bool]$verdict.SameRegionRetry
                })
                Write-Warning ("[fallback] Attempt {0} in '{1}' failed: classification={2}, code={3}, codes=[{4}]" -f `
                    $attemptNo, $location, $verdict.Classification, $verdict.MatchedCode, ($verdict.AllCodes -join ','))

                if (-not $verdict.IsRetryable) {
                    Write-Host "[fallback] Failure classified FATAL — aborting, will NOT try other regions." -ForegroundColor Red
                    foreach ($a in $attempts) {
                        Write-Host ("  - #{0} '{1}' → {2} [{3}] {4}" -f `
                            $a.AttemptNo, $a.Location, $a.Outcome, $a.Classification, $a.MatchedCode) -ForegroundColor Red
                    }
                    try { $_.Exception.Data['MhhAttempts'] = @($attempts) } catch { }
                    throw   # rethrow original ErrorRecord
                }

                if ($verdict.SameRegionRetry -and $sameRegionTries -lt $SameRegionRetryBudget) {
                    $sameRegionTries++
                    $sleepSec = [Math]::Max(15, [int]$verdict.RetryAfterSeconds)
                    Write-Host "  [fallback] Transient — same-region retry $sameRegionTries/$SameRegionRetryBudget after ${sleepSec}s." -ForegroundColor DarkYellow
                    Start-Sleep -Seconds $sleepSec
                    continue
                }

                $rotateRegion = $true   # fall through to next region (RG wiped at top of next iteration)
            }
        } # inner while

        if ($attemptNo -ge $maxAttemptsEffective) {
            $summary = ($attempts | ForEach-Object {
                "  - #$($_.AttemptNo) '$($_.Location)' → $($_.Outcome) [$($_.Classification)] $($_.MatchedCode) ($($_.DurationSeconds)s)"
            }) -join "`n"
            $exhausted = [System.InvalidOperationException]::new(
                "RegionFallbackExhausted: deployment failed in all $maxAttemptsEffective region(s) for RG '$ResourceGroupName':`n$summary")
            $exhausted.Data['MhhAttempts'] = @($attempts)
            throw $exhausted
        }
    }
}

function Initialize-MhhLabUserCache {
    <#
    .SYNOPSIS
        Seed the $global:allMhhLabUsers cache from a pre-resolved roster so
        Get-MhhLabUser serves hits without calling Graph.

    .DESCRIPTION
        Called by deploy-lab-environment.ps1 inside each Start-Job child, before
        invoking the content deploy-lab.ps1, to populate the runspace-global
        lab-user cache from the roster the parent already resolved once. Accepts
        either (deserialized) objects via -User or a JSON string via -Json; each
        record is expected to expose Id / UserPrincipalName / ShortName. Records
        without an Id are skipped.

        The cache lives in the runspace global scope, so it is shared between this
        seeding call, Get-MhhLabUser, and the content deploy-lab.ps1 invoked via
        '&' in the same job process. By default the cache is replaced; use -Merge
        to add to an existing one.

    .PARAMETER User
        One or more objects exposing Id, UserPrincipalName, ShortName.

    .PARAMETER Json
        JSON array form of the same records (e.g. the parent's
        $users | ConvertTo-Json). Ignored when -User is supplied.

    .PARAMETER Merge
        Add to the existing cache instead of replacing it.

    .OUTPUTS
        [int] number of entries in the cache after seeding.

    .EXAMPLE
        Initialize-MhhLabUserCache -Json $labUsersJson | Out-Null
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(ValueFromPipeline)]
        [AllowNull()]
        [object[]]$User,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$Json,

        [switch]$Merge
    )

    begin {
        if (-not $Merge -or $null -eq $global:allMhhLabUsers) {
            $global:allMhhLabUsers = @{}
        }
        $collected = [System.Collections.Generic.List[object]]::new()
    }
    process {
        if ($User) { foreach ($u in $User) { if ($u) { $collected.Add($u) } } }
    }
    end {
        if ($collected.Count -eq 0 -and -not [string]::IsNullOrWhiteSpace($Json)) {
            try { $collected.AddRange([object[]]@($Json | ConvertFrom-Json)) }
            catch { throw "Initialize-MhhLabUserCache: -Json is not valid JSON: $($_.Exception.Message)" }
        }
        foreach ($u in $collected) {
            if (-not $u) { continue }
            $id = [string]$u.Id
            if ([string]::IsNullOrWhiteSpace($id)) { continue }
            $global:allMhhLabUsers[$id] = [PSCustomObject]@{
                Id                = $id
                UserPrincipalName = [string]$u.UserPrincipalName
                ShortName         = [string]$u.ShortName
            }
        }
        return $global:allMhhLabUsers.Count
    }
}

function Get-MhhLabUser {
    <#
    .SYNOPSIS
        Resolve an Entra object id to a lab-user record, served from a
        process-global cache and falling back to Get-AzADUser on a miss.

    .DESCRIPTION
        Lab content scripts (deploy-lab.ps1) receive only Entra object ids via
        -AllowedEntraUserIds. Resolving each id with Get-AzADUser inside every
        content script is slow and hammers Graph. This cmdlet centralises that:

        - First checks the $global:allMhhLabUsers hashtable (object id -> record).
          deploy-lab-environment.ps1 resolves the whole roster once and seeds this
          hashtable into each Start-Job child (via Initialize-MhhLabUserCache), so
          hits cost nothing.
        - On a miss it calls Get-AzADUser -ObjectId, builds the record, stores it
          in the cache (write-through), and returns it. So even an unseeded run
          (local dev, a one-off) resolves correctly, just without the cache benefit.

        The cache lives in the runspace global scope, so the record seeded by the
        Start-Job wrapper is visible to the content deploy-lab.ps1 invoked via '&'
        in the same job process.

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

    begin {
        if ($null -eq $global:allMhhLabUsers) { $global:allMhhLabUsers = @{} }
    }
    process {
        foreach ($oid in $UserId) {
            $key = [string]$oid
            if ($global:allMhhLabUsers.ContainsKey($key)) {
                $global:allMhhLabUsers[$key]
                continue
            }
            $adUser    = Get-AzADUser -ObjectId $key -ErrorAction Stop
            $shortName = ($adUser.UserPrincipalName -split '@')[0].ToLower()
            $record    = [PSCustomObject]@{
                Id                = $key
                UserPrincipalName = $adUser.UserPrincipalName
                ShortName         = $shortName
            }
            $global:allMhhLabUsers[$key] = $record
            $record
        }
    }
}

#region Resource-group hard teardown + soft-delete purge
#
# Layered design (mirrors cleanup-subscription.ps1, but RG-scoped):
#
#   Layer 0  Get-MhhResourceGroupTeardownPlan   PURE classifier (no Az calls) —
#                                                unit-tested. Buckets a resource
#                                                manifest into live-drain vs
#                                                soft-delete-purge targets.
#   Layer 1  Remove-MhhRecoveryServicesVault     Per-resource IO primitives. Each
#            Remove-MhhDataProtectionBackupVault  acts on ONE resource and returns
#            Remove-MhhLogAnalyticsWorkspace      @{ ...; Errors } — no enumeration
#            Remove-MhhResourceMoverMoveCollection
#            Clear-MhhSoftDeletedResources        inside (except the removed-state
#                                                 sweep, which is inherently
#                                                 subscription-wide and therefore
#                                                 name-filtered).
#   Layer 2  Remove-MhhResourceGroup             RG orchestrator: capture manifest →
#                                                 drain vaults → force-delete LA →
#                                                 delete RG → purge captured names.
#
# The SAME Layer-1 primitives are consumed by cleanup-subscription.ps1 (fed from
# subscription-wide enumeration) so there is exactly one implementation to test.

function Get-MhhResourceProperty {
    # Strict-mode-safe read of the first present, non-empty property from an object.
    # Internal helper — not exported.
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

function Get-MhhResourceGroupTeardownPlan {
    <#
    .SYNOPSIS
        Classify a resource manifest into teardown buckets (pure, no Az calls).

    .DESCRIPTION
        Given the resources of a single resource group (typically the output of
        Get-AzResource -ResourceGroupName), partitions them into:

        - RecoveryServicesVaults / BackupVaults / LogAnalyticsWorkspaces — LIVE
          resources that must be drained / force-deleted BEFORE the RG is deleted
          (a plain RG delete either blocks on them or only soft-deletes them).
        - SoftDeletePurgeTargets — resource types whose names stay RESERVED after
          deletion (Key Vault, Cognitive Services / OpenAI / Foundry, Managed HSM,
          App Configuration, API Management, ML workspace). Their names feed the
          post-delete purge so a same-name redeploy (e.g. a region-fallback retry)
          does not collide with its own soft-deleted leftovers.

        This function performs NO Azure calls and is the unit-tested core of the
        teardown path.

    .PARAMETER Resource
        Resource descriptors exposing ResourceType (or Type), Name, Location,
        ResourceGroupName, ResourceId (or Id). Accepts pipeline input.

    .OUTPUTS
        [pscustomobject] with RecoveryServicesVaults, BackupVaults,
        LogAnalyticsWorkspaces, SoftDeletePurgeTargets (each an array of
        normalized descriptors carrying .Kind/.Name/.Location/.ResourceGroupName/
        .ResourceId), and UnhandledCount.
    #>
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
        }
        $softDeleteMap = @{
            'microsoft.keyvault/vaults'                      = 'KeyVault'
            'microsoft.keyvault/managedhsms'                 = 'ManagedHsm'
            'microsoft.cognitiveservices/accounts'           = 'CognitiveServices'
            'microsoft.appconfiguration/configurationstores' = 'AppConfiguration'
            'microsoft.apimanagement/service'                = 'ApiManagement'
            'microsoft.machinelearningservices/workspaces'   = 'MachineLearning'
        }
        $rsv = [System.Collections.Generic.List[object]]::new()
        $bkv = [System.Collections.Generic.List[object]]::new()
        $law = [System.Collections.Generic.List[object]]::new()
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
            SoftDeletePurgeTargets = @($sdp)
            UnhandledCount         = $unhandled
        }
    }
}

function Remove-MhhRecoveryServicesVault {
    <#
    .SYNOPSIS
        Drain and delete a single Recovery Services vault so the RG can be removed.

    .DESCRIPTION
        A Recovery Services vault blocks RG deletion while it holds protected items,
        soft-deleted items, registered containers, or ASR fabrics. This primitive
        drains one vault in order: disable soft-delete + enhanced security → undelete
        soft-deleted items and stop protection (removing recovery points) → unregister
        containers → remove ASR replication fabrics (REST) → delete the vault.

        Best-effort: individual step failures are collected in the returned Errors
        list rather than thrown, so a single stuck item does not abort the teardown.

    .PARAMETER Vault
        A Recovery Services vault object (from Get-AzRecoveryServicesVault) exposing
        .ID and .Name.

    .OUTPUTS
        [hashtable] @{ Drained = [int]; Errors = [string[]] }
    #>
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
    try {
        Set-AzRecoveryServicesVaultContext -Vault $Vault | Out-Null

        try {
            Set-AzRecoveryServicesVaultProperty -VaultId $Vault.ID -SoftDeleteFeatureState Disable -DisableHybridBackupSecurityFeature $true -ErrorAction SilentlyContinue | Out-Null
        }
        catch {
            Set-AzRecoveryServicesVaultProperty -VaultId $Vault.ID -SoftDeleteFeatureState Disable -ErrorAction SilentlyContinue | Out-Null
        }

        foreach ($workload in @('AzureVM', 'AzureStorage', 'AzureWorkload', 'MAB')) {
            $containers = Get-AzRecoveryServicesBackupContainer -ContainerType $workload -VaultId $Vault.ID -ErrorAction SilentlyContinue
            foreach ($c in $containers) {
                foreach ($wlType in @('AzureVM', 'AzureFiles', 'MSSQL', 'SAPHanaDatabase', 'FileFolder')) {
                    $items = Get-AzRecoveryServicesBackupItem -Container $c -WorkloadType $wlType -VaultId $Vault.ID -ErrorAction SilentlyContinue
                    foreach ($item in $items) {
                        try {
                            if ($item.DeleteState -eq 'ToBeDeleted') {
                                Undo-AzRecoveryServicesBackupItemDeletion -Item $item -VaultId $Vault.ID -Force -ErrorAction SilentlyContinue | Out-Null
                            }
                            Disable-AzRecoveryServicesBackupProtection -Item $item -VaultId $Vault.ID -RemoveRecoveryPoints -Force -ErrorAction SilentlyContinue | Out-Null
                        }
                        catch {
                            $errors.Add("RSV item drain $($item.Name): $($_.Exception.Message)")
                        }
                    }
                }
                try {
                    Unregister-AzRecoveryServicesBackupContainer -Container $c -VaultId $Vault.ID -Force -ErrorAction SilentlyContinue | Out-Null
                }
                catch {
                    $errors.Add("RSV unregister $($c.FriendlyName): $($_.Exception.Message)")
                }
            }
        }

        # ASR replication fabrics (REST — SR cmdlets vary by Az version). Auth flows
        # from the Az context via Invoke-AzRestMethod — no manual bearer header.
        try {
            $fResp = Invoke-AzRestMethod -Method GET -Path ("$($Vault.ID)/replicationFabrics?api-version=2023-08-01") -ErrorAction Stop
            if ($fResp.StatusCode -ge 200 -and $fResp.StatusCode -lt 300 -and $fResp.Content) {
                foreach ($f in @(($fResp.Content | ConvertFrom-Json).value)) {
                    Invoke-AzRestMethod -Method DELETE -Path ("$($f.id)?api-version=2023-08-01") -ErrorAction SilentlyContinue | Out-Null
                }
            }
        }
        catch {
            $errors.Add("ASR fabric drain ${vaultName}: $($_.Exception.Message)")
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
    return @{ Drained = $drained; Errors = @($errors) }
}

function Remove-MhhDataProtectionBackupVault {
    <#
    .SYNOPSIS
        Drain and delete a single DataProtection backup vault.

    .DESCRIPTION
        Disables soft delete (Off — AlwaysOn cannot be turned off), stops and removes
        every backup instance, then deletes the vault so RG cleanup is unblocked.
        Best-effort: step failures are collected, not thrown.

    .PARAMETER Vault
        A backup vault object (from Get-AzDataProtectionBackupVault) exposing .Id and
        .Name. The resource group is derived from the vault Id.

    .OUTPUTS
        [hashtable] @{ Drained = [int]; Errors = [string[]] }
    #>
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
    try {
        if ([string]::IsNullOrWhiteSpace($vaultId) -or $vaultId -notmatch '/resourceGroups/') {
            throw "cannot derive resource group from vault id '$vaultId'"
        }
        $rgName = ($vaultId -split '/resourceGroups/')[1].Split('/')[0]

        try {
            Update-AzDataProtectionBackupVault -ResourceGroupName $rgName -VaultName $vaultName -SoftDeleteState Off -ErrorAction Stop | Out-Null
        }
        catch {
            $errors.Add("BackupVault soft-delete off ${vaultName}: $($_.Exception.Message)")
        }

        $instances = Get-AzDataProtectionBackupInstance -ResourceGroupName $rgName -VaultName $vaultName -ErrorAction SilentlyContinue
        foreach ($bi in $instances) {
            try {
                Stop-AzDataProtectionBackupInstanceProtection -ResourceGroupName $rgName -VaultName $vaultName -BackupInstanceName $bi.Name -ErrorAction SilentlyContinue | Out-Null
                Remove-AzDataProtectionBackupInstance -ResourceGroupName $rgName -VaultName $vaultName -Name $bi.Name -ErrorAction SilentlyContinue | Out-Null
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
    return @{ Drained = $drained; Errors = @($errors) }
}

function Remove-MhhLogAnalyticsWorkspace {
    <#
    .SYNOPSIS
        Permanently (force) delete a single Log Analytics workspace.

    .DESCRIPTION
        A plain delete only SOFT-deletes a workspace: it is retained for 14 days and
        its name stays reserved. This primitive force-deletes it so the name is
        released immediately — via -ForceDelete (Az.OperationalInsights 2.3.0+) or a
        REST force=true fallback, degrading to a soft delete only if neither is
        available.

    .PARAMETER Workspace
        A workspace object exposing .ResourceGroupName, .Name and (for the REST
        fallback) .ResourceId. Accepts both Get-AzOperationalInsightsWorkspace output
        and generic Get-AzResource descriptors.

    .OUTPUTS
        [hashtable] @{ Purged = [int]; Errors = [string[]] }
    #>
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

function Remove-MhhResourceMoverMoveCollection {
    <#
    .SYNOPSIS
        Drain and delete a single Azure Resource Mover move collection.

    .DESCRIPTION
        A move collection (Microsoft.Migrate/moveCollections) blocks deletion of its
        resource group while it still holds move resources — the RG delete fails with
        DeleteCollectionFailedResourcesExists. This primitive drains one collection:
        bulk-remove every move resource (which resolves inter-resource dependency
        ordering), poll until the collection is empty, then delete the collection so
        the RG can be removed.

        Best-effort: step failures are collected in the returned Errors list rather
        than thrown, so a single stuck move resource does not abort the teardown.
        Auth flows from the Az context via Invoke-AzRestMethod — no manual bearer
        header is acquired.

    .PARAMETER MoveCollectionId
        ARM resource id of the move collection
        (/subscriptions/../providers/Microsoft.Migrate/moveCollections/<name>).

    .PARAMETER ApiVersion
        Resource Mover REST API version (default 2023-08-01).

    .PARAMETER DrainTimeoutSeconds
        Poll timeout for "all move resources removed?" (default 600).

    .OUTPUTS
        [hashtable] @{ Drained = [int]; Errors = [string[]] }
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$MoveCollectionId,

        [string]$ApiVersion = '2023-08-01',

        [ValidateRange(60, 3600)]
        [int]$DrainTimeoutSeconds = 600
    )
    $drained = 0
    $errors = [System.Collections.Generic.List[string]]::new()
    $name = ($MoveCollectionId -split '/')[-1]
    # Build query paths by concatenation, never "$id?api-version=..." — an interpolated
    # '?' immediately after a variable yields a MissingApiVersionParameter 400.
    $listPath = $MoveCollectionId + "/moveResources?api-version=$ApiVersion"
    try {
        $listResp = Invoke-AzRestMethod -Method GET -Path $listPath -ErrorAction Stop
        if ($listResp.StatusCode -ge 400) {
            throw "list move resources returned $($listResp.StatusCode): $($listResp.Content)"
        }
        $moveResources = @(($listResp.Content | ConvertFrom-Json).value)

        if ($moveResources.Count -gt 0) {
            $ids = @($moveResources | ForEach-Object { $_.id })
            $payload = @{
                moveResourceInputType = 'MoveResourceId'
                moveResources         = $ids
                validateOnly          = $false
            } | ConvertTo-Json -Depth 5
            $rmResp = Invoke-AzRestMethod -Method POST -Path ($MoveCollectionId + "/bulkRemove?api-version=$ApiVersion") -Payload $payload -ErrorAction Stop
            if ($rmResp.StatusCode -ge 400) {
                throw "bulkRemove returned $($rmResp.StatusCode): $($rmResp.Content)"
            }

            # bulkRemove is a long-running operation — poll until the collection is empty.
            $remaining = $moveResources.Count
            $deadline = [DateTime]::UtcNow.AddSeconds($DrainTimeoutSeconds)
            while ($remaining -gt 0 -and [DateTime]::UtcNow -lt $deadline) {
                Start-Sleep -Seconds 20
                $pollResp = Invoke-AzRestMethod -Method GET -Path $listPath -ErrorAction SilentlyContinue
                if ($pollResp -and $pollResp.StatusCode -lt 400 -and $pollResp.Content) {
                    $remaining = @(($pollResp.Content | ConvertFrom-Json).value).Count
                }
                else {
                    $remaining = 0
                }
            }
            if ($remaining -gt 0) {
                $errors.Add("MoveCollection ${name}: $remaining move resource(s) still present after ${DrainTimeoutSeconds}s")
            }
        }

        $delResp = Invoke-AzRestMethod -Method DELETE -Path ($MoveCollectionId + "?api-version=$ApiVersion") -ErrorAction Stop
        if ($delResp.StatusCode -in 200, 202, 204, 404) {
            $drained = 1
        }
        else {
            $errors.Add("Delete MoveCollection ${name}: DELETE returned $($delResp.StatusCode): $($delResp.Content)")
        }
    }
    catch {
        $errors.Add("MoveCollection drain ${name}: $($_.Exception.Message)")
    }
    return @{ Drained = $drained; Errors = @($errors) }
}

function Invoke-MhhSoftDeleteRestPurge {
    # Generic REST purge over a subscription-wide deleted-resource list, optionally
    # filtered to a set of names. Internal helper — not exported.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$ListPath,
        [Parameter(Mandatory)][string]$PurgeQuery,
        [AllowNull()][System.Collections.Generic.HashSet[string]]$NameSet,
        [bool]$MatchAll = $true
    )
    $purged = 0
    $errors = [System.Collections.Generic.List[string]]::new()
    try {
        $resp = Invoke-AzRestMethod -Method GET -Path $ListPath -ErrorAction Stop
        if ($resp.StatusCode -lt 200 -or $resp.StatusCode -ge 300 -or -not $resp.Content) {
            return @{ Purged = 0; Errors = @($errors) }
        }
        foreach ($item in @(($resp.Content | ConvertFrom-Json).value)) {
            $name = if ($item.name) { [string]$item.name } else { ([string]$item.id -split '/')[-1] }
            if (-not $MatchAll -and (-not $NameSet -or -not $NameSet.Contains($name))) { continue }
            try {
                $purgeResp = Invoke-AzRestMethod -Method DELETE -Path ("$($item.id)" + "?$PurgeQuery") -ErrorAction Stop
                if ($purgeResp.StatusCode -ge 400) { throw "purge returned $($purgeResp.StatusCode)" }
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
    <#
    .SYNOPSIS
        Purge soft-deleted resources in a subscription, optionally scoped by name.

    .DESCRIPTION
        Soft-deletable resources (Key Vault, Cognitive Services / OpenAI / Foundry,
        Managed HSM, App Configuration, API Management, ML workspaces) keep their
        names reserved after deletion. This primitive purges them so the names are
        released. It is the single shared implementation used by BOTH the
        subscription cleanup (no filter → purge everything) and the RG teardown
        (filter → purge only the RG's captured names).

        The removed-state lists are inherently subscription-wide (once the RG is
        gone you cannot list "removed resources in RG X"), so scoping is done via
        -NameFilter: an empty/omitted filter purges every soft-deleted resource;
        a populated filter purges only exact (case-insensitive) name matches. Since
        the affected resource names are globally/subscription unique, name matching
        precisely targets a single RG's resources without touching others.

    .PARAMETER SubscriptionId
        Subscription whose soft-deleted resources are purged (used for the REST list
        endpoints).

    .PARAMETER NameFilter
        When supplied, only removed resources whose name is in this set are purged.
        Omit (or pass empty) to purge everything soft-deleted in the subscription.

    .PARAMETER IncludeRestPurges
        Include the REST-based purges (API Management, Cognitive Services / Foundry
        deletedAccounts, ML workspaces). Default: $true.

    .OUTPUTS
        [hashtable] @{ Purged = [int]; Errors = [string[]] }
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SubscriptionId,

        [AllowNull()]
        [string[]]$NameFilter,

        [bool]$IncludeRestPurges = $true
    )

    $purged = 0
    $errors = [System.Collections.Generic.List[string]]::new()

    $matchAll = ($null -eq $NameFilter -or $NameFilter.Count -eq 0)
    $nameSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (-not $matchAll) { foreach ($n in $NameFilter) { if ($n) { [void]$nameSet.Add([string]$n) } } }

    # Key Vault (cmdlet)
    try {
        foreach ($kv in (Get-AzKeyVault -InRemovedState -ErrorAction SilentlyContinue)) {
            if (-not ($matchAll -or $nameSet.Contains([string]$kv.VaultName))) { continue }
            try {
                Remove-AzKeyVault -VaultName $kv.VaultName -Location $kv.Location -InRemovedState -Force -ErrorAction Stop | Out-Null
                $purged++
            }
            catch { $errors.Add("Purge KV $($kv.VaultName): $($_.Exception.Message)") }
        }
    }
    catch { $errors.Add("Key Vault purge enumeration: $($_.Exception.Message)") }

    # Cognitive Services / OpenAI / AI Foundry (cmdlet)
    try {
        foreach ($d in (Get-AzCognitiveServicesAccount -InRemovedState -ErrorAction SilentlyContinue)) {
            if (-not ($matchAll -or $nameSet.Contains([string]$d.AccountName))) { continue }
            try {
                Remove-AzCognitiveServicesAccount -InRemovedState -Location $d.Location -ResourceGroupName $d.ResourceGroupName -Name $d.AccountName -Force -ErrorAction Stop | Out-Null
                $purged++
            }
            catch { $errors.Add("Purge CogSvc $($d.AccountName): $($_.Exception.Message)") }
        }
    }
    catch { $errors.Add("Cognitive Services purge enumeration: $($_.Exception.Message)") }

    # Managed HSM (cmdlet, guarded — not in every Az.KeyVault build)
    try {
        if (Get-Command Get-AzKeyVaultManagedHsm -ErrorAction SilentlyContinue) {
            foreach ($hsm in (Get-AzKeyVaultManagedHsm -InRemovedState -ErrorAction SilentlyContinue)) {
                if (-not ($matchAll -or $nameSet.Contains([string]$hsm.Name))) { continue }
                try {
                    Remove-AzKeyVaultManagedHsm -Name $hsm.Name -Location $hsm.Location -InRemovedState -Force -ErrorAction Stop | Out-Null
                    $purged++
                }
                catch { $errors.Add("Purge Managed HSM $($hsm.Name): $($_.Exception.Message)") }
            }
        }
    }
    catch { $errors.Add("Managed HSM purge enumeration: $($_.Exception.Message)") }

    # App Configuration (cmdlet, guarded)
    try {
        if (Get-Command Get-AzAppConfigurationDeletedStore -ErrorAction SilentlyContinue) {
            foreach ($s in (Get-AzAppConfigurationDeletedStore -ErrorAction SilentlyContinue)) {
                if (-not ($matchAll -or $nameSet.Contains([string]$s.Name))) { continue }
                try {
                    Clear-AzAppConfigurationDeletedStore -Location $s.Location -Name $s.Name -PassThru -ErrorAction Stop | Out-Null
                    $purged++
                }
                catch { $errors.Add("Purge AppConfig $($s.Name): $($_.Exception.Message)") }
            }
        }
    }
    catch { $errors.Add("AppConfig purge enumeration: $($_.Exception.Message)") }

    # REST-based purges (drop new soft-delete types into the table below)
    if ($IncludeRestPurges) {
        $restSpecs = @(
            @{
                Label      = 'API Management'
                ListPath   = "/subscriptions/$SubscriptionId/providers/Microsoft.ApiManagement/deletedservices?api-version=2022-08-01"
                PurgeQuery = 'api-version=2022-08-01'
            },
            @{
                # Azure AI Foundry / OpenAI / AI Services accounts are all
                # Microsoft.CognitiveServices/accounts; this REST purge catches every
                # deleted account, including Foundry kinds the cmdlet path can miss.
                Label      = 'Cognitive Services / AI Foundry account'
                ListPath   = "/subscriptions/$SubscriptionId/providers/Microsoft.CognitiveServices/deletedAccounts?api-version=2021-04-30"
                PurgeQuery = 'api-version=2021-04-30'
            },
            @{
                Label      = 'ML/Foundry (hub) workspace'
                ListPath   = "/subscriptions/$SubscriptionId/providers/Microsoft.MachineLearningServices/workspaces?api-version=2024-04-01&%24filter=deleted%20eq%20true"
                PurgeQuery = 'api-version=2024-04-01&forceToPurge=true'
            }
        )
        foreach ($spec in $restSpecs) {
            $r = Invoke-MhhSoftDeleteRestPurge -Label $spec.Label -ListPath $spec.ListPath -PurgeQuery $spec.PurgeQuery -NameSet $nameSet -MatchAll:$matchAll
            $purged += $r.Purged
            foreach ($e in $r.Errors) { $errors.Add($e) }
        }
    }

    return @{ Purged = $purged; Errors = @($errors) }
}

function Remove-MhhResourceGroup {
    <#
    .SYNOPSIS
        Hard-delete a resource group and release every reserved name it held.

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
            5. Deletes the RG with forceDeletionTypes (fast VM/VMSS teardown) and
               polls until it is gone.
            6. Purges the captured soft-deletable names (Key Vault, Cognitive
               Services, Managed HSM, App Configuration, APIM, ML) so a same-name
               redeploy does not collide with its own leftovers.

        Requires an active Az subscription context (or an explicit -SubscriptionId).
        Throws 'RegionFallbackCleanupTimeout: ...' if the RG is still present after
        -CleanupTimeoutSeconds. Vault-drain / RG-delete failures surface; individual
        name-purge failures are best-effort and returned in Errors.

    .PARAMETER ResourceGroupName
        The resource group to tear down. Owned entirely by this function.

    .PARAMETER SubscriptionId
        Subscription id. Defaults to the current Az context's subscription.

    .PARAMETER CleanupTimeoutSeconds
        Poll timeout for "RG deleted?" (default 600).

    .PARAMETER SkipSoftDeletePurge
        Skip step 6 (leave soft-deleted names reserved). Off by default.

    .OUTPUTS
        [hashtable] with ResourceGroupName, Existed, ManifestCaptured, LocksRemoved,
        VaultsDrained, WorkspacesPurged, SoftDeletedPurged, Errors. ManifestCaptured
        is $false when the pre-delete resource enumeration failed (so the soft-delete
        purge may be incomplete and the RG was deleted without a full purge).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ResourceGroupName,

        [string]$SubscriptionId,

        [ValidateRange(60, 3600)]
        [int]$CleanupTimeoutSeconds = 600,

        [switch]$SkipSoftDeletePurge
    )

    if ([string]::IsNullOrWhiteSpace($SubscriptionId)) {
        $ctx = Get-AzContext -ErrorAction SilentlyContinue
        if (-not $ctx -or -not $ctx.Subscription -or -not $ctx.Subscription.Id) {
            throw "Remove-MhhResourceGroup: no -SubscriptionId supplied and no active Az context. Call Set-AzContext -Scope Process first."
        }
        $SubscriptionId = $ctx.Subscription.Id
    }

    $locksRemoved = 0
    $vaultsDrained = 0
    $workspacesPurged = 0
    $softDeletedPurged = 0
    $errors = [System.Collections.Generic.List[string]]::new()

    $existing = Get-AzResourceGroup -Name $ResourceGroupName -ErrorAction SilentlyContinue
    if (-not $existing) {
        Write-Host "  [teardown] RG '$ResourceGroupName' does not exist — nothing to remove." -ForegroundColor DarkYellow
        return @{
            ResourceGroupName = $ResourceGroupName; Existed = $false; ManifestCaptured = $true; LocksRemoved = 0
            VaultsDrained = 0; WorkspacesPurged = 0; SoftDeletedPurged = 0; Errors = @()
        }
    }
    Write-Host "  [teardown] RG '$ResourceGroupName' (location: $($existing.Location)) — capturing manifest..." -ForegroundColor DarkYellow

    # [1] Capture manifest BEFORE deletion (needed to purge soft-deletes by name
    # after the RG is gone). A transient list failure here would otherwise silently
    # degrade to a no-purge delete and leak reserved names, so retry with backoff
    # before giving up. $manifestCaptured lets the caller detect an incomplete purge.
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

    # [2] Remove RG-scoped resource locks.
    try {
        foreach ($lock in (Get-AzResourceLock -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue)) {
            try {
                $lock | Remove-AzResourceLock -Force -Confirm:$false -ErrorAction Stop | Out-Null
                $locksRemoved++
            }
            catch { $errors.Add("Remove lock $($lock.Name): $($_.Exception.Message)") }
        }
    }
    catch { $errors.Add("Lock enumeration: $($_.Exception.Message)") }

    # [3] Drain Recovery Services vaults.
    if ($plan.RecoveryServicesVaults.Count -gt 0) {
        foreach ($v in (Get-AzRecoveryServicesVault -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue)) {
            $r = Remove-MhhRecoveryServicesVault -Vault $v
            $vaultsDrained += $r.Drained
            foreach ($e in $r.Errors) { $errors.Add($e) }
        }
    }

    # [4] Drain DataProtection backup vaults.
    if ($plan.BackupVaults.Count -gt 0) {
        foreach ($v in (Get-AzDataProtectionBackupVault -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue)) {
            $r = Remove-MhhDataProtectionBackupVault -Vault $v
            $vaultsDrained += $r.Drained
            foreach ($e in $r.Errors) { $errors.Add($e) }
        }
    }

    # [5] Force-delete Log Analytics workspaces (plain RG delete only soft-deletes).
    if ($plan.LogAnalyticsWorkspaces.Count -gt 0) {
        foreach ($ws in (Get-AzOperationalInsightsWorkspace -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue)) {
            $r = Remove-MhhLogAnalyticsWorkspace -Workspace $ws
            $workspacesPurged += $r.Purged
            foreach ($e in $r.Errors) { $errors.Add($e) }
        }
    }

    # [6] Delete the RG (fast VM/VMSS force-delete) and poll until gone.
    $forceTypes = [uri]::EscapeDataString('Microsoft.Compute/virtualMachines,Microsoft.Compute/virtualMachineScaleSets')
    $escaped = [uri]::EscapeDataString($ResourceGroupName)
    $path = "/subscriptions/$SubscriptionId/resourcegroups/$escaped" +
    "?api-version=2021-04-01" +
    "&forceDeletionTypes=$forceTypes"
    Write-Host "  [teardown] Deleting RG '$ResourceGroupName' ..." -ForegroundColor DarkYellow
    try {
        $resp = Invoke-AzRestMethod -Method DELETE -Path $path -ErrorAction Stop
        if ($resp.StatusCode -notin 200, 202, 204, 404) {
            throw "REST DELETE returned $($resp.StatusCode): $($resp.Content)"
        }
    }
    catch {
        Write-Warning "  [teardown] REST DELETE failed: $($_.Exception.Message). Falling back to Remove-AzResourceGroup."
        Remove-AzResourceGroup -Name $ResourceGroupName -Force -ErrorAction Stop | Out-Null
    }

    $deadline = [DateTime]::UtcNow.AddSeconds($CleanupTimeoutSeconds)
    $gone = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds 15
        if (-not (Get-AzResourceGroup -Name $ResourceGroupName -ErrorAction SilentlyContinue)) {
            $gone = $true
            break
        }
    }
    if (-not $gone) {
        throw "RegionFallbackCleanupTimeout: RG '$ResourceGroupName' still present after ${CleanupTimeoutSeconds}s."
    }
    Write-Host "  [teardown] RG '$ResourceGroupName' deleted." -ForegroundColor DarkYellow

    # [7] Purge soft-deleted resources by the captured names (release the names).
    if (-not $SkipSoftDeletePurge -and $plan.SoftDeletePurgeTargets.Count -gt 0) {
        $names = @($plan.SoftDeletePurgeTargets | ForEach-Object { $_.Name } | Where-Object { $_ })
        if ($names.Count -gt 0) {
            Write-Host "  [teardown] Purging $($names.Count) soft-deletable name(s): $($names -join ', ')" -ForegroundColor DarkYellow
            $p = Clear-MhhSoftDeletedResources -SubscriptionId $SubscriptionId -NameFilter $names
            $softDeletedPurged += $p.Purged
            foreach ($e in $p.Errors) { $errors.Add($e) }
        }
    }

    return @{
        ResourceGroupName = $ResourceGroupName
        Existed           = $true
        ManifestCaptured  = $manifestCaptured
        LocksRemoved      = $locksRemoved
        VaultsDrained     = $vaultsDrained
        WorkspacesPurged  = $workspacesPurged
        SoftDeletedPurged = $softDeletedPurged
        Errors            = @($errors)
    }
}

#endregion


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

# GroupName -> resolved group. Module scope, so it survives across calls in one process.
$script:MhhLabGroupCache = @{}

function Get-MhhDefaultLabGroup {
    <#
    .SYNOPSIS
        Resolve this event's Entra security group, cached for the life of the process.

    .DESCRIPTION
        Takes no arguments: the event comes from Get-MhhGroupName, which reads
        MHH_EVENTID. The group itself is provisioned by create-users.ps1 on the
        global-admin runner, so this is a read-only lookup and throws when the group is
        absent rather than creating it.

        The lookup is by mailNickname, not display name: mailNickname carries the full
        hash of the event id, while the display name is sanitized and truncated and can
        therefore repeat across distinct events.

        Results are cached per derived GroupName, so repeated calls in one process (and
        in a content deploy-lab.ps1 invoked via '&' inside it) cost one Graph call total.
        A negative result is never cached — a group created after the first miss is
        picked up by the next call.

        Requires the Graph application permission Group.Read.All.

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
    # -ErrorAction Stop so a 403 surfaces as itself instead of "the group does not exist".
    $group = @(Get-AzADGroup -Filter "mailNickname eq '$escaped'" -ErrorAction Stop) | Select-Object -First 1
    if (-not $group) {
        throw "Get-MhhDefaultLabGroup: no Entra group with mailNickname '$($names.GroupName)' exists. It is created by create-users.ps1 when the event's users are provisioned."
    }

    $record = [PSCustomObject]@{
        ObjectId    = [string]$group.Id
        GroupName   = $names.GroupName
        DisplayName = if ($group.DisplayName) { [string]$group.DisplayName } else { $names.DisplayName }
    }
    $script:MhhLabGroupCache[$names.GroupName] = $record
    return $record
}


Export-ModuleMember -Function 'New-MhhSecurePassword'
Export-ModuleMember -Function 'Invoke-MhhSynchronized'
Export-ModuleMember -Function 'Set-MhhManagedIdentityRoleMember'
Export-ModuleMember -Function 'New-MhhStablePassword'
Export-ModuleMember -Function 'Get-MhhStableHash'
Export-ModuleMember -Function 'Get-MhhGroupName'
Export-ModuleMember -Function 'Get-MhhDefaultLabGroup'
Export-ModuleMember -Function 'Update-MhhToken'
Export-ModuleMember -Function 'Invoke-MhhTofuCommand'
Export-ModuleMember -Function 'Remove-MhhTofuWorkspace'
Export-ModuleMember -Function 'ConvertTo-MhhUtcDateTime'
Export-ModuleMember -Function 'Test-MhhDeploymentFailureRetryable'
Export-ModuleMember -Function 'Invoke-MhhDeploymentWithRegionFallback'
Export-ModuleMember -Function 'Initialize-MhhLabUserCache'
Export-ModuleMember -Function 'Get-MhhLabUser'
Export-ModuleMember -Function 'Get-MhhResourceGroupTeardownPlan'
Export-ModuleMember -Function 'Remove-MhhRecoveryServicesVault'
Export-ModuleMember -Function 'Remove-MhhDataProtectionBackupVault'
Export-ModuleMember -Function 'Remove-MhhLogAnalyticsWorkspace'
Export-ModuleMember -Function 'Remove-MhhResourceMoverMoveCollection'
Export-ModuleMember -Function 'Clear-MhhSoftDeletedResources'
Export-ModuleMember -Function 'Remove-MhhResourceGroup'
