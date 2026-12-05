#!/usr/bin/env bash
# Codex Local Spark — Linux / macOS One-Click Installer
# Usage:
#   bash scripts/install.sh                     # Reads kit.env (or kit.env.example), updates ~/.codex
#   bash scripts/install.sh --dry-run           # Preview changes without modifying disk
#   bash scripts/install.sh --lane guest --trust-ca --with-skills
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$KIT_ROOT/kit.env"
A_CODEX_HOME="" ; A_BASE="" ; A_LANE="" ; A_MODEL="" ; A_KEY="" ; A_PROFILE="" ; A_TRUST_DIR=""
SKIP_SELFTEST=0 ; DRY=0 ; TRUST_CA=0 ; WITH_SKILLS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --env) ENV_FILE="$2"; shift 2 ;;
    --codex-home) A_CODEX_HOME="$2"; shift 2 ;;
    --base) A_BASE="$2"; shift 2 ;;
    --lane) A_LANE="$2"; shift 2 ;;
    --model) A_MODEL="$2"; shift 2 ;;
    --key) A_KEY="$2"; shift 2 ;;
    --profile) A_PROFILE="$2"; shift 2 ;;
    --trust-dir) A_TRUST_DIR="$2"; shift 2 ;;
    --trust-ca) TRUST_CA=1; shift ;;
    --with-skills) WITH_SKILLS=1; shift ;;
    --skip-selftest) SKIP_SELFTEST=1; shift ;;
    --dry-run) DRY=1; shift ;;
    *) echo "Unknown argument: $1"; exit 2 ;;
  esac
done

if [ ! -f "$ENV_FILE" ] && [ -f "$KIT_ROOT/kit.env.example" ]; then
  if [ "$DRY" = "0" ]; then
    cp "$KIT_ROOT/kit.env.example" "$ENV_FILE"
  else
    ENV_FILE="$KIT_ROOT/kit.env.example"
  fi
fi

SPARK_BASE=""; QWEN_MODEL=""; GATE_LANE=""; QWEN_SPARK_API_KEY=""; KIT_PROFILE_NAME=""
if [ -f "$ENV_FILE" ]; then
  set -a
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  set +a
fi
KIT_PROFILE_NAME="${PROFILE_NAME:-}"
PROFILE_NAME="${A_PROFILE:-${KIT_PROFILE_NAME:-qwen-spark}}"
BASE_URL="${A_BASE:-${SPARK_BASE:-https://192.168.1.100}}"
LANE="${A_LANE:-${GATE_LANE:-owner}}"
MODEL="${A_MODEL:-${QWEN_MODEL:-qwen}}"
CODEX_HOME_DIR="${A_CODEX_HOME:-${CODEX_HOME:-$HOME/.codex}}"
[ "$LANE" = "guest" ] && MODEL="qwen-guest"
[ -z "$A_TRUST_DIR" ] && A_TRUST_DIR="$PWD"

API_KEY="${A_KEY:-}"
if [ "${#API_KEY}" -lt 20 ] && [ -f "$KIT_ROOT/secrets/codex-api-key.txt" ]; then
  API_KEY="$(tr -d '\r\n' < "$KIT_ROOT/secrets/codex-api-key.txt")"
fi
if [ "${#API_KEY}" -lt 20 ]; then API_KEY="${QWEN_SPARK_API_KEY:-}"; fi
if [ "${#API_KEY}" -lt 20 ] && [ "$DRY" = "0" ]; then read -r -p "Paste your Codex bearer key sk-rtx-... (Enter to skip): " API_KEY || true; fi
[ -z "$API_KEY" ] && API_KEY="REPLACE_ME"
echo "[1/5] Key length: ${#API_KEY} chars (redacted)"

probe() {
  local url="$1" code ids tmpf
  tmpf="$(mktemp)"
  code="$(curl -sS -k -o "$tmpf" -w '%{http_code}' --max-time 25 -H "Authorization: Bearer $API_KEY" "$url/codex/v1/models" 2>/dev/null || echo 000)"
  ids="$(grep -o '"id":"[^"]*"' "$tmpf" 2>/dev/null | sed 's/.*"id":"//;s/"//' | paste -sd, - || true)"
  rm -f "$tmpf"
  echo "$code|$ids"
}
echo "[2/5] Probing Spark Responses endpoint: $BASE_URL"
IFS='|' read -r CODE IDS <<<"$(probe "$BASE_URL")"
echo "      http=$CODE ids=$IDS"
if [ "$CODE" != "200" ] || [ -z "$IDS" ]; then
  if [ -f "$KIT_ROOT/secrets/SPARK_TUNNEL_URL.txt" ]; then
    TUN="$(tr -d '\r\n' < "$KIT_ROOT/secrets/SPARK_TUNNEL_URL.txt")"
    if [ -n "$TUN" ] && [ "${TUN%/}" != "${BASE_URL%/}" ]; then
      echo "      LAN unreachable; probing fallback tunnel $TUN"
      IFS='|' read -r CODE2 IDS2 <<<"$(probe "$TUN")"
      echo "      http=$CODE2 ids=$IDS2"
      if [ "$CODE2" = "200" ] && [ -n "$IDS2" ]; then
        BASE_URL="${TUN%/}"
        echo "      Switched to public tunnel: $BASE_URL"
        if [ "$DRY" = "0" ] && [ -f "$ENV_FILE" ]; then
          sed -i.bak "s|^SPARK_BASE=.*|SPARK_BASE=$BASE_URL|" "$ENV_FILE" && rm -f "$ENV_FILE.bak"
        fi
        CODE=200
      fi
    fi
  fi
fi
if [ "$CODE" != "200" ] && [ "$DRY" = "0" ]; then
  echo "Spark endpoint unreachable: verify 1) server & Switchyard status, 2) LAN vs tunnel URL (see docs/04-troubleshooting-pitfalls.md), 3) SPARK_BASE in kit.env" >&2
  exit 1
fi
BASE_URL="${BASE_URL%/}"

mkdir -p "$CODEX_HOME_DIR"
CONF="$CODEX_HOME_DIR/config.toml"
BEGIN='# >>> QWEN-SPARK KIT BEGIN >>>'
END='# <<< QWEN-SPARK KIT END <<<'
echo "[3/5] Writing Codex config $CONF"
HAVE_CONF=0; [ -f "$CONF" ] && HAVE_CONF=1
if [ "$DRY" = "0" ] && [ "$HAVE_CONF" = "1" ]; then
  cp -f "$CONF" "$CONF.bak-$(date +%Y%m%d-%H%M%S)"
  echo "      Backed up existing config -> $CONF.bak-*"
fi
KEPT=""
if [ "$HAVE_CONF" = "1" ]; then
  KEPT="$(awk -v b="$BEGIN" -v e="$END" 'index($0,b)==1{skip=1} index($0,e)==1{skip=0;next} skip!=1{print}' "$CONF" | grep -Ev '^[[:space:]]*\[profiles\.qwen-spark(-guest)?\][[:space:]]*$' || true)"
fi
BLOCK="$BEGIN
# Managed by codex-local-spark: delete this block to uninstall.
# Installed at $(date '+%F %T') from $KIT_ROOT
# Companion profile overlays: $PROFILE_NAME.config.toml / $PROFILE_NAME-guest.config.toml

[model_providers.$PROFILE_NAME]
name = \"Qwen Spark · RTX Spark Local Model\"
base_url = \"$BASE_URL/codex/v1\"
model_catalog_url = \"$BASE_URL/codex/catalog\"
wire_api = \"responses\"
env_key = \"QWEN_SPARK_API_KEY\"
requires_openai_auth = false
supports_websockets = false
request_max_retries = 3
stream_max_retries = 3
stream_idle_timeout_ms = 120000
$END"
NEW="$KEPT
$BLOCK"
if [ "$HAVE_CONF" = "0" ]; then
  NEW="# >>> QWEN-SPARK KIT DEFAULT >>>
model = \"$MODEL\"
model_provider = \"$PROFILE_NAME\"
model_reasoning_effort = \"medium\"
# <<< QWEN-SPARK KIT DEFAULT <<<

$NEW"
  echo "      Fresh config detected: initialized root defaults to local Qwen"
fi
if [ "$DRY" = "1" ]; then printf '%s\n' "$NEW"; else printf '%s\n' "$NEW" > "$CONF"; echo "      Wrote $CONF"; fi

write_profile() {
  local name="$1" model="$2" note="$3" f txt
  f="$CODEX_HOME_DIR/$name.config.toml"
  txt="# Generated by codex-local-spark: codex --profile $name   ($note)
# Supported model_reasoning_effort values: none / low / medium / xhigh
model = \"$model\"
model_provider = \"$PROFILE_NAME\"
model_context_window = 262144
model_reasoning_effort = \"medium\""
  if [ "$DRY" = "1" ]; then echo "      (dry-run) Would write $f"; else printf '%s\n' "$txt" > "$f"; echo "      Wrote $f"; fi
}
write_profile "$PROFILE_NAME" "$MODEL" "Owner lane: 8 concurrent slots"
write_profile "$PROFILE_NAME-guest" "qwen-guest" "Guest lane: max 2 concurrent slots, zero owner contention"

if [ "$WITH_SKILLS" = "1" ] && [ -d "$KIT_ROOT/skills/codex-local-model" ]; then
  if [ "$DRY" = "1" ]; then
    echo "      (dry-run) Would copy skill to $CODEX_HOME_DIR/skills/codex-local-model"
  else
    mkdir -p "$CODEX_HOME_DIR/skills/codex-local-model"
    cp -R "$KIT_ROOT/skills/codex-local-model/." "$CODEX_HOME_DIR/skills/codex-local-model/"
    echo "      Installed skill -> $CODEX_HOME_DIR/skills/codex-local-model"
  fi
fi

echo "[4/5] Persisting QWEN_SPARK_API_KEY"
if [ "$DRY" = "1" ]; then echo "      (dry-run) Skipped"; else
  for RC in "$HOME/.bashrc" "$HOME/.profile"; do
    touch "$RC"
    if ! grep -q 'QWEN_SPARK_API_KEY' "$RC"; then
      printf '\n# codex-local-spark\nexport QWEN_SPARK_API_KEY="%s"\n' "$API_KEY" >> "$RC"
      echo "      Appended export to $RC"
    else
      echo "      QWEN_SPARK_API_KEY already present in $RC; skipped"
    fi
  done
  export QWEN_SPARK_API_KEY="$API_KEY"
fi

if [ "$TRUST_CA" = "1" ] && [ "$DRY" = "0" ] && [ -f "$KIT_ROOT/secrets/ca.crt" ]; then
  echo "      Installing private Root CA (may prompt for sudo)"
  if sudo cp "$KIT_ROOT/secrets/ca.crt" /usr/local/share/ca-certificates/qwen-spark-ca.crt 2>/dev/null && sudo update-ca-certificates >/dev/null 2>&1; then
    echo "      Root CA installed"
  else
    echo "      Root CA install skipped (non-fatal; curl probes use -k)"
  fi
fi

if [ "$SKIP_SELFTEST" = "0" ] && [ "$DRY" = "0" ]; then
  echo "[5/5] Running 9-item self-test"
  bash "$SCRIPT_DIR/selftest.sh" --base "$BASE_URL" --lane "$LANE" --model "$MODEL" --key "$API_KEY" --kit-root "$KIT_ROOT"
fi

echo
echo "Setup complete! Quick usage:"
echo "  codex --profile $PROFILE_NAME          # Owner lane (8 concurrent slots)"
echo "  codex --profile $PROFILE_NAME-guest    # Guest lane (2 concurrent slots, zero owner contention)"
echo "  Change Spark URL: edit SPARK_BASE in $ENV_FILE, then run bash scripts/selftest.sh"
