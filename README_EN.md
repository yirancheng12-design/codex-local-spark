# Codex Local Spark (`codex-local-spark`)

**Production engineering toolkit, deep-dive architectural guide, and companion Agent Skill for connecting self-hosted & local LLMs (RTX Spark Qwen3.8 Flash-Next FP4, vLLM, SGLang, Ollama) to OpenAI Codex Desktop & CLI (`0.171+`).**

[简体中文](README.md) | [English](README_EN.md)

---

## Ecosystem Matrix (RTX Spark Open-Source Suite)

This repository is **Repository #2** of the three-part RTX Spark open-source engineering suite:

| Repository | Focus | When to Use |
|---|---|---|
| [`rtx-spark-skills`](https://github.com/yirancheng12-design/rtx-spark-skills) | RTX Spark (ARM64 GB10) inference infrastructure, FP4 serving & ops skills | Bootstrapping vLLM, portal services, and tunnels on your GPU server |
| **[`codex-local-spark`](https://github.com/yirancheng12-design/codex-local-spark)** *(this repo)* | **OpenAI Codex Desktop & CLI local/remote integration (3 routes + Unified Gateway + Server Bridge + Agent Skill)** | Connecting any Windows / Linux / macOS Codex client to local models, or switching between OpenAI Cloud & local Qwen **in the same window** |
| [`antigravity-local-collab`](https://github.com/yirancheng12-design/antigravity-local-collab) | Google Antigravity local Qwen translation gateway (`127.0.0.1:17445`) & Cloud Architect + Local Builder plugin | Pairing Cloud Gemini planning with zero-marginal-cost local RTX Spark execution in Antigravity |

---

## Why Does Connecting Local Models to Codex Need More Than `base_url`?

Pointing **OpenAI Codex (`codex-cli 0.171+` and Codex Desktop)** at a self-hosted model (such as **Qwen3.8 Flash-Next FP4** with 262K context on an NVIDIA DGX/RTX Spark GB10, or **Ollama Gemma 4 26B / Qwen3.8 27B 128K** and **vLLM** on a workstation) exposes four real-world engineering hurdles:

1. **Wire Protocol Mismatch**: Codex `0.171+` speaks the **OpenAI Responses wire protocol (`wire_api = "responses"`)**, requiring strictly monotonic SSE `sequence_number` frames, `additional_tools` developer input items, and a Codex-specific `/codex/catalog` schema (setting `model_catalog_url` to `/v1/models` immediately fails with `failed to decode models response`).
2. **The Single-Provider Picker Trap**: Codex Desktop scopes its model dropdown to the active `model_provider`. Pointing directly at a local provider hides all OpenAI Cloud models; keeping `openai` hides your local model.
3. **Config & Sandbox Footguns**: Codex `0.171+` rejects legacy `[profiles.*]` blocks inside `config.toml`; naively prepending `model = "..."` creates duplicate root TOML keys that crash Codex at startup; omitting `[windows] sandbox = "elevated"` on Windows causes every shell/tool call to fail with `blocked by policy`.
4. **Multi-User GPU Starvation**: On a single vLLM engine (`--max-num-seqs=4`), two long-running guest or CI tasks will saturate KV cache and starve interactive coding unless prioritized admission control sits in front of vLLM.

`codex-local-spark` packages **all three battle-tested integration routes**, a **9-item protocol self-test**, the **`127.0.0.1:17443` Unified Model Gateway**, the **server-side Switchyard + `qwen-gate.py` dual-lane bridge**, and a **reusable Agent Skill** into one clean, zero-secret repository.

---

## End-to-End Architecture: Three Routes Compared

```mermaid
flowchart TB
    subgraph Workstation["Developer Workstation (Windows / Linux / macOS · Codex Desktop & CLI 0.171+)"]
        CDX["Codex Desktop / codex CLI<br/>wire_api = 'responses'"]
        GW["Route C: Codex Unified Model Gateway<br/>https://127.0.0.1:17443 (gateway.mjs)<br/>DPAPI Keys + Turn Verifier + LAN/Tunnel Failover"]
    end

    subgraph LocalEngine["Route A: Direct Local Inference (Workstation GPU / Apple Silicon)"]
        OLLAMA["Ollama 0.7+ / Local vLLM<br/>http://127.0.0.1:11434/v1<br/>Gemma 4 26B / Qwen3.8 27B 128K"]
    end

    subgraph RemoteSpark["Routes B & C Upstream: Remote / LAN GPU Host (RTX Spark GB10 / Linux GPU)"]
        NGX["Nginx :443 (TLS + Bearer Auth)<br/>/codex/v1/* + /codex/catalog"]
        SWY["Switchyard :4100 (Rust Codec)<br/>Responses ⇄ Chat Completions"]
        GATE["qwen-gate.py (3-Lane Admission)<br/>:8201 Owner (cap 8) | :8202 Guest (cap 2)"]
        VLLM["vLLM :8100<br/>Qwen3.8 Flash-Next FP4 (262,144 ctx)"]
        NGX --> SWY --> GATE --> VLLM
    end

    subgraph CloudAPI["OpenAI Cloud"]
        OPENAI["https://chatgpt.com/backend-api/codex<br/>(Auto-detects Windows Loopback Proxy)"]
    end

    CDX -- "Route A: Lightweight Direct" --> OLLAMA
    CDX -- "Route B: Owner/Guest Profile Overlays" --> NGX
    CDX -- "Route C: Unified Cloud + Local Picker" --> GW
    GW -- "model == 'qwen' (20s Health Probe LAN -> Tunnel)" --> NGX
    GW -- "model == 'gpt-*'" --> OPENAI
```

---

## Feature Matrix Across the Three Routes

See [`docs/01-three-routes-comparison.md`](docs/01-three-routes-comparison.md) for the complete decision guide:

| Capability | Route A: Direct Local Provider | Route B: Remote Dual-Lane Profiles | Route C: Unified Loopback Gateway (`127.0.0.1:17443`) |
|---|---|---|---|
| **Target Setup** | Local Ollama (`Gemma 4 26B` / `Qwen3.8 27B 128K`) or single-user local vLLM | Multiple workstations / x86 servers sharing a remote RTX Spark host | Windows power users wanting **OpenAI Cloud + Local Qwen in one picker & thread** |
| **Entry Point / Example** | [`examples/config.ollama-vllm-direct.toml`](examples/config.ollama-vllm-direct.toml) | `start-here.cmd` / `install-linux.sh` / [`examples/config.remote-spark-profiles.toml`](examples/config.remote-spark-profiles.toml) | `gateway/install-gateway.ps1` / [`examples/config.unified-gateway.toml`](examples/config.unified-gateway.toml) |
| **ChatGPT Sign-In Required?** | No (`requires_openai_auth = false`) | No (`requires_openai_auth = false`) | Optional (`codex_combined` merges cloud catalog; `rtx_qwen_local` is 100% offline) |
| **Same-Window Cloud + Local Switch** | Requires editing `config.toml` + restart | CLI via `--profile`; Desktop via `switch-*.cmd` + restart | **Native per-turn switching inside the same Codex Desktop dropdown** |
| **Owner / Guest GPU Isolation** | None | **Yes** (`qwen` = 8 slots; `qwen-guest` = 2 slots & clamped tokens) | **Yes** (integrates with upstream `qwen-gate`) |
| **LAN-to-Tunnel Failover** | Localhost only | Install-time probe & fallback (`SPARK_TUNNEL_URL.txt`) | **Live 20s `/health` probe + automatic failover & 25s cooldown** |
| **Agentic Turn Verification** | Model-native | Model-native + Switchyard codec | **5s `response.in_progress` keepalives + progress-only interception + up to 3 auto-continuations** |
| **Secret Storage** | Optional env var | User env `QWEN_SPARK_API_KEY` | **Per-user Windows DPAPI (`local-token.dpapi` + `token.dpapi`)** |

---

## Quick Start

### Route A: Connect Local Ollama / vLLM in 2 Minutes

1. Pull a coding-capable local model in Ollama (`0.7+`), e.g. `ollama pull gemma4:26b` or `ollama pull qwen3.8:27b-128k` (or start vLLM with `--enable-auto-tool-choice --tool-call-parser=qwen3_xml`).
2. Add the provider from [`examples/config.ollama-vllm-direct.toml`](examples/config.ollama-vllm-direct.toml) to `~/.codex/config.toml` (ensure root keys appear **before** any `[table]` header without duplicates):

```toml
model = "gemma4:26b"
model_provider = "ollama-local"
model_reasoning_effort = "medium"

[model_providers.ollama-local]
name = "Ollama Local (Direct Responses)"
base_url = "http://127.0.0.1:11434/v1"
wire_api = "responses"
requires_openai_auth = false
supports_websockets = false
stream_idle_timeout_ms = 120000

[windows]
sandbox = "elevated"
```

---

### Route B: 30-Second Remote RTX Spark Setup (Windows / Linux / macOS)

1. **Configure Endpoint & Key**:
   - Copy `kit.env.example` to `kit.env` and set `SPARK_BASE=https://192.168.1.100` (or your Cloudflare Tunnel URL; optionally save a fallback tunnel URL in `secrets/SPARK_TUNNEL_URL.txt`).
   - Save your bearer token (`sk-rtx-...`) in `secrets/codex-api-key.txt` (see [`secrets/README.md`](secrets/README.md)).

2. **Windows One-Click Install & 9-Item Self-Test**:
   Double-click **`start-here.cmd`** in the repository root, or run from PowerShell:
   ```powershell
   # Preview changes without modifying disk
   pwsh -NoProfile -File .\scripts\install.ps1 -DryRun

   # Write idempotent config block + standalone profile overlays + run 9-item self-test
   pwsh -NoProfile -File .\scripts\install.ps1 -WithSkills
   ```

3. **Linux / macOS One-Click Install & 9-Item Self-Test** (`bash` + `curl` only, zero Python dependency):
   ```bash
   cp kit.env.example kit.env
   bash install-linux.sh --with-skills
   bash selftest-linux.sh     # Prints CODEX_ENDPOINT_OK when all 9 checks pass
   ```

4. **Daily Usage & Model Switching**:
   ```bash
   codex --profile qwen-spark          # Owner lane: 8 concurrent slots, full 256K context
   codex --profile qwen-spark-guest    # Guest lane: max 2 concurrent slots, never starves owner
   ```
   On Windows, use the root `.cmd` launchers anytime: `switch-local.cmd`, `switch-guest.cmd`, `switch-cloud.cmd` (restores your pre-switch root defaults from `qwen-spark-switch-backup.json`), `model-status.cmd` (shows active config + checks for duplicate root TOML keys), and `list-models.cmd`.

#### The 9-Item Protocol Self-Test (`selftest.ps1` / `selftest.sh`)

| # | Check | What It Verifies |
|---|---|---|
| 1 | `Model catalog` | `GET /codex/v1/models` returns HTTP 200 with valid model entries |
| 2 | `Local model isolation` | Endpoint exposes only local model slugs (no accidental cloud leakage) |
| 3 | `Non-stream response` | `POST /codex/v1/responses` (`stream=false`) completes cleanly |
| 4 | `Stream output text` | SSE stream emits `response.output_text.delta` chunks |
| 5 | `Stream reasoning` | SSE stream emits `response.reasoning_summary_text.delta` chunks |
| 6 | `Stream completion` | SSE stream terminates with `response.completed` |
| 7 | `Monotonic sequence_number` | Every SSE `sequence_number` strictly increases (`0, 1, 2, ...`) |
| 8 | `Function tool call` | End-to-end `function_call` generation with valid JSON arguments |
| 9 | `Guest route (qwen-guest)` | Explicitly probes `model="qwen-guest"` (hyphen) even on Owner runs so `routes.toml` underscore typos never regress |

---

### Route C: Install the Codex Unified Model Gateway (`127.0.0.1:17443`)

On Windows workstations with PowerShell 7 (`pwsh`) and Node.js 20+, run [`gateway/install-gateway.ps1`](gateway/install-gateway.ps1):

```powershell
# 1. Dry-run preview
pwsh -NoProfile -File .\gateway\install-gateway.ps1 -DryRun

# 2. Full setup:
#    - Stages gateway files into %LOCALAPPDATA%\CodexRtx
#    - Compiles GatewaySupervisor.cs -> GatewaySupervisor.exe on the fly via built-in Windows csc.exe (zero prebuilt .exe binaries in repo!)
#    - Encrypts per-user local-token.dpapi & token.dpapi via Windows DPAPI
#    - Generates local loopback CA & leaf TLS certificates (GATEWAY_TLS_READY)
#    - Registers AtLogOn Scheduled Task + 1-minute Watchdog task
#    - Merges codex_combined / rtx_qwen / rtx_qwen_local into ~/.codex/config.toml
pwsh -NoProfile -File .\gateway\install-gateway.ps1 -RegisterTask -MergeConfig
```

Select `OpenAI + RTX_HOST` (`codex_combined`) in Codex Desktop to see both your OpenAI Cloud models and `qwen` inside a single unified model picker, with live per-turn routing. See [`docs/02-unified-gateway-deep-dive.md`](docs/02-unified-gateway-deep-dive.md) for full internals.

---

## Server-Side Responses Bridge (`server-bridge/`)

If your GPU server currently exposes only vLLM / SGLang `/v1/chat/completions`, [`server-bridge/`](server-bridge/README.md) provides everything required to serve `/codex/v1/responses` and `/codex/catalog` with Owner/Guest isolation:

- [`server-bridge/routes.toml`](server-bridge/routes.toml): Switchyard route definitions for `qwen` (Owner `:8201`) and `qwen-guest` (Guest `:8202`, both hyphen and underscore aliases).
- [`server-bridge/qwen-gate.py`](server-bridge/qwen-gate.py): Dependency-free Python 3-lane priority admission proxy (`:8200` Fair JWT / `:8201` Owner / `:8202` Codex Guest).
- [`server-bridge/compose.gate.example.yaml`](server-bridge/compose.gate.example.yaml): Ready-to-layer Docker Compose stack.
- [`gateway/src-patches/`](gateway/src-patches/): Rust codec patches for Switchyard 0.4.0 supporting Codex `additional_tools` developer items and MCP namespace flattening.

See [`docs/03-server-responses-bridge.md`](docs/03-server-responses-bridge.md) for the complete server guide.

---

## Companion Agent Skill (`skills/codex-local-model`)

This repository ships [`skills/codex-local-model/SKILL.md`](skills/codex-local-model/SKILL.md) (with [`agents/openai.yaml`](skills/codex-local-model/agents/openai.yaml) and [`plugin.json`](plugin.json)) so **OpenAI Codex**, **Google Antigravity**, or **Claude Code** can autonomously configure, switch, and diagnose local LLM providers for you:

```bash
# Copy into your Codex skills directory (or pass -WithSkills / --with-skills to the installer)
cp -R skills/codex-local-model ~/.codex/skills/codex-local-model
```

Then prompt your agent:
> `Use $codex-local-model to connect my local vLLM / RTX Spark server and run the 9-item self-test.`

---

## Common Pitfalls Cheat Sheet

Full root-cause analysis and fixes are documented in [`docs/04-troubleshooting-pitfalls.md`](docs/04-troubleshooting-pitfalls.md):

1. **`curl: (35) schannel: failed to receive handshake`**: Local TUN proxy (`fake-ip` in Clash / Mihomo / Surge) hijacked DNS for `*.trycloudflare.com` to `198.18.x.x`. Add `trycloudflare.com` to `DIRECT` rules or use your LAN IP.
2. **`Refusing to start the interactive TUI` (even on `codex --version`)**: Triggered by `TERM=dumb` in non-interactive shells. Run `$env:TERM = $null` (PowerShell) or `env -u TERM` (Bash).
3. **`failed to parse config`**: Duplicate root `model` or `model_provider` keys in `~/.codex/config.toml`. Run `model-status.cmd` to check, and always update root keys via `Set-QwenCodexDefault` (`switch-*.cmd`).
4. **Tool calls fail with `blocked by policy` on Windows**: Add `[windows]` with `sandbox = "elevated"` to `~/.codex/config.toml`.
5. **`404 No route registered for model qwen-guest`**: Ensure Switchyard `routes.toml` defines `id = "qwen-guest"` (hyphen), not just `qwen_guest` (underscore).

---

## Security & Hygiene

- **Zero Embedded Secrets or Prebuilt Binaries**: No `.key`, `.crt`, `.pem`, `.dpapi`, `.tar.gz`, or `.exe` files are shipped in git, and `cloud-catalog-snapshot.json` is an empty stub (`{"fetched_at_ms": 0, "models": []}`) populated locally only after you sign in.
- **Per-User DPAPI Encryption**: On Windows, both the loopback gateway token and upstream bearer key are encrypted with `DataProtectionScope.CurrentUser`.
- **Non-Destructive & Reversible**: Every config update is scoped to explicit marker blocks and backed up (`config.toml.bak-*` and `qwen-spark-switch-backup.json`) prior to atomic replacement.

---

## License

Released under the [MIT License](LICENSE) (Switchyard Rust patches under `gateway/src-patches/` retain their upstream Apache-2.0 license).
