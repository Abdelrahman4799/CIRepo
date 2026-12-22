#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  One-time setup of one deploy environment (qa, staging or sandbox) on the deploy host (M4 / M5 task 5.3).
  Safe to run again: it only adds what is missing.

.DESCRIPTION
  Each environment gets its own (Task 5.3):
    - folder        <InstallRoot>  (releases, config, backups, logs), locked down with ACLs
    - app process   scheduled task "<AppName>-<Environment>" running as LOCAL SERVICE, started at boot
    - port          -Port (the app listens on 127.0.0.1:<Port> unless APP_URLS says otherwise)
    - database      <AppName>_<Environment> with two SQL logins:
                      <db>_deploy  database owner: backup, migrations, restore (deploy only)
                      <db>_app     read/write data only (the running app)
  New passwords are written ONCE to a file only Administrators can read. Copy them into the GitHub
  environment's secrets, then delete the file.

  Needs: SQL Server (Developer edition is fine for test environments) with "SQL Server and Windows
  Authentication mode", and this script run by a Windows admin who is a SQL Server sysadmin.

.EXAMPLE
  .\Initialize-Environment.ps1 -Environment qa -Port 5081
  .\Initialize-Environment.ps1 -Environment staging -Port 5082
  .\Initialize-Environment.ps1 -Environment sandbox -Port 5089
#>
param(
  [Parameter(Mandatory)][ValidateSet('qa', 'staging', 'sandbox')][string]$Environment,
  [Parameter(Mandatory)][ValidateRange(1024, 65535)][int]$Port,
  [string]$InstallRoot,
  [ValidatePattern('^[a-z][a-z0-9]*$')][string]$AppName = 'cirepo',
  [string]$SqlServer = 'localhost',
  [string]$SqlServiceAccount = 'NT Service\MSSQLSERVER',
  [string]$SecretsDir = 'C:\ProgramData\cirepo-setup',
  [switch]$ResetPasswords
)
$ErrorActionPreference = 'Stop'
if (-not $InstallRoot) { $InstallRoot = "C:\apps\$AppName\$Environment" }
$db = "${AppName}_$Environment"
$deployLogin = "${db}_deploy"
$appLogin = "${db}_app"
$taskName = "$AppName-$Environment"

function Invoke-Icacls([string[]]$Arguments) {
  $out = & icacls.exe @Arguments 2>&1
  if ($LASTEXITCODE -ne 0) { throw "icacls $($Arguments -join ' ') failed: $out" }
}

function New-Password {
  $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#%^*-_+'.ToCharArray()
  $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
  $bytes = New-Object byte[] 28
  $rng.GetBytes($bytes)
  'Aa1!' + (-join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] }))
}

# ---- 1. Folders and permissions
Write-Host "==> Folders under $InstallRoot"
foreach ($d in 'releases', 'config', 'backups', 'logs') { New-Item -ItemType Directory -Force -Path (Join-Path $InstallRoot $d) | Out-Null }
# Only Administrators and SYSTEM (the deploy runner) may change anything. LOCAL SERVICE (the app) may
# read releases and write its logs. SQL Server may write backups. Server config: admins only.
Invoke-Icacls @($InstallRoot, '/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F', '*S-1-5-19:(OI)(CI)RX')
Invoke-Icacls @((Join-Path $InstallRoot 'logs'), '/grant', '*S-1-5-19:(OI)(CI)M')
Invoke-Icacls @((Join-Path $InstallRoot 'backups'), '/grant', "${SqlServiceAccount}:(OI)(CI)M")
Invoke-Icacls @((Join-Path $InstallRoot 'config'), '/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F')

# ---- 2. App process
Write-Host "==> Scheduled task $taskName"
if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
  Write-Host "Exists: kept as it is (it points at the deployed release)."
} else {
  $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\cmd.exe" -Argument '/c exit 0'
  $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\LOCAL SERVICE' -LogonType ServiceAccount -RunLevel Limited
  $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -StartWhenAvailable
  Register-ScheduledTask -TaskName $taskName -Action $action -Trigger (New-ScheduledTaskTrigger -AtStartup) `
    -Principal $principal -Settings $settings -Description "CI-Kit $AppName app, environment $Environment (port $Port)" | Out-Null
  Write-Host "Created. The first deploy points it at a release."
}

# ---- 3. Database and logins
Write-Host "==> Database $db on $SqlServer"
$b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
$b['Data Source'] = $SqlServer; $b['Initial Catalog'] = 'master'; $b['Integrated Security'] = $true; $b['Pooling'] = $false
$conn = New-Object System.Data.SqlClient.SqlConnection $b.ConnectionString
$conn.Open()
function Invoke-Q([string]$Sql, [switch]$Scalar) {
  $cmd = $conn.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = 300
  if ($Scalar) { return $cmd.ExecuteScalar() }
  [void]$cmd.ExecuteNonQuery()
}
$secrets = @{}
try {
  if ([int](Invoke-Q "SELECT CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS int)" -Scalar) -eq 1) {
    throw "SQL Server accepts Windows logins only. Turn on 'SQL Server and Windows Authentication mode' (server properties > Security) and restart SQL Server."
  }
  Invoke-Q "IF DB_ID(N'$db') IS NULL CREATE DATABASE [$db]"
  foreach ($login in $deployLogin, $appLogin) {
    $exists = [int](Invoke-Q "SELECT CASE WHEN SUSER_ID(N'$login') IS NULL THEN 0 ELSE 1 END" -Scalar) -eq 1
    if (-not $exists -or $ResetPasswords) {
      $pw = New-Password
      if ($exists) { Invoke-Q "ALTER LOGIN [$login] WITH PASSWORD = N'$pw'" }
      else { Invoke-Q "CREATE LOGIN [$login] WITH PASSWORD = N'$pw', CHECK_POLICY = ON, DEFAULT_DATABASE = [$db]" }
      $secrets[$login] = $pw
    }
  }
  Invoke-Q "ALTER AUTHORIZATION ON DATABASE::[$db] TO [$deployLogin]"
  $conn.ChangeDatabase($db)
  Invoke-Q "IF USER_ID(N'$appLogin') IS NULL CREATE USER [$appLogin] FOR LOGIN [$appLogin]"
  Invoke-Q "ALTER ROLE db_datareader ADD MEMBER [$appLogin]; ALTER ROLE db_datawriter ADD MEMBER [$appLogin]"
} finally { $conn.Close() }

# ---- 4. Secrets file (admins only) and what to set in GitHub
if ($secrets.Count) {
  New-Item -ItemType Directory -Force -Path $SecretsDir | Out-Null
  Invoke-Icacls @($SecretsDir, '/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F')
  $file = Join-Path $SecretsDir "$Environment-secrets.txt"
  $lines = @("# GitHub > Settings > Environments > $Environment > Environment secrets. Delete this file afterwards.")
  if ($secrets.ContainsKey($deployLogin)) {
    $lines += "DEPLOY_DB_CONNECTION=Server=$SqlServer;Database=$db;User ID=$deployLogin;Password=$($secrets[$deployLogin]);Encrypt=True;TrustServerCertificate=True"
  }
  if ($secrets.ContainsKey($appLogin)) {
    $lines += "APP_DB_CONNECTION=Server=$SqlServer;Database=$db;User ID=$appLogin;Password=$($secrets[$appLogin]);Encrypt=True;TrustServerCertificate=True"
  }
  Set-Content -Path $file -Value $lines -Encoding ASCII
  Write-Warning "New passwords written to $file (Administrators only). Copy them into the '$Environment' environment secrets, then delete the file."
} else {
  Write-Host "Logins already exist: passwords unchanged (use -ResetPasswords for new ones)."
}

Write-Host ""
Write-Host "Set these variables on the GitHub environment '$Environment':"
Write-Host "  INSTALL_ROOT = $InstallRoot"
Write-Host "  APP_PORT     = $Port"
Write-Host "  TASK_NAME    = $taskName"
if ($Environment -eq 'staging') { Write-Host "  BACKUP_REQUIRED = true" }
