# Build MoviePilot fnos payload locally, then remote fnpack --nosign on fnOS.
# Each pack bumps fnos/manifest patch version (unless -SkipVersionBump).
# Product lands in releases/moviepilot-<ver>.fpk (and moviepilot.fpk latest copy).
#
# Usage:
#   .\scripts\deploy-fnos.ps1
#   .\scripts\deploy-fnos.ps1 -DownloadFpk
#   .\scripts\deploy-fnos.ps1 -SkipVersionBump
#   .\scripts\deploy-fnos.ps1 -Detach   # nohup on fnOS; PC can power off

param(
  [switch]$DownloadFpk,
  [switch]$SkipVersionBump,
  [switch]$Detach
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$Workspace = Split-Path -Parent $Root
$UseNode = Join-Path $Workspace "tool\use-node.ps1"
. $UseNode
Set-Location $Root

if ($SkipVersionBump) { $env:SKIP_VERSION_BUMP = "1" } else { Remove-Item Env:SKIP_VERSION_BUMP -ErrorAction SilentlyContinue }
if ($DownloadFpk) { $env:DOWNLOAD_FPK = "1" } else { Remove-Item Env:DOWNLOAD_FPK -ErrorAction SilentlyContinue }
if ($Detach) { $env:FPK_DETACH = "1" } else { Remove-Item Env:FPK_DETACH -ErrorAction SilentlyContinue }

Write-Host "==> build payload (no local fnpack)"
node .\scripts\build-payload.js
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$manifest = Get-Content (Join-Path $Root "fnos\manifest") -Raw
if ($manifest -notmatch '(?m)^version\s*=\s*([^\r\n]+)') {
  throw "version not found in fnos/manifest"
}
$ver = $Matches[1].Trim().Trim('"').Trim("'")

$releases = Join-Path $Root "releases"
New-Item -ItemType Directory -Force -Path $releases | Out-Null

$env:LOCAL_PACK = Join-Path $Root "fnos"
$env:LOCAL_FPK_OUT = Join-Path $releases "moviepilot-$ver.fpk"
$env:FPK_PACK_NAME = "fnos"
$env:FPK_VERSION = $ver

Write-Host "==> deploy + remote fnpack on fnOS (version $ver)"
Set-Location (Join-Path $Workspace "tool\ssh-helper")
if (-not (Test-Path ".\node_modules\ssh2")) {
  npm install --omit=dev
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
node .\deploy-fpk-moviepilot.js
exit $LASTEXITCODE
