# Codex Local Spark — Machine Baseline Snapshot & Parity Checker
# Usage:
#   .\baseline.ps1 -Action snapshot                       # Capture machine profile -> verify\baseline-<HOST>.json
#   .\baseline.ps1 -Action check                          # Compare current machine against verify\baseline-*.json
#   .\baseline.ps1 -Action check -Reference ref.json
param(
  [ValidateSet('snapshot','check')] [string]$Action = 'check',
  [string]$Reference = '',
  [string]$OutFile = '',
  [string]$CodexHome = '',
  [string]$KitRoot = '',
  [string]$CaThumbprint = '',
  [int]$Port = 0,
  [switch]$Quiet
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qwen-lib.ps1')

function Say { param([string]$M, [string]$Color = 'Gray') Write-Host $M -ForegroundColor $Color }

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
$ProfileName = [string]$cfg['PROFILE_NAME']; if (-not $ProfileName) { $ProfileName = 'qwen-spark' }
$BaseUrl = ([string]$cfg['SPARK_BASE']).TrimEnd('/'); if (-not $BaseUrl) { $BaseUrl = 'https://192.168.1.100' }

$CaThumb = if ($CaThumbprint) { $CaThumbprint } elseif ($env:QWEN_SPARK_CA_THUMBPRINT) { $env:QWEN_SPARK_CA_THUMBPRINT } else { '' }
if (-not $CaThumb) {
  $caFile = Join-Path (Join-Path $KitRoot 'secrets') 'ca.crt'
  if (Test-Path -LiteralPath $caFile) {
    try { $CaThumb = (New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($caFile)).Thumbprint } catch { $CaThumb = '' }
  }
}

if (-not $CodexHome) { if ($env:CODEX_HOME) { $CodexHome = $env:CODEX_HOME } else { $CodexHome = Join-Path $env:USERPROFILE '.codex' } }
$conf = Join-Path $CodexHome 'config.toml'

function Get-Dw { param([string]$S) $n=0; foreach($ch in ('' + $S).ToCharArray()){ if([int]$ch -gt 0x1100){$n+=2}else{$n+=1} }; return $n }
function Pad { param([string]$S,[int]$W) $s = ('' + $S) -replace "`r",' ' -replace "`n",' '; if ((Get-Dw $s) -gt $W) { while ((Get-Dw $s) -gt ($W-1) -and $s.Length -gt 1) { $s = $s.Substring(0,$s.Length-1) }; $s = $s + '~' }; $pad = $W - (Get-Dw $s); if ($pad -lt 0) { $pad = 0 }; return $s + (' ' * $pad) }
# Clear TERM=dumb temporarily so `codex --version` never refuses to start
function Ver { param([string]$Cmd, [string[]]$CmdArgs) $keepTerm = $env:TERM; $env:TERM = $null; try { $o = & $Cmd @CmdArgs 2>&1 | Select-Object -First 1; return ('' + $o).Trim() } catch { return '' } finally { if ($null -ne $keepTerm) { $env:TERM = $keepTerm } } }
function Read-QwenDpapiText { param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return '' }
  try {
    $raw = ([IO.File]::ReadAllText($Path)).Trim()
    $ss = ConvertTo-SecureString $raw
    return (ConvertFrom-SecureString $ss -AsPlainText)
  } catch {
    try {
      Add-Type -AssemblyName System.Security.Cryptography.ProtectedData -ErrorAction SilentlyContinue
      $hex = (([IO.File]::ReadAllText($Path)).Trim()) -replace '[^0-9a-fA-F]',''
      $b = [byte[]]::new([int]($hex.Length/2))
      for($i=0;$i -lt $b.Length;$i++){ $b[$i]=[Convert]::ToByte($hex.Substring($i*2,2),16) }
      return [Text.Encoding]::Unicode.GetString([Security.Cryptography.ProtectedData]::Unprotect($b,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser))
    } catch { return '' }
  }
}
function Have { param([string]$Name) return [bool](Get-Command $Name -ErrorAction SilentlyContinue) }

function Get-QwenMachineProfile {
  $p = [ordered]@{}
  $p['host_name']        = $env:COMPUTERNAME
  $os = Get-CimInstance Win32_OperatingSystem
  $p['os_build']         = '' + $os.BuildNumber
  $p['os_arch']          = '' + $os.OSArchitecture
  $p['ps_core']          = $PSVersionTable.PSVersion.ToString()
  $p['has_pwsh']         = Have 'pwsh'
  $p['has_winps']        = [bool](Get-Command powershell.exe -ErrorAction SilentlyContinue)
  $p['has_curl']         = Have 'curl.exe'
  $p['has_tar']          = Have 'tar.exe'
  $p['has_git']          = Have 'git'
  $p['has_node']         = Have 'node'
  $p['has_codex']        = Have 'codex'
  $p['codex_version']    = Ver 'codex' @('--version')
  $p['codex_path']       = '' + (Get-Command codex -ErrorAction SilentlyContinue).Source
  $p['ca_installed']     = if ($CaThumb) { [bool](Get-ChildItem Cert:\CurrentUser\Root -ErrorAction SilentlyContinue | Where-Object { $_.Thumbprint -eq $CaThumb }) } else { $false }
  $k = [Environment]::GetEnvironmentVariable('QWEN_SPARK_API_KEY','User')
  if (-not $k) { $k = [Environment]::GetEnvironmentVariable('QWEN_SPARK_API_KEY','Process') }
  if (-not $k) { $kf = Join-Path $KitRoot 'secrets\codex-api-key.txt'; if (Test-Path -LiteralPath $kf) { $k = [IO.File]::ReadAllText($kf).Trim() } }
  $p['api_key_present']  = ('' + $k).Length -ge 40
  $p['kit_root']         = $KitRoot
  $p['kit_env_base']     = $BaseUrl
  $p['kit_lane']         = [string]$cfg['GATE_LANE']
  $p['kit_model']        = [string]$cfg['QWEN_MODEL']
  $p['kit_profile']      = $ProfileName
  $p['codex_home']       = $CodexHome
  $p['conf_exists']      = [bool](Test-Path -LiteralPath $conf)
  $raw = ''
  if ($p['conf_exists']) { $raw = [IO.File]::ReadAllText($conf) }
  $p['kit_block_present']= ($raw -match 'QWEN-SPARK KIT BEGIN')
  $p['provider_defined'] = ($raw -match ('(?m)^\[model_providers\.' + [regex]::Escape($ProfileName) + '\]'))
  $p['provider_base_url_ok']   = ($raw -match ('base_url = "' + [regex]::Escape($BaseUrl) + '/codex/v1"'))
  $p['provider_catalog_ok']    = ($raw -match ('model_catalog_url = "' + [regex]::Escape($BaseUrl) + '/codex/catalog"'))
  $p['provider_wire_responses']= ($raw -match 'wire_api = "responses"')
  $p['provider_env_key_ok']    = ($raw -match 'env_key = "QWEN_SPARK_API_KEY"')
  $p['windows_sandbox_elevated'] = ($raw -match '(?ms)^\[windows\].*sandbox = "elevated"')
  $d = Get-QwenCodexDefault -ConfigPath $conf
  $p['root_model']       = '' + $d.model
  $p['root_provider']    = '' + $d.model_provider
  $p['root_effort']      = '' + $d.model_reasoning_effort
  $p['root_dup_keys']    = 0
  if ($raw) {
    $t = [regex]::Match($raw, '(?m)^[ \t]*\[')
    $rootPart = if ($t.Success) { $raw.Substring(0, $t.Index) } else { $raw }
    foreach ($kk in @('model','model_provider','model_reasoning_effort')) {
      $n = @([regex]::Matches($rootPart, ('(?m)^[ \t]*' + [regex]::Escape($kk) + '[ \t]*=[ \t]*("[^"\r\n]*"|''[^''\r\n]*'')[ \t]*$'))).Count
      if ($n -gt 1) { $p['root_dup_keys'] = [int]$p['root_dup_keys'] + 1 }
    }
  }
  $p['overlay_owner']    = [bool](Test-Path -LiteralPath (Join-Path $CodexHome ($ProfileName + '.config.toml')))
  $p['overlay_guest']    = [bool](Test-Path -LiteralPath (Join-Path $CodexHome ($ProfileName + '-guest.config.toml')))
  $p['backup_snapshot']  = [bool](Test-Path -LiteralPath (Join-Path $CodexHome 'qwen-spark-switch-backup.json'))
  $r = Invoke-QwenJson -BaseUrl $BaseUrl -Path '/codex/v1/models' -Method GET -Key $k -TimeoutSec 45
  $ids = @(); if ($r.json -and $r.json.data) { $ids = @($r.json.data | ForEach-Object { [string]$_.id }) }
  $p['models_http']      = $r.status
  $p['model_ids']        = ($ids -join ',')
  $b1 = @{ model = 'qwen'; input = 'Reply with exactly: OK'; stream = $false }
  $o = Invoke-QwenJson -BaseUrl $BaseUrl -Path '/codex/v1/responses' -Body $b1 -Key $k -TimeoutSec 120
  $p['owner_http']       = $o.status
  $b2 = @{ model = 'qwen-guest'; input = 'Reply with exactly: OK'; stream = $false }
  $g = Invoke-QwenJson -BaseUrl $BaseUrl -Path '/codex/v1/responses' -Body $b2 -Key $k -TimeoutSec 120
  $p['guest_http']       = $g.status
  # ---- Codex Unified Model Gateway (127.0.0.1:17443) ----
  $gp = 17443
  if ($Port -gt 0) { $gp = $Port }
  else { $evp = [Environment]::GetEnvironmentVariable('CODEX_LOCAL_GATEWAY_PORT','User'); if ($evp -and ($evp -match '^\d+$')) { $gp = [int]$evp } }
  $gwBase = Join-Path $env:LOCALAPPDATA 'CodexRtx'
  $gwDir  = Join-Path $gwBase 'work\codex-unified-gateway'
  foreach ($cand in @((Join-Path $gwBase 'work\codex-unified-gateway'), (Join-Path $gwBase 'codex-unified-gateway'))) {
    if (Test-Path -LiteralPath (Join-Path $cand 'gateway.mjs')) { $gwDir = $cand; break }
  }
  $task = $null; try { $task = Get-ScheduledTask -TaskName 'Codex Unified Model Gateway' -ErrorAction SilentlyContinue } catch { $task = $null }
  if ($task) { try { $wd = @($task.Actions)[0].WorkingDirectory; if ($wd -and (Test-Path -LiteralPath (Join-Path $wd 'gateway.mjs'))) { $gwDir = $wd } } catch { } }
  $p['gateway_dir_present']    = [bool](Test-Path -LiteralPath (Join-Path $gwDir 'gateway.mjs'))
  $p['gateway_dir']            = $gwDir
  $p['gateway_task_registered']= [bool]$task
  $gk = [Environment]::GetEnvironmentVariable('CODEX_LOCAL_GATEWAY_KEY','User')
  if (-not $gk) { $gk = [Environment]::GetEnvironmentVariable('CODEX_LOCAL_GATEWAY_KEY','Process') }
  $p['gateway_key_present']    = (('' + $gk).Length -eq 64)
  $lis = @(Get-NetTCPConnection -LocalPort $gp -State Listen -ErrorAction SilentlyContinue)
  $p['gateway_listening']      = ($lis.Count -gt 0)
  $gtok = Read-QwenDpapiText -Path (Join-Path $gwDir 'local-token.dpapi')
  if (-not $gtok) { $gtok = '' + $gk }
  foreach ($gpath in @('/rtx-qwen/local/v1/models','/backend-api/codex/models')) {
    $gkey = 'gateway_local_models_http'; if ($gpath -like '/backend-api/*') { $gkey = 'gateway_combined_http' }
    $gcode = '0'
    if ($p['gateway_listening']) {
      $o2 = & curl.exe -k -s -o NUL -w '%{http_code}' -m 20 ('https://127.0.0.1:' + $gp + $gpath) -H ('X-Local-Gateway-Key: ' + $gtok) 2>&1
      $gcode = ('' + ($o2 | Select-Object -First 1)).Trim()
    }
    $p[$gkey] = $gcode
  }
  $p['codex_qwen_path_ok'] = [bool](($p['provider_defined'] -and $p['provider_base_url_ok'] -and $p['provider_env_key_ok']) -or ($p['gateway_listening'] -and ($p['gateway_local_models_http'] -eq '200')))
  $stf = Join-Path $KitRoot 'verify\selftest-latest.json'
  $p['selftest_ok']      = $null
  if (Test-Path -LiteralPath $stf) { try { $p['selftest_ok'] = [bool]((Get-Content -LiteralPath $stf -Raw) | ConvertFrom-Json).ok } catch { $p['selftest_ok'] = $null } }
  $p['profile_host']     = $env:COMPUTERNAME
  $p['captured_at']      = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  return [pscustomobject]$p
}

$Severity = @{
  'has_pwsh'='INFO'; 'has_winps'='INFO'; 'has_curl'='FAIL'; 'has_tar'='WARN'; 'has_git'='INFO'; 'has_node'='INFO'
  'has_codex'='FAIL'; 'codex_version'='WARN'; 'codex_path'='INFO'
  'ca_installed'='WARN'; 'api_key_present'='FAIL'
  'kit_env_base'='FAIL'; 'kit_lane'='WARN'; 'kit_model'='WARN'; 'kit_profile'='WARN'
  'conf_exists'='FAIL'; 'kit_block_present'='WARN'; 'provider_defined'='WARN'
  'provider_base_url_ok'='WARN'; 'provider_catalog_ok'='WARN'; 'provider_wire_responses'='FAIL'; 'provider_env_key_ok'='WARN'
  'windows_sandbox_elevated'='FAIL'; 'root_dup_keys'='FAIL'
  'overlay_owner'='WARN'; 'overlay_guest'='WARN'; 'backup_snapshot'='INFO'
  'models_http'='FAIL'; 'model_ids'='FAIL'; 'owner_http'='FAIL'; 'guest_http'='FAIL'
  'gateway_dir_present'='WARN'; 'gateway_task_registered'='WARN'; 'gateway_key_present'='WARN'
  'gateway_listening'='FAIL'; 'gateway_local_models_http'='FAIL'; 'gateway_combined_http'='WARN'
  'gateway_dir'='INFO'; 'codex_qwen_path_ok'='FAIL'; 'gw_port'='INFO'
  'selftest_ok'='WARN'
  'host_name'='INFO'; 'os_build'='INFO'; 'os_arch'='INFO'; 'ps_core'='INFO'; 'kit_root'='INFO'; 'codex_home'='INFO'
  'root_model'='INFO'; 'root_provider'='INFO'; 'root_effort'='INFO'
  'profile_host'='INFO'; 'captured_at'='INFO'
}
$SkipOnCheck = @('host_name','ps_core','kit_root','codex_home','captured_at','profile_host','codex_path','selftest_ok','gateway_dir','os_arch')

if ($Action -eq 'snapshot') {
  Say 'Capturing machine baseline...' 'Cyan'
  $prof = Get-QwenMachineProfile
  if (-not $OutFile) { $OutFile = Join-Path (Join-Path $KitRoot 'verify') ('baseline-' + $env:COMPUTERNAME + '.json') }
  $dir = Split-Path -Parent $OutFile
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  [IO.File]::WriteAllText($OutFile, (($prof | ConvertTo-Json -Depth 5) + "`n"), (New-Object System.Text.UTF8Encoding($false)))
  if (-not $Quiet) { $prof.PSObject.Properties | ForEach-Object { '  {0,-24}= {1}' -f $_.Name, ($_.Value -join ',') } | ForEach-Object { Say $_ 'Gray' } }
  Say ('Baseline written to ' + $OutFile) 'Green'
  exit 0
}

if (-not $Reference) {
  $cands = @(Get-ChildItem -LiteralPath (Join-Path $KitRoot 'verify') -Filter 'baseline-*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
  if ($cands.Count -eq 0) { Say 'No baseline-*.json found in verify\; run `baseline.ps1 -Action snapshot` on your reference machine first.' 'Red'; exit 2 }
  $Reference = $cands[0].FullName
}
Say ('Comparing against reference baseline: ' + $Reference) 'Cyan'
$ref = (Get-Content -LiteralPath $Reference -Raw) | ConvertFrom-Json
$cur = Get-QwenMachineProfile
$rows = @(); $fail = 0; $warn = 0; $pass = 0
foreach ($pp in $cur.PSObject.Properties) {
  $name = $pp.Name
  if ($SkipOnCheck -contains $name) { continue }
  $sev = if ($Severity.ContainsKey($name)) { $Severity[$name] } else { 'WARN' }
  $rv = '' + $ref.$name
  $cvv = '' + $pp.Value
  if ($rv -eq $cvv) { $verdict='PASS'; $pass++ }
  elseif ($sev -eq 'FAIL') { $verdict='FAIL'; $fail++ }
  elseif ($sev -eq 'WARN') { $verdict='WARN'; $warn++ }
  else { $verdict='INFO'; $pass++ }
  $rows += [pscustomobject]@{ Check = $name; Current = $cvv; Reference = $rv; Result = $verdict }
}
Say ('  ' + (Pad 'Check' 26) + (Pad 'Current' 34) + (Pad 'Reference' 34) + 'Result') 'White'
Say ('  ' + ('-' * 100)) 'DarkGray'
foreach ($rw in $rows) {
  $cl = 'DarkGreen'
  if ($rw.Result -eq 'FAIL') { $cl = 'Red' } elseif ($rw.Result -eq 'WARN') { $cl = 'Yellow' } elseif ($rw.Result -eq 'INFO') { $cl = 'DarkGray' }
  Say ('  ' + (Pad $rw.Check 26) + (Pad $rw.Current 34) + (Pad $rw.Reference 34) + $rw.Result) $cl
}
Say ('Total: PASS=' + $pass + '  WARN=' + $warn + '  FAIL=' + $fail) $(if ($fail -gt 0) { 'Red' } elseif ($warn -gt 0) { 'Yellow' } else { 'Green' })
if ($fail -gt 0) {
  $rows | Where-Object { $_.Result -eq 'FAIL' } | ForEach-Object { Say ('    ' + $_.Check + ': current=' + $_.Current + ' expected=' + $_.Reference) 'Red' }
  Say 'BASELINE_MISMATCH' 'Red'; exit 1
}
Say 'BASELINE_MATCH' 'Green'
exit 0
