# Server-Side Responses Bridge (`server-bridge/`)

OpenAI Codex Desktop & CLI (`0.171+`) speak the **OpenAI Responses wire protocol** (`wire_api = "responses"`), including SSE event framing (`response.output_text.delta`, `response.reasoning_summary_text.delta`, `response.output_item.added`, `response.completed` with strictly monotonic `sequence_number`), `additional_tools` developer items, and a Codex-specific model catalog schema (`/codex/catalog`).

Meanwhile, most self-hosted GPU inference engines (**vLLM**, **SGLang**, **TensorRT-LLM**) expose `/v1/chat/completions` (`openai_chat`) or partial Responses implementations that lack Codex's catalog format, `additional_tools` decoding, or multi-tenant lane isolation.

This directory provides the battle-tested server-side bridge stack that turns any vLLM `/v1/chat/completions` backend into a production Codex Responses endpoint with **Owner / Guest GPU fairness**:

```text
Codex Desktop / CLI
   │  HTTPS :443  (Bearer sk-rtx-...)
   ▼
Nginx (:443 TLS + Bearer Auth + Static Catalog)
   ├─ GET  /codex/v1/models   ──► Static JSON: only exposes {"id": "qwen"}
   ├─ GET  /codex/catalog     ──► Static JSON: Codex model metadata (262,144 context, effort levels)
   └─ POST /codex/v1/responses ─► Switchyard (:4100, Responses ⇄ Chat Completions codec)
                                     ├─ model="qwen"       ─► qwen-gate :8201 (Owner lane: 8 slots)
                                     └─ model="qwen-guest" ─► qwen-gate :8202 (Guest lane: 2 slots, token cap)
                                                                  │
                                                                  ▼
                                                             vLLM :8100 (--enable-auto-tool-choice --tool-call-parser=qwen3_xml)
```

## Included Files

| File | Purpose |
|---|---|
| [`routes.toml`](routes.toml) | Switchyard routing config mapping `qwen` to `:8201` (Owner) and **both** `qwen-guest` (hyphen) and `qwen_guest` (underscore) to `:8202` (Guest). |
| [`qwen-gate.py`](qwen-gate.py) | Zero-dependency Python HTTP admission proxy enforcing 3 lanes (`:8200` WebUI JWT fair lane, `:8201` Owner priority lane, `:8202` Codex Guest fail-closed lane). |
| [`compose.gate.example.yaml`](compose.gate.example.yaml) | Docker Compose service definitions for `qwen-gate` and `switchyard`. |
| [`../gateway/src-patches/`](../gateway/src-patches/) | Rust codec patches (`switchyard-responses-mod.rs` & `switchyard-responses-buffered.rs`) adding `additional_tools` developer-item preservation and Codex namespace/custom-tool round-tripping to Switchyard 0.4.0. |

## Nginx Location Snippet (`/codex/*`)

Serve `/codex/v1/models` and `/codex/catalog` directly from Nginx (with bearer token validation) and proxy `/codex/v1/responses` to Switchyard with buffering disabled:

```nginx
# Map valid bearer keys in /etc/nginx/codex-keys.map:
#   "Bearer sk-rtx-<your-64-hex-key>" 1;
map $http_authorization $codex_auth_ok {
    default 0;
    include /etc/nginx/codex-keys.map;
}

location = /codex/v1/models {
    if ($codex_auth_ok = 0) { return 401 '{"error":{"message":"Unauthorized"}}'; }
    default_type application/json;
    return 200 '{"object":"list","data":[{"id":"qwen","object":"model","owned_by":"rtx-spark"}]}';
}

location = /codex/catalog {
    if ($codex_auth_ok = 0) { return 401 '{"error":{"message":"Unauthorized"}}'; }
    default_type application/json;
    alias /etc/nginx/static/qwen-catalog.json; # Copy from gateway/qwen-catalog.json
}

location /codex/v1/ {
    if ($codex_auth_ok = 0) { return 401 '{"error":{"message":"Unauthorized"}}'; }
    proxy_pass http://switchyard:4100/v1/;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_buffering off;
    proxy_cache off;
    proxy_read_timeout 900s;
}
```

## Critical Lessons Learned

1. **`/codex/catalog` vs `/codex/v1/models`**: Never set `model_catalog_url` in `config.toml` to `/codex/v1/models`. Codex expects `{"models":[{"slug":"qwen","context_window":262144,...}]}` from `model_catalog_url`; feeding it an OpenAI `{"object":"list","data":[...]}` payload triggers `failed to decode models response`.
2. **Hyphen vs Underscore Route IDs (`qwen-guest`)**: Switchyard matches `[routes.*].id` **verbatim** against the JSON `"model"` field, and strips custom HTTP headers before forwarding upstream. Therefore, lane routing must be encoded in the model slug (`qwen` vs `qwen-guest`), and `routes.toml` **must** register `id = "qwen-guest"` with a hyphen.
3. **vLLM Tool Parser Flags**: Always launch Qwen3 / Qwen3.8 on vLLM with `--enable-auto-tool-choice --tool-call-parser=qwen3_xml` (and `--reasoning-parser=deepseek_r1` or native Qwen3 reasoning parser) so Switchyard receives structured `tool_calls` instead of raw XML in assistant text.
