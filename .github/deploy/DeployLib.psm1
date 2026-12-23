#Requires -Version 5.1
<#
  CI-Kit deploy library (milestone M4). Runs on the deploy host (Windows PowerShell 5.1), called by
  Deploy-Release.ps1 from the deploy workflow on the environment's own self-hosted runner.

  Layout of one environment (created by Initialize-Environment.ps1):
    <root>\releases\<package>\   unpacked, checksum-verified packages (never changed after install)
    <root>\config\               server config (secrets), rendered on every deploy
    <root>\backups\              database backups (*.bak)
    <root>\logs\                 app output, one file per start
    <root>\state.json            current build + verified history (rollback targets)
    <root>\deploy.lock           held while a deploy runs

  Order of a deploy (Req 5): 1 backup -> 2 migrations -> 3 switch + health check (switch back on failure).
  A rollback skips 1 and 2: it never touches the database.
#>

$ErrorActionPreference = 'Stop'

function Write-Step([string]$Message) { Write-Host "==> $Message" }

function Set-Prop($Object, [string]$Name, $Value) {
  if ($Object.PSObject.Properties.Name -contains $Name) { $Object.$Name = $Value }
  else { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
}

function Write-Utf8File([string]$Path, [string]$Text) {
  [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
}

# ------------------------------------------------------------------ state

function Get-DeployState([string]$Root) {
  $file = Join-Path $Root 'state.json'
  if (-not (Test-Path $file)) { return [pscustomobject]@{ current = $null; history = @() } }
  $s = Get-Content $file -Raw | ConvertFrom-Json
  if (-not ($s.PSObject.Properties.Name -contains 'current')) { Set-Prop $s 'current' $null }
  if (-not ($s.PSObject.Properties.Name -contains 'history') -or $null -eq $s.history) { Set-Prop $s 'history' @() }
  $s.history = @($s.history)
  return $s
}

function Save-DeployState([string]$Root, $State) {
  $file = Join-Path $Root 'state.json'
  $tmp = "$file.tmp"
  Write-Utf8File $tmp ($State | ConvertTo-Json -Depth 10)
  Move-Item -LiteralPath $tmp -Destination $file -Force
}

function New-StateEntry($Manifest, [string]$Tag, [string]$Via) {
  [pscustomobject]@{
    tag        = $Tag
    build      = [int]$Manifest.build
    sha        = [string]$Manifest.sha
    package    = [string]$Manifest.name
    verifiedAt = $null
    via        = $Via
  }
}

# After a verified switch: the new build becomes current, the old current goes to the top of history.
function Update-StateAfterSwitch($State, $Entry, [int]$MaxHistory = 20) {
  $old = $State.current
  $history = New-Object System.Collections.ArrayList
  if ($old -and $old.package -ne $Entry.package) { [void]$history.Add($old) }
  foreach ($h in @($State.history)) {
    if ($h.package -eq $Entry.package) { continue }
    if ($old -and $h.package -eq $old.package) { continue }
    [void]$history.Add($h)
  }
  $trimmed = @($history | Select-Object -First $MaxHistory)
  return [pscustomobject]@{ current = $Entry; history = $trimmed }
}

# Rollback target: an earlier build that was verified on THIS environment and is still on disk.
# Default: the newest verified build older than the current one (else the most recent other build).
function Select-RollbackTarget($State, [string]$Root, [string]$Target) {
  if (-not $State.current) { throw "Nothing is deployed on this environment yet, so there is nothing to roll back from." }
  $candidates = @($State.history | Where-Object {
      $_.package -ne $State.current.package -and (Test-Path (Join-Path $Root "releases\$($_.package)"))
    })
  if (-not $candidates) { throw "No earlier verified build is on this server to roll back to." }
  $list = ($candidates | ForEach-Object { if ($_.tag) { $_.tag } else { $_.package } }) -join ', '
  if ($Target) {
    $match = $candidates | Where-Object {
      $_.tag -eq $Target -or $_.package -eq $Target -or ($Target.Length -ge 7 -and $_.sha.StartsWith($Target.ToLower()))
    } | Select-Object -First 1
    if (-not $match) { throw "'$Target' is not an earlier verified build on this environment. Choose one of: $list" }
    return $match
  }
  $older = $candidates | Where-Object { [int]$_.build -lt [int]$State.current.build } | Select-Object -First 1
  if ($older) { return $older }
  return $candidates[0]
}

# ------------------------------------------------------------------ lock

function Enter-DeployLock([string]$Root) {
  $lock = Join-Path $Root 'deploy.lock'
  if (Test-Path $lock) {
    $info = Get-Content $lock -Raw | ConvertFrom-Json
    if (Get-Process -Id ([int]$info.pid) -ErrorAction SilentlyContinue) {
      throw "Another deploy is running on this environment (pid $($info.pid), started $($info.started)). Deploys never overlap."
    }
    Write-Warning "Removing a stale deploy lock from $($info.started) (pid $($info.pid) is gone). The state is checked again below."
  }
  Write-Utf8File $lock (@{ pid = $PID; started = (Get-Date).ToString('o'); run = $env:GITHUB_RUN_ID } | ConvertTo-Json)
}

function Exit-DeployLock([string]$Root) {
  Remove-Item -LiteralPath (Join-Path $Root 'deploy.lock') -Force -ErrorAction SilentlyContinue
}

# ------------------------------------------------------------------ package

function Get-Manifest([string]$ReleaseDir) {
  $file = Join-Path $ReleaseDir 'manifest.json'
  if (-not (Test-Path $file)) { throw "manifest.json missing in $ReleaseDir" }
  return Get-Content $file -Raw | ConvertFrom-Json
}

function Test-ReleaseChecksums([string]$ReleaseDir) {
  $sums = Join-Path $ReleaseDir 'SHA256SUMS'
  if (-not (Test-Path $sums)) { throw "SHA256SUMS missing in $ReleaseDir" }
  $bad = 0
  foreach ($line in Get-Content $sums) {
    if (-not $line.Trim()) { continue }
    $hash, $rel = $line -split '\s+', 2
    $rel = $rel.TrimStart('*').Substring(2)
    $file = Join-Path $ReleaseDir $rel
    if (-not (Test-Path -LiteralPath $file) -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLower() -ne $hash) {
      Write-Warning "Checksum failed: $rel"; $bad++
    }
  }
  if ($bad) { throw "$bad file(s) of $(Split-Path $ReleaseDir -Leaf) failed the checksum check. The package was changed on the server." }
}

function Test-FreeSpace([string]$Root, [string]$Zip) {
  $driveName = (Get-Item $Root).PSDrive.Name
  $free = (Get-PSDrive $driveName).Free
  $need = 3 * (Get-Item $Zip).Length + 1GB
  if ($free -lt $need) {
    throw ("Not enough disk space on {0}: {1:N1} GB free, {2:N1} GB needed. Nothing was changed." -f $driveName, ($free / 1GB), ($need / 1GB))
  }
}

# Installs with the package's own install.ps1 (checksums, never overwrites). Re-uses a package that is
# already on the server after checking it again.
function Install-ReleasePackage([string]$Zip, [string]$Root) {
  $name = [IO.Path]::GetFileNameWithoutExtension($Zip)
  $target = Join-Path $Root "releases\$name"
  if (Test-Path $target) {
    Write-Step "$name is already on the server: checking its files again"
    Test-ReleaseChecksums $target
    return $target
  }
  Test-FreeSpace $Root $Zip
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ("inst-" + [guid]::NewGuid())
  New-Item -ItemType Directory -Path $tmp | Out-Null
  try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
      $entry = $z.Entries | Where-Object { $_.FullName -replace '\\', '/' -eq "$name/install.ps1" } | Select-Object -First 1
      if (-not $entry) { throw "install.ps1 not found in $Zip" }
      [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $tmp 'install.ps1'), $true)
    } finally { $z.Dispose() }
    $out = & (Join-Path $tmp 'install.ps1') -Package $Zip -InstallRoot $Root
    $installed = @($out)[-1]
    if (-not (Test-Path $installed)) { throw "install.ps1 did not install the package." }
    # install.ps1 MOVES the unpacked folder out of a temp folder; a move keeps the temp folder's
    # permissions. Reset them to the environment folder's, so the app account can read its files.
    $icacls = & icacls.exe $installed /reset /T /C /Q 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not reset permissions of ${installed}: $icacls" }
    return $installed
  } finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

# ------------------------------------------------------------------ config

# Server config = the package's template + this environment's values. Secrets come from the GitHub
# environment (never from the repo) and are never printed.
function Write-ServerConfig([string]$ReleaseDir, [string]$Root, [string]$AppConnection, [string]$Urls) {
  $template = Join-Path $ReleaseDir 'config\appsettings.Production.template.json'
  if (Test-Path $template) { $cfg = Get-Content $template -Raw | ConvertFrom-Json } else { $cfg = [pscustomobject]@{} }
  if ($AppConnection) {
    if (-not ($cfg.PSObject.Properties.Name -contains 'ConnectionStrings') -or -not $cfg.ConnectionStrings) {
      Set-Prop $cfg 'ConnectionStrings' ([pscustomobject]@{})
    }
    Set-Prop $cfg.ConnectionStrings 'Default' $AppConnection
  }
  Set-Prop $cfg 'Urls' $Urls
  $json = $cfg | ConvertTo-Json -Depth 32
  $unset = [regex]::Matches($json, '"([^"]+)"\s*:\s*"__SET_ON_SERVER__"') | ForEach-Object { $_.Groups[1].Value }
  if ($unset) { throw "Server config still has values to set: $($unset -join ', '). Add them to the deploy before going on." }
  $configDir = Join-Path $Root 'config'
  New-Item -ItemType Directory -Force -Path $configDir | Out-Null
  Write-Utf8File (Join-Path $configDir 'appsettings.Production.json') $json
  Write-Utf8File (Join-Path $ReleaseDir 'app\appsettings.Production.json') $json
}

# ------------------------------------------------------------------ database

function New-SqlConnection([string]$ConnectionString, [string]$Database) {
  # Keys, not properties: PowerShell treats the builder as a dictionary when setting values.
  $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder $ConnectionString
  $b['Pooling'] = $false   # a restore kicks every connection out: never reuse one
  if ($Database) { $b['Initial Catalog'] = $Database }
  $c = New-Object System.Data.SqlClient.SqlConnection $b.ConnectionString
  $c.Open()
  return $c
}

function Invoke-Sql($Connection, [string]$Sql, [hashtable]$Parameters = @{}, [switch]$Scalar, [int]$Timeout = 3600) {
  $cmd = $Connection.CreateCommand()
  $cmd.CommandText = $Sql
  $cmd.CommandTimeout = $Timeout
  foreach ($k in $Parameters.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Parameters[$k]) }
  if ($Scalar) { return $cmd.ExecuteScalar() }
  [void]$cmd.ExecuteNonQuery()
}

function Get-DatabaseName([string]$ConnectionString) {
  $db = [string](New-Object System.Data.SqlClient.SqlConnectionStringBuilder $ConnectionString)['Initial Catalog']
  if (-not $db) { throw "The deploy connection string has no Database (Initial Catalog)." }
  return $db
}

function Format-SqlName([string]$Name) { '[' + $Name.Replace(']', ']]') + ']' }

function Get-AppliedMigrations([string]$ConnectionString) {
  $c = New-SqlConnection $ConnectionString
  try {
    $sql = "IF OBJECT_ID(N'[__EFMigrationsHistory]') IS NULL SELECT N'' ELSE SELECT ISNULL(STRING_AGG(CAST([MigrationId] AS nvarchar(max)), N',') WITHIN GROUP (ORDER BY [MigrationId]), N'') FROM [__EFMigrationsHistory]"
    return [string](Invoke-Sql $c $sql -Scalar)
  } finally { $c.Close() }
}

function Split-SqlBatches([string]$Text) {
  # "GO" alone on a line separates batches (LF or CRLF line endings).
  @([regex]::Split($Text, '(?im)^[ \t]*GO[ \t]*;?[ \t]*\r?$') | Where-Object { $_.Trim() })
}

# Step 1 (Task 4.6)
function Invoke-DbBackup([string]$ConnectionString, [string]$BackupDir, [string]$Label) {
  $db = Get-DatabaseName $ConnectionString
  $file = Join-Path $BackupDir ('{0}-{1}-{2}.bak' -f $db, ($Label -replace '[^A-Za-z0-9.-]', '_'), (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss'))
  $c = New-SqlConnection $ConnectionString
  try {
    $express = [int](Invoke-Sql $c "SELECT CAST(SERVERPROPERTY('EngineEdition') AS int)" -Scalar) -eq 4
    $with = 'COPY_ONLY, CHECKSUM, INIT'
    if (-not $express) { $with += ', COMPRESSION' }
    # WITH CHECKSUM: SQL Server checks every page while writing and fails the backup on a bad page.
    # (RESTORE VERIFYONLY would need CREATE DATABASE permission, which the deploy login must not have.)
    Invoke-Sql $c "BACKUP DATABASE $(Format-SqlName $db) TO DISK = @file WITH $with" @{ '@file' = $file }
  } finally { $c.Close() }
  # SQL Server runs on the deploy host, so the file must now be there.
  if (-not (Test-Path -LiteralPath $file) -or (Get-Item -LiteralPath $file).Length -eq 0) { throw "Backup file $file is missing or empty." }
  return $file
}

# Step 2 (Task 4.7): the whole script runs in ONE transaction with XACT_ABORT, so an error normally
# undoes everything. "Partly applied" = some batch ran outside that transaction, or the applied
# migrations changed although the step failed. Only then is the backup restored.
function Invoke-Migrations([string]$ConnectionString, [string]$SqlFile) {
  $before = Get-AppliedMigrations $ConnectionString
  $batches = Split-SqlBatches ([IO.File]::ReadAllText($SqlFile))
  $outside = $false; $err = $null; $done = 0
  $c = New-SqlConnection $ConnectionString
  try {
    Invoke-Sql $c 'SET XACT_ABORT ON; BEGIN TRANSACTION;'
    foreach ($b in $batches) {
      if ([int](Invoke-Sql $c 'SELECT @@TRANCOUNT' -Scalar) -eq 0) { $outside = $true }
      Invoke-Sql $c $b
      $done++
    }
    $open = [int](Invoke-Sql $c 'SELECT @@TRANCOUNT' -Scalar)
    if ($open -ne 1) { throw "The migration script left $open open transactions (expected 1)." }
    Invoke-Sql $c 'COMMIT TRANSACTION;'
  } catch {
    $err = $_.Exception.Message
    try { if ([int](Invoke-Sql $c 'SELECT @@TRANCOUNT' -Scalar) -gt 0) { Invoke-Sql $c 'ROLLBACK TRANSACTION;' } } catch { }
  } finally { $c.Close() }
  $after = Get-AppliedMigrations $ConnectionString
  [pscustomobject]@{
    ok      = -not $err
    error   = $err
    partial = [bool]($err -and ($outside -or $after -ne $before))
    batches = $batches.Count
    done    = $done
    before  = $before
    after   = $after
  }
}

function Restore-DbBackup([string]$ConnectionString, [string]$BackupFile) {
  $db = Format-SqlName (Get-DatabaseName $ConnectionString)
  $c = New-SqlConnection $ConnectionString 'master'
  try {
    Invoke-Sql $c "ALTER DATABASE $db SET SINGLE_USER WITH ROLLBACK IMMEDIATE"
    try { Invoke-Sql $c "RESTORE DATABASE $db FROM DISK = @file WITH REPLACE, CHECKSUM" @{ '@file' = $BackupFile } }
    finally { Invoke-Sql $c "ALTER DATABASE $db SET MULTI_USER" }
  } finally { $c.Close() }
}

# ------------------------------------------------------------------ app process

# HostMode 'Task' (the server): a scheduled task per environment runs the app as LOCAL SERVICE, starts
# it at boot and restarts it if it stops. HostMode 'Process' is for local tests of this library only.
function Stop-App([string]$Root, [string]$TaskName, [string]$HostMode = 'Task') {
  if ($HostMode -eq 'Task') {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) { throw "Scheduled task '$TaskName' not found. Run Initialize-Environment.ps1 on the server first." }
    if ($t.State -eq 'Running') { Stop-ScheduledTask -TaskName $TaskName }
  }
  $prefix = (Join-Path $Root 'releases').TrimEnd('\') + '\'
  for ($i = 0; $i -lt 30; $i++) {
    $procs = @(Get-CimInstance Win32_Process | Where-Object {
        $_.ExecutablePath -and $_.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
    if (-not $procs) { return }
    foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 1
  }
  throw "The app of this environment did not stop within 30 seconds."
}

function Start-App([string]$Root, [string]$ReleaseDir, [string]$TaskName, [string]$HostMode = 'Task') {
  $manifest = Get-Manifest $ReleaseDir
  $appDir = Join-Path $ReleaseDir 'app'
  $exe = Join-Path $appDir $manifest.entryPoint
  if (-not (Test-Path $exe)) { throw "Entry point not found: $exe" }
  $logs = Join-Path $Root 'logs'
  New-Item -ItemType Directory -Force -Path $logs | Out-Null
  $log = Join-Path $logs ('app-{0}-{1}.log' -f (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss'), $manifest.name)
  if ($HostMode -eq 'Task') {
    $arg = '/s /c ""{0}" >> "{1}" 2>&1"' -f $exe, $log
    $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\cmd.exe" -Argument $arg -WorkingDirectory $appDir
    Set-ScheduledTask -TaskName $TaskName -Action $action | Out-Null
    Start-ScheduledTask -TaskName $TaskName
  } else {
    $p = Start-Process -FilePath $exe -WorkingDirectory $appDir -PassThru -WindowStyle Hidden `
      -RedirectStandardOutput $log -RedirectStandardError "$log.err"
    Write-Utf8File (Join-Path $Root 'app.pid') "$($p.Id)"
  }
  return $log
}

# Task 4.8: the live health page must report the new SHA within the time limit.
function Wait-Health([int]$Port, [string]$ExpectedSha, [int]$TimeoutSec) {
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  $last = 'no answer'
  while ((Get-Date) -lt $deadline) {
    try {
      $r = Invoke-WebRequest -UseBasicParsing "http://127.0.0.1:$Port/health" -TimeoutSec 5
      $sha = ($r.Content | ConvertFrom-Json).sha
      if ($sha -eq $ExpectedSha) { Write-Host "Health OK: $($r.Content)"; return $true }
      $last = "answers with SHA $sha"
    } catch { $last = $_.Exception.Message }
    Start-Sleep -Seconds 2
  }
  Write-Warning "Health page did not show $ExpectedSha within $TimeoutSec s (last: $last)."
  return $false
}

function Save-AppLogs([string]$LogFile, [datetime]$Since, [string]$OutDir) {
  New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
  foreach ($f in @($LogFile, "$LogFile.err")) {
    if (Test-Path $f) {
      Copy-Item $f $OutDir -Force
      Write-Host "::group::App output: $(Split-Path $f -Leaf) (last 100 lines)"
      Get-Content $f -Tail 100 | ForEach-Object { Write-Host $_ }
      Write-Host '::endgroup::'
    }
  }
  try {
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $Since; Level = 1, 2 } -MaxEvents 20 -ErrorAction Stop)
  } catch { $events = @() }
  if ($events) {
    $text = $events | ForEach-Object { "[$($_.TimeCreated.ToString('s'))] $($_.ProviderName): $($_.Message)" }
    Write-Utf8File (Join-Path $OutDir 'windows-application-errors.txt') ($text -join "`r`n`r`n")
    Write-Host '::group::Windows Application log errors since the switch'
    $text | ForEach-Object { Write-Host $_ }
    Write-Host '::endgroup::'
  }
}

# ------------------------------------------------------------------ retention (Task 4.11)

# Never deletes the deployed build or the KeepRollback newest rollback targets. Rollback history then
# only lists builds that are still on disk.
function Invoke-ServerRetention([string]$Root, $State, [int]$KeepReleases = 5, [int]$KeepBackups = 5,
  [int]$KeepRollback = 2, [string]$KeepBackupFile, [int]$LogDays = 30) {
  $protected = @()
  if ($State.current) { $protected += $State.current.package }
  $protected += @($State.history | Select-Object -First $KeepRollback | ForEach-Object { $_.package })

  $releases = Join-Path $Root 'releases'
  if (Test-Path $releases) {
    $dirs = @(Get-ChildItem $releases -Directory | Sort-Object CreationTimeUtc -Descending)
    $newest = @($dirs | Select-Object -First $KeepReleases | ForEach-Object { $_.Name })
    foreach ($d in $dirs) {
      if ($protected -contains $d.Name) { Write-Host "KEEP    release $($d.Name) (deployed or rollback target)"; continue }
      if ($newest -contains $d.Name) { Write-Host "KEEP    release $($d.Name) (newest $KeepReleases)"; continue }
      if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) { Write-Warning "Skipped link $($d.FullName)"; continue }
      Remove-Item -LiteralPath $d.FullName -Recurse -Force
      Write-Host "DELETED release $($d.Name)"
    }
  }
  $State.history = @($State.history | Where-Object { Test-Path (Join-Path $releases $_.package) })

  $backups = Join-Path $Root 'backups'
  if (Test-Path $backups) {
    $files = @(Get-ChildItem $backups -Filter *.bak -File | Sort-Object LastWriteTimeUtc -Descending)
    $i = 0
    foreach ($f in $files) {
      $i++
      if ($i -le $KeepBackups -or ($KeepBackupFile -and $f.FullName -eq $KeepBackupFile)) { continue }
      Remove-Item -LiteralPath $f.FullName -Force
      Write-Host "DELETED backup $($f.Name)"
    }
  }

  $logs = Join-Path $Root 'logs'
  if (Test-Path $logs) {
    Get-ChildItem $logs -File | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$LogDays) } |
      Remove-Item -Force -ErrorAction SilentlyContinue
  }
  return $State
}

# ------------------------------------------------------------------ plan + deploy

# Decides what a run will do before anything changes (the workflow creates the GitHub deployment
# record from this). Deploy + SkipIfOlder: qa never goes back to an older build than it runs.
function Get-DeployPlan([string]$Mode, [string]$Root, [string]$ManifestFile, [string]$Tag, [string]$Target, [switch]$SkipIfOlder) {
  $state = Get-DeployState $Root
  if ($Mode -eq 'Rollback') {
    $t = Select-RollbackTarget $state $Root $Target
    return [pscustomobject]@{ action = 'rollback'; sha = $t.sha; tag = $t.tag; package = $t.package; build = $t.build
      reason = "roll back from $($state.current.package) to $($t.package)" }
  }
  $m = Get-Content $ManifestFile -Raw | ConvertFrom-Json
  if ($SkipIfOlder -and $state.current -and [int]$state.current.build -gt [int]$m.build) {
    return [pscustomobject]@{ action = 'skip'; sha = $m.sha; tag = $Tag; package = $m.name; build = $m.build
      reason = "a newer build ($($state.current.package)) is already deployed" }
  }
  return [pscustomobject]@{ action = 'deploy'; sha = $m.sha; tag = $Tag; package = $m.name; build = $m.build; reason = 'deploy' }
}

function Invoke-Deploy {
  param(
    [ValidateSet('Deploy', 'Rollback')][string]$Mode = 'Deploy',
    [Parameter(Mandatory)][string]$Root,
    [string]$PackageZip,
    [string]$Tag,
    [string]$Target,
    [Parameter(Mandatory)][int]$Port,
    [string]$Urls,
    [int]$HealthTimeoutSec = 90,
    [switch]$BackupRequired,
    [int]$KeepReleases = 5,
    [int]$KeepBackups = 5,
    [int]$KeepRollback = 2,
    [string]$TaskName,
    [ValidateSet('Task', 'Process')][string]$HostMode = 'Task',
    [string]$AppConnection,
    [string]$DeployConnection,
    [Parameter(Mandatory)][string]$LogsOut,
    [switch]$SkipDatabase   # local tests of this library only; Deploy-Release.ps1 never sets it
  )
  if (-not $Urls) { $Urls = "http://127.0.0.1:$Port" }
  if (-not (Test-Path $Root)) { throw "Install root $Root does not exist. Run Initialize-Environment.ps1 first." }
  if (-not $SkipDatabase -and (-not $AppConnection -or -not $DeployConnection)) {
    throw "APP_DB_CONNECTION and DEPLOY_DB_CONNECTION must be set as secrets of this GitHub environment."
  }
  Enter-DeployLock $Root
  try {
    $state = Get-DeployState $Root
    if ($Mode -eq 'Deploy') {
      if (-not $PackageZip -or -not (Test-Path $PackageZip)) { throw "Package not found: $PackageZip. Nothing is rebuilt during a deploy." }
      Write-Step "Install $(Split-Path $PackageZip -Leaf)"
      $releaseDir = Install-ReleasePackage $PackageZip $Root
      $entry = New-StateEntry (Get-Manifest $releaseDir) $Tag 'deploy'
    } else {
      $t = Select-RollbackTarget $state $Root $Target
      $releaseDir = Join-Path $Root "releases\$($t.package)"
      Write-Step "Roll back to $($t.package) (no database backup, no migrations: data is kept)"
      Test-ReleaseChecksums $releaseDir
      $entry = New-StateEntry (Get-Manifest $releaseDir) $t.tag 'rollback'
    }
    Write-ServerConfig $releaseDir $Root $AppConnection $Urls

    $backup = $null
    if ($Mode -eq 'Deploy' -and -not $SkipDatabase) {
      Write-Step 'Step 1/3: back up the database'
      try {
        $backup = Invoke-DbBackup $DeployConnection (Join-Path $Root 'backups') $entry.package
        Write-Host "Backup: $backup"
      } catch {
        if ($BackupRequired) { throw "Database backup failed, so nothing was changed (backup is required here): $($_.Exception.Message)" }
        Write-Warning "Database backup failed (not required here), going on without one: $($_.Exception.Message)"
      }

      Write-Step 'Step 2/3: apply SQL migrations (the old app keeps running)'
      $r = Invoke-Migrations $DeployConnection (Join-Path $releaseDir 'db\migrations.sql')
      if (-not $r.ok) {
        if (-not $r.partial) {
          throw "Migrations failed and were rolled back: nothing changed, the old app is still running. Error: $($r.error)"
        }
        if (-not $backup) {
          throw "Migrations failed after part of them was applied, and there is no backup to restore. The database needs manual repair; the old app is still running. Error: $($r.error)"
        }
        Write-Warning "Migrations failed after part of them was applied. Restoring the backup $backup ..."
        Restore-DbBackup $DeployConnection $backup
        throw "Migrations failed; the partly applied changes were undone by restoring the backup. The old app is still running. Error: $($r.error)"
      }
      Write-Host "Migrations applied ($($r.batches) batches)."
    }

    Write-Step "Step 3/3: switch to $($entry.package) and check the health page"
    $previous = $state.current
    Stop-App $Root $TaskName $HostMode
    $since = Get-Date
    $log = Start-App $Root $releaseDir $TaskName $HostMode
    if (Wait-Health $Port $entry.sha $HealthTimeoutSec) {
      $entry.verifiedAt = (Get-Date).ToUniversalTime().ToString('o')
      $state = Update-StateAfterSwitch $state $entry
      Save-DeployState $Root $state
      Write-Step 'Clean up old releases, backups and logs'
      $state = Invoke-ServerRetention $Root $state $KeepReleases $KeepBackups $KeepRollback $backup
      Save-DeployState $Root $state
      return [pscustomobject]@{ result = 'deployed'; package = $entry.package; sha = $entry.sha }
    }

    Save-AppLogs $log $since $LogsOut
    if ($previous -and (Test-Path (Join-Path $Root "releases\$($previous.package)"))) {
      Write-Warning "Switching back to $($previous.package) ..."
      Stop-App $Root $TaskName $HostMode
      $log2 = Start-App $Root (Join-Path $Root "releases\$($previous.package)") $TaskName $HostMode
      if (Wait-Health $Port $previous.sha $HealthTimeoutSec) {
        throw "Health check failed for $($entry.package): switched back to $($previous.package), which is healthy. See the logs above and the deploy-logs artifact."
      }
      Save-AppLogs $log2 $since $LogsOut
      throw "Health check failed for $($entry.package) AND for $($previous.package) after switching back. The environment is DOWN: see the logs."
    }
    Stop-App $Root $TaskName $HostMode
    throw "Health check failed for $($entry.package) and there is no earlier release to switch back to. See the logs."
  } finally {
    Exit-DeployLock $Root
  }
}

Export-ModuleMember -Function Get-DeployState, Save-DeployState, Update-StateAfterSwitch, Select-RollbackTarget,
  Get-DeployPlan, Invoke-Deploy, Invoke-ServerRetention, Split-SqlBatches, Invoke-Migrations, Invoke-DbBackup,
  Restore-DbBackup, Test-ReleaseChecksums, Install-ReleasePackage, Write-ServerConfig, Stop-App, Start-App, Wait-Health
