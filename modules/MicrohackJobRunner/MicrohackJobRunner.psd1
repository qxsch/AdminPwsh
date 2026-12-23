@{
    RootModule        = 'MicrohackJobRunner.psm1'
    ModuleVersion     = '1.26.0'
    GUID              = 'b9b5f8c4-7a3e-4d4f-8e36-2c0a5d1c4e10'

    Author            = 'microhack-hub'
    CompanyName       = 'microhack-hub'
    Description       = 'Local testing helpers for MicroHack lab automation.'

    PowerShellVersion = '7.4'
    CompatiblePSEditions = @('Core')

    # Explicit exports — anything not listed here is internal to the module.
    FunctionsToExport = @(
        'Get-MhhGroupName',
        'Get-MhhDefaultLabGroup',
        'New-MhhStablePassword',
        'Get-MhhStableHash',
        'Get-MhhLabUser',
        'Update-MhhToken',
        'Invoke-MhhSynchronized',
        'Set-MhhManagedIdentityRoleMember',
        'Invoke-MhhTofuCommand',
        'Remove-MhhTofuWorkspace',
        'Invoke-MhhDeploymentWithRegionFallback',
        'Test-MhhDeploymentFailureRetryable',
        'Remove-MhhResourceGroup',
        'Get-MhhVmSizes',
        'Get-MhhFoundryModelCapacity'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()

    PrivateData = @{
        PSData = @{
            Tags       = @('microhack', 'labautomation')
            ProjectUri = 'https://github.com/qxsch/AdminPwsh'
        }
    }
}
