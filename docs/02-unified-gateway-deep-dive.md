# 02 · Unified Model Gateway Deep Dive (`127.0.0.1:17443`)

This document explains the internal architecture of [`gateway/gateway.mjs`](../gateway/gateway.mjs), [`gateway/GatewaySupervisor.cs`](../gateway/GatewaySupervisor.cs), and [`gateway/install-gateway.ps1`](../gateway/install-gateway.ps1) (Route C).

---

## 1. Request Routing & Catalog Merging

Codex Desktop queries `model_catalog_url` at startup and whenever switching providers. Furthermore, Codex Desktop can rewrite `model_provider` in memory when selecting custom models. To ensure neither cloud models nor `qwen` ever vanish from the UI, `gateway.mjs` serves three loopback base paths over TLS (`127.0.0.1:17443`):

| Base Path | Provider ID | `GET /models` Behavior | `POST /responses` Routing |
|---|---|---|---|
| `/backend-api/codex` | `codex_combined` | Fetches live `https://chatgpt.com/backend-api/codex/models` using the caller's ChatGPT `Bearer` token, caches in memory/snapshot, and appends `qwen` (`qwen-catalog.json`). | `model === "qwen"` → RTX Spark `/codex/v1/responses`<br/>All other models → `https://chatgpt.com/backend-api/codex/responses` |
| `/rtx-qwen/v1` | `rtx_qwen` | Identical merged catalog (`OpenAI + qwen`) so Desktop UI never hides cloud models when `rtx_qwen` is active; falls back to `cloud-catalog-snapshot.json` + `qwen` on unauthenticated catalog polls. | Same per-model split; also intercepts lightweight `thread_title` background requests when configured and answers locally. |
| `/rtx-qwen/local/v1` | `rtx_qwen_local` | Returns `{ "models": [qwen] }` strictly locally — zero cloud network traffic and zero ChatGPT auth required. | Serves `qwen` exclusively (`404` for non-Qwen slugs). |

> **Clean Snapshot Policy**: This repository ships an empty fallback [`gateway/cloud-catalog-snapshot.json`](../gateway/cloud-catalog-snapshot.json) (`{"fetched_at_ms": 0, "models": []}`). Once you sign in to Codex Desktop, `gateway.mjs` populates your local snapshot inside `%LOCALAPPDATA%\CodexRtx\work\codex-unified-gateway\cloud-catalog-snapshot.json` (TTL: 6 hours) so anonymous background polls still see your full model picker without shipping any proprietary prompt dumps in git.

---

## 2. Two-Tier Per-User DPAPI Credential Isolation

No plaintext API keys are ever stored in `~/.codex/config.toml`, Scheduled Task XMLs, or `gateway.mjs`:

```mermaid
flowchart LR
    CDX["Codex Desktop / CLI<br/>env: CODEX_LOCAL_GATEWAY_KEY"] -- "X-Local-Gateway-Key" --> GW["gateway.mjs<br/>(timingSafeEqual)"]
    DP1["local-token.dpapi<br/>(DPAPI CurrentUser)"] -. "local-key.ps1" .-> GW
    DP2["token.dpapi<br/>(DPAPI CurrentUser)"] -. "gateway-key.ps1" .-> GW
    GW -- "Authorization: Bearer sk-rtx-..." --> SPARK["RTX Spark Nginx :443"]
```

1. **Loopback Gatekeeper (`local-token.dpapi`)**:
   - `install-gateway.ps1` generates 32 cryptographic random bytes (64 hex chars), encrypts them with `ProtectedData::Protect(..., CurrentUser)`, writes `work\codex-unified-gateway\local-token.dpapi`, and sets user env `CODEX_LOCAL_GATEWAY_KEY`.
   - Every request to `127.0.0.1:17443` (except `GET /health`) must carry `X-Local-Gateway-Key` matching `localSecret` via `crypto.timingSafeEqual`. Other local users or unauthenticated browser scripts receive `401`.
2. **Upstream Spark Key (`token.dpapi`)**:
   - Read once at gateway startup via `rtx-codex-provider\gateway-key.ps1` from `work\rtx-codex-provider\token.dpapi` and injected into upstream `Authorization: Bearer sk-rtx-...` headers only on `route === 'qwen'`.
   - Because Windows DPAPI binds ciphertext to `(Machine SID + User SID)`, `.dpapi` blobs cannot be decrypted if copied to another machine — always run `install-gateway.ps1` on each target workstation.

---

## 3. Automatic LAN-to-Tunnel Failover & Windows Proxy Discovery

Laptops roam between office Wi-Fi (direct Gigabit/10GbE LAN to RTX Spark) and external networks (Cloudflare Tunnel), while desktop VPN/proxy clients (Clash, v2rayN, Surge) often start *after* Windows logon. `gateway.mjs` handles both dynamically:

### Upstream RTX Spark Transport (`rtxProbe` & `qwenUpstream`)
- Every **20 seconds**, `rtxProbe()` probes `${CODEX_RTX_LAN_ORIGIN}/health` (default `https://192.168.1.100/health`, 4s timeout).
- When LAN is healthy:
  - `rtxPreferred` pins to `rtxLanOrigin`.
  - Every 2 minutes (if optional SSH keys exist in `<BaseDir>\work\rtx-ssh\id_ed25519`), `rtxSyncTunnelUrl()` runs `ssh <CODEX_RTX_SSH_USER>@<host> "<CODEX_RTX_REMOTE_URL_CMD>"` and updates `rtx-fallback-origin.txt` so rotating Quick Tunnel URLs stay fresh before you leave the LAN.
- When LAN fails (`ECONNREFUSED`, `ETIMEDOUT`, `EHOSTUNREACH`, etc.):
  - `qwenUpstream()` marks the failed origin in `rtxCooldown` for **25 seconds** and immediately retries against `rtx-fallback-origin.txt` (your Cloudflare Tunnel URL).

### Upstream OpenAI Cloud Transport (`readWindowsProxy`)
- Every **5 seconds** (on demand), `currentCloudRoutes()` queries `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings`.
- If `ProxyEnable == 1` and `ProxyServer` points to `127.0.0.1:<port>` or `localhost:<port>`, `cloudUpstream()` tries `[proxy, null]` (loopback HTTP proxy first, direct connection fallback with 20s backoff on pre-TLS socket errors).

---

## 4. Agentic Reliability Layer for Local Models

Local models running long multi-step coding sessions in Codex exhibit four subtle wire-level differences compared to OpenAI's hosted reasoning models. `gateway.mjs` normalizes all four transparently:

1. **Parsed SSE Keepalives (`startQwenKeepalive`)**:
   - When vLLM prefills a 100K+ token prompt or queues behind another slot, tens of seconds can pass before the first token. Codex's SSE stream idle timer resets only on *parsed JSON SSE events*, **not** `: comment` lines. `gateway.mjs` emits `data: {"type":"response.in_progress"}\n\n` every 5 seconds until upstream headers arrive.
2. **Client `tool_search` Translation (`prepareQwenSearch` & `qwenSearchStream`)**:
   - Codex `0.171+` sends deferred MCP connectors via `{ "type": "tool_search", "execution": "client" }`. Open-weights chat templates only understand `"type": "function"`. `gateway.mjs` rewrites `tool_search` into a standard `function` tool on request, expands `tool_search_output` items into `body.tools`, and converts `function_call(name="tool_search")` back into `tool_search_call` on the SSE stream.
3. **Orphan `reasoning_summary` Filtering**:
   - Upstream chat-to-responses bridges can emit `response.reasoning_summary_text.delta` without opening an active reasoning item, causing Codex UI to log `ReasoningSummaryDelta without active item` and re-render completed steps. `qwenSearchStream()` strips orphan summary deltas cleanly.
4. **Progress-Only Turn Interception & Auto-Continuation (`prepareQwenResponse` + `verifyQwenOutcome`)**:
   - Local models occasionally emit prose such as *"Let me now run the test suite:"* or *"我先检查配置文件："* and end the response without emitting the actual tool call — prematurely terminating the Codex turn.
   - `previewQwenStream()` buffers text-only completions on action turns (while immediately streaming any turn that emits a real tool call), checks `isQwenProgressOnly()` and `verifyQwenOutcome()` (`report_turn_status`), and automatically resumes up to `maxQwenContinuations = 3` times until the work is genuinely complete or explicitly blocked.

---

## 5. Process Supervision (`GatewaySupervisor.cs` + Watchdog)

 Shipping precompiled `.exe` binaries in open-source repos is opaque and triggers security scanners. Instead:
- [`gateway/GatewaySupervisor.cs`](../gateway/GatewaySupervisor.cs) is pure, auditable C# (~80 lines) with zero external NuGet dependencies.
- During `install-gateway.ps1`, Windows' built-in `.NET Framework` compiler (`C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe`, with `Add-Type -OutputAssembly` fallback) compiles `GatewaySupervisor.exe` directly into `%LOCALAPPDATA%\CodexRtx\work\codex-unified-gateway\`.
- **Two Scheduled Tasks** provide belt-and-suspenders uptime:
  1. `Codex Unified Model Gateway` (`AtLogOn`): runs `GatewaySupervisor.exe "<node.exe>"`, rotating `gateway.log` at 2 MB and restarting Node with exponential backoff (1s → 10s).
  2. `Codex Unified Model Gateway Watchdog` (every 1 minute): checks if port `17443` is in `Listen` state and starts the main Scheduled Task if the supervisor itself was ever killed.
