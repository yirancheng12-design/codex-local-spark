# Codex Local Spark — Quick-Start Entry Point (Installs if missing, runs 9-item self-test, shows status)
param([switch]$Force)
$ErrorActionPreference = 'Stop'
$kit = $null
foreach ($c in @((Split-Path -Parent $PSScriptRoot), (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))) {
  if ($c -and ((Test-Path -LiteralPath (Join-Path $c 'kit.env')) -or (Test-Path -LiteralPath (Join-Path $c 'kit.env.example')))) { $kit = $c; break }
}
if (-not $kit) { $kit = Split-Path -Parent $PSScriptRoot }
$home0 = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
$conf = Join-Path $home0 'config.toml'
$installed = (Test-Path -LiteralPath $conf) -and ((Get-Content -LiteralPath $conf -Raw) -match 'QWEN-SPARK KIT BEGIN')
if (-not $installed -or $Force) {
  Write-Host 'First-time setup: running installer...' -ForegroundColor Cyan
  & (Join-Path $kit 'scripts\install.ps1') -KitRoot $kit -SkipSelfTest
  if ($LASTEXITCODE -ne 0) { exit 1 }
} else {
  Write-Host 'Provider already installed; proceeding to 9-item self-test.' -ForegroundColor Cyan
}
Write-Host ''
Write-Host 'Running 9-item Responses self-test...' -ForegroundColor Cyan
& (Join-Path $kit 'scripts\selftest.ps1') -KitRoot $kit
$testRc = $LASTEXITCODE
if ($testRc -ne 0) { Write-Host '  Self-test reported failures; inspect docs\04-troubleshooting-pitfalls.md.' -ForegroundColor Red }
Write-Host ''
& (Join-Path $PSScriptRoot 'switch-model.ps1') -Action status
$profileName = 'qwen-spark'
$envf = Join-Path $kit 'kit.env'
if (-not (Test-Path -LiteralPath $envf)) { $envf = Join-Path $kit 'kit.env.example' }
$q2 = [string][char]34
if (Test-Path -LiteralPath $envf) { $m0 = Select-String -LiteralPath $envf -Pattern '^PROFILE_NAME=(.+)$' | Select-Object -First 1; if ($m0) { $profileName = $m0.Matches[0].Groups[1].Value.Trim() } }
$rawConf = ''
if (Test-Path -LiteralPath $conf) { $rawConf = [IO.File]::ReadAllText($conf) }
$pat = '(?m)^model_provider = ' + $q2 + [regex]::Escape($profileName) + $q2
if ($rawConf -and -not ($rawConf -match $pat)) {
  Write-Host '  Tip: Your default Codex model was preserved. Run `switch-local.cmd` to make Qwen default,' -ForegroundColor Yellow
  Write-Host ('       or launch on demand with: codex --profile ' + $profileName) -ForegroundColor Yellow
}
Write-Host ''
Write-Host 'Convenience launchers in repository root:' -ForegroundColor Green
Write-Host '  switch-local.cmd    switch-guest.cmd    switch-cloud.cmd' -ForegroundColor White
Write-Host '  list-models.cmd     model-status.cmd    selftest-windows.cmd' -ForegroundColor White
