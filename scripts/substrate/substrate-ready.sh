#!/usr/bin/env bash
set -uo pipefail
CONTAINER="${CONTAINER:-substrate-live}"
TIMEOUT=120; ONCE=0; QUICK=0; JSON=0; SERVICES_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --timeout) TIMEOUT="$2"; shift 2 ;;
    --once) ONCE=1; shift ;;
    --quick) QUICK=1; ONCE=1; shift ;;
    --json) JSON=1; shift ;;
    --services-only) SERVICES_ONLY=1; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
if command -v docker >/dev/null 2>&1 && docker inspect "$CONTAINER" >/dev/null 2>&1; then
  IN_CONTAINER=0
else IN_CONTAINER=1; fi
csh()  { if [ "$IN_CONTAINER" = 1 ]; then sh -c "$1"; else docker exec "$CONTAINER" sh -c "$1"; fi; }
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INV="${VESSELS_INVENTORY:-}"
if [ -z "$INV" ]; then
  if [ "$IN_CONTAINER" = 1 ] && [ -f /workspace/substrate/fleet/vessels.inventory.json ]; then
    INV=/workspace/substrate/fleet/vessels.inventory.json
  elif [ "$IN_CONTAINER" = 1 ] && [ -f /usr/local/share/substrate/vessels.inventory.json ]; then
    INV=/usr/local/share/substrate/vessels.inventory.json
  elif [ -f "$SCRIPT_DIR/vessels.inventory.json" ]; then
    INV="$SCRIPT_DIR/vessels.inventory.json"
  fi
fi
if [ -z "$INV" ] || [ ! -f "$INV" ]; then echo "[ready] no inventory found" >&2; exit 2; fi
command -v jq >/dev/null 2>&1 || { echo "[ready] jq required" >&2; exit 2; }
rows() {
  jq -r '.vessels[] | [.unit, .role, (.health_port // ""), (.health_path // "/health"), (.core // false)] | join("|")' "$INV"
}
LOOP_PREV=""
LOOP_CUR=""
snapshot_restarts() {
  csh 'systemctl list-units --type=service --all --no-legend --plain 2>/dev/null | awk "{print \$1}" | grep -v "^$" | tr "\n" " " | xargs -r systemctl show --property=Id,NRestarts --no-pager 2>/dev/null' 2>/dev/null \
    | awk -F= '
        /^Id=/{id=$2}
        /^NRestarts=/{n=$2}
        /^[[:space:]]*$/{ if(id!=""){print id "\t" n} ; id=""; n="" }
        END{ if(id!=""){print id "\t" n} }'
}
restarting() {
  local unit="$1" now prev
  now="$(printf '%s' "$LOOP_CUR" | awk -F'\t' -v U="$unit" '$1==U {print $2}')"
  prev="$(printf '%s' "$LOOP_PREV" | awk -F'\t' -v U="$unit" '$1==U {print $2}')"
  [ -n "$now" ] && [ -n "$prev" ] || return 1
  [ "$now" -gt "$prev" ] 2>/dev/null || return 1
  local st rs
  st="$(csh "systemctl show '$unit' -p ActiveState --value 2>/dev/null" 2>/dev/null || true)"
  rs="$(csh "systemctl show '$unit' -p Result --value 2>/dev/null" 2>/dev/null || true)"
  [ "$st" = "inactive" ] && [ "$rs" = "success" ] && return 1
  return 0
}
IS_SPOKE=0
_hub="$(csh 'grep -m1 "^HUB_DISCOVERY_URL=" /etc/substrate/env 2>/dev/null | cut -d= -f2- | tr -d "\"'"'"'"' 2>/dev/null || true)"
[ -n "$_hub" ] && IS_SPOKE=1
if [ "$IS_SPOKE" = 0 ]; then
  _roles="$(csh 'grep -m1 "^ENABLED_ROLES=" /etc/substrate/env 2>/dev/null | cut -d= -f2- | tr -d "\"'"'"'"' 2>/dev/null || true)"
  case ",$_roles," in *,spoke,*) IS_SPOKE=1 ;; esac
fi
HAS_SELECTION=0
_sel="$(csh 'grep -m1 -E "^(PROFILE|ENABLED_VESSELS|ENABLED_ROLES|DISABLED_VESSELS)=" /etc/substrate/env 2>/dev/null | cut -d= -f2- | tr -d "\"'"'"'"' 2>/dev/null || true)"
[ -n "$_sel" ] && HAS_SELECTION=1
check_unit() { # unit role port path core -> echo status: ok|down|skipped|masked
  local unit="$1" role="$2" port="$3" path="$4" core="${5:-}" enabled state
  enabled="$(csh "systemctl is-enabled '$unit' 2>/dev/null" 2>/dev/null || true)"
  state="$(csh "systemctl is-active '$unit' 2>/dev/null" 2>/dev/null || true)"
  # A MASK IS NOT A SKIP, AND ON A STANDALONE IT IS AN OUTAGE.
  #
  # A masked unit is `is-enabled: masked` / `is-active: inactive`, which fell
  # through the membership case below into `skipped` — the same bucket as a unit
  # whose ExecCondition legitimately declined to run. So the two cheapest health
  # signals an operator has both went green through a dead data plane: measured,
  # `--quick` printed `[ready] fleet ready` and exited 0 — and `docker ps` said
  # `(healthy)`, because this IS the container HEALTHCHECK — with surrealdb,
  # activity-api, identity-vessel and llm-resolver-vessel masked and dead, every
  # port answering 000.
  #
  # This is the same class as the restart loop check 5b was grown for: a failure
  # state that reports as a healthy resting state. The mask is the newer hiding
  # place.
  #
  # Masking IS how a spoke is composed, so it cannot be failed unconditionally —
  # that would fail every correctly-built spoke. The discriminator is topology:
  # on a spoke a masked core unit is the design; on a standalone nothing in the
  # inventory's core set should ever be masked, and if it is, the fleet is down
  if [ "$enabled" = "masked" ] || [ "$enabled" = "masked-runtime" ]; then
    if [ "$core" = "true" ] && [ "$IS_SPOKE" = 0 ] && [ "$HAS_SELECTION" = 0 ]; then echo down; return; fi
    echo masked; return
  fi
  case "$enabled" in
    enabled|static|enabled-runtime) ;;
    *)
      case "$state" in
        active|activating|failed) ;;
        *) echo skipped; return ;;
      esac
      ;;
  esac
  if [ "$(csh "systemctl show '$unit' -p ConditionResult --value 2>/dev/null" 2>/dev/null || true)" = "no" ]; then echo skipped; return; fi
  if [ -n "$port" ]; then
    if csh "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:$port$path 2>/dev/null" 2>/dev/null | grep -q '^200$'; then
      echo ok
    else echo down; fi
    return
  fi
  case "$unit" in
    *.timer) [ "$state" = "active" ] && echo ok || echo down; return ;;
  esac
  local utype
  utype="$(csh "systemctl show '$unit' -p Type --value 2>/dev/null" 2>/dev/null || true)"
  if [ "$role" = "seed" ] || [ "$utype" = "oneshot" ]; then
    if [ "$(csh "systemctl is-failed '$unit' 2>/dev/null" 2>/dev/null || true)" = "failed" ]; then echo down; return; fi
    if restarting "$unit"; then echo down; return; fi
    echo ok
    return
  fi
  if [ "$state" = "active" ] && restarting "$unit"; then echo down; return; fi
  [ "$state" = "active" ] && echo ok || echo down
}
pass() {
  RESULTS=""; FAILING=0; MASKED=0
  LOOP_PREV="$LOOP_CUR"; LOOP_CUR="$(snapshot_restarts)"
  while IFS='|' read -r unit role port path core; do
    [ "$unit" = "substrate-ready.service" ] && continue
    [ "$SERVICES_ONLY" = 1 ] && [ "${unit%.timer}" != "$unit" ] && continue
    [ "$QUICK" = 1 ] && [ "$core" != "true" ] && [ -z "$port" ] && continue
    s="$(check_unit "$unit" "$role" "$port" "$path" "$core")"
    RESULTS="${RESULTS}${unit}|${s}
"
    [ "$s" = "down" ] && FAILING=$((FAILING+1))
    [ "$s" = "masked" ] && MASKED=$((MASKED+1))
  done < <(rows)
}
deadline=$(( $(date +%s) + TIMEOUT ))
LOOP_WINDOW="${READY_LOOP_WINDOW:-25}"
if [ "$ONCE" = 1 ] && [ "$QUICK" != 1 ]; then pass; sleep "$LOOP_WINDOW"; fi
while :; do
  pass
  [ "$FAILING" = 0 ] && break
  [ "$ONCE" = 1 ] && break
  [ "$(date +%s)" -ge "$deadline" ] && break
  sleep 3
done
if [ "$JSON" = 1 ]; then
  printf '%s' "$RESULTS" | jq -R -s '
    split("\n") | map(select(length>0) | split("|") | {unit: .[0], status: .[1]})
    | {ready: (map(select(.status=="down")) | length == 0), vessels: .}'
else
  printf '%s' "$RESULTS" | while IFS='|' read -r unit s; do
    [ -n "$unit" ] || continue
    printf '%-45s %s\n' "$unit" "$s"
  done
  if [ "${MASKED:-0}" -gt 0 ]; then
    if [ "$IS_SPOKE" = 1 ]; then
      echo "[ready] $MASKED unit(s) masked — expected on a spoke: the hub serves those shapes" >&2
    else echo "[ready] $MASKED unit(s) masked — NOT counted as down (not core). Masks persist across restarts; clear with 'vessel-ctl apply'" >&2; fi
    printf '%s' "$RESULTS" | awk -F'|' '$2=="masked"{printf "[ready]   masked: %s\n", $1}' >&2
  fi
  if [ "$FAILING" = 0 ]; then echo "[ready] fleet ready"; else echo "[ready] NOT ready: $FAILING unit(s) down" >&2; fi
fi
[ "$FAILING" = 0 ]
