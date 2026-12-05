# Codex Local Spark — Shared PowerShell Library (Compatible with Windows PowerShell 5.1 & PowerShell 7+)
# Dot-sourced by install.ps1 / selftest.ps1 / baseline.ps1 / tools/switch-model.ps1.
# Transport order: curl.exe -> curl.exe --tlsv1.2 -> .NET HttpClient (QwenHttpHelper).
$ErrorActionPreference = 'Stop'

try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls13 } catch { }
try { [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true } } catch { }

function Remove-QwenFile { param([string]$Path) try { if ($Path -and (Test-Path -LiteralPath $Path)) { [System.IO.File]::Delete($Path) } } catch { } }

Add-Type -AssemblyName System.Net.Http | Out-Null
$script:QwenHttpTyped = $false
$script:QwenCsPath = Join-Path $PSScriptRoot 'QwenHttpHelper.cs'
if (Test-Path -LiteralPath $script:QwenCsPath) {
  try {
    if (-not ('QwenHttpHelper' -as [type])) { Add-Type -Path $script:QwenCsPath -ErrorAction Stop | Out-Null }
    $script:QwenHttpTyped = $true
  } catch { $script:QwenHttpTyped = $false }
}

function Get-QwenCurlExe {
  foreach ($cand in @('curl.exe', 'C:\Windows\System32\curl.exe')) {
    $p = (Get-Command $cand -ErrorAction SilentlyContinue)
    if ($p) { return $p.Source }
  }
  return $null
}
$script:QwenCurl = Get-QwenCurlExe

function Read-QwenEnvFile {
  param([Parameter(Mandatory = $true)][string]$Path)
  $d = [ordered]@{}
  if (-not (Test-Path -LiteralPath $Path)) { return $d }
  foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
    $t = $line.Trim()
    if (-not $t -or $t.StartsWith('#')) { continue }
    $i = $t.IndexOf('='); if ($i -lt 1) { continue }
    $k = $t.Substring(0, $i).Trim(); $v = $t.Substring($i + 1).Trim()
    if ($v.Length -ge 2 -and (($v[0] -eq '"' -and $v[-1] -eq '"') -or ($v[0] -eq "'" -and $v[-1] -eq "'"))) { $v = $v.Substring(1, $v.Length - 2) }
    $d[$k] = $v
  }
  return $d
}

function Get-QwenKey {
  # Read API key from secrets/codex-api-key.txt to keep secrets out of shell history
  param([string]$KitRoot)
  $f = Join-Path (Join-Path $KitRoot 'secrets') 'codex-api-key.txt'
  if (Test-Path -LiteralPath $f) {
    $v = (Get-Content -LiteralPath $f -Raw -Encoding UTF8).Trim()
    if ($v) { return $v }
  }
  return ''
}

function Get-QwenTunnelUrl {
  param([string]$KitRoot)
  $f = Join-Path (Join-Path $KitRoot 'secrets') 'SPARK_TUNNEL_URL.txt'
  if (Test-Path -LiteralPath $f) { return (Get-Content -LiteralPath $f -Raw -Encoding UTF8).Trim() }
  return ''
}

function Resolve-QwenKitRoot {
  # Walk up from $Start to locate the kit root containing kit.env, kit.env.example, or secrets\codex-api-key.txt
  param([string]$Start)
  $d = (Resolve-Path -LiteralPath $Start -ErrorAction SilentlyContinue).Path
  while ($d) {
    if ((Test-Path -LiteralPath (Join-Path $d 'secrets\codex-api-key.txt')) -or
        (Test-Path -LiteralPath (Join-Path $d 'kit.env')) -or
        (Test-Path -LiteralPath (Join-Path $d 'kit.env.example'))) {
      return $d
    }
    $p = Split-Path -Parent $d
    if (-not $p -or $p -eq $d) { break }
    $d = $p
  }
  return $Start
}

function Get-QwenNetHint {
  # Resolving to 198.18.x.x / 198.19.x.x indicates a local TUN proxy (Clash / Surge / Mihomo)
  # hijacking DNS with fake-ip, causing curl (35) schannel TLS handshake failures.
  param([string]$BaseUrl)
  try {
    $host0 = ([Uri]$BaseUrl).Host
    if (-not $host0 -or $host0 -match '^\d+\.\d+\.\d+\.\d+$') { return '' }
    $ips = @((Resolve-DnsName -Name $host0 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress }).IPAddress)
    if (-not $ips) { return "$host0 DNS resolution failed (check DNS or local proxy)" }
    foreach ($ip in $ips) {
      if ($ip -match '^198\.1[89]\.') { return ('DNS hijacked by local proxy fake-ip (' + ($ips -join ',') + '); add the domain to DIRECT/bypass rules or disable TUN mode') }
    }
    return ''
  } catch { return '' }
}

function Invoke-QwenHttpCurl {
  param([string]$Url, [string]$Method = 'POST', [string]$Json = '', [string]$Key = '',
        [string[]]$Headers = @(), [int]$TimeoutSec = 300, [switch]$Stream, [switch]$Tls12)
  $outFile = [System.IO.Path]::GetTempFileName(); $errFile = [System.IO.Path]::GetTempFileName(); $bodyFile = $null
  try {
    $a = @('-sS', '-k', '--max-time', [string]$TimeoutSec, '-X', $Method, '-o', $outFile, '-w', '%{http_code}')
    if ($Stream) { $a = @('-sS', '-k', '-N', '--max-time', [string]$TimeoutSec, '-X', $Method, '-o', $outFile, '-w', '%{http_code}') }
    if ($Tls12) { $a += @('--tlsv1.2', '--tls-max', '1.2') }
    if ($Key) { $a += @('-H', ('Authorization: Bearer ' + $Key)) }
    foreach ($h in $Headers) { $a += @('-H', $h) }
    if ($Json) {
      $bodyFile = [System.IO.Path]::GetTempFileName()
      [System.IO.File]::WriteAllText($bodyFile, $Json, (New-Object System.Text.UTF8Encoding($false)))
      $a += @('-H', 'Content-Type: application/json', '--data-binary', ('@' + $bodyFile))
    }
    $a += @('--stderr', $errFile, '--', $Url)
    $codeText = (& $script:QwenCurl @a 2>$null | Out-String).Trim()
    $exit = $LASTEXITCODE
    $errText = ''
    if (Test-Path -LiteralPath $errFile) { $errText = [System.IO.File]::ReadAllText($errFile, [System.Text.Encoding]::UTF8).Trim() }
    $body = ''
    if (Test-Path -LiteralPath $outFile) { $body = [System.IO.File]::ReadAllText($outFile, [System.Text.Encoding]::UTF8) }
    $status = 0
    if ($codeText -match '(\d{3})\s*$') { $status = [int]$Matches[1] }
    $err = ''
    if ($exit -ne 0) { $err = ('curl exit ' + $exit + ' ' + $errText) }
    return @{ status = $status; body = $body; transport = 'curl'; error = $err }
  } finally {
    Remove-QwenFile $bodyFile; Remove-QwenFile $outFile; Remove-QwenFile $errFile
  }
}

function Invoke-QwenHttpNet {
  param([string]$Url, [string]$Method = 'POST', [string]$Json = '', [string]$Key = '',
        [string[]]$Headers = @(), [bool]$Insecure = $true, [int]$TimeoutSec = 300, [switch]$Stream)
  $client = $null
  try {
    if ($script:QwenHttpTyped) {
      if ($Insecure) { $client = [QwenHttpHelper]::NewInsecure($TimeoutSec) } else { $client = [QwenHttpHelper]::NewStrict($TimeoutSec) }
    } else {
      return @{ status = 0; body = ''; transport = 'httpclient'; error = 'QwenHttpHelper unavailable and curl.exe missing' }
    }
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::$Method, $Url)
    if ($Key) { $req.Headers.TryAddWithoutValidation('Authorization', 'Bearer ' + $Key) | Out-Null }
    foreach ($h in $Headers) {
      $i = $h.IndexOf(':')
      if ($i -gt 0) { $req.Headers.TryAddWithoutValidation($h.Substring(0, $i).Trim(), $h.Substring($i + 1).Trim()) | Out-Null }
    }
    if ($Json) { $req.Content = New-Object System.Net.Http.StringContent($Json, [System.Text.Encoding]::UTF8, 'application/json') }
    $option = [System.Net.Http.HttpCompletionOption]::ResponseContentRead
    if ($Stream) { $option = [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead }
    $resp = $client.SendAsync($req, $option).GetAwaiter().GetResult()
    $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    return @{ status = [int]$resp.StatusCode; body = $body; transport = 'httpclient'; error = '' }
  } catch {
    return @{ status = 0; body = ''; transport = 'httpclient'; error = $_.Exception.Message }
  } finally { if ($client) { $client.Dispose() } }
}

function Invoke-QwenHttp {
  # Unified HTTP entry point returning @{ status; body; transport; error; hint }
  param([string]$BaseUrl, [string]$Path, [string]$Method = 'POST', $Body = $null,
        [string]$Key = '', [string[]]$Headers = @(), [bool]$Insecure = $true,
        [int]$TimeoutSec = 300, [switch]$Stream)
  $url = $BaseUrl.TrimEnd('/') + $Path
  $json = $null
  if ($null -ne $Body) { $json = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 30 -Compress } }
  $r = $null
  if ($script:QwenCurl) {
    $r = Invoke-QwenHttpCurl -Url $url -Method $Method -Json $json -Key $Key -Headers $Headers -TimeoutSec $TimeoutSec -Stream:$Stream
    if (($r.status -eq 0) -and ($r.error -match 'schannel|SSL|TLS|handshake|exit 35')) {
      $r2 = Invoke-QwenHttpCurl -Url $url -Method $Method -Json $json -Key $Key -Headers $Headers -TimeoutSec $TimeoutSec -Stream:$Stream -Tls12
      if ($r2.status -gt 0) { $r = $r2 }
    }
    if (($r.status -eq 0) -and $script:QwenHttpTyped) {
      $r3 = Invoke-QwenHttpNet -Url $url -Method $Method -Json $json -Key $Key -Headers $Headers -Insecure $Insecure -TimeoutSec $TimeoutSec -Stream:$Stream
      if ($r3.status -gt 0) { $r = $r3 }
    }
  } else {
    $r = Invoke-QwenHttpNet -Url $url -Method $Method -Json $json -Key $Key -Headers $Headers -Insecure $Insecure -TimeoutSec $TimeoutSec -Stream:$Stream
  }
  $hint = ''
  if (($r.status -eq 0) -or ($r.error -match 'schannel|SSL|TLS|handshake')) { $hint = Get-QwenNetHint -BaseUrl $BaseUrl }
  return $r + @{ hint = $hint }
}

function Invoke-QwenJson {
  param([string]$BaseUrl, [string]$Path, [string]$Method = 'POST', $Body = $null,
        [string]$Key = '', [bool]$Insecure = $true, [int]$TimeoutSec = 300)
  $r = Invoke-QwenHttp -BaseUrl $BaseUrl -Path $Path -Method $Method -Body $Body -Key $Key -Insecure $Insecure -TimeoutSec $TimeoutSec
  $obj = $null
  try { $obj = $r.body | ConvertFrom-Json } catch { }
  return @{ status = $r.status; json = $obj; text = $r.body; transport = $r.transport; error = $r.error; hint = $r.hint }
}

function Invoke-QwenSse {
  # Parse OpenAI Responses SSE frames (`data: {...}`), verifying text, reasoning, completion, and monotonic sequence_number
  param([string]$BaseUrl, [string]$Path = '/codex/v1/responses', [string]$Key = '',
        $Body = $null, [bool]$Insecure = $true, [int]$TimeoutSec = 300)
  $r = Invoke-QwenHttp -BaseUrl $BaseUrl -Path $Path -Method 'POST' -Body $Body -Key $Key -Headers @('Accept: text/event-stream') -Insecure $Insecure -TimeoutSec $TimeoutSec -Stream
  $events = @{}; $text = ''; $reason = ''; $calls = @(); $completed = $false; $seqOk = $true; $last = -1
  foreach ($line in ($r.body -split "`n")) {
    $line = $line.Trim()
    if (-not $line.StartsWith('data:')) { continue }
    $payload = $line.Substring(5).Trim()
    if (-not $payload -or $payload -eq '[DONE]') { continue }
    $d = $null
    try { $d = $payload | ConvertFrom-Json } catch { continue }
    $t = [string]$d.type
    if ($events.ContainsKey($t)) { $events[$t] = $events[$t] + 1 } else { $events[$t] = 1 }
    if ($null -ne $d.sequence_number) {
      $s = [int]$d.sequence_number
      if ($s -le $last) { $seqOk = $false }
      $last = $s
    }
    switch ($t) {
      'response.output_text.delta' { $text += [string]$d.delta }
      'response.reasoning_summary_text.delta' { $reason += [string]$d.delta }
      'response.output_item.added' {
        if ($d.item -and $d.item.type -eq 'function_call') {
          $calls += [pscustomobject]@{ name = [string]$d.item.name; arguments = [string]$d.item.arguments }
        }
      }
      'response.function_call_arguments.delta' {
        if ($calls.Count -gt 0) {
          $i = $calls.Count - 1
          $calls[$i] = [pscustomobject]@{ name = $calls[$i].name; arguments = ($calls[$i].arguments + [string]$d.delta) }
        }
      }
      'response.completed' { $completed = $true }
    }
  }
  return @{ status = $r.status; events = $events; text = $text; reasoning = $reason; functionCalls = $calls; completed = $completed; sequenceMonotonic = $seqOk; transport = $r.transport; error = $r.error; hint = $r.hint }
}

function Get-QwenAnswerText {
  param($ResponseJson)
  if (-not $ResponseJson) { return '' }
  $out = ''
  foreach ($item in @($ResponseJson.output)) {
    if ($item.type -eq 'message') {
      foreach ($c in @($item.content)) { if ($c.text) { $out += [string]$c.text } }
    }
  }
  return $out
}

# ===================== Atomic Codex Root-Key Updater =====================
# TOML forbids duplicate keys inside the same table. Prepending `model = "qwen"`
# when `config.toml` already has a root `model = "..."` breaks Codex startup with
# `failed to parse config`. `Set-QwenCodexDefault` mutates ONLY the root region
# (before the first `[table]`), replacing existing keys in place and leaving all
# `[model_providers.*]` / `[projects.*]` tables untouched.
function Get-QwenRootRegionIndex {
  param([string[]]$Lines)
  for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -match '^[ \t]*\[') { return $i } }
  return $Lines.Count
}

function Get-QwenCodexDefault {
  param([Parameter(Mandatory = $true)][string]$ConfigPath)
  $o = @{ model = ''; model_provider = ''; model_reasoning_effort = '' }
  if (-not (Test-Path -LiteralPath $ConfigPath)) { return $o }
  $lines = ([IO.File]::ReadAllText($ConfigPath)) -split "`r?`n"
  $end = Get-QwenRootRegionIndex -Lines $lines
  for ($i = 0; $i -lt $end; $i++) {
    foreach ($k in @('model', 'model_provider', 'model_reasoning_effort')) {
      $m = [regex]::Match($lines[$i], ('^[ \t]*' + $k + '[ \t]*=[ \t]*("[^"\r\n]*"|''[^''\r\n]*'')[ \t]*$'))
      if ($m.Success) { $o[$k] = $m.Groups[1].Value.Trim('"', "'") }
    }
  }
  return $o
}

function Set-QwenCodexDefault {
  param(
    [Parameter(Mandatory = $true)][string]$ConfigPath,
    [string]$Model = '',
    [string]$Provider = '',
    [string]$Effort = '',
    [string[]]$ClearKeys = @(),
    [string]$BackupFile = '',
    [string]$Note = 'Managed by codex-local-spark (run switch-cloud.cmd to restore previous defaults)',
    [switch]$DryRun
  )
  $DB = '# >>> QWEN-SPARK KIT DEFAULT >>>'
  $DE = '# <<< QWEN-SPARK KIT DEFAULT <<<'
  if (-not (Test-Path -LiteralPath $ConfigPath)) { [IO.File]::WriteAllText($ConfigPath, '', (New-Object System.Text.UTF8Encoding($false))) }
  $raw = [IO.File]::ReadAllText($ConfigPath)

  if ($BackupFile -and -not (Test-Path -LiteralPath $BackupFile)) {
    $cur = Get-QwenCodexDefault -ConfigPath $ConfigPath
    $snap = [pscustomobject]@{ saved_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); model = $cur.model; model_provider = $cur.model_provider; model_reasoning_effort = $cur.model_reasoning_effort }
    if (-not $DryRun) { [IO.File]::WriteAllText($BackupFile, ($snap | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false))) }
  }

  $lines = ($raw -split "`r?`n")
  $bi = -1; $bj = -1
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($bi -lt 0 -and $lines[$i].StartsWith($DB)) { $bi = $i }
    elseif ($bi -ge 0 -and $lines[$i].StartsWith($DE)) { $bj = $i; break }
  }
  if (($bi -ge 0) -and ($bj -gt $bi)) {
    $tailBlank = $bj + 1
    if (($tailBlank -lt $lines.Count) -and ($lines[$tailBlank] -match '^\s*$')) { $bj = $tailBlank }
    $kept = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($i -lt $bi -or $i -gt $bj) { $kept.Add($lines[$i]) } }
    $lines = @($kept)
  }

  $wanted = [ordered]@{}
  if ($Model) { $wanted['model'] = $Model }
  if ($Provider) { $wanted['model_provider'] = $Provider }
  if ($Effort) { $wanted['model_reasoning_effort'] = $Effort }
  foreach ($k in $ClearKeys) { if ($wanted.Contains($k)) { $wanted.Remove($k) } }

  $end = Get-QwenRootRegionIndex -Lines $lines
  $handled = @{}
  $out = New-Object System.Collections.Generic.List[string]
  for ($i = 0; $i -lt $lines.Count; $i++) {
    $line = $lines[$i]
    if ($i -lt $end) {
      $hitKey = ''
      foreach ($k in @('model', 'model_provider', 'model_reasoning_effort')) {
        if ([regex]::IsMatch($line, ('^[ \t]*' + [regex]::Escape($k) + '[ \t]*=[ \t]*("[^"\r\n]*"|''[^''\r\n]*'')[ \t]*$'))) { $hitKey = $k; break }
      }
      if ($hitKey) {
        if ($ClearKeys -contains $hitKey) { continue }
        if ($wanted.Contains($hitKey)) {
          if (-not $handled.ContainsKey($hitKey)) { $handled[$hitKey] = $true; $out.Add($hitKey + ' = "' + [string]$wanted[$hitKey] + '"'); continue }
          continue
        }
      }
    }
    $out.Add($line)
  }

  $added = New-Object System.Collections.Generic.List[string]
  foreach ($k in $wanted.Keys) {
    if (-not $handled.ContainsKey($k)) { $added.Add($k + ' = "' + [string]$wanted[$k] + '"') }
  }
  $block = ''
  if ($added.Count -gt 0) {
    $b = New-Object System.Collections.Generic.List[string]
    $b.Add($DB + ' ' + $Note)
    foreach ($a in $added) { $b.Add($a) }
    $b.Add($DE)
    $b.Add('')
    $block = ($b -join "`r`n") + "`r`n"
  }
  $new = $block + (($out -join "`r`n"))
  if (-not $new.EndsWith("`n")) { $new += "`r`n" }

  $res = @{ changed = ($new -cne $raw); text = $new; inplace = $handled.Count; added = @($added) }
  if ($DryRun) { return $res }
  if (-not $res.changed) { return $res }
  $staged = $ConfigPath + '.qwen-stage-' + [Guid]::NewGuid().ToString('N') + '.tmp'
  try {
    [IO.File]::WriteAllText($staged, $new, (New-Object System.Text.UTF8Encoding($false)))
    if (([IO.File]::ReadAllText($ConfigPath)) -cne $raw) { throw 'config.toml was modified concurrently by another process; please re-run.' }
    [IO.File]::Replace($staged, $ConfigPath, ($ConfigPath + '.before-switch'))
  } finally {
    if (Test-Path -LiteralPath $staged) { [IO.File]::Delete($staged) }
  }
  return $res
}
