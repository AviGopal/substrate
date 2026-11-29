#!/usr/bin/env bash
set -euo pipefail
ARMS_FILE="${ARMS_FILE:-/usr/local/share/substrate/llm-arms.json}"
[ -f "$ARMS_FILE" ] || ARMS_FILE="$(dirname "$0")/llm-arms.json"
UNIT_DIR="${UNIT_DIR:-/etc/systemd/system}"
ENV_DIR="${ENV_DIR:-/etc/substrate}"
VESSEL_RUNTIME="${VESSEL_RUNTIME:-/vessels/llm-resolver-vessel}"
BUN="${BUN_BIN:-/root/.bun/bin/bun}"
command -v jq >/dev/null 2>&1 || { echo "render-llm-arms: jq missing" >&2; exit 1; }
if [ -n "${LLM_ARMS:-}" ]; then
  arms_json="$(printf '%s' "$LLM_ARMS" | jq -c '.')" || { echo "render-llm-arms: LLM_ARMS is not valid JSON" >&2; exit 1; }
else arms_json="$(jq -c '.arms' "$ARMS_FILE")"; fi
key_map="$(jq -c '.provider_key_env // {}' "$ARMS_FILE")"
mkdir -p "$UNIT_DIR" "$ENV_DIR"
count="$(printf '%s' "$arms_json" | jq 'length')"
i=0
while [ "$i" -lt "$count" ]; do
  arm="$(printf '%s' "$arms_json" | jq -c ".[$i]")"
  id="$(printf '%s' "$arm" | jq -r '.id')"
  model="$(printf '%s' "$arm" | jq -r '.model')"
  provider="$(printf '%s' "$arm" | jq -r '.provider')"
  port="$(printf '%s' "$arm" | jq -r '.port')"
  key_var="$(printf '%s' "$key_map" | jq -r --arg p "$provider" '.[$p] // empty')"
  i=$((i + 1))
  if [ -z "$id" ] || [ -z "$model" ] || [ -z "$provider" ] || [ -z "$port" ]; then echo "render-llm-arms: skipping malformed arm: $arm" >&2; continue; fi
  if [ -z "$key_var" ]; then echo "render-llm-arms: unknown provider '$provider' (no key var in provider_key_env) — skipping arm '$id'" >&2; continue; fi
  {
    printf '# rendered by render-llm-arms.sh — arm %s (%s / %s)\n' "$id" "$model" "$provider"
    printf 'LLM_DEFAULT_MODEL=%s\n' "$model"
    printf 'LLM_PINNED_PROVIDER=%s\n' "$provider"
  } > "$ENV_DIR/llm-$id.env"
  chmod 600 "$ENV_DIR/llm-$id.env" 2>/dev/null || true
  cat > "$UNIT_DIR/llm-$id.service" <<UNIT
[Unit]
Description=llm-resolver-$id ($model via $provider — rendered from llm-arms.json)
After=activity-api.service discovery-vessel.service identity-vessel.service
Wants=activity-api.service

[Service]
Type=simple
# Location independence (law 11): materialize this arm ONLY where its provider
# credential lives. ExecCondition (not ExecStartPre) makes an absent key a clean
# SKIP, not a failure, so the same image runs everywhere and the arm appears
# wherever $key_var is present — no per-role config, no dead arm in the pool.
ExecCondition=/bin/sh -c 'grep -Eq "^$key_var=[^=]*[A-Za-z0-9]" /etc/substrate/env'
EnvironmentFile=/etc/substrate/env
# The per-arm pin loads AFTER /etc/substrate/env (which sets a shared
# LLM_DEFAULT_MODEL), so this arm's model/provider win. Leading dash = optional.
EnvironmentFile=-$ENV_DIR/llm-$id.env
Environment=PORT=$port
Environment=HOST=127.0.0.1
Environment=LLM_RESOLVER_VESSEL_ID=llm-resolver-$id
WorkingDirectory=$VESSEL_RUNTIME
ExecStart=$BUN $VESSEL_RUNTIME/src/index.ts
# Stateless LLM proxy: a hung upstream call must not hold the stop job for the
# 90s default; 15s is generous for a clean discovery deregister.
TimeoutStopSec=15
Restart=on-failure
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT
  echo "render-llm-arms: rendered arm '$id' -> $UNIT_DIR/llm-$id.service (port $port, gated on $key_var)"
done
echo "render-llm-arms: $count arm(s) processed"
