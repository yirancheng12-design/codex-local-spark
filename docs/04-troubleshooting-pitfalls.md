# 04 · Troubleshooting & Real-World Pitfalls

Every issue below was encountered and fixed during real production deployments of **Codex Desktop & CLI (`0.171+`)** against **RTX Spark Qwen**, **vLLM**, and **Ollama**.

---

## 1. `curl: (35) schannel: failed to receive handshake, SSL/TLS connection failed` (Clash `fake-ip` `198.18.x.x`)

### Symptom
LAN works, or your Cloudflare Tunnel works from your phone, but on your workstation `install.ps1` / `selftest.ps1` fails with `curl exit 35 schannel: failed to receive handshake` and prints:
`[Hint] DNS hijacked by local proxy fake-ip (198.18.x.x)...`

### Root Cause
Proxy clients running in **TUN + `fake-ip` mode** (Clash Verge, Mihomo, Surge, v2rayN) intercept DNS queries for `*.trycloudflare.com` (or your custom domain) and return a synthetic `198.18.x.x` / `198.19.x.x` address. When the proxy rule fails to forward the QUIC/TLS handshake cleanly, Windows Schannel aborts immediately.

### Fix
1. Confirm with `Resolve-DnsName example-tunnel.trycloudflare.com`. If the IP starts with `198.18.` or `198.19.`, it is 100% local proxy `fake-ip` hijacking.
2. Add `DOMAIN-SUFFIX,trycloudflare.com,DIRECT` (and your LAN IP `192.168.1.100/32,DIRECT`) to your proxy bypass/direct list, or add `trycloudflare.com` to `fake-ip-filter`.
3. When on the same Wi-Fi/Ethernet as your GPU server, prefer the LAN IP (`SPARK_BASE=https://192.168.1.100`).

---

## 2. `Refusing to start the interactive TUI` / `stdin is not a terminal` (`TERM=dumb`)

### Symptom
Running `codex` — or even `codex --version` inside scripts, CI runners, SSH shells, or subagent terminals — exits with an error refusing to start because `TERM` is set to `dumb`.

### Fix
Clear `TERM` (or set `TERM=xterm-256color`) before invoking `codex`:

```powershell
# PowerShell
$env:TERM = $null
codex --version
```

```bash
# Bash / Zsh
env -u TERM codex --version
```
*(Note: `scripts/baseline.ps1` automatically clears `$env:TERM` inside `Ver` before probing `codex --version`.)*

---

## 3. `failed to parse config` — Duplicate Root Keys in `~/.codex/config.toml`

### Symptom
Codex refuses to start at all after switching models or pasting a config snippet, complaining about duplicate keys (`model` or `model_provider`) in `config.toml`.

### Root Cause
In TOML, any `key = "value"` line appearing before the first `[table]` header belongs to the root table, and **a key cannot appear twice in the same table**. Naive scripts that prepend `model = "qwen"` to the top of an existing `config.toml` that already has `model = "gpt-5.1"` corrupt the file.

### Fix
- Run `model-status.cmd` (`pwsh -File tools/switch-model.ps1 -Action status`), which scans the root region of `config.toml` and flags any duplicate keys.
- Always use `switch-local.cmd`, `switch-guest.cmd`, or `switch-cloud.cmd` (`Set-QwenCodexDefault` in `scripts/qwen-lib.ps1`), which mutates existing root keys **in place**, ignores identically named keys inside `[model_providers.*]` tables, and writes atomically via a staged temp file + `config.toml.before-switch` backup.

---

## 4. `--profile qwen-spark cannot be used while config.toml contains legacy [profiles.qwen-spark]`

### Symptom
Passing `codex --profile qwen-spark` aborts immediately on Codex `0.171+`.

### Root Cause
Codex `0.171+` deprecated inline `[profiles.<name>]` sections inside `config.toml` in favor of standalone profile overlay files (`~/.codex/<name>.config.toml`).

### Fix
1. Delete any `[profiles.qwen-spark]` section from `~/.codex/config.toml` (`scripts/install.ps1` and `scripts/install.sh` strip these automatically).
2. Put profile overrides inside `~/.codex/qwen-spark.config.toml` and `~/.codex/qwen-spark-guest.config.toml`:
   ```toml
   model = "qwen"
   model_provider = "qwen-spark"
   model_context_window = 262144
   model_reasoning_effort = "medium"
   ```

---

## 5. Model Replies With Text, But Tool Calls Fail With `Rejected(...) blocked by policy`

### Symptom
Chatting works, but whenever the local model tries to run a shell command or edit files on Windows, Codex blocks the execution with `blocked by policy`.

### Root Cause
On Windows, Codex `0.171+` requires explicit opt-in to the Windows sandbox subsystem inside `~/.codex/config.toml`.

### Fix
Add `[windows]` to `~/.codex/config.toml` (done automatically by `scripts/install.ps1`):
```toml
[windows]
sandbox = "elevated"
```
For non-interactive CLI runs (`codex exec`), pass `--sandbox danger-full-access` (or configure `[projects.'C:\path\to\repo'] trust_level = "trusted"`).

---

## 6. `apply_patch` vs `shell_command` Tool Mode Mismatches

### Symptom
A local Qwen / Gemma / Llama model either hallucinates malformed unified diffs inside GPT's proprietary `apply_patch` freeform grammar, or Switchyard returns an unsupported native output error (`apply_patch_call` / `shell_call`).

### Root Cause
OpenAI's first-party GPT-5/Codex models use custom native Responses item types (`apply_patch_call`, `shell_call`) trained specifically into OpenAI weights. Open-weights models on vLLM/Ollama expect standard JSON Schema function tools (`type: "function"`).

### Fix
1. Serve [`gateway/qwen-catalog.json`](../gateway/qwen-catalog.json) at `model_catalog_url` (`/codex/catalog`) with:
   ```json
   "shell_type": "shell_command",
   "experimental_supported_tools": []
   ```
   This instructs Codex to give the model structured JSON function tools (`exec_command`, `write_stdin`) instead of native `shell_call` / `apply_patch` items.
2. Start vLLM with `--enable-auto-tool-choice --tool-call-parser=qwen3_xml` so Qwen3/Qwen3.8 tool invocations are parsed into structured OpenAI `tool_calls`.

---

## 7. Windows PowerShell 5.1 vs PowerShell 7 (`pwsh`) Quirks

### Symptoms & Fixes
1. **TLS Certificate Generation (`initialize.ps1`)**:
   - `RSA.ExportPkcs8PrivateKey()` and `CertificateRequest` extensions require **.NET 5+ / PowerShell 7 (`pwsh`)**. Always install PowerShell 7 (`winget install Microsoft.PowerShell`) before running `gateway/install-gateway.ps1`.
   - Avoid `[Convert]::ToHexString()` and `RandomNumberGenerator::Fill()` in scripts shared with Windows PowerShell 5.1; our sanitized `initialize.ps1` and `install-gateway.ps1` use `[BitConverter]::ToString(...).Replace('-','')` and `RandomNumberGenerator::Create().GetBytes(...)` for cross-version safety.
2. **UTF-8 BOM Corruption**:
   - In Windows PowerShell 5.1, `Set-Content -Encoding UTF8` writes a **3-byte UTF-8 BOM (`EF BB BF`)**, which breaks Rust TOML parsers (`config.toml`) and Linux shell scripts! Always write config files via `New-Object System.Text.UTF8Encoding($false)` (UTF-8 without BOM), as implemented in `Write-TextUtf8` across this toolkit.
3. **Schannel TLS 1.3 Interop**:
   - Some Windows builds fail TLS 1.3 negotiation with certain Nginx/Cloudflare edges via `curl.exe`. `Invoke-QwenHttp` in `scripts/qwen-lib.ps1` automatically retries with `--tlsv1.2 --tls-max 1.2` and falls back to `.NET HttpClient` (`QwenHttpHelper.cs`).

---

## 8. `404 No route registered for model qwen-guest` (Hyphen vs Underscore)

### Symptom
`qwen` works, but switching to the guest lane (`switch-guest.cmd` or `codex --profile qwen-spark-guest`) returns HTTP 404: `No route registered for model qwen-guest`.

### Root Cause
Switchyard matches `[routes.*].id` in `routes.toml` **verbatim** against the `"model"` string in the JSON request. Defining `id = "qwen_guest"` (underscore) does **not** match `"qwen-guest"` (hyphen).

### Fix
Ensure [`server-bridge/routes.toml`](../server-bridge/routes.toml) includes `[routes.qwen_guest_hyphen]` with `id = "qwen-guest"` pointing to `qwen-gate:8202`, then restart Switchyard. Check #9 in `scripts/selftest.ps1` and `scripts/selftest.sh` explicitly tests `qwen-guest` even when running on the `owner` lane so this regression is caught immediately.

---

## 9. `failed to decode models response` on Startup

### Symptom
Codex logs `failed to decode models response` or warns `Unknown model qwen` at the start of every session.

### Root Cause
`model_catalog_url` in `config.toml` was pointed at `/codex/v1/models` (OpenAI `{ "object": "list", "data": [...] }` format) instead of `/codex/catalog` (Codex `{ "models": [{ "slug": "qwen", ... }] }` format).

### Fix
- For **Route A** (Ollama / plain vLLM without a `/codex/catalog` endpoint): **omit** `model_catalog_url` altogether and set `model_context_window` inside `~/.codex/<profile>.config.toml`.
- For **Route B**: set `model_catalog_url = "https://192.168.1.100/codex/catalog"`.
- For **Route C**: `gateway.mjs` serves the exact Codex catalog format automatically at `/backend-api/codex/models`, `/rtx-qwen/v1/models`, and `/rtx-qwen/local/v1/models`.

---

## 10. Port `17443` Returns `401` Right After Reinstalling the Gateway

### Symptom
`install-gateway.ps1` finishes, `127.0.0.1:17443` is listening, yet probing `/rtx-qwen/local/v1/models` with the newly generated `local-token.dpapi` returns `HTTP 401`.

### Root Cause
An older `node.exe` / `GatewaySupervisor.exe` process from a previous installation directory is still bound to `127.0.0.1:17443` with an older in-memory `localSecret`.

### Fix
Inspect the owning process with:
```powershell
Get-NetTCPConnection -LocalPort 17443 -State Listen | Select-Object LocalPort, OwningProcess
Get-Process -Id <OwningProcess> | Select-Object Id, ProcessName, Path
```
Stop the old Scheduled Task / process (or pass `-Port 17444` to `install-gateway.ps1`) and restart `Codex Unified Model Gateway`.
