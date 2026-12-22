#Requires -Version 5.1
<#
.SYNOPSIS
  Deploy, or roll back, one environment on the deploy host (milestone M4). Called by deploy-env.yml.

.DESCRIPTION
  -Plan     Decide what will happen (deploy / skip / rollback target) and write it to -OutputFile.
            Changes nothing.
  -Mode Deploy    Install the given package, then: 1 back up the database, 2 apply migrations,
                  3 switch and check the health page (switch back automatically if it fails).
  -Mode Rollback  Switch to an earlier verified build that is still on the server. No backup,
                  no migrations: the database and the data saved since are kept.

  Secrets are read from environment variables, never from parameters:
    APP_DB_CONNECTION     connection string the app uses
    DEPLOY_DB_CONNECTION  connection string for backup, migrations and restore (database owner)
#>
param(
  [ValidateSet('Deploy', 'Rollback')][string]$Mode = 'Deploy',
  [switch]$Plan,
  [Parameter(Mandatory)][string]$InstallRoot,
  [string]$PackageZip,
  [string]$ManifestFile,
  [string]$Tag,
  [string]$Target,
  [switch]$SkipIfOlder,
  [int]$Port,
  [string]$Urls,
  [int]$HealthTimeoutSec = 90,
  [string]$BackupRequired = 'false',
  [int]$KeepReleases = 5,
  [int]$KeepBackups = 5,
  [int]$KeepRollback = 2,
  [string]$TaskName,
  [string]$LogsOut,
  [string]$OutputFile = $env:GITHUB_OUTPUT
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DeployLib.psm1') -Force
if (-not $LogsOut) {
  $tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
  $LogsOut = Join-Path $tempRoot 'deploy-logs'
}

function Write-Outputs($Object) {
  $lines = $Object.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }
  $lines | ForEach-Object { Write-Host "  $_" }
  # No BOM: Windows PowerShell's "utf8" adds one, which would corrupt the first output name.
  if ($OutputFile) { [IO.File]::AppendAllText($OutputFile, (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false)) }
}

try {
  if ($Plan) {
    $p = Get-DeployPlan -Mode $Mode -Root $InstallRoot -ManifestFile $ManifestFile -Tag $Tag -Target $Target -SkipIfOlder:$SkipIfOlder
    Write-Host "Plan: $($p.action) ($($p.reason))"
    Write-Outputs $p
    exit 0
  }
  if (-not $Port) { throw '-Port is required.' }
  if (-not $TaskName) { throw '-TaskName is required.' }
  $result = Invoke-Deploy -Mode $Mode -Root $InstallRoot -PackageZip $PackageZip -Tag $Tag -Target $Target `
    -Port $Port -Urls $Urls -HealthTimeoutSec $HealthTimeoutSec -BackupRequired:($BackupRequired -eq 'true') `
    -KeepReleases $KeepReleases -KeepBackups $KeepBackups -KeepRollback $KeepRollback -TaskName $TaskName `
    -AppConnection $env:APP_DB_CONNECTION -DeployConnection $env:DEPLOY_DB_CONNECTION -LogsOut $LogsOut
  Write-Host "Done: $($result.result) $($result.package)"
  Write-Outputs $result
} catch {
  Write-Host "::error::$($_.Exception.Message)"
  exit 1
}
