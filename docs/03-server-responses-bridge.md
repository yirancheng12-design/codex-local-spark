# 03 · Server-Side Responses Bridge & Dual-Lane GPU Gate

This guide explains how the server side (RTX Spark / Linux GPU host) exposes a vLLM or SGLang `/v1/chat/completions` engine as a fully compliant OpenAI Codex `wire_api = "responses"` service with **Owner / Guest concurrency isolation**.

---

## 1. End-to-End Server Topology

```mermaid
sequenceDiagram
    participant C as Codex CLI / Desktop
    participant N as Nginx :443 (TLS + Auth)
    participant S as Switchyard :4100 (Rust Codec)
    participant G as qwen-gate (:8201 / :8202)
    participant V as vLLM :8100 (Qwen3.8 FP4)

    C->>N: GET /codex/catalog (Bearer sk-rtx-...)
    N-->>C: 200 OK {"models":[{"slug":"qwen","context_window":262144,...}]}

    C->>N: POST /codex/v1/responses (model="qwen" or "qwen-guest", stream=true)
    N->>S: Proxy /v1/responses (proxy_buffering off)
    Note over S: Decode Responses JSON + additional_tools<br/>Route by exact model ID in routes.toml
    alt model == "qwen" (Owner Lane)
        S->>G: POST :8201/v1/chat/completions
        Note over G: Owner Priority (cap=8, full tokens)
    else model == "qwen-guest" (Guest Lane)
        S->>G: POST :8202/v1/chat/completions
        Note over G: Fail-closed Guest (cap=2, clamp max_tokens<=8192,<br/>yields whenever owner_wait > 0)
    end
    G->>V: POST :8100/v1/chat/completions
    V-->>G: SSE chat.completion.chunk (content + reasoning + tool_calls)
    G-->>S: Stream chunks
    S-->>N: Encode Responses SSE (monotonic sequence_number 0..N + response.completed)
    N-->>C: Stream SSE events
```

---

## 2. Why Codex Needs `/codex/catalog` (Not `/codex/v1/models`)

Codex queries two different discovery endpoints depending on configuration:

1. **`GET /codex/v1/models`** (standard OpenAI model list):
   ```json
   {
     "object": "list",
     "data": [{ "id": "qwen", "object": "model", "owned_by": "rtx-spark" }]
   }
   ```
   Used by health checks and basic model enumeration. Only `qwen` is listed so cloud model names never pollute a local-only provider.

2. **`GET /codex/catalog`** (Codex-native `model_catalog_url` schema — see [`gateway/qwen-catalog.json`](../gateway/qwen-catalog.json)):
   ```json
   {
     "models": [
       {
         "slug": "qwen",
         "display_name": "Qwen FlashNext - RTX_HOST",
         "context_window": 262144,
         "max_context_window": 262144,
         "auto_compact_token_limit": 226000,
         "shell_type": "shell_command",
         "default_reasoning_level": "none",
         "supported_reasoning_levels": [
           { "effort": "none", "description": "Respond without a separate reasoning phase." },
           { "effort": "low", "description": "Use brief, focused reasoning." },
           { "effort": "medium", "description": "Use standard reasoning." },
           { "effort": "xhigh", "description": "Use the deepest native reasoning setting for complex tasks." }
         ],
         "input_modalities": ["text", "image"],
         "supports_search_tool": true
       }
     ]
   }
   ```
   - **Never point `model_catalog_url` at `/codex/v1/models`!** Doing so causes Codex `0.171+` to fail with `failed to decode models response`.
   - Setting `"shell_type": "shell_command"` tells Codex to expose standard JSON function tools (`exec_command` / `write_stdin`) rather than proprietary GPT-only native patch grammars.
   - Note that `supported_reasoning_levels` explicitly defines `none`, `low`, `medium`, and `xhigh` (`high` is intentionally omitted to match Qwen's reasoning budget tiers; `tools/switch-model.ps1 -Action effort` validates against this live array).

---

## 3. Switchyard Codec Patches (`gateway/src-patches/`)

Stock OpenAI Responses-to-Chat translators often fail on Codex `0.171+` payloads for three reasons. The Rust patches in [`gateway/src-patches/`](../gateway/src-patches/) (`switchyard-responses-mod.rs` and `switchyard-responses-buffered.rs`) resolve all three:

1. **`additional_tools` Developer Input Items**:
   - Responses-lite turns in Codex can pass tool schemas inside `input[]` as `{ "type": "additional_tools", "role": "developer", "tools": [...] }` instead of top-level `tools`. `switchyard-responses-buffered.rs` extracts these definitions into `request.tools` for downstream `openai_chat` encoding while preserving their round-trip structure.
2. **Tool Namespaces & Custom Tool Outputs**:
   - Flattens and restores MCP/connector tool namespaces (`namespace__tool_name`) and `custom_tool_call_output` items cleanly across turns.
3. **Native Output Guard (`is_native_output`)**:
   - Explicitly validates non-translatable OpenAI-native output blocks (`apply_patch_call`, `shell_call`, `computer_call`, `image_generation_call`) before streaming so errors surface deterministically instead of emitting malformed SSE frames.

---

## 4. `routes.toml` & The `qwen-guest` Hyphen Lesson

Switchyard strips custom HTTP headers (such as `X-Qwen-Gate-Token`) when translating requests to `openai_chat`. Consequently, **lane selection must travel inside the `"model"` field**:

- Owner profile (`qwen-spark.config.toml`) sends `"model": "qwen"`.
- Guest profile (`qwen-spark-guest.config.toml`) sends `"model": "qwen-guest"`.

In [`server-bridge/routes.toml`](../server-bridge/routes.toml), both routes rewrite the target upstream model ID back to `"qwen"` (`id = "qwen"` under `[targets.*]`) so vLLM serves the exact same loaded weights, while directing traffic to different `qwen-gate` ports:

- `[routes.qwen]` (`id = "qwen"`) → `http://qwen-gate:8201/v1` (Owner lane)
- `[routes.qwen_guest_hyphen]` (`id = "qwen-guest"`) → `http://qwen-gate:8202/v1` (Codex Guest lane)
- `[routes.qwen_guest]` (`id = "qwen_guest"`) → `http://qwen-gate:8202/v1` (Legacy underscore alias kept for backward compatibility)

---

## 5. `qwen-gate.py` Three-Lane Admission Control

On a single-engine local server (for example NVIDIA GB10 running `Qwen3.8 Flash-Next FP4` with `--max-num-seqs=4 --max-num-batched-tokens=4096`), two heavy background Codex tasks from a colleague or CI runner would otherwise saturate KV cache and stall your interactive coding session.

[`server-bridge/qwen-gate.py`](../server-bridge/qwen-gate.py) sits immediately in front of `vllm:8100` and enforces strict priority scheduling (`Admission` condition variable):

| Port | Lane Name | Classification | Concurrency & Clamping |
|---|---|---|---|
| `:8200` | `fair` | Verifies Open WebUI `X-OpenWebUI-User-Jwt` (HS256); `admin` / `GATE_OWNER_EMAILS` → `owner`, everyone else → `guest` (fail-closed). | Guests max `2` concurrent, body ≤ 400 KB, `max_tokens` clamped ≤ `4096`. |
| `:8201` | `owner` | Dedicated upstream for Switchyard `[routes.qwen]`. | Owner max `8` concurrent, **zero token clamping**, never waits behind guests. |
| `:8202` | `codex` | Dedicated upstream for Switchyard `[routes.qwen_guest_hyphen]`. **Fail-closed**: treated as `guest` regardless of headers. | Shares global `guest_busy < 2` pool, blocks new guest admits whenever `owner_wait > 0`, body ≤ 3 MB (to fit Codex tool schemas), `max_tokens` clamped ≤ `8192`. |

Live telemetry is available at `GET http://127.0.0.1:8200/gate/stats` (`owner_busy`, `guest_busy`, `owner_wait_ms_avg`, `guest_rejected`, `clamped_max_tokens`).
