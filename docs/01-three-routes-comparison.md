# 01 · Three Integration Routes for Local Models in OpenAI Codex

Connecting a self-hosted LLM (**RTX Spark Qwen3.8 Flash-Next FP4**, **vLLM**, **SGLang**, or **Ollama**) to **OpenAI Codex Desktop & CLI (`0.171+`)** is not a one-size-fits-all configuration. Depending on whether your GPU runs on `localhost`, on a shared LAN/remote server, or alongside an active ChatGPT Plus/Pro/Team subscription, one of three distinct architectures fits best.

---

## Architectural Overview

```mermaid
flowchart TB
    subgraph Client["Developer Workstation (Codex Desktop & CLI 0.171+)"]
        CDX["Codex App / codex CLI<br/>wire_api = 'responses'"]
        GW["Route C: Unified Loopback Gateway<br/>https://127.0.0.1:17443 (gateway.mjs)"]
    end

    subgraph LocalGPU["Same-Machine GPU / Apple Silicon / Workstation"]
        OLLAMA["Route A: Ollama / Local vLLM<br/>http://127.0.0.1:11434/v1<br/>(Gemma 4 26B / Qwen3.8 27B 128K)"]
    end

    subgraph SparkServer["Remote / LAN GPU Host (e.g. NVIDIA DGX Spark GB10)"]
        NGX["Nginx :443 TLS + Bearer Auth<br/>/codex/v1/* + /codex/catalog"]
        SWY["Switchyard :4100<br/>Responses ⇄ Chat Completions"]
        GATE["qwen-gate<br/>:8201 Owner (cap 8) | :8202 Guest (cap 2)"]
        VLLM["vLLM :8100<br/>Qwen3.8 Flash-Next FP4 (256K ctx)"]
        NGX --> SWY --> GATE --> VLLM
    end

    subgraph OpenAICloud["OpenAI Cloud"]
        CLOUD["https://chatgpt.com/backend-api/codex"]
    end

    CDX -- "Route A (Direct HTTP)" --> OLLAMA
    CDX -- "Route B (Direct HTTPS + Profiles)" --> NGX
    CDX -- "Route C (Unified Picker)" --> GW
    GW -- "model == 'qwen' (LAN -> Tunnel Failover)" --> NGX
    GW -- "model == 'gpt-*' (Direct / Win Proxy)" --> CLOUD
```

---

## Side-by-Side Decision Matrix

| Dimension | Route A: Direct Local Provider | Route B: Remote Dual-Lane Profiles | Route C: Unified Loopback Gateway (`17443`) |
|---|---|---|---|
| **Best For** | Single developer with Ollama / vLLM on `127.0.0.1` | Multiple workstations sharing one GPU box (LAN or Cloudflare Tunnel) | Power users wanting **OpenAI Cloud + Local Qwen in one picker & thread** |
| **Setup Complexity** | Minimal (10 lines in `config.toml`) | One-click (`start-here.cmd` / `install-linux.sh`) | Automated Windows service (`gateway/install-gateway.ps1`) |
| **Config Example** | [`examples/config.ollama-vllm-direct.toml`](../examples/config.ollama-vllm-direct.toml) | [`examples/config.remote-spark-profiles.toml`](../examples/config.remote-spark-profiles.toml) | [`examples/config.unified-gateway.toml`](../examples/config.unified-gateway.toml) |
| **ChatGPT Login Needed?** | No (`requires_openai_auth = false`) | No (`requires_openai_auth = false`) | Optional (`codex_combined` uses login; `rtx_qwen_local` works offline) |
| **Same-Window Cloud + Local Switch?** | No (requires switching root `model_provider` or `--profile`) | Via CLI `--profile` or `switch-*.cmd` + app restart | **Yes — live per-turn switching inside the same Codex Desktop window** |
| **Owner vs Guest GPU Isolation** | None | **Yes** (`qwen` = 8 slots; `qwen-guest` = 2 slots & token cap) | **Yes** (compatible with upstream `qwen-gate` lanes) |
| **LAN-to-Tunnel Auto-Failover** | N/A (`localhost`) | Install-time fallback (`SPARK_TUNNEL_URL.txt`) | **Live 20s health probe + automatic failover & cooldown** |
| **Agentic Turn Verification** | Model-native only | Model-native + Switchyard codec | **Gateway SSE keepalive + progress-only detection + up to 3 auto-continuations** |
| **Secret Storage** | Optional env var | User env var (`QWEN_SPARK_API_KEY`) | **Per-user Windows DPAPI (`local-token.dpapi` + `token.dpapi`)** |

---

## Route A — Lightweight Direct Local Responses Provider

When running **Ollama (`0.7+`)** or a **vLLM / SGLang** instance with native `/v1/responses` support on the same machine, Codex can talk to it directly without an intermediate proxy:

1. Copy the relevant `[model_providers.*]` stanza from [`examples/config.ollama-vllm-direct.toml`](../examples/config.ollama-vllm-direct.toml) into `~/.codex/config.toml`.
2. Ensure `wire_api = "responses"`, `requires_openai_auth = false`, and `supports_websockets = false`.
3. On Windows, always include `[windows] sandbox = "elevated"` or Codex will block every shell command with `blocked by policy`.

**Tested Lightweight Models on Ollama / Local vLLM:**
- `gemma4:26b` (**Gemma 4 26B**) — strong local coding & fast interactive tool calling on 24–32 GB VRAM.
- `qwen3.8:27b-128k` (**Qwen3.8 27B 128K**) — deep reasoning and multi-file edits with 128K context window.

**Limitations of Route A:**
- Ollama's `/v1/models` is OpenAI-list formatted, so you **cannot** set `model_catalog_url` to `/v1/models` (Codex will log `Unknown model` and use fallback context window limits unless you set `model_context_window` in a profile overlay).
- Switching back to OpenAI Cloud in Codex Desktop requires editing root `model_provider` in `config.toml` and restarting the app.

---

## Route B — Remote Inference Server + Owner/Guest Dual-Lane Profiles

When your heavy model (such as **Qwen3.8 Flash-Next FP4** with 262,144-token context on an **NVIDIA DGX Spark GB10** or multi-GPU Linux server) runs over the network, **Route B** solves four production problems:

1. **Zero Client GPU Footprint**: Client laptops and x86 build servers need zero CUDA/weights; they connect over HTTPS (`SPARK_BASE=https://192.168.1.100` on LAN, or `https://example-tunnel.trycloudflare.com` off-site).
2. **Codex-Native Model Metadata (`/codex/catalog`)**: Eliminates `Unknown model` warnings and configures exact `context_window = 262144`, `auto_compact_token_limit = 226000`, `shell_type = "shell_command"`, and `supported_reasoning_levels` (`none`, `low`, `medium`, `xhigh`).
3. **Codex 0.171+ Standalone Profile Overlays**: Automatically writes `~/.codex/qwen-spark.config.toml` (Owner) and `~/.codex/qwen-spark-guest.config.toml` (Guest) while stripping legacy `[profiles.*]` blocks from `config.toml`.
4. **Atomic Root-Key Switching (`Set-QwenCodexDefault`)**: `tools/switch-model.ps1` updates root `model`, `model_provider`, and `model_reasoning_effort` in place without ever creating duplicate TOML keys, backed by a 9-item protocol self-test (`scripts/selftest.ps1` / `scripts/selftest.sh`).

---

## Route C — Codex Unified Model Gateway (`127.0.0.1:17443`)

Codex Desktop (`0.171+`) binds its model picker to the active `model_provider`. If you point `model_provider` directly at a local server, OpenAI's cloud models disappear from the UI; if you keep `model_provider = "openai"`, your local model disappears.

**Route C (`gateway/gateway.mjs`)** resolves this cleanly:
- Listens on `https://127.0.0.1:17443` with a locally generated CA/leaf certificate (`initialize.ps1`) and per-user DPAPI auth (`X-Local-Gateway-Key`).
- Exposes `codex_combined` (`/backend-api/codex`), which fetches your live authenticated OpenAI Cloud catalog, merges in `qwen` from `qwen-catalog.json`, and routes `POST /responses` per turn based on `parsed.model`:
  - `model === "qwen"` → forwarded to your RTX Spark server (with automatic LAN-to-Tunnel failover, SSE `response.in_progress` keepalives, `tool_search` client adaptation, and incomplete-turn auto-continuation).
  - Any OpenAI Cloud model (`gpt-*`) → forwarded upstream to `https://chatgpt.com/backend-api/codex` (with automatic Windows loopback proxy discovery).
- Also exposes `rtx_qwen_local` (`/rtx-qwen/local/v1`) for 100% air-gapped / logged-out local operation.

## Recommended Progression

1. **Start with Route A** if you just installed Ollama or vLLM on your own workstation and want a 2-minute smoke test.
2. **Use Route B** for Linux/macOS clients, headless CI/x86 build servers, or multi-user teams sharing an RTX Spark server via `--profile qwen-spark` and `--profile qwen-spark-guest`.
3. **Upgrade Windows workstations to Route C** (`gateway/install-gateway.ps1 -RegisterTask -MergeConfig`) when you want seamless same-window Cloud + Local model switching in Codex Desktop with background failover and turn-completion guards.
