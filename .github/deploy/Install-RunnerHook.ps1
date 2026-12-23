#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Installs the deploy runner guard (runner-job-started.ps1) for one self-hosted runner and restarts it.

.EXAMPLE
  .\Install-RunnerHook.ps1 -RunnerDir C:\actions-runner\qa -Environment qa -Repository MohamedEmad-CodeLab/CIRepo
#>
param(
  [Parameter(Mandatory)][string]$RunnerDir,
  [Parameter(Mandatory)][ValidateSet('qa', 'staging', 'sandbox')][string]$Environment,
  [Parameter(Mandatory)][ValidatePattern('^[^/]+/[^/]+$')][string]$Repository
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path (Join-Path $RunnerDir '.runner'))) { throw "$RunnerDir is not a configured runner folder (no .runner file)." }

$hookDir = "C:\ProgramData\cirepo-runner-hooks\$Environment"
New-Item -ItemType Directory -Force -Path $hookDir | Out-Null
$out = & icacls.exe $hookDir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' 2>&1
if ($LASTEXITCODE -ne 0) { throw "icacls failed: $out" }
Copy-Item (Join-Path $PSScriptRoot 'runner-job-started.ps1') $hookDir -Force
@{ repository = $Repository; environment = $Environment } | ConvertTo-Json |
  Set-Content (Join-Path $hookDir 'hook-config.json') -Encoding ASCII

$envFile = Join-Path $RunnerDir '.env'
$lines = @()
if (Test-Path $envFile) { $lines = @(Get-Content $envFile | Where-Object { $_ -notmatch '^ACTIONS_RUNNER_HOOK_JOB_STARTED=' }) }
$lines += "ACTIONS_RUNNER_HOOK_JOB_STARTED=$hookDir\runner-job-started.ps1"
Set-Content $envFile $lines -Encoding ASCII

$svc = Get-CimInstance Win32_Service | Where-Object { $_.Name -like 'actions.runner.*' -and $_.PathName -like "*$RunnerDir*" }
if (-not $svc) { throw "No runner service found for $RunnerDir. Configure the runner with --runasservice first." }
Restart-Service -Name $svc.Name
Write-Host "Guard installed for $($svc.Name) ($Environment, $Repository)."
