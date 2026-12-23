# Admin Powershell

## How to use

You can easily run administrative Powershell scripts in a containerized environment.

This gives you 2 main benefits:
 * No installation and maintenance of modules on your host system required
 * Isolation from your host system (Credentials are kept in the container session only --rm esures no leftovers)

Use the following command to start an admin powershell:
```sh
docker run -it -v '.\:/app' --rm  "ghcr.io/qxsch/adminpwsh:latest"
```

The `latest` tag is a multi-platform image for `linux/amd64` and `linux/arm64`. Docker reads the image manifest and automatically pulls the variant matching the host architecture. To override that selection, pass `--platform linux/amd64` or `--platform linux/arm64` to `docker pull` or `docker run`.

## Features

* Latest Powershell version
* Commonly used modules for administration
  * Infrastructure as Code
    * bicep
    * Opentofu (Terraform)
  * [Az Module](https://learn.microsoft.com/en-us/powershell/azure/)
  * [Graph Module](https://learn.microsoft.com/en-us/powershell/microsoftgraph/)
  * [ExchangeOnlineManagement Module](https://learn.microsoft.com/powershell/module/exchange/)
  * [MicrosoftTeams Module](https://learn.microsoft.com/powershell/module/teams/)
  * [SharePoint Online Management Shell](https://learn.microsoft.com/en-us/powershell/sharepoint/sharepoint-online/connect-sharepoint-online)
  * [PNP.Powershell Module](https://pnp.github.io/powershell/)
  * [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/)


## Testing MicroHack lab automation

Start AdminPwsh from the lab's `labautomation` directory using the Docker command above. The image auto-loads `MicrohackJobRunner`, including in `Start-Job` processes. For a checkout without Docker, use PowerShell 7.4+ and `Import-Module .\modules\MicrohackJobRunner\MicrohackJobRunner.psd1` from the repository root, then change to your `labautomation` directory.

Sign in with `Connect-AzAccount -UseDeviceAuthentication` and select a test subscription. If your scripts use Azure CLI or OpenTofu's default authentication, sign in to Azure CLI separately. **These helpers use real Azure resources.** Use a dedicated, disposable resource group: a region or variation change can delete and recreate the entire group, including its backups.

```powershell
$lab = @{
    SubscriptionId      = (Get-AzContext).Subscription.Id
    PreferredLocation   = @('swedencentral')
    AllowedEntraUserIds = @((Get-AzADUser -SignedIn -ErrorAction Stop).Id)
}
$rg = "lab-local-$([guid]::NewGuid().ToString('N'))"
New-AzResourceGroup -Name $rg -Location $lab.PreferredLocation[0] -ErrorAction Stop
if (Test-Path .\shared-deploy-lab.ps1) { & .\shared-deploy-lab.ps1 @lab }
& .\deploy-lab.ps1 @lab -DeploymentType resourcegroup -ResourceGroupName $rg
```

Use `Get-Command -Module MicrohackJobRunner` after import and `Get-Help <command> -Full` for the individual contracts. For an enabled global event hook, run it before the shared hook with all event participants.

* `Update-MhhToken` reports local clients as skipped; it never signs you in. `New-MhhStablePassword` uses a random seed per module instance. Pass a private `-Secret` and the same subscription, resource group and purpose to reproduce a password across sessions.
* `Get-MhhGroupName` requires `-EventId` or `MHH_EVENTID`. `Get-MhhDefaultLabGroup` uses `MHH_EVENTID` and looks up an existing Entra group by mail nickname; it never creates one.
* `Set-MhhManagedIdentityRoleMember` requires `Connect-MgGraph -UseDeviceCode -Scopes 'Application.Read.All','RoleManagement.ReadWrite.Directory'`. It validates the whole batch before granting **Directory Readers** in your tenant. Local tests allow any top-level provider, so verify that your lab uses a supported provider before publishing it.
* `Invoke-MhhTofuCommand` needs OpenTofu on `PATH` and `-ModulePath` on the first call and with `-Clean`. State and variables stay in a temporary workspace per subscription and resource group. Use `Remove-MhhTofuWorkspace` after teardown; it never removes your local Azure CLI login.
* `Invoke-MhhDeploymentWithRegionFallback` skips the remaining variations when a region is blocked. For a SKU or quota failure, it tries another variation first. It waits up to 900 seconds by default to verify purged names are free before redeploying; adjust this with `-PurgeVerifyTimeoutSeconds`.
* `Remove-MhhResourceGroup` targets the active Az subscription. It reports Fabric capacities but does not grant Fabric admin rights or delete tenant workspaces, pipelines or gateways. Clean those up separately before removing their Azure resources. Check `Errors`, `ManifestCaptured` and `SoftDeletedResidual` before redeploying.

## Helpful function to put into your profile
Put the following content into your [Powershell Profile](https://learn.microsoft.com/en-us/powershell/scripting/learn/shell/creating-profiles?view=powershell-7.5):
```pwsh
function AdminPwsh {
    param (
        [string] $Directory = (Get-Location),
        [switch] $StartBash
    )
    $Directory = (Resolve-Path -Path $Directory -ErrorAction Stop).Path
    if(-not (Test-Path -Path $Directory -PathType Container)) {
        throw "The specified path '$Directory' is not a valid directory."
    }
    
    $mountPath = ( $Directory + ":/app" )
    if($StartBash) {
        Write-Host "Starting AdminBash container with mounted directory: $Directory"
        docker run -it -v "$mountPath" --rm  "ghcr.io/qxsch/adminpwsh:latest" /bin/bash
    }
    else {
        Write-Host "Starting AdminPwsh container with mounted directory: $Directory"
        docker run -it -v "$mountPath" --rm  "ghcr.io/qxsch/adminpwsh:latest"
    }
}
```

## Customization - Build your own image

### On Windows with PowerShell
Create the Dockerfile and build the image with the following commands:
```pwsh
# example: install additional modules
prepareDockerfile.ps1 -modules @( "additional.module", "another.module" )

# modify the Dockerfile as needed

# build the image
buildAdminShell.ps1

# test the newly created image
docker run -it -v '.\:/app' --rm  "adminpwsh:latest"
```

### On Linux with Bash
Create the Dockerfile and build the image with the following commands:
```bash
# example: install additional modules
./prepareDockerfile.sh --modules "additional.module,another.module"

# modify the Dockerfile as needed

# build the image
./buildAdminShell.sh

# test the newly created image
docker run -it -v '.\:/app' --rm  "adminpwsh:latest"
```


### `prepareDockerfile.ps1` options

| Parameter | Description | Default |
| --- | --- | --- |
| `-modules` | Additional PowerShell modules to install. Invalid names are ignored and duplicates are skipped. | `@()` |
| `-dockerfilePath` | Custom output path for the generated Dockerfile. | `Dockerfile` in repo root |
| `-skipModuleAz` | Do not install the Az module (also prevents automatic Bicep install). | `False` |
| `-skipModuleGraph` | Skip installing Microsoft.Graph. | `False` |
| `-skipModuleTeams` | Skip installing MicrosoftTeams. | `False` |
| `-skipModuleExchange` | Skip installing ExchangeOnlineManagement. | `False` |
| `-skipModuleSharePoint` | Skip installing Microsoft.Online.SharePoint.PowerShell. | `False` |
| `-skipModulePnP` | Skip installing PnP.PowerShell. | `False` |
| `-skipOpentofuInstallation` | Do not install OpenTofu/Terraform tooling. | `False` |
| `-skipAzureCliInstallation` | Do not install Azure CLI tooling. | `False` |
| `-skipLocalModules` | Do not copy the local `modules` folder into the image. | `False` |

By default all common admin modules plus Bicep and OpenTofu are present; combine the switches above to trim the image or focus on the tooling you need.

Every module folder inside the `modules` directory is copied into `/usr/local/share/powershell/Modules/` in the image, which is part of `$env:PSModulePath`, so those modules are auto-imported on first use.

