# Codex Unified Model Gateway (`127.0.0.1:17443`)

`gateway/` contains the local HTTPS loopback multiplexer that lets **OpenAI Codex Desktop & CLI** display and switch between **OpenAI Cloud models** and your **self-hosted RTX Spark Qwen model** inside the **same window and model picker** — without logging out or editing `config.toml` between turns.

For full architectural details, see [docs/02-unified-gateway-deep-dive.md](../docs/02-unified-gateway-deep-dive.md).

## Quick Install (Windows)

1. Save your upstream Spark bearer key (`sk-rtx-<64-hex>`) to `../secrets/codex-api-key.txt` (and optional `../secrets/ca.crt`).
2. Preview or run the installer from PowerShell 7 (`pwsh`):

```powershell
# Preview without touching disk
pwsh -NoProfile -File .\gateway\install-gateway.ps1 -DryRun

# Install files, compile GatewaySupervisor.cs on the fly, generate DPAPI tokens & loopback certs,
# register Logon Scheduled Task + 1-min Watchdog, and merge unified providers into ~/.codex/config.toml
pwsh -NoProfile -File .\gateway\install-gateway.ps1 -RegisterTask -MergeConfig
```

## Directory Layout Created Under `%LOCALAPPDATA%\CodexRtx`

```text
%LOCALAPPDATA%\CodexRtx\
├─ work\
│  ├─ codex-unified-gateway\        # gateway.mjs, GatewaySupervisor.exe (compiled from .cs), initialize.ps1,
│  │                                # loopback.{crt,key}, loopback-ca.crt, codex-ca-bundle.pem,
│  │                                # local-token.dpapi, qwen-catalog.json, cloud-catalog-snapshot.json
│  ├─ rtx-codex-provider\           # gateway-key.ps1, token.dpapi, check-provider.mjs
│  └─ rtx-ssh\                      # Optional id_ed25519 + rtx-known-hosts for SSH tunnel URL auto-sync
└─ outputs\
   └─ rtx-host-root-ca.crt          # Optional private Root CA staged from secrets\ca.crt
```

## Environment Variables Supported by `gateway.mjs`

| Variable | Default | Purpose |
|---|---|---|
| `CODEX_LOCAL_GATEWAY_PORT` | `17443` | Loopback HTTPS port bound on `127.0.0.1` |
| `CODEX_RTX_LAN_ORIGIN` | `https://192.168.1.100` | Primary LAN origin probed every 20 seconds via `/health` |
| `CODEX_RTX_ORIGIN` | *(empty)* | Force a single upstream origin (disables LAN/Tunnel failover) |
| `CODEX_RTX_SSH_USER` | `spark-admin` | SSH username used when refreshing rotating tunnel URLs |
| `CODEX_RTX_REMOTE_URL_CMD` | `cat /srv/spark-portal/REMOTE_URL` | Remote command executed over SSH to fetch latest tunnel URL |
| `QWEN_QUEUED_REQUEST_DEADLINE_MS` | `600000` | Header timeout budget when requests queue behind busy GPU slots |
| `QWEN_VERIFY_FAIL_PASSTHROUGH` | `1` | Deliver buffered model completion if transient turn-verifier errors occur |
