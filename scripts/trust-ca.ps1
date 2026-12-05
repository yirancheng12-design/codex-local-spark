# Codex Local Spark — Install Private Root CA into CurrentUser\Root
param([string]$KitRoot = '', [string]$CaFile = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qwen-lib.ps1')
if (-not $KitRoot) { $KitRoot = Split-Path -Parent $PSScriptRoot }
$KitRoot = Resolve-QwenKitRoot -Start $KitRoot
$ca = if ($CaFile) { $CaFile } else { Join-Path (Join-Path $KitRoot 'secrets') 'ca.crt' }
if (-not (Test-Path -LiteralPath $ca)) { Write-Host ('CA certificate not found: ' + $ca) -ForegroundColor Red; exit 1 }
try {
  $r = Import-Certificate -FilePath $ca -CertStoreLocation 'Cert:\CurrentUser\Root'
  Write-Host ('Root CA installed into Cert:\CurrentUser\Root: ' + $r.Thumbprint) -ForegroundColor Green
} catch {
  Write-Host ('CA installation failed: ' + $_.Exception.Message) -ForegroundColor Yellow
  Write-Host 'Non-fatal: toolkit probes use TLS skip-verify when needed.' -ForegroundColor Gray
  exit 1
}
