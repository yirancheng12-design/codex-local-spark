# Codex Local Spark — Atomic Default Model Switcher
# Actions: local | guest | cloud | status | list | effort
# Safely mutates ONLY root keys (`model`, `model_provider`, `model_reasoning_effort`) in `~/.codex/config.toml`
# via `Set-QwenCodexDefault` (staged write + concurrency check + `config.toml.before-switch` backup).
param(
  [ValidateSet('local', 'guest', 'cloud', 'status', 'list', 'effort')]
  [string]$Action = 'status',
  [string]$CodexHome = '',
  [string]$ProfileName = '',
  [string]$Effort = '',
  [string]$KitRoot = '',
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\qwen-lib.ps1')

function Say { param([string]$M, [string]$Color = 'Gray') Write-Host $M -ForegroundColor $Color }
function Die { param([string]$M) Write-Host ('Error: ' + $M) -ForegroundColor Red; exit 1 }

if (-not $KitRoot) {
  $cand = @((Split-Path -Parent $PSScriptRoot), (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
  $KitRoot = $null
  foreach ($c in $cand) { if ($c -and ((Test-Path -LiteralPath (Join-Path $c 'kit.env')) -or (Test-Path -LiteralPath (Join-Path $c 'kit.env.example')))) { $KitRoot = $c; break } }
  if (-not $KitRoot) { $KitRoot = Split-Path -Parent $PSScriptRoot }
}
$KitRoot = Resolve-QwenKitRoot -Start $KitRoot
$envPath = Join-Path $KitRoot 'kit.env'
if (-not (Test-Path -LiteralPath $envPath)) { $envPath = Join-Path $KitRoot 'kit.env.example' }
$cfg = Read-QwenEnvFile -Path $envPath
if (-not $ProfileName) { $ProfileName = [string]$cfg['PROFILE_NAME']; if (-not $ProfileName) { $ProfileName = 'qwen-spark' } }
if (-not $CodexHome) {
  if ($env:CODEX_HOME) { $CodexHome = $env:CODEX_HOME } else { $CodexHome = Join-Path $env:USERPROFILE '.codex' }
}
$conf = Join-Path $CodexHome 'config.toml'
if (-not (Test-Path -LiteralPath $conf)) { Die ('Config not found: ' + $conf + ' (run install-windows.cmd first)') }
$backupFile = Join-Path $CodexHome 'qwen-spark-switch-backup.json'

function Apply-Defaults {
  param([string]$M, [string]$P, [string]$E, [string[]]$Clear = @())
  $r = Set-QwenCodexDefault -ConfigPath $conf -Model $M -Provider $P -Effort $E -ClearKeys $Clear -BackupFile $backupFile -DryRun:$DryRun
  if ($DryRun) { Say '  (DryRun) Resulting config.toml:' 'Yellow'; Write-Host $r.text; return $r }
  if (-not $r.changed) { Say '  No change needed (already active)' 'DarkGray'; return $r }
  Say ('  Updated ' + $conf + ' (previous file saved as config.toml.before-switch)') 'Green'
  Say ('  Root keys updated in-place: ' + $r.inplace + ', added: ' + @($r.added).Count + ', cleared: ' + @($Clear).Count) 'DarkGray'
  return $r
}

function Show-Current {
  $c = Get-QwenCodexDefault -ConfigPath $conf
  $m = [string]$c.model; $pr = [string]$c.model_provider; $e = [string]$c.model_reasoning_effort
  $who = 'Codex built-in default (OpenAI Cloud)'
  if ($pr -eq $ProfileName -and $m -eq 'qwen') { $who = 'Local Qwen Spark · Owner lane (8 concurrent slots)' }
  elseif ($pr -eq $ProfileName -and $m -eq 'qwen-guest') { $who = 'Local Qwen Spark · Guest lane (2 concurrent slots, zero owner contention)' }
  elseif ($pr) { $who = 'provider=' + $pr + ' / model=' + $m }
  Say 'Current Codex Default Selection:' 'Cyan'
  Say ('  ' + $who) 'White'
  Say ('  model = "' + $m + '"   model_provider = "' + $pr + '"   model_reasoning_effort = "' + $e + '"') 'White'
  $all = [IO.File]::ReadAllText($conf)
  $hasProvider = ([regex]::Matches($all, ('(?m)^\[model_providers\.' + [regex]::Escape($ProfileName) + '\]'))).Count -gt 0
  Say ('  Provider [' + $ProfileName + '] configured: ' + $(if ($hasProvider) { 'Yes' } else { 'No (run install-windows.cmd)' })) 'DarkGray'
  $ov = @(Get-ChildItem -LiteralPath $CodexHome -Filter '*.config.toml' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
  if ($ov.Count -gt 0) { Say ('  Available --profile overlays: ' + (($ov | ForEach-Object { $_ -replace '\.config\.toml$', '' }) -join ', ')) 'DarkGray' }
  $dup = 0
  foreach ($k in @('model', 'model_provider', 'model_reasoning_effort')) {
    $rootPart = $all
    $t = [regex]::Match($all, '(?m)^[ \t]*\[')
    if ($t.Success) { $rootPart = $all.Substring(0, $t.Index) }
    $rn = @([regex]::Matches($rootPart, ('(?m)^[ \t]*' + [regex]::Escape($k) + '[ \t]*=[ \t]*("[^"\r\n]*"|''[^''\r\n]*'')[ \t]*$'))).Count
    if ($rn -gt 1) { $dup = $dup + 1; Say ('  WARNING: Root key "' + $k + '" appears ' + $rn + ' times; Codex will fail to parse config.toml!') 'Red' }
  }
  if ($dup -eq 0) { Say '  Root TOML key check: 0 duplicates (valid)' 'DarkGray' }
}

switch ($Action) {
  'status' { Show-Current; exit 0 }

  'list' {
    Say 'Available models on Spark endpoint (live):' 'Cyan'
    $key = Get-QwenKey -KitRoot $KitRoot
    if (-not $key) { $key = [Environment]::GetEnvironmentVariable('QWEN_SPARK_API_KEY', 'User') }
    $base = [string]$cfg['SPARK_BASE']
    if (-not $base) { $base = 'https://192.168.1.100' }
    $m = Invoke-QwenJson -BaseUrl $base -Path '/codex/v1/models' -Method GET -Key $key -TimeoutSec 25
    if ($m.status -ne 200) { $t = Get-QwenTunnelUrl -KitRoot $KitRoot; if ($t) { $base = $t; $m = Invoke-QwenJson -BaseUrl $t -Path '/codex/v1/models' -Method GET -Key $key -TimeoutSec 25 } }
    if ($m.status -ne 200) {
      Say ('  Spark unreachable (http=' + $m.status + ' ' + $m.error + ')' + $(if ($m.hint) { '; ' + $m.hint } else { '' })) 'Yellow'
      Say '  Offline root switching (local / guest / cloud / effort) remains available.' 'Gray'
    } else {
      $rows = @()
      foreach ($x in @($m.json.data)) { $rows += [pscustomobject]@{ Model = $x.id; Details = $x.owned_by } }
      $c = Invoke-QwenJson -BaseUrl $base -Path '/codex/catalog' -Method GET -Key $key -TimeoutSec 25
      if ($c.status -eq 200 -and $c.json -and $c.json.models) {
        foreach ($cm in @($c.json.models)) {
          $lv = @($cm.supported_reasoning_levels | ForEach-Object { $_.effort }) -join '/'
          $rows += [pscustomobject]@{ Model = $cm.slug; Details = ($cm.display_name + ' | ctx=' + $cm.context_window + ' | effort=' + $lv) }
        }
      }
      $rows | Format-Table -AutoSize | Out-String -Width 150 | Write-Host
      Say ('  Endpoint: ' + $base) 'DarkGray'
    }
    exit 0
  }

  'local' {
    $e = $(if ($Effort) { $Effort } else { 'medium' })
    $null = Apply-Defaults -M 'qwen' -P $ProfileName -E $e
    if (-not $DryRun) { Show-Current }
    Say '  Note: Restart Codex Desktop / CLI for new root defaults to take effect.' 'DarkGray'
    exit 0
  }

  'guest' {
    $e = $(if ($Effort) { $Effort } else { 'medium' })
    $null = Apply-Defaults -M 'qwen-guest' -P $ProfileName -E $e
    if (-not $DryRun) { Show-Current }
    Say '  Guest lane active: capped at 2 concurrent slots so owner capacity is never starved.' 'DarkGray'
    exit 0
  }

  'cloud' {
    $snap = $null
    if (Test-Path -LiteralPath $backupFile) { try { $snap = [IO.File]::ReadAllText($backupFile) | ConvertFrom-Json } catch { $snap = $null } }
    if ($snap -and ($snap.model -or $snap.model_provider)) {
      $clear = @()
      if (-not $snap.model) { $clear += 'model' }
      if (-not $snap.model_provider) { $clear += 'model_provider' }
      if (-not $snap.model_reasoning_effort) { $clear += 'model_reasoning_effort' }
      $null = Apply-Defaults -M ([string]$snap.model) -P ([string]$snap.model_provider) -E ([string]$snap.model_reasoning_effort) -Clear $clear
      Say ('  Restored pre-switch defaults: model="' + [string]$snap.model + '"  model_provider="' + [string]$snap.model_provider + '"') 'Green'
    } else {
      $null = Apply-Defaults -Clear @('model', 'model_provider', 'model_reasoning_effort')
      Say '  Cleared local root model keys; Codex reverted to built-in OpenAI Cloud defaults.' 'Yellow'
    }
    if (-not $DryRun) { Show-Current }
    exit 0
  }

  'effort' {
    if (-not $Effort) { Die 'Specify -Effort (e.g. -Effort medium; supported: none/low/medium/xhigh)' }
    $allow = @('none', 'low', 'medium', 'xhigh')
    $key = Get-QwenKey -KitRoot $KitRoot
    if (-not $key) { $key = [Environment]::GetEnvironmentVariable('QWEN_SPARK_API_KEY', 'User') }
    $base = [string]$cfg['SPARK_BASE']; if (-not $base) { $base = 'https://192.168.1.100' }
    $c = Invoke-QwenJson -BaseUrl $base -Path '/codex/catalog' -Method GET -Key $key -TimeoutSec 20
    if ($c.status -ne 200) { $t = Get-QwenTunnelUrl -KitRoot $KitRoot; if ($t) { $c = Invoke-QwenJson -BaseUrl $t -Path '/codex/catalog' -Method GET -Key $key -TimeoutSec 20 } }
    if ($c.status -eq 200 -and $c.json -and $c.json.models) {
      $lv = @(@($c.json.models[0].supported_reasoning_levels) | ForEach-Object { [string]$_.effort })
      if ($lv.Count -gt 0) { $allow = $lv }
    }
    if ($allow -notcontains $Effort) { Die ('Unsupported effort "' + $Effort + '"; allowed: ' + ($allow -join '/')) }
    $cur = Get-QwenCodexDefault -ConfigPath $conf
    if ([string]$cur.model_provider -ne $ProfileName) { Die 'Active default provider is not local Qwen; switch to local or guest first.' }
    $null = Apply-Defaults -M ([string]$cur.model) -P ([string]$cur.model_provider) -E $Effort
    Say ('  Reasoning effort set to "' + $Effort + '" (supported: ' + ($allow -join '/') + ')') 'Green'
    exit 0
  }
}
