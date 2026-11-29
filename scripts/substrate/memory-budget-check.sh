#!/usr/bin/env bash
set -uo pipefail
CONTAINER="${SUBSTRATE_CONTAINER:-substrate-live}"
UNIT_DIR="${SUBSTRATE_UNIT_DIR:-}"
fails=0
if command -v docker >/dev/null 2>&1 && docker inspect "$CONTAINER" >/dev/null 2>&1; then
  IN_CONTAINER=0
else IN_CONTAINER=1; fi
csh()  { if [ "$IN_CONTAINER" = 1 ]; then sh -c "$1"; else docker exec "$CONTAINER" sh -c "$1"; fi; }
csys() { if [ "$IN_CONTAINER" = 1 ]; then systemctl "$@"; else docker exec "$CONTAINER" systemctl "$@"; fi; }
if [ -z "$UNIT_DIR" ]; then
  if [ -d "$(dirname "$0")/units" ]; then UNIT_DIR="$(dirname "$0")/units"
  elif [ -d /usr/lib/systemd/system ]; then UNIT_DIR=/usr/lib/systemd/system
  else UNIT_DIR="$(dirname "$0")/units"; fi
fi
say()  { printf '%s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; fails=$((fails + 1)); }
ok()   { printf 'ok    %s\n' "$*"; }
to_bytes() {
  local v="${1:-}"
  case "$v" in
    *[Gg]) echo $(( ${v%[Gg]} * 1024 * 1024 * 1024 )) ;;
    *[Mm]) echo $(( ${v%[Mm]} * 1024 * 1024 )) ;;
    *[Kk]) echo $(( ${v%[Kk]} * 1024 )) ;;
    ''|*[!0-9]*) echo 0 ;;
    *) echo "$v" ;;
  esac
}
unit_role_disabled() {
  local unit="$1" inv="${SUBSTRATE_UNIT_DIR:-$(dirname "$0")}/vessels.inventory.json"
  [ -f "$inv" ] || inv="$(dirname "$0")/vessels.inventory.json"
  [ -f "$inv" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  local roles="${ENABLED_ROLES:-}"
  [ -n "$roles" ] || return 1
  local unit_role
  unit_role="$(jq -r --arg u "${unit}.service" '.vessels[] | select(.unit==$u) | .role // empty' "$inv" 2>/dev/null | head -1)"
  [ -n "$unit_role" ] || return 1
  case ",${DISABLED_VESSELS:-}," in *",${unit}.service,"*) return 0 ;; esac
  local enabled_roles
  enabled_roles="$(jq -r --arg g "$roles" '[.roles[$g] // empty] | flatten | join(",")' "$inv" 2>/dev/null)"
  [ -n "$enabled_roles" ] || return 1
  case ",${enabled_roles}," in *",${unit_role},"*) return 1 ;; *) return 0 ;; esac
}
gb() { awk -v b="${1:-0}" 'BEGIN{ printf "%.1fG", b/1073741824 }'; }
say "== declared budget vs host =="
total_bytes=0
declare -a capped=()
shopt -s nullglob
for f in "$UNIT_DIR"/*.service; do
  m="$(grep -oP '^MemoryMax=\K.*' "$f" 2>/dev/null | tail -1)"
  [ -n "$m" ] || continue
  b="$(to_bytes "$m")"
  total_bytes=$(( total_bytes + b ))
  capped+=("$(basename "$f" .service):$b")
done
shopt -u nullglob
if [ "${#capped[@]}" -eq 0 ]; then
  fail "no unit declares MemoryMax — the whole fleet is unbounded (check SUBSTRATE_UNIT_DIR=$UNIT_DIR)"
else
  host_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
  host_bytes=$(( host_kb * 1024 ))
  say "      host MemTotal      : $(gb $host_bytes)"
  say "      sum of MemoryMax   : $(gb $total_bytes) across ${#capped[@]} capped unit(s)"
  others="$(ps -eo rss,comm --sort=-rss 2>/dev/null | awk 'NR>1 && $1 > 2097152 {printf "        %.1fG  %s\n", $1/1048576, $2}' | head -5)"
  foreign_kb="$(ps -eo rss,comm --sort=-rss 2>/dev/null \
    | awk -v c="$CONTAINER" 'NR>1 && $1 > 2097152 && $2 !~ /^(bun|node|surreal|valkey)$/ {s+=$1} END{print s+0}')"
  foreign_bytes=$(( foreign_kb * 1024 ))
  headroom=$(( host_bytes - foreign_bytes ))
  if [ -n "$others" ]; then
    say "      foreign >2G processes (not this fleet):"
    say "$others"
    say "      headroom after them : $(gb $headroom)"
  fi
  if [ "$total_bytes" -gt "$host_bytes" ]; then
    fail "declared caps ($(gb $total_bytes)) EXCEED host RAM ($(gb $host_bytes)) — a cap above the host's memory is not a cap; the kernel OOM killer decides instead"
  elif [ "$total_bytes" -gt "$headroom" ]; then
    fail "declared caps ($(gb $total_bytes)) fit host RAM but EXCEED real headroom ($(gb $headroom)) once foreign tenants are counted — this is the shape that killed surrealdb: a cap sized for a dedicated box, running on a shared one"
  else ok "declared caps fit real headroom ($(gb $headroom))"; fi
fi
say ""
say "== OOM victim ordering =="
{
  top="$(csh 'for d in /proc/[0-9]*; do r=$(awk "/^VmRSS:/{print \$2}" $d/status 2>/dev/null); [ -n "$r" ] || continue; c=$(tr "\0" " " < $d/cmdline 2>/dev/null | cut -c1-90); echo "$r $c"; done | sort -rn | head -1' 2>/dev/null)"
  [ -n "$top" ] || top="$(csh "ps -eo rss,args --sort=-rss 2>/dev/null | awk 'NR>1' | head -1" 2>/dev/null)"
  top_rss_kb="$(awk '{print $1+0}' <<<"$top")"
  if [ "${top_rss_kb:-0}" -gt 0 ]; then
    say "      largest in-container RSS: $(gb $(( top_rss_kb * 1024 ))) — ${top}"
  else say "      largest in-container RSS: UNMEASURED (ps returned nothing in $CONTAINER) — not zero, unknown"; fi
  uncapped=0
  shopt -s nullglob
  for f in "$UNIT_DIR"/*.service; do grep -q '^MemoryMax=' "$f" || uncapped=$((uncapped + 1)); done
  shopt -u nullglob
  total_units=$(ls -1 "$UNIT_DIR"/*.service 2>/dev/null | wc -l)
  say "      uncapped units: $uncapped of $total_units"
  if [ "$total_units" -gt 0 ] && [ "$uncapped" -gt $(( total_units / 2 )) ]; then
    fail "$uncapped of $total_units units are uncapped while the largest process IS capped — the cap elects a victim rather than bounding pressure; cap by class or cap nothing"
  else ok "capped units are the majority"; fi
}
say ""
say "== recoverability of capped units =="
{
  for entry in "${capped[@]}"; do
    u="${entry%%:*}"
    enabled="$(csys is-enabled "$u" 2>&1 | tr -d '\r')"
    state="$(csys is-active "$u" 2>&1 | tr -d '\r')"
    case "$enabled" in
      masked|masked-runtime)
        if unit_role_disabled "$u"; then
          ok "$u is $enabled — role not in ENABLED_ROLES=${ENABLED_ROLES:-<unset>}; masked by design, nothing to recover"
        else fail "$u is $enabled (state=$state) but its role IS enabled — Restart=on-failure and self-recovery are BOTH disarmed; an OOM here is unrecoverable without a human"; fi
        ;;
      *) ok "$u recoverable (is-enabled=$enabled, state=$state)" ;;
    esac
  done
}
say ""
if [ "$fails" -gt 0 ]; then say "$fails FAIL(s) — the fleet's memory budget or its recovery path does not hold."; exit 1; fi
say "memory budget and victim ordering OK."
