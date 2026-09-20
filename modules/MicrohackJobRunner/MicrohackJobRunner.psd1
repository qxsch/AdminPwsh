@{
    # Module manifest for MicrohackJobRunner.
    #
    # Shipped by both job-runner/Dockerfile and global-admin-job-runner/Dockerfile
    # into /usr/local/share/powershell/Modules/, so it is auto-discoverable by
    # entrypoint.ps1, every hack script under /scripts, and any child runspace
    # spawned via Start-Job inside those scripts (PSModulePath is inherited).

    RootModule        = 'MicrohackJobRunner.psm1'
    ModuleVersion     = '1.9.0'
    GUID              = 'b9b5f8c4-7a3e-4d4f-8e36-2c0a5d1c4e10'

    Author            = 'microhack-hub'
    CompanyName       = 'microhack-hub'
    Description       = 'Shared cmdlets for microhack-hub job-runner scripts'

    # PowerShell 7+ only. dotnet/sdk:9.0 base image ships pwsh 7.4.
    PowerShellVersion = '7.4'
    CompatiblePSEditions = @('Core')

    # Explicit exports — anything not listed here is internal to the module.
    FunctionsToExport = @(
        'New-MhhSecurePassword',
        'Invoke-MhhSynchronized',
        'Set-MhhManagedIdentityRoleMember',
        'New-MhhStablePassword',
        'Get-MhhStableHash',
        'Get-MhhGroupName',
        'Get-MhhDefaultLabGroup',
        'Update-MhhToken',
        'Invoke-MhhTofuCommand',
        'Remove-MhhTofuWorkspace',
        'ConvertTo-MhhUtcDateTime',
        'Test-MhhDeploymentFailureRetryable',
        'Invoke-MhhDeploymentWithRegionFallback',
        'Initialize-MhhLabUserCache',
        'Get-MhhLabUser',
        'Get-MhhResourceGroupTeardownPlan',
        'Remove-MhhRecoveryServicesVault',
        'Remove-MhhDataProtectionBackupVault',
        'Remove-MhhLogAnalyticsWorkspace',
        'Remove-MhhResourceMoverMoveCollection',
        'Clear-MhhSoftDeletedResources',
        'Remove-MhhResourceGroup'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()

    PrivateData = @{
        PSData = @{
            Tags       = @('microhack', 'jobrunner', 'internal')
            ProjectUri = 'https://github.com/microsoft/microhack-hub'
        }
    }
}
