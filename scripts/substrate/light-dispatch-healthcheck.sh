#!/usr/bin/env bash
set -u
UNIT="${LD_UNIT:-light-dispatch-vessel.service}"
URL="${LD_HEALTH_URL:-http://127.0.0.1:8280/health}"
MAX_TIME="${LD_PROBE_TIMEOUT:-5}"
state="$(systemctl show "$UNIT" -p SubState --value 2>/dev/null)"
if [ "$state" != "running" ]; then echo "[ld-healthcheck] SubState=$state (not running) — skipping probe, deferring to Restart=always"; exit 0; fi
probe() {
  local out
  out="$(curl -s -o /dev/null -w '%{http_code}' --max-time "$MAX_TIME" "$URL" 2>/dev/null)"
  echo "${out:-000}"
}
code1="$(probe)"
if [ "$code1" = "200" ]; then echo "[ld-healthcheck] ok ($code1)"; exit 0; fi
sleep 2
code2="$(probe)"
if [ "$code2" = "200" ]; then echo "[ld-healthcheck] recovered on recheck (first=$code1 second=$code2)"; exit 0; fi
echo "[ld-healthcheck] /health unresponsive twice (first=$code1 second=$code2) while SubState=running — alive-but-hung; restarting $UNIT"
systemctl restart "$UNIT"
