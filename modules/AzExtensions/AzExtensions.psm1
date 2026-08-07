# AzExtensions.psm1 — Azx* convenience cmdlets layered on top of the Az modules.
#
# Auto-loaded by pwsh on first call to any exported function (no Import-Module
# required) because the module lives on the default AllUsers PSModulePath
# (/usr/local/share/powershell/Modules/) inside the container.
#
# Naming convention: Verb-Azx<Noun>. Keep the Azx prefix on every exported
# function so the commands never collide with Microsoft's own Az* cmdlets.

function Resolve-AzxSubscriptionReference {
    # Internal: matches a GUID or an exact subscription name against a cached subscription list.
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory)]
        [string]$Reference,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$AvailableSubscriptions
    )

    $idMatches = @($AvailableSubscriptions | Where-Object { $_.Id -ieq $Reference })
    if ($idMatches.Count -eq 1) {
        return $idMatches[0]
    }

    $nameMatches = @($AvailableSubscriptions | Where-Object { $_.Name -ieq $Reference })
    if ($nameMatches.Count -eq 1) {
        return $nameMatches[0]
    }

    if ($nameMatches.Count -gt 1) {
        throw "Subscription name '$Reference' is ambiguous. Use the subscription GUID instead."
    }

    throw "Subscription '$Reference' was not found by GUID or exact name."
}

function Move-AzxSubscription {
    <#
    .SYNOPSIS
        Move one or more Azure subscriptions into a management group.

    .DESCRIPTION
        Resolves every subscription reference by subscription ID first and then by exact
        subscription name, verifies that the target management group exists, and moves each
        resolved subscription into it.

        Requires the Az.Accounts and Az.Resources modules and an existing sign-in via
        Connect-AzAccount.

    .PARAMETER Subscription
        One or more subscription references. Each value is either a subscription GUID or an
        exact subscription name. Accepts pipeline input, including objects from Get-AzSubscription.

    .PARAMETER ManagementGroupId
        ID of the management group to move the subscriptions into. Validated before any move.

    .PARAMETER PassThru
        Return the moved subscription objects.

    .EXAMPLE
        Move-AzxSubscription -Subscription '11111111-1111-1111-1111-111111111111' -ManagementGroupId 'Contoso-Platform'

    .EXAMPLE
        Move-AzxSubscription -Subscription 'Prod Subscription', 'Dev Subscription' -ManagementGroupId 'Contoso-Apps' -WhatIf

    .EXAMPLE
        Get-AzSubscription | Where-Object Name -like 'Lab *' | Move-AzxSubscription -ManagementGroupId 'Contoso-Labs'
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([void], [object])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('Id', 'SubscriptionId', 'Name')]
        [ValidateNotNullOrEmpty()]
        [string[]]$Subscription,

        [Parameter(Mandatory, Position = 1)]
        [Alias('GroupId')]
        [ValidateNotNullOrEmpty()]
        [string]$ManagementGroupId,

        [switch]$PassThru
    )

    begin {
        foreach ($requiredCommand in 'Get-AzContext', 'Get-AzSubscription', 'Get-AzManagementGroup', 'New-AzManagementGroupSubscription') {
            if (-not (Get-Command -Name $requiredCommand -ErrorAction Ignore)) {
                throw 'The Az.Accounts and Az.Resources modules are required. Install them with: Install-Module Az.Accounts, Az.Resources'
            }
        }

        if (-not (Get-AzContext -ErrorAction SilentlyContinue)) {
            throw 'No Azure context found. Sign in first with Connect-AzAccount.'
        }

        $targetManagementGroup = Get-AzManagementGroup -GroupId $ManagementGroupId -ErrorAction SilentlyContinue
        if (-not $targetManagementGroup) {
            throw "Management group '$ManagementGroupId' was not found."
        }

        $availableSubscriptions = @(Get-AzSubscription -ErrorAction Stop)
    }

    process {
        foreach ($reference in $Subscription) {
            if ([string]::IsNullOrWhiteSpace($reference)) {
                continue
            }

            $resolved = Resolve-AzxSubscriptionReference -Reference $reference.Trim() -AvailableSubscriptions $availableSubscriptions
            $target = "$($resolved.Name) [$($resolved.Id)] -> $ManagementGroupId"

            if ($PSCmdlet.ShouldProcess($target, 'Move subscription to management group')) {
                New-AzManagementGroupSubscription -GroupName $targetManagementGroup.Name -SubscriptionId $resolved.Id -ErrorAction Stop | Out-Null
                Write-Verbose "Moved subscription '$($resolved.Name)' ($($resolved.Id)) to management group '$ManagementGroupId'."

                if ($PassThru) {
                    $resolved
                }
            }
        }
    }
}

#region Subscription teardown — drain primitives + orchestrator
#
# Self-contained port of the teardown primitives from the MicrohackJobRunner
# module. AzExtensions must not depend on that module, so the logic is duplicated
# here under the Azx prefix; keep both copies in sync when fixing bugs.
#
#   Layer 1  Remove-AzxRecoveryServicesVault      Per-resource IO primitives. Each
#            Remove-AzxDataProtectionBackupVault   acts on ONE resource and returns
#            Remove-AzxLogAnalyticsWorkspace       @{ ...; Errors } instead of throwing.
#            Remove-AzxResourceMoverMoveCollection
#            Clear-AzxSoftDeletedResources
#   Layer 2  Clear-AzxSubscription                Subscription orchestrator.

function Get-AzxResourceProperty {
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

function Remove-AzxRecoveryServicesVault {
    <#
    .SYNOPSIS
        Drain and delete a single Recovery Services vault so its resource group can be removed.

    .DESCRIPTION
        A Recovery Services vault blocks resource group deletion while it holds protected
        items, soft-deleted items, registered containers, or ASR fabrics. This primitive
        drains one vault in order: disable soft-delete + enhanced security → undelete
        soft-deleted items and stop protection (removing recovery points) → unregister
        containers → remove ASR replication fabrics (REST) → delete the vault.

        Best-effort: individual step failures are collected in the returned Errors list
        rather than thrown, so a single stuck item does not abort the teardown.

    .PARAMETER Vault
        A Recovery Services vault object (from Get-AzRecoveryServicesVault) exposing
        .ID and .Name.

    .OUTPUTS
        [hashtable] @{ Drained = [int]; Errors = [string[]] }

    .EXAMPLE
        Get-AzRecoveryServicesVault | ForEach-Object { Remove-AzxRecoveryServicesVault -Vault $_ }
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
    $vaultName = Get-AzxResourceProperty -InputObject $Vault -Name @('Name')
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

function Remove-AzxDataProtectionBackupVault {
    <#
    .SYNOPSIS
        Drain and delete a single DataProtection backup vault.

    .DESCRIPTION
        Disables soft delete (Off — AlwaysOn cannot be turned off), stops and removes
        every backup instance, then deletes the vault so resource group cleanup is
        unblocked. Best-effort: step failures are collected, not thrown.

    .PARAMETER Vault
        A backup vault object (from Get-AzDataProtectionBackupVault) exposing .Id and
        .Name. The resource group is derived from the vault Id.

    .OUTPUTS
        [hashtable] @{ Drained = [int]; Errors = [string[]] }

    .EXAMPLE
        Get-AzDataProtectionBackupVault | ForEach-Object { Remove-AzxDataProtectionBackupVault -Vault $_ }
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
    $vaultName = Get-AzxResourceProperty -InputObject $Vault -Name @('Name')
    $vaultId = Get-AzxResourceProperty -InputObject $Vault -Name @('Id', 'ResourceId')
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

function Remove-AzxLogAnalyticsWorkspace {
    <#
    .SYNOPSIS
        Permanently (force) delete a single Log Analytics workspace.

    .DESCRIPTION
        A plain delete only SOFT-deletes a workspace: it is retained for 14 days and its
        name stays reserved. This primitive force-deletes it so the name is released
        immediately — via -ForceDelete (Az.OperationalInsights 2.3.0+) or a REST
        force=true fallback, degrading to a soft delete only if neither is available.

    .PARAMETER Workspace
        A workspace object exposing .ResourceGroupName, .Name and (for the REST fallback)
        .ResourceId. Accepts both Get-AzOperationalInsightsWorkspace output and generic
        Get-AzResource descriptors.

    .OUTPUTS
        [hashtable] @{ Purged = [int]; Errors = [string[]] }

    .EXAMPLE
        Get-AzOperationalInsightsWorkspace | ForEach-Object { Remove-AzxLogAnalyticsWorkspace -Workspace $_ }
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
    $name = Get-AzxResourceProperty -InputObject $Workspace -Name @('Name')
    $rg = Get-AzxResourceProperty -InputObject $Workspace -Name @('ResourceGroupName')
    $id = Get-AzxResourceProperty -InputObject $Workspace -Name @('ResourceId', 'Id')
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

function Remove-AzxResourceMoverMoveCollection {
    <#
    .SYNOPSIS
        Drain and delete a single Azure Resource Mover move collection.

    .DESCRIPTION
        A move collection (Microsoft.Migrate/moveCollections) blocks deletion of its
        resource group while it still holds move resources — the RG delete fails with
        DeleteCollectionFailedResourcesExists. This primitive drains one collection:
        bulk-remove every move resource (which resolves inter-resource dependency
        ordering), poll until the collection is empty, then delete the collection.

        Best-effort: step failures are collected in the returned Errors list rather than
        thrown. Auth flows from the Az context via Invoke-AzRestMethod — no manual bearer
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

    .EXAMPLE
        Remove-AzxResourceMoverMoveCollection -MoveCollectionId $moveCollection.id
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

function Invoke-AzxSoftDeleteRestPurge {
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

function Clear-AzxSoftDeletedResources {
    <#
    .SYNOPSIS
        Purge soft-deleted resources in a subscription, optionally scoped by name.

    .DESCRIPTION
        Soft-deletable resources (Key Vault, Cognitive Services / OpenAI / Foundry,
        Managed HSM, App Configuration, API Management, ML workspaces) keep their names
        reserved after deletion. This primitive purges them so the names are released.

        The removed-state lists are inherently subscription-wide (once the resource group
        is gone you cannot list "removed resources in RG X"), so scoping is done via
        -NameFilter: an empty/omitted filter purges every soft-deleted resource; a
        populated filter purges only exact (case-insensitive) name matches.

    .PARAMETER SubscriptionId
        Subscription whose soft-deleted resources are purged (used for the REST list
        endpoints).

    .PARAMETER NameFilter
        When supplied, only removed resources whose name is in this set are purged. Omit
        (or pass empty) to purge everything soft-deleted in the subscription.

    .PARAMETER IncludeRestPurges
        Include the REST-based purges (API Management, Cognitive Services / Foundry
        deletedAccounts, ML workspaces). Default: $true.

    .OUTPUTS
        [hashtable] @{ Purged = [int]; Errors = [string[]] }

    .EXAMPLE
        Clear-AzxSoftDeletedResources -SubscriptionId $subscriptionId

    .EXAMPLE
        Clear-AzxSoftDeletedResources -SubscriptionId $subscriptionId -NameFilter 'kv-lab-01', 'oai-lab-01'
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
            $r = Invoke-AzxSoftDeleteRestPurge -Label $spec.Label -ListPath $spec.ListPath -PurgeQuery $spec.PurgeQuery -NameSet $nameSet -MatchAll:$matchAll
            $purged += $r.Purged
            foreach ($e in $r.Errors) { $errors.Add($e) }
        }
    }

    return @{ Purged = $purged; Errors = @($errors) }
}

function Clear-AzxSubscription {
    <#
    .SYNOPSIS
        Delete every resource, policy and deployment in an Azure subscription.

    .DESCRIPTION
        Empties a subscription without deleting the subscription itself. Steps, in order:

          1. Remove all resource locks (they would block every later step).
          2. Revoke active SAS exports on managed disks.
          3. Drain and delete Recovery Services vaults.
          4. Drain and delete DataProtection backup vaults.
          5. Force-delete Log Analytics workspaces (releases their reserved names).
          6. Drain and delete Resource Mover move collections.
          7. Delete all resource groups (in parallel, via jobs).
          8. Purge soft-deleted resources so their names are released immediately.
          9. Remove subscription-scoped policy assignments, initiatives and definitions.
         10. Remove subscription-level deployments.

        Best-effort: failures are collected into the returned Errors list instead of
        aborting the run. Progress is reported through Write-Verbose — run with -Verbose
        to follow a long teardown.

        The process-scoped Azure context is switched to the target subscription and
        restored afterwards. Requires an existing sign-in via Connect-AzAccount.

    .PARAMETER SubscriptionId
        GUID of the subscription to empty. Accepts pipeline input, including objects
        from Get-AzSubscription.

    .PARAMETER SubscriptionName
        Display name used in output and log messages. Resolved automatically when omitted.

    .OUTPUTS
        [hashtable] with keys SubscriptionName, SubscriptionId, LocksRemoved,
        ResourceGroupsDeleted, DeploymentsDeleted, PoliciesRemoved, SoftDeletedPurged,
        VaultsDrained, MoveCollectionsDrained, Errors.

    .EXAMPLE
        Clear-AzxSubscription -SubscriptionId '00000000-0000-0000-0000-000000000000' -WhatIf

    .EXAMPLE
        Clear-AzxSubscription -SubscriptionId '00000000-0000-0000-0000-000000000000' -Verbose

    .EXAMPLE
        Get-AzSubscription | Where-Object Name -like 'Lab *' | Clear-AzxSubscription -Confirm:$false
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('Id')]
        [ValidateNotNullOrEmpty()]
        [string]$SubscriptionId,

        [Parameter(ValueFromPipelineByPropertyName)]
        [Alias('Name')]
        [string]$SubscriptionName
    )

    begin {
        foreach ($requiredCommand in 'Get-AzContext', 'Set-AzContext', 'Get-AzResourceGroup', 'Remove-AzResourceGroup') {
            if (-not (Get-Command -Name $requiredCommand -ErrorAction Ignore)) {
                throw 'The Az.Accounts and Az.Resources modules are required. Install them with: Install-Module Az.Accounts, Az.Resources'
            }
        }

        $originalContext = Get-AzContext -ErrorAction SilentlyContinue
        if (-not $originalContext) {
            throw 'No Azure context found. Sign in first with Connect-AzAccount.'
        }
    }

    process {
        $result = @{
            SubscriptionName       = $SubscriptionName
            SubscriptionId         = $SubscriptionId
            LocksRemoved           = 0
            ResourceGroupsDeleted  = 0
            DeploymentsDeleted     = 0
            PoliciesRemoved        = 0
            SoftDeletedPurged      = 0
            VaultsDrained          = 0
            MoveCollectionsDrained = 0
            Errors                 = @()
        }

        if ([string]::IsNullOrWhiteSpace($result.SubscriptionName)) {
            $result.SubscriptionName = try {
                (Get-AzSubscription -SubscriptionId $SubscriptionId -ErrorAction Stop).Name
            }
            catch {
                $SubscriptionId
            }
        }

        $target = "$($result.SubscriptionName) [$SubscriptionId]"
        if (-not $PSCmdlet.ShouldProcess($target, 'Delete ALL resources, policies and deployments')) {
            return $result
        }

        try {
            Set-AzContext -SubscriptionId $SubscriptionId -Scope Process -ErrorAction Stop | Out-Null
        }
        catch {
            $result.Errors += "Set context error: $_"
            return $result
        }

        try {
            # Locks first — everything below is blocked while they exist.
            try {
                foreach ($lock in (Get-AzResourceLock -ErrorAction SilentlyContinue | Sort-Object ResourceId)) {
                    Write-Verbose "Removing lock from resource: $($lock.ResourceId)"
                    $lock | Remove-AzResourceLock -ErrorAction Continue -Force -Confirm:$false | Out-Null
                    $result.LocksRemoved++
                }
                if ($result.LocksRemoved -gt 0) {
                    Write-Verbose 'Waiting 10 seconds for locks to be fully removed...'
                    Start-Sleep -Seconds 10
                }
            }
            catch {
                $result.Errors += "Lock removal error: $_"
            }

            # Active SAS exports keep their disks undeletable.
            try {
                if (Get-Command Get-AzDisk -ErrorAction SilentlyContinue) {
                    foreach ($disk in (Get-AzDisk -ErrorAction SilentlyContinue | Where-Object { $_.DiskState -eq 'ActiveSAS' })) {
                        try {
                            Write-Verbose "Revoking access for disk: $($disk.Name)"
                            Revoke-AzDiskAccess -ResourceGroupName $disk.ResourceGroupName -DiskName $disk.Name -ErrorAction Stop | Out-Null
                        }
                        catch {
                            $result.Errors += "Revoke disk access $($disk.Name): $($_.Exception.Message)"
                        }
                    }
                }
            }
            catch {
                $result.Errors += "Disk access revocation error: $_"
            }

            try {
                Write-Verbose 'Draining Recovery Services vaults...'
                if (Get-Command Get-AzRecoveryServicesVault -ErrorAction SilentlyContinue) {
                    foreach ($vault in (Get-AzRecoveryServicesVault -ErrorAction SilentlyContinue)) {
                        Write-Verbose "  Vault: $($vault.Name)"
                        $r = Remove-AzxRecoveryServicesVault -Vault $vault
                        $result.VaultsDrained += $r.Drained
                        $result.Errors += $r.Errors
                    }
                }
            }
            catch {
                $result.Errors += "Recovery Services vault drain error: $_"
            }

            try {
                Write-Verbose 'Draining DataProtection backup vaults...'
                if (Get-Command Get-AzDataProtectionBackupVault -ErrorAction SilentlyContinue) {
                    foreach ($backupVault in (Get-AzDataProtectionBackupVault -ErrorAction SilentlyContinue)) {
                        Write-Verbose "  Backup vault: $($backupVault.Name)"
                        $r = Remove-AzxDataProtectionBackupVault -Vault $backupVault
                        $result.VaultsDrained += $r.Drained
                        $result.Errors += $r.Errors
                    }
                }
            }
            catch {
                $result.Errors += "Backup vault drain error: $_"
            }

            # A plain delete only soft-deletes a workspace and keeps its name reserved
            # for 14 days, so force-delete while the resource still exists.
            try {
                Write-Verbose 'Force-deleting Log Analytics workspaces...'
                if (Get-Command Get-AzOperationalInsightsWorkspace -ErrorAction SilentlyContinue) {
                    foreach ($ws in (Get-AzOperationalInsightsWorkspace -ErrorAction SilentlyContinue)) {
                        Write-Verbose "  Workspace: $($ws.Name)"
                        $r = Remove-AzxLogAnalyticsWorkspace -Workspace $ws
                        $result.SoftDeletedPurged += $r.Purged
                        $result.Errors += $r.Errors
                    }
                }
            }
            catch {
                $result.Errors += "Log Analytics workspace deletion error: $_"
            }

            # Enumerated via REST so no Az.ResourceMover dependency is needed.
            try {
                Write-Verbose 'Draining Azure Resource Mover move collections...'
                $mcResp = Invoke-AzRestMethod -Method GET -Path "/subscriptions/$SubscriptionId/providers/Microsoft.Migrate/moveCollections?api-version=2023-08-01" -ErrorAction Stop
                if ($mcResp.StatusCode -lt 400 -and $mcResp.Content) {
                    foreach ($mc in @(($mcResp.Content | ConvertFrom-Json).value)) {
                        Write-Verbose "  Move collection: $($mc.name)"
                        $r = Remove-AzxResourceMoverMoveCollection -MoveCollectionId $mc.id
                        $result.MoveCollectionsDrained += $r.Drained
                        $result.Errors += $r.Errors
                    }
                }
            }
            catch {
                $result.Errors += "Move collection drain error: $_"
            }

            try {
                Write-Verbose 'Removing resource groups...'
                $rgJobs = @()
                foreach ($rg in (Get-AzResourceGroup -ErrorAction Stop)) {
                    Write-Verbose "  Queueing delete: $($rg.ResourceGroupName)"
                    $rgJobs += Remove-AzResourceGroup -Name $rg.ResourceGroupName -Force -Confirm:$false -AsJob -ErrorAction Continue
                    $result.ResourceGroupsDeleted++
                }
                if ($rgJobs.Count -gt 0) {
                    Write-Verbose "  Waiting for $($rgJobs.Count) resource group deletion(s) to complete..."
                    $rgJobs | Wait-Job | Out-Null
                    $rgJobs | ForEach-Object {
                        if ($_.State -ne 'Completed') {
                            $result.Errors += "RG delete job $($_.Id) state=$($_.State): $($_.ChildJobs[0].JobStateInfo.Reason.Message)"
                        }
                        Remove-Job $_ -Force | Out-Null
                    }
                }
            }
            catch {
                $result.Errors += "Resource group deletion error: $_"
            }

            # Without this, deleted names stay reserved for up to 90 days.
            Write-Verbose 'Purging soft-deleted resources...'
            $purge = Clear-AzxSoftDeletedResources -SubscriptionId $SubscriptionId
            $result.SoftDeletedPurged += $purge.Purged
            $result.Errors += $purge.Errors

            try {
                Write-Verbose 'Removing policy assignments at subscription scope...'
                $subscriptionScope = "/subscriptions/$SubscriptionId"
                # Filter by Id prefix (works across Az.Resources versions; .Scope property shape changed)
                $policyAssignments = Get-AzPolicyAssignment -Scope $subscriptionScope -ErrorAction SilentlyContinue |
                    Where-Object { $_.Id -like "$subscriptionScope/providers/Microsoft.Authorization/policyAssignments/*" }
                foreach ($pa in $policyAssignments) {
                    Write-Verbose "  Deleting policy assignment: $($pa.Name)"
                    Remove-AzPolicyAssignment -Id $pa.Id -ErrorAction Continue | Out-Null
                }
            }
            catch {
                $result.Errors += "Policy assignment removal error: $_"
            }

            try {
                Write-Verbose 'Removing custom policy set definitions at subscription scope...'
                $policySetDefinitions = Get-AzPolicySetDefinition -Custom -ErrorAction SilentlyContinue | Where-Object { $_.Id -like "/subscriptions/$SubscriptionId/*" }
                foreach ($psd in $policySetDefinitions) {
                    Write-Verbose "  Deleting policy set definition: $($psd.Name)"
                    Remove-AzPolicySetDefinition -Id $psd.Id -Force -ErrorAction Continue | Out-Null
                    $result.PoliciesRemoved++
                }
            }
            catch {
                $result.Errors += "Policy set definition removal error: $_"
            }

            try {
                Write-Verbose 'Removing custom policy definitions at subscription scope...'
                $policyDefinitions = Get-AzPolicyDefinition -Custom -ErrorAction SilentlyContinue | Where-Object { $_.Id -like "/subscriptions/$SubscriptionId/*" }
                foreach ($pd in $policyDefinitions) {
                    Write-Verbose "  Deleting policy definition: $($pd.Name)"
                    Remove-AzPolicyDefinition -Id $pd.Id -Force -ErrorAction Continue | Out-Null
                    $result.PoliciesRemoved++
                }
            }
            catch {
                $result.Errors += "Policy definition removal error: $_"
            }

            try {
                Write-Verbose 'Removing subscription-level deployments...'
                foreach ($deployment in (Get-AzSubscriptionDeployment -ErrorAction SilentlyContinue)) {
                    Write-Verbose "  Deleting deployment: $($deployment.DeploymentName)"
                    Remove-AzSubscriptionDeployment -Name $deployment.DeploymentName -ErrorAction Continue | Out-Null
                    $result.DeploymentsDeleted++
                }
            }
            catch {
                $result.Errors += "Subscription deployment removal error: $_"
            }
        }
        finally {
            try {
                Set-AzContext -Context $originalContext -Scope Process -ErrorAction Stop | Out-Null
            }
            catch {
                $result.Errors += "Restore context error: $_"
            }
        }

        return $result
    }
}

#endregion

#region Orphaned role assignments

function Get-AzxPrincipalExistenceState {
    # Internal: returns 'Exists', 'Missing' or 'Unknown' for a directory object id.
    # A permission, throttling or transport failure yields 'Unknown', never 'Missing' —
    # treating those as missing would delete role assignments of live principals.
    # Auth flows from the Az context via Invoke-AzRestMethod; no bearer token is handled.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ObjectId,

        [Parameter(Mandatory)]
        [hashtable]$Cache
    )

    if ($Cache.ContainsKey($ObjectId)) {
        return $Cache[$ObjectId]
    }

    $state = 'Missing'
    # directoryObjects covers users, groups and service principals; the type-specific
    # probes are fallbacks for tenants where only Application.Read.All / User.Read.All
    # is granted.
    foreach ($segment in 'directoryObjects', 'servicePrincipals', 'users') {
        try {
            $response = Invoke-AzRestMethod -Uri "https://graph.microsoft.com/v1.0/$segment/$ObjectId" -Method GET -ErrorAction Stop
        }
        catch {
            $state = 'Unknown'
            continue
        }

        if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300) {
            $state = 'Exists'
            break
        }
        if ($response.StatusCode -ne 404) {
            $state = 'Unknown'
        }
    }

    $Cache[$ObjectId] = $state
    return $state
}

function Remove-AzxOrphanedRoleAssignmentInScope {
    # Internal: single-scope worker. $Cmdlet is the caller's $PSCmdlet so -WhatIf and
    # -Confirm keep working from here.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Scope,

        [Parameter(Mandatory)]
        [hashtable]$Cache,

        [Parameter(Mandatory)]
        [System.Management.Automation.PSCmdlet]$Cmdlet,

        [switch]$PassThru
    )

    Write-Verbose "Scanning scope: $Scope"
    try {
        $assignments = @(Get-AzRoleAssignment -Scope $Scope -ErrorAction Stop)
    }
    catch {
        Write-Warning "Cannot read role assignments at '$Scope': $($_.Exception.Message)"
        return
    }

    $lowerScope = $Scope.ToLowerInvariant()
    foreach ($assignment in $assignments) {
        # Assignments inherited from a parent scope must be removed at their own scope.
        if (-not $assignment.Scope -or -not $assignment.Scope.ToLowerInvariant().StartsWith($lowerScope)) {
            continue
        }
        if ([string]::IsNullOrWhiteSpace($assignment.ObjectId)) {
            continue
        }

        $state = Get-AzxPrincipalExistenceState -ObjectId $assignment.ObjectId -Cache $Cache
        if ($state -eq 'Exists') {
            continue
        }
        if ($state -eq 'Unknown') {
            Write-Warning "Skipping '$($assignment.RoleDefinitionName)' for $($assignment.ObjectId) at $($assignment.Scope): principal lookup failed (missing Graph permissions or throttling)."
            continue
        }

        $target = "$($assignment.RoleDefinitionName) for missing principal $($assignment.ObjectId) at $($assignment.Scope)"
        if ($Cmdlet.ShouldProcess($target, 'Remove orphaned role assignment')) {
            try {
                $assignment | Remove-AzRoleAssignment -ErrorAction Stop | Out-Null
                Write-Verbose "Removed $target"
                if ($PassThru) {
                    $assignment
                }
            }
            catch {
                Write-Error "Failed to remove ${target}: $($_.Exception.Message)"
            }
        }
    }
}

function Remove-AzxOrphanedRoleAssignment {
    <#
    .SYNOPSIS
        Remove role assignments whose principal no longer exists in Entra ID.

    .DESCRIPTION
        Deleting a user, group, service principal or managed identity leaves its role
        assignments behind as entries with an unresolvable object id. This cmdlet
        enumerates role assignments, verifies each principal against Microsoft Graph, and
        removes the assignments whose principal is gone.

        A principal is only treated as missing when Graph answers 404. Permission
        failures, throttling and transport errors mark it Unknown and the assignment is
        SKIPPED with a warning — never deleted. Lookups are cached per object id for the
        duration of the run.

        Assignments inherited from a parent scope are ignored at the child scope; they are
        removed when their own scope is scanned. Graph access requires at least one of
        Directory.Read.All, Application.Read.All or User.Read.All.

    .PARAMETER Scope
        Explicit scopes to scan (management group, subscription, resource group or
        resource ids). Accepts pipeline input. When omitted, scopes are discovered using
        the switches below.

    .PARAMETER ExcludeSubscriptionScope
        Skip the subscription scopes that would otherwise be scanned by default.

    .PARAMETER IncludeManagementGroupScope
        Also scan every management group.

    .PARAMETER IncludeResourceGroupScope
        Also scan every resource group in every subscription. The process-scoped Azure
        context is switched per subscription and restored afterwards.

    .PARAMETER PassThru
        Emit the removed role assignment objects.

    .OUTPUTS
        None by default; the removed role assignments when -PassThru is used.

    .EXAMPLE
        Remove-AzxOrphanedRoleAssignment -WhatIf

        Dry run over every subscription scope.

    .EXAMPLE
        Remove-AzxOrphanedRoleAssignment -IncludeManagementGroupScope -IncludeResourceGroupScope -PassThru

    .EXAMPLE
        Remove-AzxOrphanedRoleAssignment -Scope '/subscriptions/00000000-0000-0000-0000-000000000000' -Confirm:$false
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High', DefaultParameterSetName = 'Discover')]
    [OutputType([void], [object])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, ParameterSetName = 'Scope')]
        [Alias('Id', 'ResourceId')]
        [ValidateNotNullOrEmpty()]
        [string[]]$Scope,

        [Parameter(ParameterSetName = 'Discover')]
        [switch]$ExcludeSubscriptionScope,

        [Parameter(ParameterSetName = 'Discover')]
        [switch]$IncludeManagementGroupScope,

        [Parameter(ParameterSetName = 'Discover')]
        [switch]$IncludeResourceGroupScope,

        [switch]$PassThru
    )

    begin {
        foreach ($requiredCommand in 'Get-AzContext', 'Get-AzRoleAssignment', 'Remove-AzRoleAssignment', 'Invoke-AzRestMethod') {
            if (-not (Get-Command -Name $requiredCommand -ErrorAction Ignore)) {
                throw 'The Az.Accounts and Az.Resources modules are required. Install them with: Install-Module Az.Accounts, Az.Resources'
            }
        }

        $originalContext = Get-AzContext -ErrorAction SilentlyContinue
        if (-not $originalContext) {
            throw 'No Azure context found. Sign in first with Connect-AzAccount.'
        }

        $principalCache = @{}
    }

    process {
        if ($PSCmdlet.ParameterSetName -ne 'Scope') {
            return
        }

        foreach ($scopeValue in $Scope) {
            Remove-AzxOrphanedRoleAssignmentInScope -Scope $scopeValue -Cache $principalCache -Cmdlet $PSCmdlet -PassThru:$PassThru
        }
    }

    end {
        if ($PSCmdlet.ParameterSetName -eq 'Scope') {
            return
        }

        if ($IncludeManagementGroupScope) {
            foreach ($managementGroup in (Get-AzManagementGroup -ErrorAction Stop)) {
                Write-Verbose "Processing management group: $($managementGroup.Name)"
                Remove-AzxOrphanedRoleAssignmentInScope -Scope $managementGroup.Id -Cache $principalCache -Cmdlet $PSCmdlet -PassThru:$PassThru
            }
        }

        if (-not $ExcludeSubscriptionScope) {
            foreach ($subscription in (Get-AzSubscription -ErrorAction Stop)) {
                Write-Verbose "Processing subscription: $($subscription.Name) [$($subscription.Id)]"
                Remove-AzxOrphanedRoleAssignmentInScope -Scope "/subscriptions/$($subscription.Id)" -Cache $principalCache -Cmdlet $PSCmdlet -PassThru:$PassThru
            }
        }

        if ($IncludeResourceGroupScope) {
            try {
                foreach ($subscription in (Get-AzSubscription -ErrorAction Stop)) {
                    # Resource group scopes are only readable from within their own subscription context.
                    Set-AzContext -SubscriptionId $subscription.Id -Scope Process -ErrorAction Stop | Out-Null
                    foreach ($resourceGroup in (Get-AzResourceGroup -ErrorAction Stop)) {
                        Write-Verbose "Processing resource group: $($resourceGroup.ResourceGroupName) in $($subscription.Id)"
                        Remove-AzxOrphanedRoleAssignmentInScope -Scope $resourceGroup.ResourceId -Cache $principalCache -Cmdlet $PSCmdlet -PassThru:$PassThru
                    }
                }
            }
            finally {
                try {
                    Set-AzContext -Context $originalContext -Scope Process -ErrorAction Stop | Out-Null
                }
                catch {
                    Write-Warning "Could not restore the original Azure context: $($_.Exception.Message)"
                }
            }
        }
    }
}

#endregion

Export-ModuleMember -Function @(
    'Move-AzxSubscription',
    'Remove-AzxRecoveryServicesVault',
    'Remove-AzxDataProtectionBackupVault',
    'Remove-AzxLogAnalyticsWorkspace',
    'Remove-AzxResourceMoverMoveCollection',
    'Clear-AzxSoftDeletedResources',
    'Clear-AzxSubscription',
    'Remove-AzxOrphanedRoleAssignment'
)
