# Local Secrets Directory (`secrets/`)

Drop your deployment-specific credentials here before running `start-here.cmd`, `scripts/install.ps1`, `scripts/install.sh`, or `gateway/install-gateway.ps1`.

All `.txt`, `.crt`, `.pem`, and `.key` files in this folder are ignored by `.gitignore` and must **never** be committed to version control.

## Files Read by the Toolkit

| File | Required? | Format / Purpose |
|---|---|---|
| `codex-api-key.txt` | **Yes** (Routes B & C) | Single-line bearer token (for example `sk-rtx-<64-hex-chars>`) matching your server's Nginx / Switchyard bearer map. Stored into `QWEN_SPARK_API_KEY` (Route B) or encrypted per-user with Windows DPAPI into `token.dpapi` (Route C). |
| `ca.crt` | Optional | PEM Root CA certificate if your LAN inference portal (`https://192.168.1.100`) uses a private CA. Used by `trust-ca.cmd` (`scripts/trust-ca.ps1`), `install.sh --trust-ca`, and `gateway/install-gateway.ps1` to build `codex-ca-bundle.pem`. |
| `SPARK_TUNNEL_URL.txt` | Optional | Single-line fallback public HTTPS URL (for example `https://example-tunnel.trycloudflare.com`). When `SPARK_BASE` on LAN is unreachable, `install.ps1` and `install.sh` automatically probe this URL and update `kit.env`. |

## Generating a Fresh Bearer Key

```bash
# Linux / macOS / Git Bash (71 chars: sk-rtx- + 64 hex chars)
printf 'sk-rtx-%s\n' "$(openssl rand -hex 32)" > secrets/codex-api-key.txt
```

```powershell
# Windows PowerShell
$bytes = New-Object byte[] 32
[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$key = 'sk-rtx-' + ([BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant())
Set-Content -LiteralPath .\secrets\codex-api-key.txt -Value $key -NoNewline -Encoding ASCII
```
