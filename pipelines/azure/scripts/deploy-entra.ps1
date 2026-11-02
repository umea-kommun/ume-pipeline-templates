# Deploys a subscription scoped template with Microsoft Graph resources and returns its outputs.
# Retries deployments that fail while running, such as on Graph replication delays for newly created objects.
# Template and validation errors fail immediately.

# ------------ Parameters ------------
[CmdletBinding()]
param
(
  [Parameter(Mandatory = $true)]
  [String] $deploymentName,

  [Parameter(Mandatory = $true)]
  [String] $location,

  [Parameter(Mandatory = $true)]
  [String] $templateFile,

  [Parameter(Mandatory = $true)]
  [String] $parametersFilePath,

  [Parameter(Mandatory = $false)]
  [String[]] $parameters = @()
)
$ErrorActionPreference = 'Stop'

# ------------ Variables ------------
# Seconds between retries, about 5 minutes in total.
$retryDelaysInSeconds = @(30, 60, 90, 120)

# ------------ Resources ------------
for ($attempt = 0; ; $attempt++) {
  $attemptDeploymentName = "${deploymentName}_$($attempt + 1)"
  Write-Host "Deploying [$attemptDeploymentName]..."

  $ErrorActionPreference = 'Continue'
  $output = az deployment sub create `
    --name $attemptDeploymentName `
    --location $location `
    --template-file $templateFile `
    --parameters $parametersFilePath @parameters `
    --output json 2>&1
  $exitCode = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'

  if ($exitCode -eq 0) {
    $json = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    Write-Host "Deployment [$attemptDeploymentName] succeeded!"
    return ($json | ConvertFrom-Json).properties.outputs
  }

  $message = $output -join "`n"
  if ($message -notmatch 'DeploymentFailed' -or $attempt -ge $retryDelaysInSeconds.Count) {
    throw "Deployment [$attemptDeploymentName] failed: $message"
  }

  $delay = $retryDelaysInSeconds[$attempt]
  Write-Host "##vso[task.logissue type=warning]Deployment [$attemptDeploymentName] failed, retrying in $delay seconds: $message"
  Start-Sleep -Seconds $delay
}
