@{
    # Module manifest for AzExtensions.
    #
    # Copied by the Dockerfile into /usr/local/share/powershell/Modules/, so every
    # exported cmdlet is auto-discoverable inside the container without Import-Module.

    RootModule        = 'AzExtensions.psm1'
    ModuleVersion     = '1.2.0'
    GUID              = '52c06786-0b7d-4d31-adde-cb55ff3d18ec'

    Author            = 'qxsch'
    CompanyName       = 'qxsch'
    Description       = 'Azx* convenience cmdlets layered on top of the Az modules'

    # PowerShell 7+ only. dotnet/sdk:9.0 base image ships pwsh 7.4.
    PowerShellVersion = '7.4'
    CompatiblePSEditions = @('Core')

    # Explicit exports — every exported function uses the Azx noun prefix.
    FunctionsToExport = @(
        'Move-AzxSubscription',
        'Remove-AzxRecoveryServicesVault',
        'Remove-AzxDataProtectionBackupVault',
        'Remove-AzxLogAnalyticsWorkspace',
        'Remove-AzxResourceMoverMoveCollection',
        'Clear-AzxSoftDeletedResources',
        'Clear-AzxSubscription',
        'Remove-AzxOrphanedRoleAssignment'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()

    PrivateData = @{
        PSData = @{
            Tags       = @('Azure', 'Az', 'admin')
            ProjectUri = 'https://github.com/qxsch/AdminPwsh'
        }
    }
}
