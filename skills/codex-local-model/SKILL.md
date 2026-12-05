---
name: codex-local-model
description: Connect, configure, switch, and self-test local or self-hosted LLMs (Ollama, vLLM, SGLang, RTX Spark Qwen) in OpenAI Codex Desktop & CLI (0.171+). Use when setting up a local Responses provider, dual-lane remote profiles, the 127.0.0.1:17443 unified cloud+local gateway, or diagnosing Codex config.toml / tool-calling / TLS errors.
---

# Codex Local Model Integration Skill

Use this skill whenever the user wants to connect a self-hosted or local model (**Ollama**, **vLLM**, **SGLang**, **NVIDIA DGX/RTX Spark Qwen**) to **OpenAI Codex Desktop or CLI (`0.171+`)**, switch between local and cloud models, or debug local provider failures.

## Step 1: Choose the Right Integration Route

Ask or infer which of the three battle-tested routes matches the user's setup (see `docs/01-three-routes-comparison.md` in this repo):

1. **Route A — Direct Local Responses Provider (`examples/config.ollama-vllm-direct.toml`)**
   - **When to use**: Ollama (`0.7+`, e.g., `gemma4:26b` or `qwen3.8:27b-128k`) or local vLLM/SGLang with native `/v1/responses` running on `127.0.0.1`, no multi-user rate-limiting needed, and no need for same-window cloud+local picker switching.
   - **Key config rules**:
     - `wire_api = "responses"`, `requires_openai_auth = false`, `supports_websockets = false`.
     - **Omit** `model_catalog_url` unless the server serves Codex's `{ "models": [{ "slug": ... }] }` catalog schema (never point `model_catalog_url` to `/v1/models`!).
     - On Windows, always add `[windows] sandbox = "elevated"`.

2. **Route B — Remote Server + Owner/Guest Dual-Lane Profiles (`scripts/install.ps1` / `scripts/install.sh`)**
   - **When to use**: Connecting x86/ARM Windows, Linux, or macOS machines to a shared LAN/remote GPU host (such as RTX Spark serving `/codex/v1` + `/codex/catalog` behind Nginx + Switchyard + `qwen-gate.py`).
   - **Execution**:
     - Configure `kit.env` (copy from `kit.env.example`, set `SPARK_BASE=https://192.168.1.100` or tunnel URL) and place bearer key in `secrets/codex-api-key.txt`.
     - Windows: `pwsh -NoProfile -File scripts/install.ps1` (preview first with `-DryRun`).
     - Linux/macOS: `bash scripts/install.sh` (preview first with `--dry-run`).
   - **Switching**:
     - Per-invocation: `codex --profile qwen-spark` (Owner, 8 slots) or `codex --profile qwen-spark-guest` (Guest, 2 slots).
     - Default root switch on Windows: `pwsh -NoProfile -File tools/switch-model.ps1 -Action local|guest|cloud|status|list|effort`.

3. **Route C — Unified Loopback Gateway on `127.0.0.1:17443` (`gateway/install-gateway.ps1`)**
   - **When to use**: Windows Codex Desktop & CLI users who want **both OpenAI Cloud models and local RTX Spark Qwen inside a single unified model picker (`codex_combined`)** with live per-turn switching, DPAPI secret protection, automatic LAN-to-Tunnel failover, and incomplete-turn auto-continuation.
   - **Execution**:
     - Ensure PowerShell 7 (`pwsh`) and Node.js 20+ are available, and `secrets/codex-api-key.txt` exists.
     - Preview: `pwsh -NoProfile -File gateway/install-gateway.ps1 -DryRun`
     - Install & register: `pwsh -NoProfile -File gateway/install-gateway.ps1 -RegisterTask -MergeConfig`
     - Note: `install-gateway.ps1` automatically compiles `gateway/GatewaySupervisor.cs` into `%LOCALAPPDATA%\CodexRtx\work\codex-unified-gateway\GatewaySupervisor.exe` using Windows built-in `csc.exe`.

## Step 2: Mandatory Guardrails When Editing `~/.codex/config.toml`

1. **Never Create Duplicate Root Keys**:
   - In TOML, `model`, `model_provider`, and `model_reasoning_effort` must appear **before the first `[table]` header** and at most **once** each. Prepending a second `model = "..."` breaks Codex startup with `failed to parse config`. Always mutate root keys in place (`Set-QwenCodexDefault` in `scripts/qwen-lib.ps1`) and write UTF-8 **without BOM**.
2. **Never Write Legacy `[profiles.<name>]` Inside `config.toml`**:
   - Codex `0.171+` rejects `[profiles.*]` inside `config.toml` when `--profile` is used. Always write standalone `~/.codex/<name>.config.toml` overlay files instead.
3. **Always Enable Elevated Sandbox on Windows**:
   - Ensure `[windows]` with `sandbox = "elevated"` exists in `~/.codex/config.toml`, otherwise local model shell/tool execution fails with `blocked by policy`.
4. **Clear `TERM=dumb` When Invoking `codex` From Non-Interactive Shells**:
   - Run `$env:TERM = $null` (PowerShell) or `env -u TERM` (Bash) before running `codex --version` or `codex exec`.

## Step 3: Verification Checklist

Never claim Codex local integration is working without running protocol verification:

- **Route B / Server Endpoint Verification (9 Checks)**:
  - Windows: `pwsh -NoProfile -File scripts/selftest.ps1` → must print `CODEX_ENDPOINT_OK` (verifying model list, local isolation, non-stream answer, SSE text deltas, SSE reasoning deltas, `response.completed`, strictly monotonic `sequence_number`, `function_call` emission, and `qwen-guest` hyphen route).
  - Linux/macOS: `bash scripts/selftest.sh` → must print `CODEX_ENDPOINT_OK`.
- **Route C / Unified Gateway Verification**:
  - Check port `17443` listener (`Get-NetTCPConnection -LocalPort 17443 -State Listen`) and verify `GET https://127.0.0.1:17443/health` and `/rtx-qwen/local/v1/models` (with `X-Local-Gateway-Key`) return `HTTP 200`.
- **Troubleshooting**:
  - If `curl exit 35` / TLS handshake fails on a tunnel domain, check DNS for `198.18.x.x` / `198.19.x.x` (Clash/Mihomo TUN `fake-ip` hijack) and instruct the user to add the tunnel domain to `DIRECT` rules (see `docs/04-troubleshooting-pitfalls.md`).
