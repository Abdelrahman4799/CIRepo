<#
.SYNOPSIS
  CI-Kit M4 - deploy or roll back one environment on its Windows server. Runs on that environment's
  self-hosted runner (non-admin, own virtual account). Never builds anything.

.DESCRIPTION
  -Mode deploy   (tasks 4.6-4.8, 4.11)
     1. install the pre-built package (checksums checked)   -> releases\<package>
     2. back up the database (COPY_ONLY, CHECKSUM)            -> backups\  (required with -RequireBackup)
     3. apply db\migrations.sql BEFORE switching the app. On failure: stop, the old app keeps running;
        if the schema changed (partly applied), restore the backup from step 2.
     4. switch IIS to the new release (app_offline, copy into 'current', restart), then poll the health
        page until it shows the new SHA. On timeout: switch back to the previous release, print logs, fail.
     5. record the verified deploy in deployments.json, then clean up old releases and backups
        (never the current or the rollback build).
  -Mode rollback (task 4.10)
     Re-activates an earlier build that is still on the server and had a verified deploy. No database
     restore: data written after the release is kept. Same health check and automatic switch-back.

  Server settings come from the runner's .env (written by server\setup-environment.ps1):
  CI_KIT_ENV_ROOT, CI_KIT_SITE, CI_KIT_PORT. The package config holds ${NAME} variables; step 1 fills them
  with THIS environment's values into the release's app\appsettings.Production.json (and web\config.json if
  the package has one) and stops if any variable has no value. Values come from:
    <env root>\config\settings.json      plain settings such as URLs (ENV_SETTINGS in kit.env)
    <env root>\secrets\credentials.json  secrets (only this environment's runner can read it)
  SQL work uses the environment's deploy login, the app its app login.
#>
param(
  [ValidateSet('deploy','rollback')][string]$Mode = 'deploy',
  [string]$Package,                       # deploy: path to <name>.zip (with <name>.zip.sha256 next to it)
  [int]$Build,                            # rollback: build number to re-activate
  [Parameter(Mandatory)][string]$HealthPath,
  [string]$WebPath = '/ui/',               # the web page and the files it loads must answer too
  [int]$HealthTimeoutSec = 90,
  [int]$KeepReleases = 5,
  [int]$KeepBackups = 5,
  [switch]$RequireBackup,
  [switch]$SkipIfOlder                    # qa auto-deploy: never go back to an older build than the one running
)
$ErrorActionPreference = 'Stop'
$root   = $env:CI_KIT_ENV_ROOT
$port   = $env:CI_KIT_PORT
foreach ($v in 'CI_KIT_ENV_ROOT','CI_KIT_SITE','CI_KIT_PORT') {
  if (-not [Environment]::GetEnvironmentVariable($v)) { throw "$v is not set: run server\setup-environment.ps1 for this runner." }
}
$env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + $env:Path
$current  = Join-Path $root 'current'
$releases = Join-Path $root 'releases'
$backups  = Join-Path $root 'backups'
$stateFile = Join-Path $root 'deployments.json'
$credFile = Join-Path $root 'secrets\credentials.json'
if (-not (Test-Path $credFile)) { throw "No credentials file for this environment: $credFile (run server\setup-environment.ps1)." }
$creds = Get-Content $credFile -Raw | ConvertFrom-Json
# Plain per-environment settings (URLs and the like, not secret): <env root>\config\settings.json.
$settingsFile = Join-Path $root 'config\settings.json'
$values = @{}
if (Test-Path $settingsFile) { (Get-Content $settingsFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $values[$_.Name] = [string]$_.Value } }
foreach ($prop in $creds.PSObject.Properties) {
  if ($values.ContainsKey($prop.Name)) { throw "$($prop.Name) is in both settings.json and credentials.json: keep it in one place." }
  $values[$prop.Name] = [string]$prop.Value
}
$db = $creds.DB_NAME; $sqlSrv = $creds.DB_SERVER
$env:SQLCMDPASSWORD = $creds.DB_DEPLOY_PASSWORD      # sqlcmd reads it from here: never on a command line
$sqlAuth = @('-U', $creds.DB_DEPLOY_USER)

function Write-Step($m) { Write-Host "==> $m" }
function Invoke-Sql([string]$Query, [string]$Database = $db) {
  $out = & sqlcmd -S $sqlSrv @sqlAuth -C -b -d $Database -h -1 -W -Q "SET NOCOUNT ON; $Query" 2>&1
  if ($LASTEXITCODE -ne 0) { throw "SQL failed: $Query`n$($out -join "`n")" }
  ($out | Where-Object { $_ -ne '' }) -join "`n"
}
function Get-SchemaFingerprint {
  # Tables, columns, types, indexes, foreign keys and applied migrations: any partial change alters this hash.
  $rows = Invoke-Sql ("SELECT CONCAT(t.name,'.',c.name,':',ty.name,':',c.max_length,':',c.is_nullable) FROM sys.tables t " +
    "JOIN sys.columns c ON c.object_id=t.object_id JOIN sys.types ty ON ty.user_type_id=c.user_type_id " +
    "UNION ALL SELECT CONCAT('ix:',OBJECT_NAME(object_id),'.',name) FROM sys.indexes WHERE name IS NOT NULL AND OBJECTPROPERTY(object_id,'IsUserTable')=1 " +
    "UNION ALL SELECT CONCAT('fk:',name) FROM sys.foreign_keys ORDER BY 1")
  if ((Invoke-Sql "SELECT CASE WHEN OBJECT_ID('__EFMigrationsHistory') IS NULL THEN 0 ELSE 1 END") -eq '1') {
    $rows += "`n" + (Invoke-Sql "SELECT MigrationId FROM __EFMigrationsHistory ORDER BY 1")
  }
  $bytes = [Text.Encoding]::UTF8.GetBytes($rows)
  -join ([Security.Cryptography.SHA256]::Create().ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') })
}
function Expand-Variables([string]$text, [string]$what) {
  # Replace every ${NAME} with this environment's value (JSON-escaped); stop if one has no value.
  $names = @([regex]::Matches($text, '\$\{([A-Za-z0-9_]+)\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
  $missing = @($names | Where-Object { -not $values.ContainsKey($_) })
  if ($missing) { throw "No value on this server for: $($missing -join ', ') ($what). Add them to $settingsFile (plain settings) or $credFile (secrets)." }
  foreach ($n in $names) { $text = $text.Replace("`${$n}", (($values[$n] | ConvertTo-Json).Trim('"'))) }
  if ($text -match '__SET_ON_SERVER__') { throw "$what still has __SET_ON_SERVER__ values: this package is older than the `${...} variables (CI-Kit M4)." }
  Write-Host "Config: $what filled $($names.Count) variable(s) for $env:CI_KIT_SITE ($($names -join ', '))"
  $text
}
function Write-AppConfig([string]$release) {
  # App: the package's config template -> app\appsettings.Production.json with this environment's values.
  $tpl = Join-Path $release 'config\appsettings.Production.template.json'
  if (-not (Test-Path $tpl)) { throw "The package has no config template: $tpl" }
  Set-Content -Path (Join-Path $release 'app\appsettings.Production.json') -Encoding UTF8 -Value (Expand-Variables (Get-Content $tpl -Raw) 'app config')
  # Web: a runtime config file (web\config.json) is filled the same way, when the package has one.
  $web = Join-Path $release 'web\config.json'
  if (Test-Path $web) {
    $webTpl = Join-Path $release 'web\config.template.json'
    if (-not (Test-Path $webTpl)) { Copy-Item $web $webTpl }
    Set-Content -Path $web -Encoding UTF8 -Value (Expand-Variables (Get-Content $webTpl -Raw) 'web config.json')
  }
}
function Get-State {
  if (Test-Path $stateFile) { @(Get-Content $stateFile -Raw | ConvertFrom-Json) } else { @() }
}
function Add-State($entry) {
  $all = @(Get-State) + $entry
  ConvertTo-Json -InputObject @($all) -Depth 4 | Set-Content $stateFile -Encoding UTF8
}
function Get-CurrentRelease {
  # 'current' is a real folder (IIS serves it); current\release.txt names the release it holds.
  $marker = Join-Path $current 'release.txt'
  if (Test-Path $marker) { (Get-Content $marker -Raw).Trim() } else { $null }
}
function Get-ReleaseSha([string]$release) {
  $m = Join-Path $release 'manifest.json'
  if (Test-Path $m) { (Get-Content $m -Raw | ConvertFrom-Json).sha } else { $null }
}
function Switch-Release([string]$target) {
  # IIS keeps serving the fixed folder 'current' (site root = current\app, /ui = current\web).
  # 1. app_offline.htm stops the app and frees its files  2. copy the release in (robocopy /MIR)
  # 3. remove app_offline.htm: the ASP.NET Core Module starts the new app on the next request.
  $offline = Join-Path $current 'app\app_offline.htm'
  New-Item -ItemType Directory -Force -Path (Join-Path $current 'app'), (Join-Path $current 'web') | Out-Null
  Set-Content $offline '<html><body>Updating, back in a moment.</body></html>'
  Start-Sleep -Seconds 5
  foreach ($part in 'app','web') {
    $src = Join-Path $target $part
    if (-not (Test-Path $src)) { New-Item -ItemType Directory -Force -Path $src | Out-Null }
    & robocopy $src (Join-Path $current $part) /MIR /XF app_offline.htm /R:10 /W:3 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copying $part of $target into $current failed (robocopy $LASTEXITCODE): files may still be locked." }
  }
  $global:LASTEXITCODE = 0      # robocopy 1-7 = success; do not let it become the step's exit code
  Set-Content (Join-Path $current 'release.txt') $target
  Remove-Item $offline
  Write-Host "Switched IIS site $env:CI_KIT_SITE to $target"
}
function Wait-Health([string]$sha, [int]$timeout) {
  $url = "http://localhost:$port$HealthPath"
  $deadline = (Get-Date).AddSeconds($timeout)
  $last = ''
  while ((Get-Date) -lt $deadline) {
    try {
      $r = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 10
      $last = "$($r.StatusCode) $($r.Content)"
      if ($r.StatusCode -eq 200 -and $r.Content -match [regex]::Escape($sha)) { Write-Host "Health OK: $url -> $($r.Content)"; return $true }
    } catch { $last = $_.Exception.Message }
    Start-Sleep -Seconds 3
  }
  Write-Host "::error::Health check did not show $sha within $timeout s at $url. Last answer: $last"
  $false
}
function Test-Web {
  # The API can be healthy while the web page is blank: load the page and every script/style it needs.
  if (-not (Test-Path (Join-Path $current 'web\index.html'))) { Write-Host '::error::Web: this release has no index.html.'; return $false }
  $page = "http://localhost:$port$WebPath"
  $problem = ''
  foreach ($try in 1..3) {
    $problem = ''
    $url = $page
    try {
      $html = (Invoke-WebRequest -UseBasicParsing -Uri $page -TimeoutSec 10).Content
      $refs = @([regex]::Matches($html, '(?i)<(?:script|link)\b[^>]*?\b(?:src|href)\s*=\s*["'']([^"'']+)["'']') | ForEach-Object { $_.Groups[1].Value })
      $files = @($refs | ForEach-Object { [uri]::new([uri]$page, $_) } | Where-Object { $_.Host -eq 'localhost' -and $_.Port -eq [int]$port })
      if (-not ($files | Where-Object { $_.AbsolutePath -like '*.js' })) { throw 'the page loads no script, so it would be blank.' }
      foreach ($f in $files) { $url = "$f"; Invoke-WebRequest -UseBasicParsing -Uri $f -TimeoutSec 10 | Out-Null }
      Write-Host "Web OK: $page and $($files.Count) file(s) it loads"
      return $true
    } catch { $problem = "$url -> $($_.Exception.Message)" }
    Start-Sleep -Seconds 3
  }
  Write-Host "::error::The web page does not load: $problem"
  $false
}
function Show-Logs {
  Write-Host '::group::Server logs (last 20 IIS / ASP.NET Core Module events)'
  try {
    Get-WinEvent -LogName Application -MaxEvents 200 |
      Where-Object { $_.ProviderName -match 'AspNetCore|IIS|\.NET Runtime|Application Error' -and $_.TimeCreated -gt (Get-Date).AddMinutes(-15) } |
      Select-Object -First 20 | ForEach-Object { Write-Host "[$($_.TimeCreated)] $($_.ProviderName): $($_.Message)" }
  } catch { Write-Host "Could not read the event log: $_" }
  Write-Host '::endgroup::'
}
function Invoke-Activate([string]$target, [string]$sha) {
  # Switch to $target and verify; on failure switch back to the previous release automatically.
  $previous = Get-CurrentRelease
  $previousSha = if ($previous) { Get-ReleaseSha $previous } else { $null }
  Switch-Release $target
  if (Wait-Health $sha $HealthTimeoutSec) {
    if (Test-Web) { return $previous }
    # A rollback must stay possible to builds older than this check: report it, do not undo the rollback.
    if ($Mode -eq 'rollback') { Write-Host '::warning::Rolled back, but the web page of this build does not load.'; return $previous }
  }
  Show-Logs
  if ($previous) {
    Write-Step "Switching back to the previous release: $previous"
    Switch-Release $previous
    if ($previousSha) {
      if (Wait-Health $previousSha $HealthTimeoutSec) { Write-Host "Previous release $previousSha is serving again." }
      else { Write-Host '::error::The previous release did not come back healthy either: check the server.' }
    }
  }
  throw "Release $sha failed its health check; switched back to the previous release."
}
function Invoke-Cleanup {
  # Task 4.11: keep the current release, the last 2 verified (rollback) releases and the newest N
  # releases that passed a deploy here. A release that never passed (failed migrations or health)
  # is removed first: it can never be rolled back to.
  $cur = Get-CurrentRelease
  $state = @(Get-State)
  $verified = @($state | Where-Object { $_.status -eq 'verified' } | Sort-Object { [datetime]$_.time } -Descending | Select-Object -ExpandProperty release -Unique)
  $protect = @($cur) + @($verified | Select-Object -First 2)
  $buildOf = { [int](($_.Name -split '-build-')[1] -split '-')[0] }
  $all = @(Get-ChildItem $releases -Directory | Sort-Object $buildOf -Descending)
  $newestVerified = @($all | Where-Object { $verified -contains $_.FullName } | Select-Object -First $KeepReleases | ForEach-Object FullName)
  $keep = $newestVerified + $protect
  foreach ($d in $all) {
    if ($keep -notcontains $d.FullName) {
      $why = if ($verified -contains $d.FullName) { 'old' } else { 'never passed a deploy here' }
      try { Remove-Item $d.FullName -Recurse -Force -ErrorAction Stop; Write-Host "Removed release $($d.Name) ($why)" }
      catch { Write-Host "::warning::Could not remove release $($d.Name): $($_.Exception.Message)" }
    }
  }
  Get-ChildItem $backups -Filter *.bak | Sort-Object LastWriteTime -Descending | Select-Object -Skip $KeepBackups |
    ForEach-Object { Remove-Item $_.FullName -Force; Write-Host "Removed old backup $($_.Name)" }
  Write-Host "Kept releases: $((Get-ChildItem $releases -Directory).Name -join ', ')"
}

# One deploy at a time on this environment, even if two jobs ever reached the server together.
$lock = [IO.File]::Open((Join-Path $root 'deploy.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
  if ($Mode -eq 'deploy') {
    if (-not $Package -or -not (Test-Path $Package)) { throw "Package not found: $Package (deploys never rebuild; publish the release first)." }
    $name = [IO.Path]::GetFileNameWithoutExtension($Package)
    $target = Join-Path $releases $name

    Write-Step "1/5 Install $name"
    if (Test-Path $target) { Write-Host "Already on the server: $target" }
    else {
      $tmp = Join-Path $env:RUNNER_TEMP ("inst-" + [guid]::NewGuid())
      New-Item -ItemType Directory -Path $tmp | Out-Null
      Expand-Archive -Path $Package -DestinationPath $tmp
      $installer = Join-Path $tmp "$name\install.ps1"
      $target = (& $installer -Package $Package -InstallRoot $root | Select-Object -Last 1)
      Remove-Item $tmp -Recurse -Force
      # The release was moved from the runner temp folder and kept that folder's permissions: give it the
      # environment folder's (inherited) permissions, so the app pool can read it and clean-up can remove it.
      & icacls $target /reset /T /C /Q | Out-Null
      $global:LASTEXITCODE = 0
    }
    $manifest = Get-Content (Join-Path $target 'manifest.json') -Raw | ConvertFrom-Json
    $sha = $manifest.sha
    if ($SkipIfOlder) {
      $running = Get-State | Where-Object { $_.status -eq 'verified' } | Select-Object -Last 1
      if ($running -and [int]$running.build -gt [int]$manifest.build) {
        Write-Host "::notice::Skipped: build $($running.build) is already running here, newer than build $($manifest.build)."
        if ($env:GITHUB_OUTPUT) { 'skipped=true' | Out-File -Append -Encoding ascii $env:GITHUB_OUTPUT }
        return
      }
    }
    Write-AppConfig $target

    Write-Step "2/5 Back up database $db"
    $bak = Join-Path $backups ("{0}-before-build-{1}-{2:yyyyMMdd-HHmmss}.bak" -f $db, $manifest.build, (Get-Date))
    try {
      Invoke-Sql "BACKUP DATABASE [$db] TO DISK = N'$bak' WITH COPY_ONLY, INIT, CHECKSUM;" 'master' | Out-Null
      Write-Host "Backup: $bak"
    } catch {
      if ($RequireBackup) { throw "Pre-deploy backup failed (required here): $_" }
      Write-Host "::warning::Backup failed (not required on this environment): $_"; $bak = $null
    }

    Write-Step '3/5 Apply SQL migrations (the old app is still serving)'
    $before = Get-SchemaFingerprint
    $out = & sqlcmd -S $sqlSrv @sqlAuth -C -b -d $db -I -i (Join-Path $target 'db\migrations.sql') 2>&1
    if ($LASTEXITCODE -ne 0) {
      Write-Host ($out -join "`n")
      $after = Get-SchemaFingerprint
      if ($after -ne $before -and $bak) {
        Write-Step 'Migrations were partly applied: restoring the pre-deploy backup'
        Invoke-Sql "ALTER DATABASE [$db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; RESTORE DATABASE [$db] FROM DISK = N'$bak' WITH REPLACE, CHECKSUM; ALTER DATABASE [$db] SET MULTI_USER;" 'master' | Out-Null
        Write-Host "Restored $bak"
      } elseif ($after -ne $before) { Write-Host '::error::Schema changed and there is no backup to restore.' }
      else { Write-Host 'Schema unchanged: nothing to restore.' }
      Add-State @{ build = $manifest.build; sha = $sha; release = $target; time = (Get-Date).ToString('o'); status = 'failed-migrations' }
      throw 'Migrations failed: the app was not switched, the previous release keeps serving.'
    }
    Write-Host 'Migrations applied.'

    Write-Step "4/5 Switch to build $($manifest.build) and check health"
    try { Invoke-Activate $target $sha | Out-Null }
    catch { Add-State @{ build = $manifest.build; sha = $sha; release = $target; time = (Get-Date).ToString('o'); status = 'failed-health' }; throw }
    Add-State @{ build = $manifest.build; sha = $sha; release = $target; time = (Get-Date).ToString('o'); status = 'verified' }

    Write-Step '5/5 Clean up old releases and backups'
    # The release is already live and verified: a clean-up problem is reported, never fails the deploy.
    try { Invoke-Cleanup } catch { Write-Host "::warning::Clean-up incomplete: $($_.Exception.Message)" }
    Write-Host "DEPLOYED build $($manifest.build) ($sha) to $env:CI_KIT_SITE"
  }
  else {
    $entry = Get-State | Where-Object { $_.status -eq 'verified' -and [int]$_.build -eq $Build } | Select-Object -Last 1
    if (-not $entry) { throw "Build $Build has no verified deploy on this environment; only verified builds can be rolled back to." }
    if (-not (Test-Path $entry.release)) { throw "Build $Build is no longer on the server ($($entry.release))." }
    if ((Get-CurrentRelease) -eq $entry.release) { throw "Build $Build is already the running release." }
    Write-Step "Roll back to build $Build (no database restore; data written since is kept)"
    Write-AppConfig $entry.release                 # current credentials of this environment
    Invoke-Activate $entry.release $entry.sha | Out-Null
    Add-State @{ build = [int]$Build; sha = $entry.sha; release = $entry.release; time = (Get-Date).ToString('o'); status = 'verified'; rollback = $true }
    Write-Host "ROLLED BACK to build $Build ($($entry.sha)) on $env:CI_KIT_SITE"
  }
}
finally { $lock.Close() }
# Success: only a thrown error above ends this script with a failure.
exit 0
