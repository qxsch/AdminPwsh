BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '..' 'modules' 'MicrohackJobRunner' 'MicrohackJobRunner.psd1'
    $module = Import-Module $modulePath -Force -PassThru -ErrorAction Stop
    & $module {
        param($root)
        $script:MhhLockRoot = Join-Path $root 'locks'
        $script:MhhTofuRoot = Join-Path $root 'workspaces'
    } $TestDrive
    $subscription = [guid]::NewGuid().ToString()
}

AfterAll {
    if ($module) { Remove-Module $module }
}

Describe 'Local lab helpers' {
    It 'exports only the lab automation commands, even when loaded directly' {
        $expected = @(
            'Get-MhhGroupName', 'Get-MhhDefaultLabGroup', 'New-MhhStablePassword',
            'Get-MhhStableHash', 'Get-MhhLabUser', 'Update-MhhToken', 'Invoke-MhhSynchronized',
            'Set-MhhManagedIdentityRoleMember', 'Invoke-MhhTofuCommand', 'Remove-MhhTofuWorkspace',
            'Invoke-MhhDeploymentWithRegionFallback', 'Test-MhhDeploymentFailureRetryable',
            'Remove-MhhResourceGroup', 'Get-MhhVmSizes', 'Get-MhhFoundryModelCapacity'
        )
        Compare-Object $expected @($module.ExportedCommands.Keys) | Should -BeNullOrEmpty
        $direct = Import-Module $module.Path -AsCustomObject -Force
        Compare-Object $expected @($direct.PSObject.Methods.Where({ $_.Name -like '*-Mhh*' }).Name) | Should -BeNullOrEmpty
    }

    It 'keeps passwords stable within a local lab and separates scopes without external configuration' {
        $scope = @{ SubscriptionId = $subscription; ResourceGroupName = 'one' }
        $first = New-MhhStablePassword @scope
        $first | Should -CMatch '^(?=.*[a-z])(?=.*[A-Z])(?=.*[0-9])[A-Za-z0-9]{16}$'
        (New-MhhStablePassword @scope -AsSecureString | ConvertFrom-SecureString -AsPlainText) | Should -BeExactly $first
        $scope.ResourceGroupName = 'two'
        New-MhhStablePassword @scope | Should -Not -BeExactly $first
    }

    It 'reports only available local clients and rejects an unavailable explicit target' {
        $result = & $module {
            function Get-Command { param($Name) if ($Name -eq 'Get-AzContext') { $Name } }
            Update-MhhToken
        }
        $result.Skipped | Should -Be @('AzPowerShell')
        $result.Refreshed.Count | Should -Be 0
        $result.Rotated | Should -BeFalse
        { & $module { function Get-Command {}; Update-MhhToken -Target OpenTofu } } | Should -Throw '*OpenTofu is not installed*'
    }

    It 'requires an event ID and only looks up the derived mail nickname' {
        $previous = $env:MHH_EVENTID
        try {
            $env:MHH_EVENTID = $null
            { Get-MhhDefaultLabGroup } | Should -Throw '*EventId is required*'
            $env:MHH_EVENTID = 'My local event'
            $names = Get-MhhGroupName -EventId $env:MHH_EVENTID
            $record = & $module {
                function Get-AzADGroup { param($Filter) [pscustomobject]@{ Id = 'group-id'; DisplayName = $Filter } }
                Get-MhhDefaultLabGroup
            }
            $record.DisplayName | Should -Be "mailNickname eq '$($names.GroupName)'"
            $record.ObjectId | Should -Be 'group-id'
        }
        finally { $env:MHH_EVENTID = $previous }
    }

    It 'resolves lab users from Az on demand and caches only successful results' {
        $users = & $module {
            $lookups = [Collections.Generic.List[string]]::new()
            function Get-AzADUser {
                param($ObjectId)
                $lookups.Add($ObjectId)
                if ($lookups.Count -gt 1) { throw 'unexpected duplicate lookup' }
                @{ UserPrincipalName = 'Lab.User@example.org' }
            }
            'user-id', 'USER-ID' | Get-MhhLabUser
        }
        $users.Count | Should -Be 2
        $users[1].ShortName | Should -BeExactly 'lab.user'
    }
}

Describe 'Local Directory Readers assignment' {
    BeforeAll {
        $baseId = "/subscriptions/$subscription/resourceGroups/lab/providers/Example.Custom/widgets"
        $assign = {
            param($baseId, $ids, $writes)
            function Get-MgContext { @{ TenantId = 'local' } }
            function Get-MgServicePrincipal {
                param($Filter)
                foreach ($name in 'first', 'existing') {
                    if ($Filter -like "*'$name'") { [pscustomobject]@{ Id = $name; AlternativeNames = @("$baseId/$name") } }
                }
            }
            function Get-MgDirectoryRole { @{ Id = 'readers' } }
            function New-MgDirectoryRole { throw 'unexpected activation' }
            function Get-MgDirectoryRoleMember { [pscustomobject]@{ Id = 'existing' } }
            function New-MgDirectoryRoleMemberByRef { param($OdataId) $writes.Add($OdataId) }
            $ids | Set-MhhManagedIdentityRoleMember
        }
    }
    BeforeEach { $writes = [Collections.Generic.List[string]]::new() }

    It 'supports other providers and pipeline aliases while deduplicating IDs and memberships' {
        $ids = @([pscustomobject]@{ Id = "$baseId/first" }, "$baseId/FIRST/", "$baseId/existing")
        $results = @(& $module $assign $baseId $ids $writes)
        $results.status | Should -Be @('Assigned', 'AlreadyAssigned')
        $results[0].role | Should -Be 'Directory Readers'
        $results[0].principalId | Should -Be 'first'
        $writes.Count | Should -Be 1
        $writes[0] | Should -BeLike '*/directoryObjects/first'
    }

    It 'rejects the whole batch before any write when the last identity is missing or nested' {
        foreach ($bad in 'missing', 'first/children/item') {
            { & $module $assign $baseId @("$baseId/first", "$baseId/$bad") $writes } | Should -Throw "*$bad*"
        }
        $writes.Count | Should -Be 0
    }
}

Describe 'Deployment and cleanup' {
    It 'restores named deployments without rerunning variations or touching the group' {
        $result = & $module {
            param($file)
            function Get-AzContext { @{ Subscription = @{ Id = 'test' } } }
            function Get-AzResourceGroup { @{ Location = 'eastus'; ProvisioningState = 'Succeeded' } }
            function Get-AzResourceGroupDeployment {
                @{ ProvisioningState = 'Succeeded'; Parameters = @{ vmSize = @{ Value = 'small' } }; Outputs = @{ url = @{ Value = 'endpoint' } } }
            }
            Invoke-MhhDeploymentWithRegionFallback -PreferredLocations westus -ResourceGroupName lab -TemplateFile $file `
                -DeploymentName lab -VariationKeys vmSize -Variations { throw 'unexpected variation lookup' }
        } $modulePath
        $result.Skipped | Should -BeTrue
        $result.Values.vmSize | Should -Be 'small'
        $result.Outputs.url | Should -Be 'endpoint'
        $result.LocationUsed | Should -Be 'eastus'
    }

    It 'skips empty regions and submits a variation with only caller-supplied tags' {
        $result = & $module {
            param($file)
            function Get-AzContext { @{ Subscription = @{ Id = 'test' } } }
            function Get-AzResourceGroup { throw 'ResourceGroupNotFound: not found' }
            function New-AzResourceGroup {
                param($Tag)
                if ($Tag.Count -ne 1 -or $Tag.lab -ne 'test') { throw 'unexpected group tags' }
            }
            function New-AzResourceGroupDeployment {
                param($TemplateParameterObject)
                @{ ProvisioningState = 'Succeeded'; Outputs = @{ size = @{ Value = $TemplateParameterObject.vmSize } } }
            }
            Invoke-MhhDeploymentWithRegionFallback -PreferredLocations westus,eastus -ResourceGroupName lab -TemplateFile $file `
                -DeploymentName lab -VariationKeys vmSize -Tag @{ lab = 'test' } `
                -Variations { param($region) if ($region -eq 'eastus') { @{ vmSize = 'small' } } }
        } $modulePath
        $result.LocationUsed | Should -Be 'eastus'
        $result.Outputs.size | Should -Be 'small'
        $result.Attempts.Count | Should -Be 1
    }

    It 'chooses the next <choice> based on the nested failing resource' -ForEach @(
        @{ choice = 'region'; type = 'Microsoft.Search/searchServices'; outer = 'QuotaExceeded'; expected = 'eastus/large' }
        @{ choice = 'variation'; type = 'Microsoft.Compute/virtualMachines'; outer = 'DeploymentFailed'; expected = 'westus/small' }
    ) {
        $state = @{ submissions = @(); reads = @() }
        $result = & $module {
            param($file, $state, $type, $outer)
            function Get-AzContext { @{ Subscription = @{ Id = 'sub' } } }
            function Get-AzResourceGroup { $state.group }
            function Get-AzResourceGroupDeployment { @{ ProvisioningState = 'Failed' } }
            function New-AzResourceGroup { param($Location) $state.group = @{ Location = $Location } }
            function New-AzResourceGroupDeployment {
                param($TemplateParameterObject)
                $state.submissions += "$($state.group.Location)/$($TemplateParameterObject.size)"
                if ($state.submissions.Count -eq 1) { throw "Code: $outer" }
                @{ ProvisioningState = 'Succeeded' }
            }
            function Get-AzResourceGroupDeploymentOperation {
                param($DeploymentName)
                $state.reads += $DeploymentName
                if ($DeploymentName -eq 'lab') {
                    foreach ($rg in 'lab', 'other') {
                        $name = "nested-$rg"
                        @{ ProvisioningState = 'Failed'; TargetResource = @{
                            ResourceType = 'Microsoft.Resources/deployments'; ResourceName = $name
                            Id = "/subscriptions/sub/resourceGroups/$rg/providers/Microsoft.Resources/deployments/$name"
                        } }
                    }
                }
                else {
                    @{ ProvisioningState = 'Failed'; TargetResource = @{ ResourceType = $type }
                        StatusMessage = @{ error = @{ code = 'InsufficientResourcesAvailable' } } }
                    @{ ProvisioningState = 'Failed'; TargetResource = @{ ResourceType = 'Microsoft.Resources/deployments'; ResourceName = 'LAB' } }
                }
            }
            function Remove-MhhResourceGroup {
                param($PurgeVerifyTimeoutSeconds)
                $state.timeout = $PurgeVerifyTimeoutSeconds
                $state.group = $null
                @{ ManifestCaptured = $true; Errors = @(); SoftDeletedResidual = @() }
            }
            Invoke-MhhDeploymentWithRegionFallback -PreferredLocations westus,eastus -ResourceGroupName lab -TemplateFile $file `
                -DeploymentName lab -Variations @(@{ size = 'large' }, @{ size = 'small' }) -WarningAction SilentlyContinue
        } $modulePath $state $type $outer
        $state.reads | Should -Be @('lab', 'nested-lab')
        $state.submissions | Should -Be @('westus/large', $expected)
        $state.timeout | Should -Be 900
        $result.Attempts[0].TryNextVariation | Should -Be ($choice -eq 'variation')
        if ($choice -eq 'region') { $result.Attempts[0].FailedResourceType | Should -Be $type }
    }

    It 'prioritizes fatal errors over regional failures, and regional failures over SKU failures' {
        $regional = try { throw 'Code: SkuNotAvailable {"errorCode":"AKSCapacityHeavyUsage"}' }
                    catch { Test-MhhDeploymentFailureRetryable -ErrorRecord $_ }
        $regional.MatchedCode | Should -Be 'AKSCapacityHeavyUsage'
        $regional.TryNextVariation | Should -BeFalse
        $fatal = try { throw 'Code=ManagedEnvironmentCapacityHeavyUsageError (Code:AuthorizationFailed)' }
                 catch { Test-MhhDeploymentFailureRetryable -ErrorRecord $_ }
        $fatal.IsRetryable | Should -BeFalse
        $fatal.MatchedCode | Should -Be 'AuthorizationFailed'
    }

    It 'requires two consecutive clean reads after throttling during a slow account purge' {
        $state = @{ seconds = 0; purges = 0; submissions = 0 }
        $result = & $module {
            param($file, $state)
            function Get-AzContext { @{ Subscription = @{ Id = 'sub' } } }
            function Get-AzResourceGroup { @{ Location = 'eastus' } }
            function New-AzResourceGroupDeployment {
                if (++$state.submissions -eq 1) { throw 'Code: FlagMustBeSetForRestore' }
                @{ ProvisioningState = 'Succeeded' }
            }
            function Get-AzResourceGroupDeploymentOperation {
                @{ ProvisioningState = 'Failed'; TargetResource = @{ ResourceType = 'Microsoft.CognitiveServices/accounts'; ResourceName = 'sample' } }
            }
            function Get-MhhUtcNow { [datetime]::UnixEpoch.AddSeconds($state.seconds) }
            function Start-Sleep { param($Seconds) $state.seconds += $Seconds }
            function Get-AzCognitiveServicesAccount {}
            function Get-MhhArmPagedValue {
                if ($state.seconds -eq 330) { return @{ Ok = $false; Status = 429; RetryAfterSeconds = 15 } }
                $items = @(if ($state.seconds -lt 315) { @{ ResourceGroupName = 'lab'; Name = 'sample'; Location = 'eastus' } })
                @{ Ok = $true; Items = $items }
            }
            function Invoke-AzRestMethod {
                param($Method)
                if ($Method -eq 'DELETE') { $state.purges++; return @{ StatusCode = 202 } }
                @{ StatusCode = 404 }
            }
            Invoke-MhhDeploymentWithRegionFallback -PreferredLocations eastus -ResourceGroupName lab -TemplateFile $file -WarningAction SilentlyContinue
        } $modulePath $state
        $result.Success | Should -BeTrue
        $state.purges | Should -Be 1
        $state.submissions | Should -Be 2
        $state.seconds | Should -Be 360
    }

    It 'stops unnamed fallback before recreating a group when purge verification times out' {
        $state = @{ exists = $true; recreated = $false }
        {
            & $module {
                param($file, $state)
                function Get-AzContext { @{ Subscription = @{ Id = 'sub' } } }
                function Get-AzResourceGroup { if ($state.exists) { @{ Location = 'westus' } } }
                function Get-AzResource { [pscustomobject]@{ ResourceType = 'Microsoft.KeyVault/vaults'; Name = 'vault' } }
                function Get-AzResourceLock {}
                function Start-Sleep {}
                function Invoke-AzRestMethod { $state.exists = $false; @{ StatusCode = 202 } }
                function Remove-AzResourceGroup { throw 'unexpected fallback' }
                function Clear-MhhCapturedSoftDeletedResources { param($VerifyTimeoutSeconds) throw "Purge timeout after $VerifyTimeoutSeconds seconds" }
                function New-AzResourceGroup { $state.recreated = $true; throw 'unexpected group recreation' }
                Invoke-MhhDeploymentWithRegionFallback -PreferredLocations eastus -ResourceGroupName lab -TemplateFile $file `
                    -PurgeVerifyTimeoutSeconds 60 -WarningAction SilentlyContinue
            } $modulePath $state
        } | Should -Throw '*Purge timeout after 60 seconds*'
        $state.recreated | Should -BeFalse
    }

    It 'only requests captured Compute types and retries a rejected force delete without them' {
        $state = @{ exists = $true }
        $result = & $module {
            param($state)
            function Get-AzContext { @{ Subscription = @{ Id = 'sub' } } }
            function Get-AzResourceGroup { if ($state.exists) { @{ Location = 'eastus' } } }
            function Get-AzResource { [pscustomobject]@{ ResourceType = 'Microsoft.Compute/virtualMachines'; Name = 'vm' } }
            function Get-AzResourceLock {}
            function Start-Sleep {}
            function Invoke-AzRestMethod { param($Path) $state.path = $Path; @{ StatusCode = 400 } }
            function Remove-AzResourceGroup {
                param([switch]$Force, $ForceDeletionType)
                if ($ForceDeletionType) { throw 'unsupported force deletion' }
                $state.exists = $false
            }
            Remove-MhhResourceGroup -ResourceGroupName lab -WarningAction SilentlyContinue
        } $state
        $state.path | Should -Match 'forceDeletionTypes=Microsoft\.Compute%2FvirtualMachines$'
        $result.Errors.Count | Should -Be 0
    }

    It 'reports Fabric limitations and only purges captured Azure resource names' {
        $deleted = [Collections.Generic.List[string]]::new()
        $result = & $module {
            param($deleted)
            function Get-AzContext { @{ Subscription = @{ Id = 'test' } } }
            function Get-AzResourceGroup { if (-not $deleted.Count) { @{ Location = 'eastus' } } }
            function Get-AzResource {
                [pscustomobject]@{ ResourceType = 'Microsoft.Fabric/capacities'; Name = 'capacity' }
                [pscustomobject]@{ ResourceType = 'Microsoft.KeyVault/vaults'; Name = 'lab-vault' }
            }
            function Get-AzResourceLock {}
            function Start-Sleep {}
            function Invoke-AzRestMethod { param($Path) $deleted.Add($Path); @{ StatusCode = 202 } }
            function Remove-AzResourceGroup { throw 'unexpected fallback' }
            function Get-AzKeyVault { foreach ($name in 'lab-vault', 'other') { @{ VaultName = $name; Location = 'eastus' } } }
            function Remove-AzKeyVault { param($VaultName) $deleted.Add($VaultName) }
            Remove-MhhResourceGroup -ResourceGroupName lab -PurgeVerifyTimeoutSeconds 0 -WarningAction SilentlyContinue
        } $deleted
        $result.Errors -join ' ' | Should -Match 'Fabric'
        $result.FabricWorkspacesDeleted | Should -Be 0
        $result.SoftDeletedPurged | Should -Be 1
        $deleted.Count | Should -Be 2
        $deleted[0] | Should -Be '/subscriptions/test/resourcegroups/lab?api-version=2021-04-01'
        $deleted[1] | Should -Be 'lab-vault'
    }

    It 'rejects cleanup in a different subscription before reading or changing resources' {
        {
            & $module {
                function Get-AzContext { @{ Subscription = @{ Id = 'current' } } }
                function Get-AzResourceGroup { throw 'unexpected lookup' }
                Remove-MhhResourceGroup -ResourceGroupName lab -SubscriptionId other
            }
        } | Should -Throw '*must match the active Az subscription*'
    }
}

Describe 'Read-only capacity planning' {
    It 'returns an array of fitting sizes and excludes blocked and over-quota sizes' {
        $sizes = & $module {
            param($sub)
            function Invoke-AzRestMethod {
                param($Path)
                $items = if ($Path -like '*/usages?*') {
                    foreach ($name in 'cores', 'virtualMachines', 'family') { @{ name = @{ value = $name }; currentValue = 0; limit = 6 } }
                }
                else {
                    @{ resourceType = 'virtualMachines'; name = 'restricted'; restrictions = @(@{ type = 'Location' }) }
                    foreach ($v in 2, 4) {
                        @{ resourceType = 'virtualMachines'; family = 'family'; name = "size$v"; capabilities = @(@{ name = 'vCPUs'; value = "$v" }) }
                    }
                }
                @{ StatusCode = 200; Content = ConvertTo-Json @{ value = @($items) } -Depth 8 }
            }
            Get-MhhVmSizes -Location 'East US' -Sizes restricted,size4,size2 -Count 2 -SubscriptionId $sub
        } $subscription
        ($sizes -is [array]) | Should -BeTrue
        $sizes.Count | Should -Be 1
        $sizes[0].VmSize | Should -Be 'size2'
        $sizes[0].Status | Should -Be 'Fits'
        $sizes[0].Region.Contains('DataQuality') | Should -BeFalse
    }

    It 'rounds Foundry capacity to the offered step and rejects a minimum above quota' {
        $plans = & $module {
            param($sub)
            function Invoke-AzRestMethod {
                param($Path)
                $item = switch -Wildcard ($Path) {
                    '*/models?*' {
                        $sku = @{ name = 'GlobalStandard'; usageName = 'units'; capacity = @{ minimum = 10; step = 10 } }
                        @{ kind = 'OpenAI'; model = @{ format = 'OpenAI'; name = 'sample'; version = '1'; skus = @($sku) } }
                    }
                    '*/usages?*' { @{ name = @{ value = 'units' }; limit = 50; currentValue = 13 } }
                    '*/modelCapacities?*' { @{ properties = @{ skuName = 'GlobalStandard'; availableCapacity = 37 } } }
                    default { throw "Unexpected request: $Path" }
                }
                @{ StatusCode = 200; Content = ConvertTo-Json @{ value = @($item) } -Depth 8 }
            }
            foreach ($minimum in 10, 35) {
                Get-MhhFoundryModelCapacity -Location eastus -Model sample -Version 1 -Sku GlobalStandard `
                    -Target 50 -Minimum $minimum -SubscriptionId $sub
            }
        } $subscription
        $plans[0].Capacity | Should -Be 30
        $plans[1].Status | Should -Be 'Blocked'
        $plans[1].Reason.Code | Should -Be 'QuotaExhausted'
        $plans[1].Reason.RegionChangeHelps | Should -BeFalse
    }
}

Describe 'Local OpenTofu workspaces' {
    It 'isolates state, reuses variables, handles native failures and leaves the local login alone' {
        $source = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'module')
        Set-Content -LiteralPath (Join-Path $source 'main.tf') -Value '# fixture'
        Set-Content -LiteralPath (Join-Path $source 'terraform.tfstate') -Value 'unrelated state'
        $runs = & $module {
            param($sub, $source)
            $pwsh = Get-Command pwsh -CommandType Application | Select-Object -First 1
            function Get-Command { param($Name) if ($Name -eq 'tofu') { $pwsh } }
            $options = @{ SubscriptionId = $sub; SkipCredentialRefresh = $true }
            $read = @('-NoProfile', '-Command', @'
if ((Test-Path terraform.tfstate) -or -not (Test-Path main.tf)) { exit 2 }
(Get-Content mhh.auto.tfvars.json -Raw | ConvertFrom-Json).label
$env:ARM_SUBSCRIPTION_ID
'@)
            try {
                Invoke-MhhTofuCommand @options -ResourceGroupName one -ModulePath $source -Clean -Variable @{ label = 'first' } -ArgumentList $read
                Invoke-MhhTofuCommand @options -ResourceGroupName two -ModulePath $source -Clean -Variable @{ label = 'second' } -ArgumentList $read
                Remove-MhhTofuWorkspace -SubscriptionId $sub -ResourceGroupName two -IncludeAzCliContext
                Invoke-MhhTofuCommand @options -ResourceGroupName ONE -ArgumentList $read
                Invoke-MhhTofuCommand @options -ResourceGroupName one -IgnoreExitCode -ArgumentList @('-NoProfile', '-Command', 'exit 3')
                Invoke-MhhTofuCommand @options -ResourceGroupName one -IgnoreExitCode -TimeoutSeconds 1 -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep 10')
            }
            finally {
                foreach ($group in 'one', 'two') { Remove-MhhTofuWorkspace $sub $group | Out-Null }
            }
        } $subscription $source.FullName
        $runs[0].Output | Should -Be @('first', $subscription)
        $runs[1].WorkingDirectory | Should -Not -Be $runs[0].WorkingDirectory
        $runs[2].Removed | Should -BeTrue
        $runs[2].AzCliRemoved | Should -BeFalse
        $runs[3].Output | Should -Be $runs[0].Output
        $runs[4].ExitCode | Should -Be 3
        $runs[5].TimedOut | Should -BeTrue
        $runs[5].Success | Should -BeFalse
        { Remove-MhhTofuWorkspace $subscription '..' } | Should -Throw '*Invalid ResourceGroupName*'
    }
}
