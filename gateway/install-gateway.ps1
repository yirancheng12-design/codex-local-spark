# Codex Local Spark — Install Unified Model Gateway (`127.0.0.1:17443`)
# Enables Codex Desktop & CLI to switch seamlessly between OpenAI Cloud models and local RTX Spark Qwen
# inside the same window and unified model picker.
#
# Usage:
#   pwsh -File install-gateway.ps1 -DryRun                     # Preview actions without touching disk
#   pwsh -File install-gateway.ps1                             # Install files, compile GatewaySupervisor.cs, generate DPAPI keys & TLS certs
#   pwsh -File install-gateway.ps1 -RegisterTask               # Also register Logon Scheduled Task + 1-min Watchdog
#   pwsh -File install-gateway.ps1 -RegisterTask -MergeConfig  # Also merge codex_combined / rtx_qwen / rtx_qwen_local into ~/.codex/config.toml
param(
  [string]$BaseDir = '',
  [string]$NodePath = '',
  [string]$KeyFile = '',
  [string]$CaFile = '',
  [string]$CodexHome = '',
  [int]$Port = 17443,
  [string]$RtxLanOrigin = '',
  [string]$RtxSshUser = '',
  [string]$RtxRemoteUrlCmd = '',
  [string]$RtxSshDir = '',
  [string]$PwshPath = '',
  [switch]$RegisterTask,
  [switch]$MergeConfig,
  [switch]$SetGatewayDefault,
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$pkg = Split-Path -Parent $PSScriptRoot
. (Join-Path $pkg 'scripts\qwen-lib.ps1')
$KitRoot = Resolve-QwenKitRoot -Start $pkg
$null = [Reflection.Assembly]::LoadWithPartialName('System.Security')

function Say { param([string]$M, [string]$Color = 'Gray') Write-Host $M -ForegroundColor $Color }
function ToHex([byte[]]$Bytes) { return ([BitConverter]::ToString($Bytes)).Replace('-','').ToLowerInvariant() }
function Do-It { param([string]$What, [scriptblock]$Action)
  if ($DryRun) { Say ('  (DryRun) ' + $What) 'Yellow'; return }
  & $Action; Say ('  ' + $What) 'Green'
}

Say '== Codex Unified Model Gateway Installer ==' 'Cyan'
$src = Join-Path $KitRoot 'gateway'
if (-not (Test-Path -LiteralPath (Join-Path $src 'gateway.mjs'))) { throw ('Missing gateway\gateway.mjs under ' + $src) }
if (-not $BaseDir) { $BaseDir = Join-Path $env:LOCALAPPDATA 'CodexRtx' }
# Directory hierarchy required by relative imports in gateway.mjs & initialize.ps1:
#   <BaseDir>\work\{codex-unified-gateway, rtx-codex-provider, rtx-ssh}
#   <BaseDir>\outputs\rtx-host-root-ca.crt (optional)
$workDir  = Join-Path $BaseDir 'work'
$gwDir    = Join-Path $workDir 'codex-unified-gateway'
$provDir  = Join-Path $workDir 'rtx-codex-provider'
$outDir   = Join-Path $BaseDir 'outputs'
Say ('  KitRoot   = ' + $KitRoot) 'DarkGray'
Say ('  BaseDir   = ' + $BaseDir) 'DarkGray'
Say ('  Endpoint  = https://127.0.0.1:' + $Port) 'DarkGray'

# ---- 1. Locate Node.js ----
if (-not $NodePath) {
  $c = Get-Command node -ErrorAction SilentlyContinue
  if ($c) { $NodePath = $c.Source }
  else {
    $hit = @(Get-ChildItem -LiteralPath 'C:\Program Files\WindowsApps' -Filter 'node.exe' -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -like '*node\bin\*' -or $_.FullName -like '*cua_node\bin\*' } | Select-Object -First 1)
    if ($hit.Count -gt 0) { $NodePath = $hit[0].FullName }
  }
}
if (-not $NodePath -or -not (Test-Path -LiteralPath $NodePath)) {
  throw 'node.exe not found. Install Node.js 20+ (winget install OpenJS.NodeJS.LTS) or pass -NodePath.'
}
Say ('  NodePath  = ' + $NodePath) 'DarkGray'
$nodeVer = (& $NodePath --version 2>&1 | Select-Object -First 1)
Say ('  NodeVer   = ' + $nodeVer) 'DarkGray'

# ---- 2. Stage Gateway & Provider Files ----
Do-It ('Create directories under ' + $BaseDir) { foreach($d in @($BaseDir,$gwDir,$provDir,$outDir)){ if(-not(Test-Path -LiteralPath $d)){ New-Item -ItemType Directory -Path $d -Force | Out-Null } } }
$copied = 0
foreach ($f in (Get-ChildItem -LiteralPath $src -File | Where-Object { $_.Name -notin @('install-gateway.ps1','README.md','README-gateway.md') })) {
  $t = Join-Path $gwDir $f.Name
  if ((Test-Path -LiteralPath $t) -and ((Get-Item -LiteralPath $t).LastWriteTime -gt $f.LastWriteTime)) { continue }
  Do-It ('Copy ' + $f.Name) { Copy-Item -LiteralPath $f.FullName -Destination $t -Force }
  $copied++
}
foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $src 'rtx-codex-provider') -File -ErrorAction SilentlyContinue)) {
  Do-It ('Copy rtx-codex-provider\' + $f.Name) { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $provDir $f.Name) -Force }
  $copied++
}
Say ('  Processed ' + $copied + ' files') 'DarkGray'

# Optional private Root CA (`secrets\ca.crt` or `-CaFile`)
if (-not $CaFile) { $CaFile = Join-Path $KitRoot 'secrets\ca.crt' }
if (Test-Path -LiteralPath $CaFile) {
  Do-It 'Stage private Root CA -> rtx-host-root-ca.crt (work & outputs)' {
    Copy-Item -LiteralPath $CaFile -Destination (Join-Path $gwDir 'rtx-host-root-ca.crt') -Force
    Copy-Item -LiteralPath $CaFile -Destination (Join-Path $outDir 'rtx-host-root-ca.crt') -Force
  }
} else {
  Say '  No secrets\ca.crt provided (skipping private Root CA bundle; public TLS / Cloudflare Tunnel works without it)' 'DarkGray'
}

# ---- 3. Compile GatewaySupervisor.cs -> GatewaySupervisor.exe on the fly ----
$sup = Join-Path $gwDir 'GatewaySupervisor.exe'
$supCs = Join-Path $gwDir 'GatewaySupervisor.cs'
if (-not (Test-Path -LiteralPath $sup)) {
  Do-It 'Compile GatewaySupervisor.cs -> GatewaySupervisor.exe via built-in .NET compiler' {
    $cscCandidates = @(
      (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
      (Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
    )
    $csc = $cscCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if ($csc) {
      $co = & $csc /nologo /optimize+ /target:exe ('/out:' + $sup) $supCs 2>&1
      if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $sup)) {
        throw ('csc.exe failed compiling GatewaySupervisor.cs: ' + ($co -join ' '))
      }
    } else {
      Add-Type -Path $supCs -OutputAssembly $sup -OutputType ConsoleApplication -ErrorAction Stop
    }
  }
} else {
  Say '  GatewaySupervisor.exe already present; skipping compilation' 'DarkGray'
}

# ---- 4. Local Loopback Token (DPAPI) + User Env ----
$localToken = $null
$tokFile = Join-Path $gwDir 'local-token.dpapi'
if (Test-Path -LiteralPath $tokFile) {
  Say '  Reusing existing local-token.dpapi' 'DarkGray'
  $hex = ([IO.File]::ReadAllText($tokFile)).Trim()
  $b = [byte[]]::new($hex.Length / 2); for($i=0;$i -lt $b.Length;$i++){ $b[$i] = [Convert]::ToByte($hex.Substring($i*2,2),16) }
  $localToken = [Text.Encoding]::Unicode.GetString([Security.Cryptography.ProtectedData]::Unprotect($b,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser))
} else {
  $rand = [byte[]]::new(32); [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($rand)
  $localToken = ToHex $rand
  $blob = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::Unicode.GetBytes($localToken), $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
  $hex = ToHex $blob
  Do-It 'Generate local-token.dpapi (per-user DPAPI)' { [IO.File]::WriteAllText($tokFile, $hex, [Text.Encoding]::ASCII) }
}
Do-It ('Persist User env CODEX_LOCAL_GATEWAY_KEY (length ' + ('' + $localToken).Length + ', redacted)') {
  [Environment]::SetEnvironmentVariable('CODEX_LOCAL_GATEWAY_KEY', $localToken, 'User')
}

# ---- 5. Upstream Spark Bearer Key (DPAPI) ----
if (-not $KeyFile) { $KeyFile = Join-Path $KitRoot 'secrets\codex-api-key.txt' }
if (-not (Test-Path -LiteralPath $KeyFile)) { throw ('Upstream key file missing: ' + $KeyFile + ' (create secrets\codex-api-key.txt or pass -KeyFile)') }
$sk = ([IO.File]::ReadAllText($KeyFile)).Trim()
if ($sk -notmatch '^sk-rtx-[0-9a-f]{64}$') { throw ('Expected sk-rtx-<64-hex> key format (71 chars), got length=' + $sk.Length) }
$pk = Join-Path $provDir 'token.dpapi'
if (Test-Path -LiteralPath $pk) { Say '  Reusing existing rtx-codex-provider\token.dpapi' 'DarkGray' }
else {
  $blob2 = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::Unicode.GetBytes($sk), $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
  Do-It 'Generate rtx-codex-provider\token.dpapi (per-user DPAPI)' { [IO.File]::WriteAllText($pk, (ToHex $blob2), [Text.Encoding]::ASCII) }
}
Do-It 'Persist User env QWEN_SPARK_API_KEY' { [Environment]::SetEnvironmentVariable('QWEN_SPARK_API_KEY', $sk, 'User') }

# ---- 6. Optional LAN / SSH Tunnel Auto-Sync Overrides ----
if ($RtxLanOrigin) { Do-It ('Set CODEX_RTX_LAN_ORIGIN=' + $RtxLanOrigin) { [Environment]::SetEnvironmentVariable('CODEX_RTX_LAN_ORIGIN', $RtxLanOrigin, 'User') } }
if ($RtxSshUser) { Do-It ('Set CODEX_RTX_SSH_USER=' + $RtxSshUser) { [Environment]::SetEnvironmentVariable('CODEX_RTX_SSH_USER', $RtxSshUser, 'User') } }
if ($RtxRemoteUrlCmd) { Do-It ('Set CODEX_RTX_REMOTE_URL_CMD') { [Environment]::SetEnvironmentVariable('CODEX_RTX_REMOTE_URL_CMD', $RtxRemoteUrlCmd, 'User') } }
if ($Port -ne 17443) { Do-It ('Set CODEX_LOCAL_GATEWAY_PORT=' + $Port) { [Environment]::SetEnvironmentVariable('CODEX_LOCAL_GATEWAY_PORT', ('' + $Port), 'User') } }
if ($RtxSshDir -and (Test-Path -LiteralPath (Join-Path $RtxSshDir 'id_ed25519'))) {
  Do-It 'Copy optional rtx-ssh credentials into <BaseDir>\work\rtx-ssh' {
    $d = Join-Path $workDir 'rtx-ssh'; if(-not(Test-Path -LiteralPath $d)){ New-Item -ItemType Directory -Path $d -Force | Out-Null }
    Copy-Item -LiteralPath (Join-Path $RtxSshDir 'id_ed25519') -Destination (Join-Path $d 'id_ed25519') -Force
    if (Test-Path -LiteralPath (Join-Path $RtxSshDir 'rtx-known-hosts')) { Copy-Item -LiteralPath (Join-Path $RtxSshDir 'rtx-known-hosts') -Destination (Join-Path $d 'rtx-known-hosts') -Force }
  }
}

# ---- 7. Generate Loopback TLS Certificates (`initialize.ps1` requires PowerShell 7 / .NET 5+ for ExportPkcs8PrivateKey) ----
$ini = Join-Path $gwDir 'initialize.ps1'
if ($DryRun) { Say '  (DryRun) Run initialize.ps1 to generate loopback-ca.crt, loopback.crt, loopback.key, and codex-ca-bundle.pem' 'Yellow' }
else {
  if (-not $PwshPath) {
    $c7 = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($c7) { $PwshPath = $c7.Source }
    else {
      $hit7 = @(Get-ChildItem -LiteralPath 'C:\Program Files\WindowsApps' -Filter 'pwsh.exe' -Recurse -File -ErrorAction SilentlyContinue |
              Where-Object { $_.FullName -like '*powershell*' } | Select-Object -First 1)
      if ($hit7.Count -gt 0) { $PwshPath = $hit7[0].FullName }
    }
  }
  if ($PwshPath -and (Test-Path -LiteralPath $PwshPath)) {
    Say ('  Generating loopback TLS certificates with PowerShell 7: ' + $PwshPath) 'DarkGray'
    $o = & $PwshPath -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $ini 2>&1
  } else {
    Say '  PowerShell 7 not found; attempting fallback via Windows PowerShell 5.1 (install Microsoft.PowerShell if ExportPkcs8PrivateKey is unavailable)' 'Yellow'
    $o = & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $ini 2>&1
  }
  $tail = (($o | ForEach-Object { '' + $_ }) -join ' | ')
  $okAll = $true
  foreach($need in @('loopback.crt','loopback.key','loopback-ca.crt','codex-ca-bundle.pem')){
    if (-not (Test-Path -LiteralPath (Join-Path $gwDir $need))) { $okAll = $false }
  }
  if ($okAll) { Say ('  initialize.ps1 -> ' + $tail) 'Green' }
  else { Say ('  initialize.ps1 output: ' + $tail) 'Red'; throw 'initialize.ps1 did not produce loopback TLS certificates; ensure PowerShell 7 (`winget install Microsoft.PowerShell`) is installed.' }
}

# ---- 8. Update node path inside run.ps1 ----
$runPs = Join-Path $gwDir 'run.ps1'
if (Test-Path -LiteralPath $runPs) {
  $rt = [IO.File]::ReadAllText($runPs)
  $fixed = [regex]::Replace($rt, '(?m)^\s*\$node\s*=\s*''[^'']*''', ('$node = ''' + $NodePath + ''''))
  if ($fixed -ne $rt) { Do-It ('Pin node path in run.ps1 -> ' + $NodePath) { [IO.File]::WriteAllText($runPs, $fixed, (New-Object Text.UTF8Encoding($false))) } }
}

# ---- 9. Register Scheduled Task + 1-Minute Watchdog ----
$taskMain = 'Codex Unified Model Gateway'
$taskWatch = 'Codex Unified Model Gateway Watchdog'
if ($RegisterTask) {
  if ((-not $DryRun) -and (-not (Test-Path -LiteralPath $sup))) { throw ('Missing compiled supervisor: ' + $sup) }
  $a = New-ScheduledTaskAction -Execute $sup -Argument ('"' + $NodePath + '"') -WorkingDirectory $gwDir
  $t = New-ScheduledTaskTrigger -AtLogOn -User ($env:USERDOMAIN + '\' + $env:USERNAME)
  $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 5 -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable
  $p = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
  Do-It ('Register Scheduled Task "' + $taskMain + '" (AtLogOn, auto-restart)') {
    Unregister-ScheduledTask -TaskName $taskMain -Confirm:$false -ErrorAction SilentlyContinue
    Register-ScheduledTask -TaskName $taskMain -Action $a -Trigger $t -Settings $s -Principal $p -Description 'Local loopback HTTPS gateway for Codex OpenAI and RTX_HOST providers.' | Out-Null
  }
  $watch = 'if ((Get-ScheduledTask -TaskName ''' + $taskMain + ''' -ErrorAction SilentlyContinue).State -eq ''Ready'' -and -not (Get-NetTCPConnection -LocalPort ' + $Port + ' -State Listen -ErrorAction SilentlyContinue)) { Start-ScheduledTask -TaskName ''' + $taskMain + ''' }'
  $aw = New-ScheduledTaskAction -Execute 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -Argument ('-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -Command "' + $watch + '"')
  $tw = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)
  $sw = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds 30) -MultipleInstances IgnoreNew -StartWhenAvailable
  Do-It ('Register Watchdog Task "' + $taskWatch + '" (checks port every 1 min)') {
    Unregister-ScheduledTask -TaskName $taskWatch -Confirm:$false -ErrorAction SilentlyContinue
    Register-ScheduledTask -TaskName $taskWatch -Action $aw -Trigger $tw -Settings $sw -Principal $p | Out-Null
    Start-ScheduledTask -TaskName $taskMain -ErrorAction SilentlyContinue
    Start-ScheduledTask -TaskName $taskWatch -ErrorAction SilentlyContinue
  }
}

# ---- 10. Merge Unified Providers into ~/.codex/config.toml ----
if ($MergeConfig) {
  if (-not $CodexHome) { if ($env:CODEX_HOME) { $CodexHome = $env:CODEX_HOME } else { $CodexHome = Join-Path $env:USERPROFILE '.codex' } }
  if ((-not $DryRun) -and (-not (Test-Path -LiteralPath $CodexHome))) { New-Item -ItemType Directory -Path $CodexHome -Force | Out-Null }
  $conf = Join-Path $CodexHome 'config.toml'
  $BEGIN = '# >>> QWEN-SPARK GATEWAY BEGIN >>>'; $END = '# <<< QWEN-SPARK GATEWAY END <<<'
  $raw = ''; if (Test-Path -LiteralPath $conf) { $raw = [IO.File]::ReadAllText($conf) }
  $kept = $raw
  $i = $raw.IndexOf($BEGIN); $j = $raw.IndexOf($END)
  if (($i -ge 0) -and ($j -gt $i)) { $kept = $raw.Substring(0,$i) + $raw.Substring($j + $END.Length) }
  $q = [string][char]34
  $b = New-Object System.Collections.Generic.List[string]
  $b.Add('')
  $b.Add($BEGIN + ' Managed by codex-local-spark: delete block to uninstall.')
  $b.Add('[model_providers.rtx_qwen]')
  $b.Add('name = ' + $q + 'RTX_HOST · Qwen + Codex' + $q)
  $b.Add('base_url = ' + $q + 'https://localhost:' + $Port + '/rtx-qwen/v1' + $q)
  $b.Add('model_catalog_url = ' + $q + 'https://localhost:' + $Port + '/rtx-qwen/v1/models' + $q)
  $b.Add('wire_api = ' + $q + 'responses' + $q)
  $b.Add('requires_openai_auth = true')
  $b.Add('supports_websockets = false')
  $b.Add('[model_providers.rtx_qwen.env_http_headers]')
  $b.Add('X-Local-Gateway-Key = ' + $q + 'CODEX_LOCAL_GATEWAY_KEY' + $q)
  $b.Add('[model_providers.codex_combined]')
  $b.Add('name = ' + $q + 'OpenAI + RTX_HOST' + $q)
  $b.Add('base_url = ' + $q + 'https://localhost:' + $Port + '/backend-api/codex' + $q)
  $b.Add('model_catalog_url = ' + $q + 'https://localhost:' + $Port + '/backend-api/codex/models' + $q)
  $b.Add('wire_api = ' + $q + 'responses' + $q)
  $b.Add('requires_openai_auth = true')
  $b.Add('supports_websockets = false')
  $b.Add('[model_providers.codex_combined.env_http_headers]')
  $b.Add('X-Local-Gateway-Key = ' + $q + 'CODEX_LOCAL_GATEWAY_KEY' + $q)
  $b.Add('[model_providers.rtx_qwen_local]')
  $b.Add('name = ' + $q + 'RTX_HOST · Qwen (Local Only)' + $q)
  $b.Add('base_url = ' + $q + 'https://localhost:' + $Port + '/rtx-qwen/local/v1' + $q)
  $b.Add('model_catalog_url = ' + $q + 'https://localhost:' + $Port + '/rtx-qwen/local/v1/models' + $q)
  $b.Add('wire_api = ' + $q + 'responses' + $q)
  $b.Add('env_key = ' + $q + 'CODEX_LOCAL_GATEWAY_KEY' + $q)
  $b.Add('requires_openai_auth = false')
  $b.Add('supports_websockets = false')
  $b.Add('[model_providers.rtx_qwen_local.env_http_headers]')
  $b.Add('X-Local-Gateway-Key = ' + $q + 'CODEX_LOCAL_GATEWAY_KEY' + $q)
  $b.Add($END)
  $new = $kept
  if ($new -and -not $new.EndsWith("`n")) { $new += "`r`n" }
  $new += ($b -join "`r`n") + "`r`n"
  Do-It ('Merge 3 unified gateway providers into ' + $conf) {
    if (Test-Path -LiteralPath $conf) { Copy-Item -LiteralPath $conf -Destination ($conf + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) -Force }
    [IO.File]::WriteAllText($conf, $new, (New-Object System.Text.UTF8Encoding($false)))
  }
  if ($SetGatewayDefault) {
    Do-It 'Set root default model -> qwen via rtx_qwen_local' {
      $null = Set-QwenCodexDefault -ConfigPath $conf -Model 'qwen' -Provider 'rtx_qwen_local' -Effort 'medium' -BackupFile (Join-Path $CodexHome 'qwen-spark-switch-backup.json')
    }
  } else {
    Say '  Preserved existing root default model (pass -SetGatewayDefault to switch root defaults)' 'DarkGray'
  }
}

# ---- 11. Loopback Readiness Check ----
Say '' 'Gray'
Say 'Verification:' 'Cyan'
$listening = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
Say ('  127.0.0.1:' + $Port + ' listening = ' + [bool]$listening.Count) $(if ($listening.Count) { 'Green' } else { 'Yellow' })
if (-not $DryRun -and $listening.Count -and $localToken) {
  $u = 'https://127.0.0.1:' + $Port + '/rtx-qwen/local/v1/models'
  $code0 = & curl.exe -k -s -o NUL -w '%{http_code}' -m 20 $u -H ('X-Local-Gateway-Key: ' + $localToken) 2>&1
  Say ('  ' + $u + ' -> http=' + $code0) $(if ('' + $code0 -eq '200') { 'Green' } else { 'Red' })
  $u2 = 'https://127.0.0.1:' + $Port + '/rtx-qwen/v1/models'
  $code1 = & curl.exe -k -s -o NUL -w '%{http_code}' -m 20 $u2 -H ('X-Local-Gateway-Key: ' + $localToken) 2>&1
  Say ('  ' + $u2 + ' -> http=' + $code1) $(if ('' + $code1 -eq '200') { 'Green' } else { 'Red' })
}
