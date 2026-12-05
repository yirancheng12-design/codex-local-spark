#!/usr/bin/env bash
# Codex Local Spark — Linux / macOS 9-Item Responses Self-Test (curl-only, zero Python dependency)
# Usage:
#   bash scripts/selftest.sh
#   bash scripts/selftest.sh --base https://192.168.1.100 --lane guest
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BASE="" ; LANE="" ; MODEL="" ; KEY="" ; OUT="" ; QUIET=0
while [ $# -gt 0 ]; do
  case "$1" in
    --base) BASE="$2"; shift 2 ;;
    --lane) LANE="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --key) KEY="$2"; shift 2 ;;
    --kit-root) KIT_ROOT="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --quiet) QUIET=1; shift ;;
    *) echo "Unknown argument: $1"; exit 2 ;;
  esac
done
[ -z "$OUT" ] && OUT="$KIT_ROOT/verify/selftest-latest.json"
mkdir -p "$(dirname "$OUT")"

ENVF="$KIT_ROOT/kit.env"
[ ! -f "$ENVF" ] && ENVF="$KIT_ROOT/kit.env.example"
cfg_get() { [ -f "$ENVF" ] && sed -n "s|^$1=||p" "$ENVF" | tail -1 | tr -d '\r' | sed 's/^"\(.*\)"$/\1/;s/^'"'"'\(.*\)'"'"'$/\1/' || true; }
[ -z "$BASE" ] && BASE="$(cfg_get SPARK_BASE)"
[ -z "$BASE" ] && BASE="https://192.168.1.100"
[ -z "$LANE" ] && LANE="$(cfg_get GATE_LANE)"
[ -z "$LANE" ] && LANE="owner"
[ -z "$MODEL" ] && MODEL="$(cfg_get QWEN_MODEL)"
if [ -z "$KEY" ] || [ "${#KEY}" -lt 20 ]; then KEY="$(cfg_get QWEN_SPARK_API_KEY)"; fi
if [ -z "$KEY" ] || [ "${#KEY}" -lt 20 ]; then [ -f "$KIT_ROOT/secrets/codex-api-key.txt" ] && KEY="$(tr -d '\r\n' < "$KIT_ROOT/secrets/codex-api-key.txt")"; fi
[ -z "$KEY" ] && KEY="${QWEN_SPARK_API_KEY:-}"
[ "$LANE" = "guest" ] && MODEL="qwen-guest"
[ -z "$MODEL" ] && MODEL="qwen"
BASE="${BASE%/}"
if [ -z "$KEY" ]; then echo "API key missing: set QWEN_SPARK_API_KEY in kit.env or save key to secrets/codex-api-key.txt" >&2; exit 2; fi
command -v curl >/dev/null 2>&1 || { echo "curl is required; install curl first." >&2; exit 2; }

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
FAILS=0
ROWS=""
add() {
  local name="$1" ok="$2" detail="$3"
  local tag; if [ "$ok" = "1" ]; then tag="PASS"; else tag="FAIL"; FAILS=$((FAILS+1)); fi
  detail="${detail//\"/}"
  ROWS="$ROWS{\"check\":\"$name\",\"pass\":$([ "$ok" = "1" ] && echo true || echo false),\"detail\":\"$detail\"},"
  [ "$QUIET" = "1" ] || echo "  $tag  $name   $detail"
}
call() { # call <path> <json|-> <stream:0|1> <timeout>
  local path="$1" body="$2" stream="$3" to="$4" out="$TMPD/resp.$$" code
  local args=(-sS -k --max-time "$to" -o "$out" -w '%{http_code}')
  [ "$stream" = "1" ] && args+=(-N --no-buffer)
  args+=(-H "Authorization: Bearer $KEY")
  if [ "$body" != "-" ]; then args+=(-X POST -H "Content-Type: application/json" --data-binary "$body"); fi
  code="$(curl "${args[@]}" "$BASE$path" 2>"$TMPD/err" || echo 000)"
  HTTP="$code"; BODY="$(cat "$out" 2>/dev/null || true)"; ERR="$(tr '\n' ' ' < "$TMPD/err" 2>/dev/null || true)"
}

echo ""
echo "== Codex Local Spark Self-Test ==  $BASE   model=$MODEL   lane=$LANE"

call "/codex/v1/models" "-" 0 25
IDS="$(printf '%s' "$BODY" | grep -o '"id":"[^"]*"' | sed 's/.*"id":"//;s/"//' | paste -sd, -)"
[ "$HTTP" = "200" ] && [ -n "$IDS" ] && OK=1 || OK=0
add "1 Model catalog" "$OK" "http=$HTTP ids=$IDS $ERR"
ONLY_LOCAL=1; IFS=',' read -ra ARR <<< "$IDS"
for m in "${ARR[@]}"; do case "$m" in qwen|qwen-guest) ;; *) ONLY_LOCAL=0 ;; esac; done
[ -n "$IDS" ] || ONLY_LOCAL=0
add "2 Local model isolation" "$ONLY_LOCAL" "ids=$IDS"

call "/codex/v1/responses" "{\"model\":\"$MODEL\",\"input\":\"Reply with exactly: OK\",\"stream\":false}" 0 240
ANS="$(printf '%s' "$BODY" | grep -o '"text":"[^"]*"' | tail -1 | sed 's/.*"text":"//;s/"$//')"
[ "$HTTP" = "200" ] && [ -n "${ANS// /}" ] && OK=1 || OK=0
add "3 Non-stream response" "$OK" "http=$HTTP answer=${ANS:0:40} $ERR"

call "/codex/v1/responses" "{\"model\":\"$MODEL\",\"input\":\"Explain in one sentence what model you are.\",\"stream\":true}" 1 300
TX="$(printf '%s' "$BODY" | grep -c 'response.output_text.delta' || true)"
RS="$(printf '%s' "$BODY" | grep -c 'reasoning_summary_text.delta' || true)"
CP="$(printf '%s' "$BODY" | grep -c '"type":"response.completed"' || true)"
[ "${TX:-0}" -gt 0 ] && OK=1 || OK=0
add "4 Stream output text" "$OK" "deltas=$TX http=$HTTP $ERR"
[ "${RS:-0}" -gt 0 ] && OK=1 || OK=0
add "5 Stream reasoning" "$OK" "reasoningDeltas=$RS"
[ "${CP:-0}" -gt 0 ] && OK=1 || OK=0
add "6 Stream completion" "$OK" "completed=$CP"
SEQ_OK=1; PREV=-1; SEQN=0
while read -r n; do
  [ -z "$n" ] && continue
  SEQN=$((SEQN+1)); if [ "$n" -le "$PREV" ] 2>/dev/null; then SEQ_OK=0; fi
  PREV="$n"
done < <(printf '%s' "$BODY" | grep -o '"sequence_number":[0-9]*' | sed 's/.*://')
add "7 Monotonic sequence_number" "$SEQ_OK" "count=$SEQN sequenceMonotonic=$([ "$SEQ_OK" = "1" ] && echo True || echo False)"

TOOL='{"model":"MODELPLACE","input":"You MUST call the get_weather tool for Beijing; do not guess.","stream":false,"tool_choice":"auto","tools":[{"type":"function","name":"get_weather","description":"Query city weather","parameters":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}]}'
TOOL="${TOOL/MODELPLACE/$MODEL}"
call "/codex/v1/responses" "$TOOL" 0 240
FCN="$(printf '%s' "$BODY" | grep -o '"type":"function_call"' | head -1 || true)"
FNAME="$(printf '%s' "$BODY" | grep -o '"name":"[^"]*"' | head -1 | sed 's/.*"name":"//;s/"//' || true)"
FARG="$(printf '%s' "$BODY" | grep -o '"arguments":"[^"]*\(\\\\.[^"]*\)*"' | head -1 | cut -c1-60 || true)"
[ "$HTTP" = "200" ] && [ -n "$FCN" ] && OK=1 || OK=0
add "8 Function tool call" "$OK" "http=$HTTP ${FNAME} ${FARG}"

# 9) Guest hyphen route (`qwen-guest`) check
if [ "$MODEL" != "qwen-guest" ]; then
  call "/codex/v1/responses" '{"model":"qwen-guest","input":"Reply with exactly: OK","stream":false}' 0 240
  GANS="$(printf '%s' "$BODY" | grep -o '"text":"[^"]*"' | tail -1 | sed 's/.*"text":"//;s/"$//')"
  [ "$HTTP" = "200" ] && [ -n "${GANS// /}" ] && OK=1 || OK=0
  add "9 Guest route (qwen-guest)" "$OK" "http=$HTTP answer=${GANS:0:40} $ERR"
else
  add "9 Guest route (qwen-guest)" 1 "Covered by Check 3 (running on guest lane)"
fi

if [ "$FAILS" -eq 0 ]; then ALLOK=true; else ALLOK=false; fi
printf '{"ok":%s,"base_url":"%s","model":"%s","lane":"%s","transport":"curl","kit_root":"%s","checked_at":"%s","model_ids":"%s","checks":[%s]}\n' \
  "$ALLOK" "$BASE" "$MODEL" "$LANE" "$KIT_ROOT" "$(date '+%F %T')" "$IDS" "${ROWS%,}" > "$OUT"
echo ""
echo "Report written to $OUT"
if [ "$FAILS" -eq 0 ]; then echo CODEX_ENDPOINT_OK; exit 0; else echo SELFTEST_FAILED; exit 1; fi
