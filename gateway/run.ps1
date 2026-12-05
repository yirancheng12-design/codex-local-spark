$ErrorActionPreference='Stop'
$gateway=Join-Path $PSScriptRoot 'gateway.mjs'
$log=Join-Path $PSScriptRoot 'gateway.log'
$node=''
$cmdNode=Get-Command node -ErrorAction SilentlyContinue
if ($cmdNode) { $node=$cmdNode.Source }
if (-not $node) {
  $hit=@(Get-ChildItem -LiteralPath 'C:\Program Files\WindowsApps' -Filter 'node.exe' -Recurse -File -ErrorAction SilentlyContinue |
         Where-Object { $_.FullName -like '*node\bin\*' -or $_.FullName -like '*cua_node\bin\*' } | Select-Object -First 1)
  if ($hit.Count -gt 0) { $node=$hit[0].FullName }
}
if (-not $node) { throw 'node.exe not found; install Node.js 20+ or run install-gateway.ps1 -NodePath <path>' }
$internet=Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
$server=[string]$internet.ProxyServer
if ($internet.ProxyEnable -and $server -match '^(?:https?://)?(?<loopback>(?:127\.0\.0\.1|localhost):[0-9]{2,5})$') {
  $env:CODEX_LOCAL_GATEWAY_HTTPS_PROXY='http://'+$Matches.loopback
}
function Write-GatewayLog([string]$Message) {
  $line='[{0:o}] {1}{2}' -f [DateTimeOffset]::Now,$Message,[Environment]::NewLine
  try { [IO.File]::AppendAllText($log,$line,[Text.UTF8Encoding]::new($false)) }
  catch { Write-Warning ('Gateway log unavailable: '+$_.Exception.GetType().Name) }
}
$delay=1
while ($true) {
  if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -gt 2MB) {
    try { Move-Item -LiteralPath $log -Destination ($log+'.previous') -Force }
    catch { Write-Warning ('Gateway log rotation failed: '+$_.Exception.GetType().Name) }
  }
  $clock=[Diagnostics.Stopwatch]::StartNew()
  Write-GatewayLog "Starting gateway process (supervisor PID $PID)."
  $previousErrorPreference=$ErrorActionPreference
  $ErrorActionPreference='Continue'
  try {
    & $node $gateway 2>&1 | ForEach-Object { Write-GatewayLog ([string]$_) }
    $result=$LASTEXITCODE
  } finally {
    $ErrorActionPreference=$previousErrorPreference
  }
  if ($clock.Elapsed.TotalSeconds -ge 30) { $delay=1 }
  Write-GatewayLog "Gateway process exited (code $result). Restarting in $delay s."
  Start-Sleep -Seconds $delay
  if ($clock.Elapsed.TotalSeconds -lt 30) { $delay=[Math]::Min(10,$delay*2) }
}
