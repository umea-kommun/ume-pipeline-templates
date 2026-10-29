# Syncs app role assignments on service principals with the desired assignments:
# creates missing assignments and removes assignments that are not desired.
# Each assignment entry: { servicePrincipalObjectId, appRoleId, principals: [{ type, objectId }] }.
# Supports -WhatIf to log the changes without applying them.

# ------------ Parameters ------------
[CmdletBinding(SupportsShouldProcess = $true)]
param
(
  [Parameter(Mandatory = $true)]
  [AllowEmptyCollection()]
  [Object[]] $assignments
)
$ErrorActionPreference = 'Stop'

# ------------ Variables ------------
$graphBaseUri = 'https://graph.microsoft.com/v1.0'
$supportedPrincipalTypes = @('Group')
# Seconds between retries on Request_ResourceNotFound, about 5 minutes in total.
$retryDelaysInSeconds = @(10, 20, 30, 60, 60, 60, 60)

# ------------ Functions ------------
Function Invoke-Graph($method, $uri, $body) {
  $ErrorActionPreference = 'Continue'

  $arguments = @('rest', '--method', $method, '--url', $uri, '--output', 'json')
  if ($null -ne $body) {
    $bodyFile = New-TemporaryFile
    $body | ConvertTo-Json -Compress | Set-Content -Path $bodyFile.FullName
    $arguments += @('--headers', 'Content-Type=application/json', '--body', "@$($bodyFile.FullName)")
  }

  for ($attempt = 0; ; $attempt++) {
    $output = az @arguments 2>&1

    if ($LASTEXITCODE -eq 0) {
      $json = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
      if ([string]::IsNullOrWhiteSpace($json)) {
        return $null
      }
      return $json | ConvertFrom-Json
    }

    $message = $output -join "`n"
    if ($message -notmatch 'Request_ResourceNotFound' -or $attempt -ge $retryDelaysInSeconds.Count) {
      throw "Graph request [$method $uri] failed: $message"
    }

    $delay = $retryDelaysInSeconds[$attempt]
    Write-Host "Graph object not found yet, retrying in $delay seconds..."
    Start-Sleep -Seconds $delay
  }
}

Function Get-AppRoleAssignments($servicePrincipalObjectId) {
  $appRoleAssignments = @()
  $uri = "$graphBaseUri/servicePrincipals/$servicePrincipalObjectId/appRoleAssignedTo"

  while ($uri) {
    $page = Invoke-Graph 'get' $uri
    $appRoleAssignments += $page.value
    $uri = $page.'@odata.nextLink'
  }

  return $appRoleAssignments
}

Function Get-AssignmentKey($appRoleId, $principalId) {
  return "$appRoleId|$principalId".ToLowerInvariant()
}

# ------------ Resources ------------
$failures = @()

foreach ($servicePrincipalAssignments in ($assignments | Group-Object -Property servicePrincipalObjectId)) {
  $servicePrincipalObjectId = $servicePrincipalAssignments.Name
  try {
    Write-Host "Syncing app role assignments for service principal [$servicePrincipalObjectId]..."

    $desired = @(
      foreach ($assignment in $servicePrincipalAssignments.Group) {
        foreach ($principal in $assignment.principals) {
          if ($principal.type -notin $supportedPrincipalTypes) {
            throw "Unsupported principal type [$($principal.type)]. Supported: $($supportedPrincipalTypes -join ', ')"
          }
          [PSCustomObject]@{
            appRoleId   = $assignment.appRoleId
            principalId = $principal.objectId
          }
        }
      }
    )
    $current = @(Get-AppRoleAssignments $servicePrincipalObjectId)

    if ($desired.Count -eq 0 -and $current.Count -gt 0) {
      throw "No desired assignments for service principal [$servicePrincipalObjectId], which has $($current.Count). Refusing to remove all access."
    }

    $desiredKeys = @($desired | ForEach-Object { Get-AssignmentKey $_.appRoleId $_.principalId })
    $currentKeys = @($current | ForEach-Object { Get-AssignmentKey $_.appRoleId $_.principalId })

    foreach ($assignment in $desired) {
      if ((Get-AssignmentKey $assignment.appRoleId $assignment.principalId) -in $currentKeys) {
        continue
      }
      $target = "principal [$($assignment.principalId)], app role [$($assignment.appRoleId)]"
      if ($PSCmdlet.ShouldProcess($target, 'Create app role assignment')) {
        $created = Invoke-Graph 'post' "$graphBaseUri/servicePrincipals/$servicePrincipalObjectId/appRoleAssignedTo" @{
          principalId = $assignment.principalId
          resourceId  = $servicePrincipalObjectId
          appRoleId   = $assignment.appRoleId
        }
        Write-Host "Created app role assignment for principal [$($created.principalId)] ($($created.principalDisplayName)), app role [$($created.appRoleId)]"
      }
    }

    foreach ($assignment in $current) {
      if ((Get-AssignmentKey $assignment.appRoleId $assignment.principalId) -in $desiredKeys) {
        continue
      }
      $target = "principal [$($assignment.principalId)] ($($assignment.principalDisplayName)), app role [$($assignment.appRoleId)]"
      if ($PSCmdlet.ShouldProcess($target, 'Remove app role assignment')) {
        Write-Host "Removing app role assignment for $target..."
        Invoke-Graph 'delete' "$graphBaseUri/servicePrincipals/$servicePrincipalObjectId/appRoleAssignedTo/$($assignment.id)" | Out-Null
      }
    }

    Write-Host "Synced app role assignments for service principal [$servicePrincipalObjectId]"
  }
  catch {
    Write-Host "##vso[task.logissue type=error]Failed to sync app role assignments for service principal [$servicePrincipalObjectId]: $_"
    $failures += $servicePrincipalObjectId
  }
}

if ($failures.Count -gt 0) {
  throw "Failed to sync app role assignments for $($failures.Count) service principal(s): $($failures -join ', ')"
}
