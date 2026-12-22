<#
.SYNOPSIS
  Offline installer for a CI-Kit release package (milestone M3). Uses local files only: no download.

.DESCRIPTION
  1. Checks the zip against <zip>.sha256 when that file is next to it.
  2. Unpacks to a temp folder and checks every file against SHA256SUMS.
  3. Moves the package to <InstallRoot>\releases\<package name>. An installed package is never overwritten.
  4. Server config lives in <InstallRoot>\config. On first install it is created from the template
     (fill in the __SET_ON_SERVER__ values). It is then copied into the release's app folder.
  Prints the path of the installed release. Switching traffic to it is the deploy step (M4).

.EXAMPLE
  .\install.ps1 -Package D:\drop\cirepo-build-12-1a2b3c4.zip -InstallRoot D:\apps\cirepo
#>
param(
  [Parameter(Mandatory)][string]$Package,
  [Parameter(Mandatory)][string]$InstallRoot
)
$ErrorActionPreference = 'Stop'
$Package = (Resolve-Path $Package).Path
$name = [IO.Path]::GetFileNameWithoutExtension($Package)

$sidecar = "$Package.sha256"
if (Test-Path $sidecar) {
  $want = ((Get-Content $sidecar -Raw).Trim() -split '\s+')[0].ToLower()
  $have = (Get-FileHash $Package -Algorithm SHA256).Hash.ToLower()
  if ($want -ne $have) { throw "Package checksum mismatch: $Package" }
  Write-Host "Package checksum OK."
}

$releases = Join-Path $InstallRoot 'releases'
$target = Join-Path $releases $name
if (Test-Path $target) { throw "Already installed (packages are never overwritten): $target" }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("pkg-" + [guid]::NewGuid())
Expand-Archive -Path $Package -DestinationPath $tmp
$unpacked = Join-Path $tmp $name
if (-not (Test-Path (Join-Path $unpacked 'SHA256SUMS'))) { throw "SHA256SUMS missing in the package." }

$bad = 0
foreach ($line in Get-Content (Join-Path $unpacked 'SHA256SUMS')) {
  if (-not $line.Trim()) { continue }
  $hash, $rel = $line -split '\s+', 2
  $rel = $rel.TrimStart('*').Substring(2)   # './path' -> 'path'
  $file = Join-Path $unpacked $rel
  if (-not (Test-Path -LiteralPath $file) -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLower() -ne $hash) {
    Write-Warning "Checksum failed: $rel"; $bad++
  }
}
if ($bad) { Remove-Item $tmp -Recurse -Force; throw "$bad file(s) failed the checksum check." }
Write-Host "All files match SHA256SUMS."

New-Item -ItemType Directory -Force -Path $releases | Out-Null
Move-Item $unpacked $target
Remove-Item $tmp -Recurse -Force

$config = Join-Path $InstallRoot 'config'
New-Item -ItemType Directory -Force -Path $config | Out-Null
$serverConfig = Join-Path $config 'appsettings.Production.json'
$template = Join-Path $target 'config\appsettings.Production.template.json'
if (-not (Test-Path $serverConfig) -and (Test-Path $template)) {
  Copy-Item $template $serverConfig
  Write-Warning "Created $serverConfig from the template. Replace every __SET_ON_SERVER__ value before going live."
}
if (Test-Path $serverConfig) { Copy-Item $serverConfig (Join-Path $target 'app\appsettings.Production.json') -Force }

Write-Host "Installed $name to $target"
$target
