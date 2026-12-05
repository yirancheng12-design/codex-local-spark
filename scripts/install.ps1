# Codex Local Spark — One-Click Installer (Connects Remote/Local Responses Server to Codex)
# Usage:
#   .\install.ps1                        # Reads kit.env (or kit.env.example), updates %USERPROFILE%\.codex
#   .\install.ps1 -DryRun                # Preview changes without touching disk
#   .\install.ps1 -Lane guest -TrustCA   # Configure guest lane & trust private Root CA
# Note: Codex 0.171+ requires standalone overlay files (`~/.codex/<profile>.config.toml`).
#       Legacy `[profiles.*]` blocks inside `config.toml` cause startup errors and are stripped.
param(
  [string]$EnvFile = '',
  [string]$CodexHome = '',
  [string]$BaseUrl = '',
  [string]$Lane = '',
  [string]$ApiKey = '',
  [string]$ProfileName = '',
  [string]$KitRoot = '',
  [string]$TrustDir = '',
  [switch]$SkipSelfTest,
  [switch]$TrustCA,
  [switch]$WithSkills,
  [switch]$SetDefault,
  [switch]$NoSetDefault,
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qwen-lib.ps1')

function Say { param([string]$M, [string]$Color = 'Gray') Write-Host $M -ForegroundColor $Color }
function Step { param([string]$M) Write-Host ('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $M) -ForegroundColor Cyan }
function Write-TextUtf8 { param([string]$Path, [string]$Text) $enc = New-Object System.Text.UTF8Encoding($false); [System.IO.File]::WriteAllText($Path, $Text, $enc) }

if (-not $KitRoot) { $KitRoot = Split-Path -Parent $PSScriptRoot }
$KitRoot = Resolve-QwenKitRoot -Start $KitRoot
if (-not $EnvFile) {
  $cand = Join-Path $KitRoot 'kit.env'
  if (-not (Test-Path -LiteralPath $cand)) {
    $ex = Join-Path $KitRoot 'kit.env.example'
    if ((-not $DryRun) -and (Test-Path -LiteralPath $ex)) {
      Copy-Item -LiteralPath $ex -Destination $cand -Force
    } else {
      $cand = $ex
    }
  }
  $EnvFile = $cand
}
$cfg = Read-QwenEnvFile -Path $EnvFile

if (-not $BaseUrl)     { $BaseUrl = [string]$cfg['SPARK_BASE'] }
if (-not $BaseUrl)     { $BaseUrl = 'https://192.168.1.100' }
if (-not $Lane)        { $Lane = [string]$cfg['GATE_LANE'] }
if (-not $ProfileName) { $ProfileName = [string]$cfg['PROFILE_NAME'] }
if (-not $ProfileName) { $ProfileName = 'qwen-spark' }
if (-not $Lane)        { $Lane = 'owner' }
$Model = [string]$cfg['QWEN_MODEL']; if (-not $Model) { $Model = 'qwen' }
if ($Lane -eq 'guest') { $Model = 'qwen-guest' }

if (-not $CodexHome) {
  if ($env:CODEX_HOME) { $CodexHome = $env:CODEX_HOME } else { $CodexHome = Join-Path $env:USERPROFILE '.codex' }
}
if (-not $TrustDir) { $TrustDir = (Get-Location).Path }

# ---------- 1. API Key ----------
Step 'Step 1: Locate API key'
if (-not $ApiKey) { $ApiKey = [string]$cfg['QWEN_SPARK_API_KEY'] }
if (-not $ApiKey -or $ApiKey.Length -lt 20 -or $ApiKey.Contains('...')) { $ApiKey = Get-QwenKey -KitRoot $KitRoot }
if (-not $ApiKey) { $ApiKey = [Environment]::GetEnvironmentVariable('QWEN_SPARK_API_KEY', 'User') }
if (-not $ApiKey) { $ApiKey = [Environment]::GetEnvironmentVariable('QWEN_SPARK_API_KEY', 'Process') }
if ((-not $ApiKey) -and (-not $DryRun)) {
  try { $ApiKey = (Read-Host 'Paste your Codex bearer key sk-rtx-... (press Enter to skip)').Trim() } catch { }
}
if (-not $ApiKey) { $ApiKey = 'REPLACE_ME' }
Say ('  Key length: ' + $ApiKey.Length + ' chars (redacted)')

# ---------- 2. Connectivity: LAN first, then public tunnel ----------
Step 'Step 2: Probe Spark Responses endpoint'
$BaseUrl = $BaseUrl.TrimEnd('/')
function Test-Base { param([string]$B, [string]$K)
  $h = Invoke-QwenJson -BaseUrl $B -Path '/codex/v1/models' -Method GET -Key $K -TimeoutSec 25
  $ids = @(); if ($h.json -and $h.json.data) { $ids = @($h.json.data | ForEach-Object { [string]$_.id }) }
  return @{ ok = (($h.status -eq 200) -and ($ids.Count -ge 1)); status = $h.status; ids = $ids; error = $h.error; transport = $h.transport; hint = $h.hint }
}
$probe = Test-Base -B $BaseUrl -K $ApiKey
Say ('  ' + $BaseUrl + ' -> http=' + $probe.status + ' ids=' + ($probe.ids -join ',') + ' ' + $probe.error)
if ($probe.hint) { Say ('  [Hint] ' + $probe.hint) 'Yellow' }
if (-not $probe.ok) {
  $tun = Get-QwenTunnelUrl -KitRoot $KitRoot
  if ($tun -and ($tun.TrimEnd('/') -ne $BaseUrl)) {
    Say '  LAN unreachable, falling back to public tunnel...' 'Yellow'
    $probe2 = Test-Base -B $tun -K $ApiKey
    Say ('  ' + $tun + ' -> http=' + $probe2.status + ' ids=' + ($probe2.ids -join ',') + ' ' + $probe2.error)
    if ($probe2.hint) { Say ('  [Hint] ' + $probe2.hint) 'Yellow' }
    if ($probe2.ok) {
      $BaseUrl = $tun.TrimEnd('/')
      $probe = $probe2
      Say ('  Switched to public tunnel: ' + $BaseUrl) 'Green'
      if ((-not $DryRun) -and (Test-Path -LiteralPath $EnvFile) -and ($EnvFile -notlike '*.example')) {
        $raw = Get-Content -LiteralPath $EnvFile -Raw
        $raw = $raw -replace '(?m)^SPARK_BASE=.*$', ('SPARK_BASE=' + $BaseUrl)
        Write-TextUtf8 -Path $EnvFile -Text $raw
        Say ('  Updated SPARK_BASE in ' + $EnvFile) 'DarkGray'
      }
    }
  }
}
if ((-not $probe.ok) -and (-not $DryRun)) {
  throw 'Spark endpoint unreachable: check 1) server & Switchyard status, 2) LAN vs tunnel URL (see docs/04-troubleshooting-pitfalls.md), 3) SPARK_BASE in kit.env'
}

if (-not (Test-Path -LiteralPath $CodexHome)) { if (-not $DryRun) { New-Item -ItemType Directory -Path $CodexHome -Force | Out-Null } }
$conf = Join-Path $CodexHome 'config.toml'
$hadConfig = Test-Path -LiteralPath $conf

# ---------- 3. Write Codex Config (idempotent marker block + standalone profile overlays) ----------
Step 'Step 3: Write Codex configuration'
$BEGIN = '# >>> QWEN-SPARK KIT BEGIN >>>'
$END = '# <<< QWEN-SPARK KIT END <<<'
$old = ''
if ($hadConfig) { $old = Get-Content -LiteralPath $conf -Raw -Encoding UTF8 }
$kept = ''
if ($old) {
  $i = $old.IndexOf($BEGIN); $j = $old.IndexOf($END)
  if (($i -ge 0) -and ($j -gt $i)) { $kept = $old.Substring(0, $i) + $old.Substring($j + $END.Length) } else { $kept = $old }
  # Strip legacy [profiles.qwen-spark] table headers incompatible with Codex 0.171+
  $kept = ($kept -split "`n" | Where-Object { $_ -notmatch '^\s*\[profiles\.qwen-spark(-guest)?\]\s*$' }) -join "`n"
}

$b = New-Object System.Collections.Generic.List[string]
$b.Add($BEGIN)
$b.Add('# Managed by codex-local-spark: delete this block to uninstall.')
$b.Add('# Installed at ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' from ' + $KitRoot)
$b.Add('# Companion profile overlays: ' + $ProfileName + '.config.toml / ' + $ProfileName + '-guest.config.toml')
$b.Add('')
$b.Add('[model_providers.' + $ProfileName + ']')
$b.Add('name = "Qwen Spark · RTX Spark Local Model"')
$b.Add('base_url = "' + ($BaseUrl + '/codex/v1') + '"')
$b.Add('model_catalog_url = "' + ($BaseUrl + '/codex/catalog') + '"')
$b.Add('wire_api = "responses"')
$b.Add('env_key = "QWEN_SPARK_API_KEY"')
$b.Add('requires_openai_auth = false')
$b.Add('supports_websockets = false')
$b.Add('request_max_retries = 3')
$b.Add('stream_max_retries = 3')
$b.Add('stream_idle_timeout_ms = 120000')
$b.Add($END)
$block = ($b -join "`r`n")

# Without `[windows] sandbox = "elevated"`, Codex 0.171+ on Windows rejects shell tool calls (`blocked by policy`).
if (-not ($kept -match '(?m)^\[windows\]')) {
  $b2 = New-Object System.Collections.Generic.List[string]
  $b2.Add('')
  $b2.Add('[windows]')
  $b2.Add('sandbox = "elevated"')
  $block += ($b2 -join "`r`n")
  Say '  Enabled [windows] sandbox = "elevated" for local tool execution' 'Green'
}
if ($TrustDir) {
  $t = $TrustDir.TrimEnd('\')
  $needle = '[projects.''' + $t + ''']'
  if ($kept.IndexOf($needle) -lt 0) {
    $b3 = New-Object System.Collections.Generic.List[string]
    $b3.Add('')
    $b3.Add('[projects.''' + $t + ''']')
    $b3.Add('trust_level = "trusted"')
    $block += ($b3 -join "`r`n")
    Say ('  Marked workspace directory as trusted: ' + $t) 'Green'
  }
}

$newText = $kept
if ($newText -and -not $newText.EndsWith("`n")) { $newText += "`r`n" }
$newText += $block + "`r`n"

$makeDefault = [bool](((-not $hadConfig) -and (-not $NoSetDefault)) -or $SetDefault)

if ($DryRun) {
  Say '  (DryRun) Block to write into config.toml:' 'Yellow'
  Write-Host $block
  if ($makeDefault) {
    Say ('  (DryRun) Root defaults -> model="' + $Model + '"  model_provider="' + $ProfileName + '"  model_reasoning_effort="medium"') 'Yellow'
  }
} else {
  if ($hadConfig) {
    $bak = $conf + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $conf -Destination $bak -Force
    Say ('  Backed up existing config -> ' + $bak) 'DarkGray'
  }
  Write-TextUtf8 -Path $conf -Text $newText
  Say ('  Wrote ' + $conf) 'Green'
  if ($makeDefault) {
    $d = Set-QwenCodexDefault -ConfigPath $conf -Model $Model -Provider $ProfileName -Effort 'medium' -BackupFile (Join-Path $CodexHome 'qwen-spark-switch-backup.json')
    if ($d.changed) {
      Say ('  Default model -> model="' + $Model + '"  model_provider="' + $ProfileName + '" (updated ' + $d.inplace + ' root keys, added ' + @($d.added).Count + '; backup in qwen-spark-switch-backup.json)') 'Green'
    } else {
      Say '  Root default model already matches; unchanged' 'DarkGray'
    }
  }
}

function Write-ProfileOverlay { param([string]$Name, [string]$ProfileModel, [string]$Note)
  $path = Join-Path $CodexHome ($Name + '.config.toml')
  $p = New-Object System.Collections.Generic.List[string]
  $p.Add('# Generated by codex-local-spark: codex --profile ' + $Name + '   (' + $Note + ')')
  $p.Add('# Supported model_reasoning_effort values: none / low / medium / xhigh')
  $p.Add('model = "' + $ProfileModel + '"')
  $p.Add('model_provider = "' + $ProfileName + '"')
  $p.Add('model_context_window = 262144')
  $p.Add('model_reasoning_effort = "medium"')
  if ($DryRun) { Say ('  (DryRun) Would write ' + $path) 'Yellow' }
  else { Write-TextUtf8 -Path $path -Text (($p -join "`r`n") + "`r`n"); Say ('  Wrote profile overlay ' + $path) 'Green' }
}
Write-ProfileOverlay -Name $ProfileName -ProfileModel $Model -Note 'Owner lane: 8 concurrent slots'
Write-ProfileOverlay -Name ($ProfileName + '-guest') -ProfileModel 'qwen-guest' -Note 'Guest lane: max 2 concurrent slots, never starves owner'

# ---------- 4. Companion Agent Skill (optional) ----------
if ($WithSkills) {
  Step 'Step 4: Install companion codex-local-model skill'
  $srcSkill = Join-Path $KitRoot 'skills\codex-local-model'
  $dstSkill = Join-Path $CodexHome 'skills\codex-local-model'
  if (Test-Path -LiteralPath $srcSkill) {
    if ($DryRun) {
      Say ('  (DryRun) Would copy ' + $srcSkill + ' -> ' + $dstSkill) 'Yellow'
    } else {
      New-Item -ItemType Directory -Path $dstSkill -Force | Out-Null
      Copy-Item -Path (Join-Path $srcSkill '*') -Destination $dstSkill -Recurse -Force
      Say ('  Installed skill -> ' + $dstSkill) 'Green'
    }
  } else { Say ('  Skill folder not found: ' + $srcSkill) 'Yellow' }
}

# ---------- 5. Environment Variable ----------
Step 'Step 5: Persist user environment variable QWEN_SPARK_API_KEY'
if ($DryRun) { Say '  (DryRun) Skipping user env & CA installation' 'Yellow' }
else {
  try {
    [Environment]::SetEnvironmentVariable('QWEN_SPARK_API_KEY', $ApiKey, 'User')
    Say '  Saved QWEN_SPARK_API_KEY to User environment' 'Green'
  } catch { Say ('  Could not persist User env var: ' + $_.Exception.Message) 'Yellow' }
  $env:QWEN_SPARK_API_KEY = $ApiKey
}

# ---------- 6. Trust Private Root CA ----------
if ($TrustCA -and (-not $DryRun)) {
  Step 'Step 6: Install private Root CA into Cert:\CurrentUser\Root'
  $ca = Join-Path (Join-Path $KitRoot 'secrets') 'ca.crt'
  if (Test-Path -LiteralPath $ca) {
    try {
      Import-Certificate -FilePath $ca -CertStoreLocation 'Cert:\CurrentUser\Root' | Out-Null
      Say '  Root CA installed into CurrentUser\Root' 'Green'
    } catch { Say ('  CA installation warning (non-fatal): ' + $_.Exception.Message) 'Yellow' }
  } else { Say ('  No secrets\ca.crt found (skipping CA install)') 'Yellow' }
}

# ---------- 7. 9-Item Self-Test ----------
if ((-not $SkipSelfTest) -and (-not $DryRun)) {
  Step 'Step 7: Run 9-item Responses protocol self-test'
  & (Join-Path $PSScriptRoot 'selftest.ps1') -BaseUrl $BaseUrl -Lane $Lane -Model $Model -ApiKey $ApiKey -KitRoot $KitRoot
  if ($LASTEXITCODE -ne 0) { throw 'Self-test failed; check docs/04-troubleshooting-pitfalls.md' }
}

# ---------- 8. Usage Summary ----------
Write-Host ''
Say 'Setup complete! Quick usage:' 'Green'
Say ('  codex --profile ' + $ProfileName + '            # Owner lane (8 concurrent slots)') 'White'
Say ('  codex --profile ' + $ProfileName + '-guest      # Guest lane (2 concurrent slots, zero owner contention)') 'White'
Say '  Codex Desktop: New thread -> select `qwen` (or `qwen-guest`) in model picker' 'White'
Say ('  Change Spark URL: edit SPARK_BASE in ' + $EnvFile + ', then run selftest-windows.cmd') 'DarkGray'
Say '  Uninstall: remove the QWEN-SPARK KIT marker block in config.toml + delete both *.config.toml overlays' 'DarkGray'
Write-Host ''
if ($DryRun) { Say '(DryRun mode: no files were modified)' 'Yellow' }
