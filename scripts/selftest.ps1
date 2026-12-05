# Codex Local Spark — 9-Item Responses Protocol Self-Test
# Usage:
#   .\selftest.ps1                                       # Reads kit.env & secrets/codex-api-key.txt
#   .\selftest.ps1 -BaseUrl https://192.168.1.100 -Lane guest
param(
  [string]$EnvFile = '',
  [string]$BaseUrl = '',
  [string]$Model = '',
  [string]$Lane = '',
  [string]$ApiKey = '',
  [string]$OutFile = '',
  [string]$KitRoot = '',
  [switch]$Quiet
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qwen-lib.ps1')

if (-not $KitRoot) { $KitRoot = Split-Path -Parent $PSScriptRoot }
$KitRoot = Resolve-QwenKitRoot -Start $KitRoot
if (-not $EnvFile) {
  $cand = Join-Path $KitRoot 'kit.env'
  if (-not (Test-Path -LiteralPath $cand)) { $cand = Join-Path $KitRoot 'kit.env.example' }
  $EnvFile = $cand
}
$cfg = Read-QwenEnvFile -Path $EnvFile

if (-not $BaseUrl) { $BaseUrl = [string]$cfg['SPARK_BASE'] }
if (-not $BaseUrl) { $BaseUrl = 'https://192.168.1.100' }
if (-not $Lane)    { $Lane    = [string]$cfg['GATE_LANE'] }
if (-not $Model)   { $Model   = [string]$cfg['QWEN_MODEL'] }
if ($Lane -eq 'guest') { $Model = 'qwen-guest' }
if (-not $Model) { $Model = 'qwen' }

if (-not $ApiKey) { $ApiKey = [string]$cfg['QWEN_SPARK_API_KEY'] }
if (-not $ApiKey -or $ApiKey.Length -lt 20 -or $ApiKey.Contains('...')) { $ApiKey = Get-QwenKey -KitRoot $KitRoot }
if (-not $ApiKey) { $ApiKey = [Environment]::GetEnvironmentVariable('QWEN_SPARK_API_KEY', 'User') }
if (-not $ApiKey) { $ApiKey = [Environment]::GetEnvironmentVariable('QWEN_SPARK_API_KEY', 'Process') }
if (-not $ApiKey) { throw 'API key missing: set QWEN_SPARK_API_KEY in kit.env or save key to secrets\codex-api-key.txt' }

$BaseUrl = $BaseUrl.TrimEnd('/')
$script:Hints = @()
$results = New-Object System.Collections.Generic.List[object]
function Add-Result { param($Name, $Ok, $Detail) $results.Add([pscustomobject]@{ Check = $Name; Pass = [bool]$Ok; Detail = [string]$Detail }) }

Write-Host ''
Write-Host ('== Codex Local Spark Self-Test ==  ' + $BaseUrl + '   model=' + $Model + '   lane=' + $Lane) -ForegroundColor Cyan

# 1 & 2) Model catalog & isolation (must expose only local model slugs)
$r = Invoke-QwenJson -BaseUrl $BaseUrl -Path '/codex/v1/models' -Method GET -Key $ApiKey -TimeoutSec 60
$ids = @()
if ($r.json -and $r.json.data) { $ids = @($r.json.data | ForEach-Object { [string]$_.id }) }
Add-Result '1 Model catalog' (($r.status -eq 200) -and ($ids.Count -ge 1)) ('http=' + $r.status + ' ids=' + ($ids -join ',') + ' ' + $r.error)
if ($r.hint) { $script:Hints += $r.hint; Write-Host ('  [Hint] ' + $r.hint) -ForegroundColor Yellow }
$onlyLocal = ($ids.Count -ge 1) -and (@($ids | Where-Object { $_ -notmatch '^(qwen|qwen-guest)$' }).Count -eq 0)
Add-Result '2 Local model isolation' $onlyLocal ('ids=' + ($ids -join ','))

# 3) Non-streaming Responses round-trip
$body = @{ model = $Model; input = 'Reply with exactly: OK'; stream = $false }
$r2 = Invoke-QwenJson -BaseUrl $BaseUrl -Path '/codex/v1/responses' -Body $body -Key $ApiKey -TimeoutSec 240
$ans = Get-QwenAnswerText $r2.json
Add-Result '3 Non-stream response' (($r2.status -eq 200) -and ($ans.Trim().Length -gt 0)) ('http=' + $r2.status + ' answer=' + ($ans -replace '\s', '') + ' ' + $r2.error)

# 4-7) Streaming SSE: output text, reasoning deltas, response.completed, monotonic sequence_number
$body3 = @{ model = $Model; input = 'Explain in one sentence what model you are.'; stream = $true }
$s = Invoke-QwenSse -BaseUrl $BaseUrl -Body $body3 -Key $ApiKey -TimeoutSec 300
Add-Result '4 Stream output text' ($s.text.Length -gt 0) ('chars=' + $s.text.Length + ' http=' + $s.status + ' ' + $s.error)
Add-Result '5 Stream reasoning' ($s.reasoning.Length -gt 0) ('reasoningChars=' + $s.reasoning.Length)
Add-Result '6 Stream completion' ([bool]$s.completed) ('completed=' + $s.completed)
Add-Result '7 Monotonic sequence_number' ([bool]$s.sequenceMonotonic) ('sequenceMonotonic=' + $s.sequenceMonotonic)

# 8) Function tool call round-trip
$toolBody = @{
  model       = $Model
  input       = 'You MUST call the get_weather tool for Beijing; do not guess.'
  stream      = $false
  tools       = @(@{ type = 'function'; name = 'get_weather'; description = 'Query city weather'; parameters = @{ type = 'object'; properties = @{ city = @{ type = 'string' } }; required = @('city') } })
  tool_choice = 'auto'
}
$r4 = Invoke-QwenJson -BaseUrl $BaseUrl -Path '/codex/v1/responses' -Body $toolBody -Key $ApiKey -TimeoutSec 240
$fc = @()
if ($r4.json -and $r4.json.output) { $fc = @($r4.json.output | Where-Object { $_.type -eq 'function_call' }) }
$fcDetail = ''
if ($fc.Count -gt 0) { $fcDetail = [string]$fc[0].name + ' ' + [string]$fc[0].arguments }
Add-Result '8 Function tool call' (($r4.status -eq 200) -and ($fc.Count -gt 0)) ('http=' + $r4.status + ' ' + $fcDetail + ' ' + $r4.error)

# 9) Guest hyphen route (`qwen-guest`) regression check:
#    Guards against Switchyard `routes.toml` registering `qwen_guest` (underscore) without `qwen-guest` (hyphen).
if ($Model -ne 'qwen-guest') {
  $gb = @{ model = 'qwen-guest'; input = 'Reply with exactly: OK'; stream = $false }
  $r5 = Invoke-QwenJson -BaseUrl $BaseUrl -Path '/codex/v1/responses' -Body $gb -Key $ApiKey -TimeoutSec 240
  $ga = Get-QwenAnswerText $r5.json
  Add-Result '9 Guest route (qwen-guest)' (($r5.status -eq 200) -and ($ga.Trim().Length -gt 0)) ('http=' + $r5.status + ' answer=' + ($ga -replace '\s', '') + ' ' + $r5.error)
} else {
  Add-Result '9 Guest route (qwen-guest)' $true 'Covered by Check 3 (running on guest lane)'
}

$allOk = -not (@($results | Where-Object { -not $_.Pass }).Count -gt 0)
if (-not $Quiet) {
  $rows = @($results | ForEach-Object { [pscustomobject]@{ Check = $_.Check; Pass = $(if ($_.Pass) { 'PASS' } else { 'FAIL' }); Detail = $_.Detail } })
  $rows | Format-Table -AutoSize | Out-String -Width 150 | Write-Host
}

$dir = Join-Path $KitRoot 'verify'
if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
if (-not $OutFile) { $OutFile = Join-Path $dir 'selftest-latest.json' }
$record = [pscustomobject]@{
  ok         = [bool]$allOk
  base_url   = $BaseUrl
  model      = $Model
  lane       = $Lane
  transport  = $r.transport
  hints      = @($script:Hints)
  kit_root   = $KitRoot
  checked_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  model_ids  = $ids
  checks     = @($results | ForEach-Object { [pscustomobject]@{ check = $_.Check; pass = [bool]$_.Pass; detail = $_.Detail } })
}
$record | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $OutFile -Encoding UTF8
Write-Host ('Report written to ' + $OutFile) -ForegroundColor DarkGray
if ($allOk) { Write-Host 'CODEX_ENDPOINT_OK' -ForegroundColor Green; exit 0 } else { Write-Host 'SELFTEST_FAILED' -ForegroundColor Red; exit 1 }
