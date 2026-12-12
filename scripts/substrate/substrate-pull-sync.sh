#!/usr/bin/env bash
set -uo pipefail
PULLSYNC_ARGS=("$@")
if [ "${PULLSYNC_REEXECED:-}" = 1 ] && [ -n "${PULLSYNC_T0:-}" ]; then :; else PULLSYNC_T0="$(date +%s)"; fi
unit_timeout_s() {
  local _ut_unit="${PULLSYNC_UNIT:-substrate-pull-sync.service}" _ut_v
  [ "$(systemctl show "$_ut_unit" -p LoadState --value 2>/dev/null || true)" = loaded ] || { echo 3600; return 0; }
  _ut_v="$(systemctl show "$_ut_unit" -p TimeoutStartUSec --value 2>/dev/null || true)"
  case "$_ut_v" in ''|infinity) echo 3600; return 0 ;; esac
  printf '%s\n' "$_ut_v" | awk '{ t = 0
    for (i = 1; i <= NF; i++) { n = $i; sub(/[a-z]+$/, "", n); u = $i; sub(/^[0-9.]+/, "", u)
      if (n == "") { print 3600; exit }
      if (u == "us") t += n / 1e6; else if (u == "ms") t += n / 1e3; else if (u == "" || u == "s" || u == "sec") t += n
      else if (u == "min" || u == "m") t += n * 60; else if (u == "h") t += n * 3600; else if (u == "d") t += n * 86400
      else { print 3600; exit } }
    if (t < 1) t = 3600; printf "%d\n", t }'
}
: "${UNIT_TIMEOUT_S:=$(unit_timeout_s)}"
GEN_QUEUE=""
SLOW_QUEUE=""
PULLSYNC_ACCEPTED_DIR="${PULLSYNC_ACCEPTED_DIR:-}"
PULLSYNC_GATE_DIR="${PULLSYNC_GATE_DIR:-${PULLSYNC_ACCEPTED_DIR:+${PULLSYNC_ACCEPTED_DIR%/*}}}"
GATE_LIBEXEC_DIR="${PULLSYNC_LIBEXEC_DIR:-/usr/local/libexec/substrate}"
MIRROR_BIN=/usr/local/bin/mirror-to-live
if [ -n "$PULLSYNC_ACCEPTED_DIR" ] && [ -f "$PULLSYNC_ACCEPTED_DIR/scripts/substrate/mirror-to-live.sh" ]; then MIRROR_BIN="$PULLSYNC_ACCEPTED_DIR/scripts/substrate/mirror-to-live.sh"; fi
CLONE_DIR="${MITOSIS_PUSH_CLONE_DIR:-/workspace/git/vessels}"
RUNTIME_DIR="${MITOSIS_RUNTIME_DIR:-/vessels}"
INV="${VESSELS_INVENTORY:-/workspace/substrate/fleet/vessels.inventory.json}"
[ -f "$INV" ] || INV=/usr/local/share/substrate/vessels.inventory.json
MARKER_DIR=/workspace/.pull-sync
LAST_GOOD_DIR=/workspace/.last-good
BRANCH="${BRANCH:-dev}"
STAGGER_SECONDS="${STAGGER_SECONDS:-8}"
MITOSIS_LOCK=/workspace/mitosis-pending.json
MITOSIS_LOCK_TTL_MIN="${MITOSIS_LOCK_TTL_MIN:-30}"
AUTHORING_MARKER_DIR="${AUTHORING_MARKER_DIR:-/workspace/authoring-inflight}"
AUTHORING_MARKER_TTL_MIN="${AUTHORING_MARKER_TTL_MIN:-40}"
STALE_AUTHORING_MARKER_MIN="${STALE_AUTHORING_MARKER_MIN:-90}"
DEFERRAL_LOG=/workspace/pull-sync-deferrals.jsonl
mkdir -p "$MARKER_DIR" "$LAST_GOOD_DIR"
log() { PASS_LAST_LOG="$*"; echo "[pull-sync $(date -Iseconds)] $*"; }
restart_breadcrumb() {
  _rb_dir="${RESTART_BREADCRUMB_DIR:-/workspace/restart-requests}"
  mkdir -p "$_rb_dir" 2>/dev/null || return 0
  _rb_if="${3:-null}"
  case "$_rb_if" in ''|*[!0-9]*) _rb_if=null ;; esac
  printf '{"requester":"pull-sync","reason":"%s","in_flight":%s,"at":"%s"}' "$2" "$_rb_if" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$_rb_dir/$1.json" 2>/dev/null || true
}
RESTART_WINDOW_FILE="${RESTART_WINDOW_FILE:-/workspace/restart-window.json}"
RESTART_READY_S=""
store_head() {
  dev_resolve '{"impulse":{"pointer":{"type":"record_read","head":true}}}' --max-time "${1:-10}" 2>/dev/null | jq -r '(.at_seq // .content.at_seq // empty) | tostring' 2>/dev/null
}
systemctl() {
  if [ "${1:-}" = restart ]; then restart_span "$@"; else command systemctl "$@"; fi
}
restart_closure() {
  local -a _cl_q=("$@"); local _cl_seen=" $* " _cl_m _cl_i=0
  while [ "$_cl_i" -lt "${#_cl_q[@]}" ]; do
    for _cl_m in $(command systemctl show -p ConsistsOf --value "${_cl_q[$_cl_i]}.service" 2>/dev/null); do
      case "$_cl_m" in *.service) _cl_m="${_cl_m%.service}" ;; *) continue ;; esac
      case "$_cl_seen" in *" $_cl_m "*) ;; *) _cl_seen="$_cl_seen$_cl_m "; _cl_q+=("$_cl_m") ;; esac
    done
    _cl_i=$((_cl_i + 1))
  done
  echo "${_cl_q[*]}"
}
restart_left() { RL=$(( $1 - SECONDS )); [ "$RL" -ge 1 ] || RL=1; }
unit_port() {
  local _up_u="${1%.service}.service"; UP=""
  command -v jq >/dev/null 2>&1 && [ -f "${INV:-}" ] && UP="$(jq -r --arg u "$_up_u" '.vessels[] | select(.unit == $u) | .health_port // empty' "$INV" 2>/dev/null | head -1)"
  if [ -z "$UP" ]; then
    UP="$(command systemctl cat "$_up_u" 2>/dev/null | grep -oE '^Environment="?[A-Z][A-Z0-9_]*_PORT=[0-9]+' | grep -oE '[0-9]+$')"
    case "$UP" in *[!0-9]*) UP="" ;; esac
  fi
}
restart_ready() { # unit end -> waits until it is active and answers, while SECONDS is before end (checked once at least,
                  # with no wait once end has passed; each health check cut at the time left)
  local _rr_u="${1%.service}.service" _rr_p="" _rr_once=1
  unit_port "$_rr_u"; _rr_p="$UP"
  [ -n "$_rr_p" ] || log "restart window: $_rr_u declares no single health port (inventory or unit file); its span ends once it is active"
  while [ "$_rr_once" = 1 ] || [ "$SECONDS" -lt "$2" ]; do
    _rr_once=0
    if command systemctl is-active --quiet "$_rr_u" 2>/dev/null; then
      [ -z "$_rr_p" ] && return 0
      restart_left "$2"; healthy "$_rr_p" "$RL" && return 0
    fi
    [ "$SECONDS" -lt "$2" ] && sleep 1
  done
  return 1
}
# install_vessel unit -> IV: the vesselId of this node's own registration on the unit's port, read from discovery's
install_vessel() {
  local _iv_u="${1%.service}"; IV=""
  unit_port "$_iv_u"
  [ -n "$UP" ] || { log "install: $_iv_u has no single port, so its registration is not known; the install names no vessel"; return 0; }
  IV="$(dev_resolve '{"impulse":{"pointer":{"type":"vesselRegistry"}}}' --max-time 5 2>/dev/null \
    | jq -r --arg p "$UP" '[(.content // .).vessels[]? | select(.origin == "local")
        | select((.endpoint // "") | test("^https?://(127\\.0\\.0\\.1|localhost|\\[::1\\]):" + $p + "(/|$)")) | .vesselId]
        | if length == 1 then .[0] else empty end' 2>/dev/null)"
  [ -n "$IV" ] || log "install: not exactly one local registration answers on port $UP for $_iv_u; the install names no vessel"
}
restart_span() {
  local _rs_f="$RESTART_WINDOW_FILE" _rs_h _rs_e _rs_rc _rs_us="" _rs_n _rs_w _rs_end _a
  for _a in "${@:2}"; do case "$_a" in -*) ;; *) _rs_us="$_rs_us ${_a%.service}" ;; esac; done
  command -v jq >/dev/null 2>&1 || { command systemctl "$@"; return; }
  _rs_n=" $_rs_us "; _rs_w=""
  for _a in $(restart_closure $_rs_us); do
    case "$_rs_n" in *" $_a "*) _rs_w="$_rs_w $_a"; continue ;; esac
    if command systemctl is-active --quiet "$_a.service" 2>/dev/null; then _rs_w="$_rs_w $_a"
    else log "restart window: $_a was not active before the restart, so the restart leaves it down; it is not waited for"; fi
  done
  _rs_us="${_rs_w# }"
  _rs_h="$(store_head 3)"
  case "$_rs_h" in
    ''|*[!0-9]*) log "restart window: the store's head could not be read before restarting $_rs_us; no span is kept for it${RESTART_INSTALL:+, and the install it makes is not recorded}" ;;
    *)
       { [ -s "$_rs_f" ] && cat "$_rs_f" || echo '[]'; } | jq -c --argjson from "$((_rs_h + 1))" --arg us "$_rs_us" --argjson inst "${RESTART_INSTALL:-null}" \
             '. + [{from: $from, units: $us} + (if $inst == null then {} else {installed: [$inst]} end)]' > "$_rs_f.new" 2>/dev/null && mv "$_rs_f.new" "$_rs_f" ;;
  esac
  if [ -z "$RESTART_READY_S" ]; then tuning_param pull_sync.restart_ready_seconds 60; RESTART_READY_S="$TP_VALUE"; fi
  command systemctl "$@"; _rs_rc=$?
  case "$_rs_h" in ''|*[!0-9]*) return "$_rs_rc" ;; esac
  _rs_end=$((SECONDS + RESTART_READY_S))
  for _a in $_rs_us; do restart_ready "$_a" "$_rs_end" || log "restart window: $_a was not ready within ${RESTART_READY_S}s; its span ends now"; done
  if [ -n "${RESTART_INSTALL:-}" ] && [ "$RESTART_INSTALL" != null ]; then
    install_vessel "${_rs_us%% *}"
    if [ -n "$IV" ]; then
      jq -c --argjson from "$((_rs_h + 1))" --arg iv "$IV" 'map(if .from == $from and (has("to") | not) then .installed |= map(. + {vessel: $iv}) else . end)' "$_rs_f" > "$_rs_f.new" 2>/dev/null \
        && mv "$_rs_f.new" "$_rs_f"
    fi
  fi
  restart_left "$_rs_end"; _rs_e="$(store_head "$RL")"
  while case "$_rs_e" in ''|*[!0-9]*) [ "$SECONDS" -lt "$_rs_end" ] ;; *) false ;; esac; do sleep 1; restart_left "$_rs_end"; _rs_e="$(store_head "$RL")"; done
  case "$_rs_e" in
    ''|*[!0-9]*) log "restart window: the store's head could not be read after restarting $_rs_us (within ${RESTART_READY_S}s); its span is dropped, not written"
       jq -c --argjson from "$((_rs_h + 1))" 'map(select(.from != $from or has("to")))' "$_rs_f" > "$_rs_f.new" 2>/dev/null && mv "$_rs_f.new" "$_rs_f" ;;
    *) jq -c --argjson from "$((_rs_h + 1))" --argjson to "$_rs_e" 'map(if .from == $from and (has("to") | not) then . + {to: $to} else . end)' "$_rs_f" > "$_rs_f.new" 2>/dev/null && mv "$_rs_f.new" "$_rs_f" ;;
  esac
  return "$_rs_rc"
}
restart_window_close() {
  local _rw_f="$RESTART_WINDOW_FILE" _rw_n _rw_i _rw_s _rw_from _rw_to _rw_vs _rw_inst _rw_row _rw_out _rw_keep='[]'
  [ -f "$_rw_f" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  _rw_n="$(jq 'length' "$_rw_f" 2>/dev/null)"; case "$_rw_n" in ''|*[!0-9]*) _rw_n=0 ;; esac
  for _rw_i in $(seq 0 $((_rw_n - 1))); do
    _rw_s="$(jq -c ".[$_rw_i]" "$_rw_f" 2>/dev/null)"
    _rw_from="$(jq -r '.from // empty' <<<"$_rw_s")"; _rw_to="$(jq -r '.to // empty' <<<"$_rw_s")"; _rw_vs="$(jq -r '.units // ""' <<<"$_rw_s")"
    case "$_rw_from" in ''|*[!0-9]*) continue ;; esac
    _rw_inst="$(jq -c '.installed // []' <<<"$_rw_s")"
    if [ -z "$_rw_to" ]; then
      log "restart window: a span from $_rw_from ($_rw_vs) has no end (its tick was killed during the restart); dropped, not written$( [ "$_rw_inst" = '[]' ] || printf '; the install it carried (%s) is not recorded' "$_rw_inst")"; continue
    fi
    case "$_rw_to" in *[!0-9]*) continue ;; esac
    if [ "$_rw_to" -lt "$_rw_from" ] && [ "$_rw_inst" = '[]' ]; then
      log "restart window: the store's head after restarting $_rw_vs ($_rw_to) is not past its head before it ($((_rw_from - 1))): nothing was cut, so no window is written"; continue
    fi
    _rw_row="$(jq -nc --argjson from "$_rw_from" --argjson to "$_rw_to" --arg vs "$_rw_vs" --argjson inst "$_rw_inst" \
      '{shape: "infra_window", from_seq: $from, to_seq: $to, statuses: [0],
        window_id: ("restart-\($from)-\($to)" + (if $inst == [] then "" else "-" + ($vs | gsub(" "; "+")) + "@" + ($inst | map(.commit) | join("+")) end)),
        reason: ("pull-sync restarted " + $vs + (if $from <= $to then ": a call cut by the restart (status 0) was stopped, not failed" else ": no call was cut" end)
          + (if $inst == [] then "" else "; it installed " + ($inst | map(.repo + " at " + .commit) | join(", ")) end)),
        input_refs: []} + (if $inst == [] then {} else {installed: $inst} end)')"
    _rw_out="$(dev_resolve "$(jq -nc --argjson row "$_rw_row" '{impulse: {pointer: {type: "record_write", row: $row, writer: "owner", role: "owner"}}}')" --max-time 15 2>/dev/null)"
    if [ "$(printf '%s' "$_rw_out" | jq -r '.shape // .content.shape // empty' 2>/dev/null)" = infra_window ]; then
      log "restart window: wrote infra_window $_rw_from..$_rw_to ($_rw_vs)"
    else
      log "restart window: the infra_window row $_rw_from..$_rw_to was NOT written; the next tick's start writes it"
      _rw_keep="$(jq -c --argjson s "$_rw_s" '. + [$s]' <<<"$_rw_keep")"
    fi
  done
  if [ "$_rw_keep" = '[]' ]; then rm -f "$_rw_f"; else printf '%s\n' "$_rw_keep" > "$_rw_f"; fi
}
PW_STATE=""
probe_window_open() {
  if [ -z "$PW_STATE" ]; then
    _pw_me="${FED_SUBSTRATE_ID:-$(hostname 2>/dev/null)}"; _pw_h="$(hostname 2>/dev/null)"
    tuning_param pull_sync.probe_window_max_seconds 7200; _pw_max="$TP_VALUE"
    _pw_read() { dev_resolve "{\"impulse\":{\"type\":\"poolImpulse\",\"shape\":\"$1\",\"status\":\"open\"}}" --max-time 10 2>/dev/null; }
    _pw_sel='def ts: if . == null then null else (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // null) end;
      if (.body.impulses | type) != "array" then "UNREADABLE" else
      [.body.impulses[] | select(.shape == $shape) | select(.body.node == $me or .body.node == $h)
        | ((.body.from | ts) // (.injected_at | ts) // (.created_at | ts)) as $from
        | ((.body.until | ts)) as $until
        | (if $from == null then null else $from + $max end) as $cap
        | {id, tag: (.body.tag // ""), from: $from, until: $until, cap: $cap}
        | select(.from == null or .from <= $now)
        | .expired_by_cap = (.cap != null and .cap <= $now and (.until == null or .until > $now))
        | select(.until == null or .until > $now)] as $w
      | ($w | map(select(.expired_by_cap | not))) as $live
      | if ($live | length) > 0 then "OPEN " + ($live[0].id | tostring) + " tag=" + ($live[0].tag | tostring)
        elif ($w | length) > 0 then "CAPPED " + ($w[0].id | tostring)
        else "NONE" end end'
    _pw_now="$(date -u +%s)"
    PW_STATE="$(_pw_read probeWindow | jq -r --arg shape probeWindow --arg me "$_pw_me" --arg h "$_pw_h" --argjson now "$_pw_now" --argjson max "$_pw_max" "$_pw_sel" 2>/dev/null)"
    [ -n "$PW_STATE" ] || PW_STATE="UNREADABLE"
    case "$PW_STATE" in
      OPEN*)
        echo "${PW_STATE#OPEN }" > "$MARKER_DIR/probe-window.last" 2>/dev/null || true
        _pw_ov="$(_pw_read probeWindowOverride | jq -r --arg shape probeWindowOverride --arg me "$_pw_me" --arg h "$_pw_h" --argjson now "$_pw_now" --argjson max "$_pw_max" "$_pw_sel" 2>/dev/null)"
        case "$_pw_ov" in OPEN*)
          log "probe window ${PW_STATE#OPEN } is open but override ${_pw_ov#OPEN } lets convergence through (security override)"
          PW_STATE="OVERRIDDEN ${PW_STATE#OPEN }" ;;
        esac ;;
      CAPPED*) log "probe window ${PW_STATE#CAPPED } passed pull_sync.probe_window_max_seconds (${_pw_max}s) — no longer holding convergence" ;;
      UNREADABLE) log "probe window: probeWindow records unreadable this tick — restarts are NOT held (pull-sync must be able to restart the record's own server); last window seen open: $(cat "$MARKER_DIR/probe-window.last" 2>/dev/null || echo none) — flag its probe results environment-suspect" ;;
    esac
  fi
  PW_WHY="probe window ${PW_STATE#OPEN }"
  case "$PW_STATE" in OPEN*) return 0 ;; *) return 1 ;; esac
}
restart_age_defer() {
  RA_INFLIGHT=""; RA_OLDEST=""; RA_DEFER=0; RA_WHY=""; RA_PROBE=0; RA_PROGRESS=""; RA_PROGRESS_ID=""; RA_PROGRESSING=0; RA_FRESH=0; RA_STALL_S=""
  if probe_window_open; then RA_DEFER=1; RA_PROBE=1; RA_WHY="$PW_WHY open on this node — restart held until it closes"; return 0; fi
  if [ -n "$1" ]; then
    _ra_h="$(curl -s --max-time 5 "http://127.0.0.1:$1/health" 2>/dev/null)"
    RA_INFLIGHT="$(printf '%s' "$_ra_h" | sed -n 's/.*"in_flight"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)"
    RA_OLDEST="$(printf '%s' "$_ra_h" | sed -n 's/.*"in_flight_oldest_ms"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)"
    RA_PROGRESS="$(printf '%s' "$_ra_h" | sed -n 's/.*"in_flight_last_progress_ms"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)"
    RA_PROGRESS_ID="$(printf '%s' "$_ra_h" | sed -n 's/.*"in_flight_last_progress_id"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9._:-]*\)".*/\1/p' | head -1)"
  fi
  _ra_ceiling="${COMPOSE_CEILING_MS:-900000}"
  [ -n "$RA_INFLIGHT" ] && [ "$RA_INFLIGHT" -gt 0 ] 2>/dev/null || return 0
  if [ -n "$RA_PROGRESS" ]; then tuning_param pull_sync.stall_seconds 600; RA_STALL_S="$TP_VALUE"; [ "$RA_PROGRESS" -lt $(( RA_STALL_S * 1000 )) ] 2>/dev/null && RA_FRESH=1; fi
  if [ -n "$RA_OLDEST" ]; then
    if [ "$RA_OLDEST" -lt "$_ra_ceiling" ] 2>/dev/null; then
      RA_DEFER=1; RA_WHY="$RA_INFLIGHT in flight, oldest ${RA_OLDEST}ms < ceiling ${_ra_ceiling}ms"
    elif [ "$RA_FRESH" = 1 ]; then
      RA_DEFER=1; RA_PROGRESSING=1
      RA_WHY="oldest of $RA_INFLIGHT in-flight request(s) is ${RA_OLDEST}ms, past the ${_ra_ceiling}ms ceiling, but progressing: last stage transition ${RA_PROGRESS}ms ago < pull_sync.stall_seconds ${RA_STALL_S}s${RA_PROGRESS_ID:+ (attempt $RA_PROGRESS_ID)}"
    else RA_WHY="oldest of $RA_INFLIGHT in-flight request(s) is ${RA_OLDEST}ms, past the ${_ra_ceiling}ms compose ceiling${RA_PROGRESS:+, and no stage transition for ${RA_PROGRESS}ms (stalled)}"; fi
  elif [ "${2:-0}" -lt "${RESTART_DEFER_MAX:-3}" ] 2>/dev/null; then
    RA_DEFER=1; RA_WHY="$RA_INFLIGHT in flight ($(( ${2:-0} + 1 ))/${RESTART_DEFER_MAX:-3}, no in_flight_oldest_ms published)"
  else RA_WHY="$RA_INFLIGHT in flight after ${2:-0} deferral(s) and no in_flight_oldest_ms published — convergence must not be starved"; fi
}
DISCOVERY="${DISCOVERY_ENDPOINT:-http://127.0.0.1:8100}"
SHAPE_ROUTES=" "
SR_ROUTE=""
shape_route() {
  local _sr_hit _sr_n
  _sr_hit="$(printf '%s' "$SHAPE_ROUTES" | tr ' ' '\n' | sed -n "s/^$1=//p" | head -1)"
  [ -n "$_sr_hit" ] && { SR_ROUTE="$_sr_hit"; return 0; }
  _sr_n="$({ if [ -n "${METABOB_API_KEY:-}" ]; then printf 'header = "Authorization: ApiKey %s"\n' "$METABOB_API_KEY"; fi; } \
    | curl -K - -s --max-time 5 -X POST "$DISCOVERY/resolve" -H 'Content-Type: application/json' \
        -d "{\"pointer\":{\"type\":\"vesselCapability\",\"shape\":\"$1\"}}" 2>/dev/null \
    | jq -r 'if (.content.vessels | type) == "array" then (.content.vessels | length) else empty end' 2>/dev/null)"
  if [ -z "$_sr_n" ]; then _sr_hit=absent; log "discovery did not answer for $1: what pull-sync reads or writes as $1 is skipped this tick"
  elif [ "$_sr_n" -gt 0 ] 2>/dev/null; then _sr_hit=served
  else _sr_hit=absent; log "no producer serves $1: what pull-sync reads or writes as $1 is skipped this tick"; fi
  SHAPE_ROUTES="$SHAPE_ROUTES$1=$_sr_hit "
  SR_ROUTE="$_sr_hit"
}
gap_resolve() {
  local _g_ptr="$1" _g_type _g_rows _g_code=200 _g_out _g_row; shift
  _g_type="$(printf '%s' "$_g_ptr" | jq -r '.type')"
  shape_route record_read; [ "$SR_ROUTE" = served ] || return 7
  _g_post() {
    { if [ -n "${METABOB_API_KEY:-}" ]; then printf 'header = "Authorization: ApiKey %s"\n' "$METABOB_API_KEY"; fi; } | curl -K - -s --max-time 30 -X POST "$DISCOVERY/resolve" -H 'Content-Type: application/json' -d "$1"
  }
  _g_rows="$(_g_post '{"pointer":{"type":"record_read","shape":"gap","stored":true}}' | jq -c '
    (if type == "array" then . elif (.content | type) == "array" then .content else error("not a list of rows") end)
    | map(select(.role == "detector")) | group_by(.gap_id) | map(max_by(.seq))
    | map(del(.shape, .id, .seq, .t, .writer, .role, .input_refs) + {id: .gap_id, classification_metadata: (.meta // {})} | del(.gap_id, .meta))' 2>/dev/null)"
  [ -n "$_g_rows" ] || return 7
  if [ "$_g_type" = substrateGap ]; then
    _g_out="$(printf '%s' "$_g_rows" | jq -c --argjson p "$_g_ptr" '
      map(select(($p.status // null) == null or .status == $p.status) | select(($p.id // null) == null or .id == $p.id))
      | .[: ($p.limit // 5000)] | {body: {gaps: .}}')"
  else
    _g_row="$(printf '%s' "$_g_ptr" | jq -c '.gap as $g
      | ($g.classification_metadata // {}) as $m | ($m | tostring) as $ms
      | ($g | del(.id, .summary, .classification_metadata, .shape, .seq, .t, .writer, .role, .input_refs)) as $rest
      | {shape: "gap", gap_id: $g.id, status: ($g.status // "open"), summary: (($g.summary // "") | .[:2048]),
         meta: (if ($ms | length) <= 4096 then $m else {cut: true, bytes: ($ms | length), start: $ms[:4096]} end)}
      | if ($rest | tostring | length) <= 1024 then $rest + . else . end')"
    if printf '%s' "$_g_rows" | jq -e --argjson r "$_g_row" '
        map(select(.id == $r.gap_id)) | .[0] // null
        | . as $l | ($r | del(.shape) | . + {id: .gap_id, classification_metadata: .meta} | del(.gap_id, .meta)) as $w
        | $l != null and ([$w | to_entries[] | $l[.key] == .value] | all) and $l.claim == $r.claim' >/dev/null 2>&1; then
      _g_out='{"body":{"ok":true,"unchanged":true}}'
    else
      _g_out="$(_g_post "$(jq -cn --argjson r "$_g_row" '{pointer: {type: "record_write", row: $r, writer: "pull-sync", role: "detector"}}')" \
        | jq -c 'if .id and .role == "detector" then {body: {ok: true, row: .id}} else {body: {ok: false, role: .role}} end' 2>/dev/null)"
      printf '%s' "$_g_out" | jq -e '.body.ok' >/dev/null 2>&1 || _g_code=502
    fi
  fi
  printf '%s' "$_g_out"
  case " $* " in *'%{http_code}'*) printf '\n%s' "$_g_code" ;; esac
}
dev_resolve() {
  local _dr_body="$1" _dr_ptr _dr_route _dr_url; shift
  _dr_ptr="$(printf '%s' "$_dr_body" | jq -c '.impulse.pointer // .impulse' 2>/dev/null)"
  case "$(printf '%s' "$_dr_ptr" | jq -r '.type // empty' 2>/dev/null)" in
    substrateGap|substrateGap_write) gap_resolve "$_dr_ptr" "$@"; return ;;
  esac
  shape_route "$(printf '%s' "$_dr_ptr" | jq -r '.type // empty' 2>/dev/null)"; _dr_route="$SR_ROUTE"
  [ "$_dr_route" = served ] || return 7
  _dr_url="$DISCOVERY/resolve"; _dr_body="{\"pointer\":$_dr_ptr}"
  { if [ -n "${METABOB_API_KEY:-}" ]; then printf 'header = "Authorization: ApiKey %s"\n' "$METABOB_API_KEY"; fi; } | curl -K - -s -X POST "$_dr_url" -H 'Content-Type: application/json' -d "$_dr_body" "$@"
}
TP_FALLBACK_SEEN=" "
tuning_param() {
  local _tp_out _tp_code _tp_body _tp_why=""
  TP_VALUE=""
  shape_route tuning_param
  case "$SR_ROUTE" in
    absent) _tp_out="no_producer" ;;
    *) _tp_out="$(if [ -n "${METABOB_API_KEY:-}" ]; then printf 'header = "Authorization: ApiKey %s"\n' "$METABOB_API_KEY"; fi \
      | curl -K - -s --max-time 5 -w '\n%{http_code}' -X POST "$DISCOVERY/resolve" -H 'Content-Type: application/json' \
          -d "{\"pointer\":{\"type\":\"tuning_param\",\"name\":\"$1\"}}" 2>/dev/null)" ;;
  esac
  _tp_code="${_tp_out##*$'\n'}"; _tp_body="${_tp_out%$'\n'*}"
  [ "$_tp_out" = "$_tp_code" ] && _tp_body=""
  case "$_tp_code" in
    2[0-9][0-9])
      if [ "${3:-}" = string ]; then
        TP_VALUE="$(printf '%s' "$_tp_body" | sed -n 's/.*"value"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
      else
        TP_VALUE="$(printf '%s' "$_tp_body" | sed -n 's/.*"value"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\)\(\.[0-9]*\)\{0,1\}[[:space:]]*[,}].*/\1/p' | head -1)"
      fi
      if [ -z "$TP_VALUE" ]; then
        if grep -q '"value"[[:space:]]*:[[:space:]]*null' <<<"$_tp_body"; then _tp_why=null; elif [ "${3:-}" = string ]; then _tp_why=non_string; else _tp_why=non_numeric; fi
      fi ;;
    no_producer) _tp_why=no_producer ;;
    ''|000|*[!0-9]*) _tp_why=unreachable ;;
    *) _tp_why="http_$_tp_code" ;;
  esac
  if [ "${3:-}" = string ]; then
    [ -n "$TP_VALUE" ] || { TP_VALUE="$2"; _tp_why="${_tp_why:-non_string}"; }
  else
    case "$TP_VALUE" in ''|*[!0-9]*) TP_VALUE="$2"; _tp_why="${_tp_why:-non_numeric}" ;; esac
  fi
  TP_WHY="$_tp_why" # why the default was used ("" = the row was read), for a caller that must tell "no row" from "unreadable"
  if [ -n "$_tp_why" ] && [ "${TP_FALLBACK_SEEN#* $1 }" = "$TP_FALLBACK_SEEN" ]; then
    TP_FALLBACK_SEEN="$TP_FALLBACK_SEEN$1 "
    log "tuning_param_fallback name=$1 reason=$_tp_why default=$2"
    printf '{"at":"%s","actor":"pull-sync","action":"tuning_param_fallback","name":"%s","reason":"%s","default":%s}\n' \
      "$(date -Iseconds)" "$1" "$_tp_why" "$(if [ "${3:-}" = string ]; then printf '"%s"' "$2"; else printf '%s' "$2"; fi)" >> "$DEFERRAL_LOG" 2>/dev/null || true
  fi
}
# HOST CONTENTION ADMISSION. The nodes of one substrate can share a host, and each node's pull-sync
host_contended() {
  HC_WHY=""
  declare -F tuning_param >/dev/null 2>&1 || return 1
  tuning_param pull_sync.testgate_psi_defer_pct 0; local _hc_pct="${TP_VALUE:-0}"
  case "$_hc_pct" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_hc_pct" -gt 0 ] || return 1
  local _hc_f="${PSI_CPU_FILE:-/proc/pressure/cpu}" _hc_line _hc_a10 _hc_a60 _hc_w
  [ -r "$_hc_f" ] || return 1
  _hc_line="$(grep '^some' "$_hc_f" 2>/dev/null | head -1)"
  _hc_a10="$(printf '%s' "$_hc_line" | sed -n 's/.*avg10=\([0-9]*\).*/\1/p')"
  _hc_a60="$(printf '%s' "$_hc_line" | sed -n 's/.*avg60=\([0-9]*\).*/\1/p')"
  case "$_hc_a10$_hc_a60" in ''|*[!0-9]*) return 1 ;; esac
  _hc_w="$_hc_a10"; [ "$_hc_a60" -gt "$_hc_w" ] && _hc_w="$_hc_a60"
  [ "$_hc_w" -ge "$_hc_pct" ] || return 1
  HC_WHY="host contended: cpu pressure some avg10=${_hc_a10}% avg60=${_hc_a60}% >= ${_hc_pct}% (pull_sync.testgate_psi_defer_pct)"
  return 0
}
host_contention_settle() {
  local _hs_why="$HC_WHY" _hs_max _hs_waited=0 _hs_n=0 _hs_step _hs_left
  tuning_param pull_sync.testgate_psi_settle_s 75; _hs_max="${TP_VALUE:-0}"
  case "$_hs_max" in ''|*[!0-9]*) _hs_max=0 ;; esac
  if declare -F gate_left >/dev/null 2>&1; then _hs_left=$(( $(gate_left) - ${2:-0} )); [ "$_hs_left" -lt "$_hs_max" ] && _hs_max="$_hs_left"; fi
  [ "$_hs_max" -gt 0 ] || return 0
  while [ "$_hs_waited" -lt "$_hs_max" ]; do
    _hs_step=5; [ $(( _hs_max - _hs_waited )) -lt "$_hs_step" ] && _hs_step=$(( _hs_max - _hs_waited ))
    sleep "$_hs_step"; _hs_waited=$(( _hs_waited + _hs_step )); _hs_n=$(( _hs_n + 1 ))
    if ! host_contended; then
      log "${1:-?}: host contention settled after ${_hs_waited}s (${_hs_n} samples, bound ${_hs_max}s, pull_sync.testgate_psi_settle_s; first reading: ${_hs_why#host contended: }; now $(grep '^some' "${PSI_CPU_FILE:-/proc/pressure/cpu}" 2>/dev/null | head -1)): starting"
      return 1
    fi
  done
  HC_WHY="$HC_WHY; still contended after a ${_hs_waited}s settle wait (${_hs_n} samples, bound ${_hs_max}s, pull_sync.testgate_psi_settle_s)"
  return 0
}
testgate_start_jitter() {
  [ -n "${TJ_DONE:-}" ] && return 1
  TJ_DONE=1
  declare -F tuning_param >/dev/null 2>&1 || return 1
  tuning_param pull_sync.testgate_start_jitter_s 180; local _tj_max="${TP_VALUE:-0}" _tj
  case "$_tj_max" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_tj_max" -gt 0 ] || return 1
  case "${TP_WHY:-}" in ''|null) ;; *) log "${1:-?}: suite start jitter skipped: pull_sync.testgate_start_jitter_s unreadable (${TP_WHY}); no wait added"; return 1 ;; esac
  _tj=$(( RANDOM % (_tj_max + 1) ))
  log "${1:-?}: suite start jitter ${_tj}s (drawn from 0..${_tj_max}s, pull_sync.testgate_start_jitter_s; once this tick) so co-hosted gates do not start in phase"
  [ "$_tj" -gt 0 ] && sleep "$_tj"
  return 0
}
testgate_run_cap() {
  local _rc_b _rc_g _rc_max
  _rc_b=$(( ${UNIT_TIMEOUT_S:-3600} - ${GATE_UNIT_MARGIN_S:-${QUIESCE_MARGIN_S:-120}} ))
  _rc_g="${TEST_KILL_GRACE_SECONDS:-30}"
  _rc_max=$(( _rc_b / 2 - _rc_g ))
  RUN_CAP_S=1200
  if declare -F tuning_param >/dev/null 2>&1; then tuning_param pull_sync.testgate_run_cap_seconds 1200; RUN_CAP_S="$TP_VALUE"; fi
  case "$RUN_CAP_S" in ''|*[!0-9]*) RUN_CAP_S=1200 ;; esac
  [ "$RUN_CAP_S" -gt "$_rc_max" ] && RUN_CAP_S="$_rc_max"
  return 0
}
PULLSYNC_SLOW_TEST_GLOBS_DEFAULT='activity-api=*.real*.test.ts,*.scale.test.ts,test/trace-list-bounded-newest-first.test.ts;development-vessel=test/lib/self-call-auth-sweep.test.ts,test/resolvers/feature-compose-semantic-gate-unconditional.test.ts,test/drafter-split/f8-time-bound.test.ts,test/drafter/v1-prompts.test.ts,test/drafter-split/f6-behaviour-preservation.test.ts,test/drafter-split/verdict-diff.golden.test.ts,test/drafter-split/f1-adversarial-module.test.ts,test/resolvers/gap-check-supply-site-mutation.test.ts,test/drafter-split/f10-variant-allowlist.test.ts,test/resolvers/gap-check-supply-region-pair-5e69d7a0.test.ts'
slow_test_globs() {
  local _sg_all="$PULLSYNC_SLOW_TEST_GLOBS_DEFAULT" _sg_e _sg_list
  SLOW_GLOBS=""
  if declare -F tuning_param >/dev/null 2>&1; then tuning_param pull_sync.slow_test_globs "$PULLSYNC_SLOW_TEST_GLOBS_DEFAULT" string; _sg_all="$TP_VALUE"; fi
  IFS=';' read -ra _sg_list <<< "$_sg_all"
  for _sg_e in "${_sg_list[@]}"; do
    _sg_e="${_sg_e#"${_sg_e%%[![:space:]]*}"}"
    case "$_sg_e" in "$1="*) SLOW_GLOBS="${_sg_e#*=}" ;; esac
  done
}
slow_split() {
  [ -n "${SLOW_GLOBS:-}" ] || return 0
  local _ss_f _ss_g _ss_rel _ss_hit _ss_fast="" _ss_slow="" _ss_globs
  IFS=',' read -ra _ss_globs <<< "$SLOW_GLOBS"
  while IFS= read -r _ss_f; do
    [ -n "$_ss_f" ] || continue
    _ss_rel="${_ss_f#./}"; _ss_hit=""
    for _ss_g in "${_ss_globs[@]}"; do
      [ -n "$_ss_g" ] || continue
      case "$_ss_rel" in $_ss_g) _ss_hit=1; break ;; esac
    done
    if [ -n "$_ss_hit" ]; then _ss_slow="$_ss_slow$_ss_f"$'\n'; else _ss_fast="$_ss_fast$_ss_f"$'\n'; fi
  done < <(cd "$1" 2>/dev/null && find . \( -name node_modules -o -name '.?*' \) -prune -o -type f -print 2>/dev/null | grep -E '[._](test|spec)\.[cm]?[jt]sx?$' | LC_ALL=C sort)
  [ -n "$_ss_slow" ] || return 0
  case "$2" in
    slow) printf '%s' "$_ss_slow" ;;
    *) printf '%s' "$_ss_fast" ;;
  esac
}
slow_lane_run() {
  local _sl_v="$1" _sl_head="$2" _sl_d="$3" SLOW_GLOBS="$4" _sl_left _sl_wall _sl_grace _sl_out _sl_rc _sl_t0 _sl_root _sl_nf
  local _sl_pairs _sl_names _sl_base _sl_new _sl_files _sl_bf="$TEST_BASELINE_DIR/$1.slow-failnames" _sl_mark="$MARKER_DIR/$1.slow-lane-regression"
  local -a _sl_list=()
  [ "$(cat "$LAST_GOOD_DIR/$_sl_v" 2>/dev/null)" = "$_sl_head" ] || { log "$_sl_v: slow lane not run: ${_sl_head:0:10} passed its gate but did not converge this tick"; return 0; }
  [ "$(git -C "$_sl_d" rev-parse HEAD 2>/dev/null)" = "$_sl_head" ] || { log "$_sl_v: slow lane not run: the clone is no longer at ${_sl_head:0:10}"; return 0; }
  mapfile -t _sl_list < <(slow_split "$_sl_d" slow)
  [ "${#_sl_list[@]}" -gt 0 ] || return 0
  _sl_grace="${TEST_KILL_GRACE_SECONDS:-30}"
  if declare -F testgate_run_cap >/dev/null 2>&1; then testgate_run_cap; _sl_wall="$RUN_CAP_S"
  else _sl_wall=$(( ( ${UNIT_TIMEOUT_S:-3600} - ${GATE_UNIT_MARGIN_S:-${QUIESCE_MARGIN_S:-120}} ) / 4 - _sl_grace )); fi
  [ "$_sl_wall" -lt "${SUITE_WALL_FLOOR_S:-240}" ] && _sl_wall="${SUITE_WALL_FLOOR_S:-240}"
  _sl_left=$(( ${UNIT_TIMEOUT_S:-3600} - ( $(date +%s) - ${PULLSYNC_T0:-$(date +%s)} ) - ${GATE_UNIT_MARGIN_S:-${QUIESCE_MARGIN_S:-120}} ))
  if [ "$_sl_left" -lt $(( _sl_wall + _sl_grace )) ]; then
    log "$_sl_v: slow lane not run for ${_sl_head:0:10}: its ${#_sl_list[@]} slow file(s) need up to $(( _sl_wall + _sl_grace ))s and ${_sl_left}s of the tick remain; the next converged candidate runs them (convergence is unaffected)"
    return 0
  fi
  _sl_out="$( (cd "$_sl_d" && _sl_root="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-root-XXXXXX")" && _sl_o="$(mktemp "${TMPDIR:-/tmp}/pullsync-out-XXXXXX")" && _sl_t0=$(date +%s) && scrubbed_env "$_sl_root" timeout --kill-after="$_sl_grace" "$_sl_wall" "$BUN_BIN" test "${_sl_list[@]}" > "$_sl_o" 2>&1; echo "__PULLSYNC_RC=$? wall=$(( $(date +%s) - _sl_t0 ))s" >> "$_sl_o"; cat "$_sl_o"; rm -rf "$_sl_root" "$_sl_o" 2>/dev/null) || true )"
  _sl_rc="$(printf '%s' "$_sl_out" | sed -n 's/^__PULLSYNC_RC=\([0-9]*\) .*/\1/p' | tail -1)"
  _sl_nf="$(printf '%s' "$_sl_out" | grep -oE '^ *[0-9]+ fail' | grep -oE '[0-9]+' | tail -1 || true)"
  if [ -z "$_sl_nf" ] || [ "$_sl_rc" = 124 ] || [ "$_sl_rc" = 137 ]; then
    log "$_sl_v: !!! slow lane at ${_sl_head:0:10} measured nothing (rc ${_sl_rc:-?}, wall ${_sl_wall}s): not a result; no baseline written, no verdict (convergence is unaffected)"
    return 0
  fi
  _sl_pairs="$(printf '%s\n' "$_sl_out" | sed 's/\x1b\[[0-9;]*m//g' | awk '
    /tests? failed:$/ { f = ""; next }
    /^[^ (].*[._](test|spec)\.[cm]?[jt]sx?:$/ { f = substr($0, 1, length($0) - 1); next }
    /^\(fail\)|^✗/ { n = $0; sub(/ \[[0-9.]*m*s\]$/, "", n); sub(/[[:space:]]*$/, "", n); print f "\t" n }')"
  _sl_names="$(printf '%s\n' "$_sl_pairs" | cut -f2 | grep . | LC_ALL=C sort -u || true)"
  if [ ! -f "$_sl_bf" ]; then
    printf '%s\n' "$_sl_names" | grep . > "$_sl_bf"
    log "$_sl_v: slow lane baseline recorded at ${_sl_head:0:10}: ${#_sl_list[@]} slow file(s), $_sl_nf failing (no verdict on first observation)"
    return 0
  fi
  _sl_base="$(LC_ALL=C sort -u "$_sl_bf" 2>/dev/null | grep . || true)"
  _sl_new="$(LC_ALL=C comm -23 <(printf '%s\n' "$_sl_names" | grep .) <(printf '%s\n' "$_sl_base" | grep .) 2>/dev/null || true)"
  LC_ALL=C comm -12 <(printf '%s\n' "$_sl_names" | grep .) <(printf '%s\n' "$_sl_base" | grep .) > "$_sl_bf" 2>/dev/null || true
  if [ -n "$_sl_new" ]; then
    _sl_files="$(printf '%s\n' "$_sl_pairs" | awk -F'\t' 'NR == FNR { if ($0 != "") N[$0] = 1; next } ($2 in N) && $1 != "" { print $1 }' <(printf '%s\n' "$_sl_new") - | LC_ALL=C sort -u)"
    [ -n "$_sl_files" ] || _sl_files="$(printf '%s\n' "${_sl_list[@]#./}")"
    log "$_sl_v: !!! slow lane REGRESSION at ${_sl_head:0:10} — $(printf '%s' "$_sl_new" | grep -c .) newly failing test(s) in $(printf '%s' "$_sl_files" | tr '\n' ' ' | sed 's/ $//'): $(printf '%s' "$_sl_new" | tr '\n' ';' | cut -c1-400) (filed; convergence is unaffected)"
    : > "$_sl_mark" 2>/dev/null || true
    emit_gap "$(jq -n -c --arg v "$_sl_v" --arg head "$_sl_head" --arg names "$_sl_new" --arg files "$_sl_files" --arg globs "$SLOW_GLOBS" \
      '($names | split("\n") | map(select(length > 0))) as $n | ($files | split("\n") | map(select(length > 0))) as $f | {impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-slow-lane-regression-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",severity:"medium",
        summary:("Repair needed: " + $v + " at " + $head[0:10] + " converged past its fast test gate, and its slow lane (the files the gate excludes, pull_sync.slow_test_globs) then failed " + ($n | length | tostring) + " test(s) that were not failing before, in " + ($f | join(", ")) + ": " + ($n | join("; ")) + ". The slow lane never blocks or reverts a convergence, so this gap is the only signal; it closes when the slow lane runs clean."),
        classification_metadata:{vessel:$v,candidate_sha:$head,files:$f,failing_tests:$n,slow_test_globs:$globs}}}}}' 2>/dev/null)"
  else
    log "$_sl_v: slow lane at ${_sl_head:0:10}: ${#_sl_list[@]} slow file(s), $_sl_nf failing, none new against the slow baseline"
    if [ -e "$_sl_mark" ]; then
      emit_gap "$(jq -n -c --arg v "$_sl_v" --arg head "$_sl_head" \
        '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-slow-lane-regression-" + $v),category:"systematic_failure",source:"substrate_detected",status:"closed",closed_reason:"slow_lane_clean",
          summary:("pull-sync slow lane: " + $v + " at " + $head[0:10] + " has no failing test that was not failing before."),
          classification_metadata:{vessel:$v,candidate_sha:$head}}}}}' 2>/dev/null)"
      rm -f "$_sl_mark" 2>/dev/null || true
    fi
  fi
}
# >>> gap-tracked-red loader
PULLSYNC_SELF_DIR="${PULLSYNC_SELF_DIR:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")")}"
GTR_LIB=""
gtr_lib_candidates() { printf '%s\n' "$PULLSYNC_SELF_DIR/lib/gap-tracked-red.sh" "${PULLSYNC_SHARE_DIR:-/usr/local/share/substrate}/lib/gap-tracked-red.sh"; }
gtr_try_load() {
  local c
  [ -n "$GTR_LIB" ] && return 0
  while IFS= read -r c; do
    if [ -r "$c" ] && . "$c" && declare -F gtr_tracked_names gtr_select gtr_person_marked >/dev/null; then GTR_LIB="$c"; return 0; fi
  done < <(gtr_lib_candidates)
  return 1
}
tfn_rows() {
  local raw code=""
  raw="$(dev_resolve "{\"impulse\":{\"pointer\":$1}}" --max-time 30 -w '\n%{http_code}' 2>/dev/null)" || return 1
  case "$raw" in *$'\n'[0-9][0-9][0-9]) code="${raw##*$'\n'}"; raw="${raw%$'\n'*}" ;; esac
  if [ "$code" = 401 ]; then echo "credential refused (401) — key stale? records refused the node key (the key is never printed); tracked-red verdict unknown (environment), not red" >&2; return 2; fi
  printf '%s' "$raw" | jq -c 'if type == "array" then . elif (.content | type) == "array" then .content else error("no rows") end' > "$2" 2>/dev/null || return 1
}
regression_evidence() {
  printf '%s\n' "${2:-}" | jq -R -s -c --arg v "${1:-}" '{shape: "test_suite", input: {vessel: $v,
    only_tests: (split("\n") | map(sub("^(\\(fail\\)|✗) *"; "") | sub("\\s*\\[[0-9.]+m?s\\]$"; "") | select(test("\\S"))) | unique)}}'
}
tracked_fail_names() {
  local st rc
  [ -n "$GTR_LIB" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  st="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-gtr.XXXXXX" 2>/dev/null)" || return 0
  tfn_rows '{"type":"record_read","shape":"gap","stored":true}' "$st/gaps.json"; rc=$?
  [ "$rc" -eq 0 ] && { tfn_rows '{"type":"record_read","shape":"outcome","where":{"role":"person"}}' "$st/outs.json"; rc=$?; }
  if [ "$rc" -eq 0 ] && gtr_person_marked "$st/gaps.json" "$st/outs.json" "$st/marked.json"; then gtr_tracked_names "$st/marked.json" "$1" "$2"; fi
  rm -rf "${st:?}"
  [ "$rc" -eq 2 ] && return 2
  return 0
}
gtr_try_load || true
# <<< gap-tracked-red loader
# FAILING-TEST GAP GENERATOR
gen_failing_test_gaps() {
  local v="$1" out="$2" prev="$3" head="$4" dir="${5:-}" rows st payloads id ex exs n=0 flags tf
  command -v jq >/dev/null 2>&1 || return 0
  [ -s "$prev" ] || return 0
  rows="$(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g' | awk -v prevf="$prev" '
    BEGIN { while ((getline l < prevf) > 0) P[l] = 1 }
    /^[[:space:]]*[0-9]+ tests? (failed|skipped|todo):/ { exit }
    /^[^ (].*\.test\.[jt]sx?:$/ { file = substr($0, 1, length($0) - 1); sub(/^\.\//, "", file); err = ""; why = ""; frame = ""; next }
    /^\(pass\)/ { err = ""; why = ""; frame = ""; next }
    /^\(fail\) / {
      name = $0; sub(/^\(fail\) /, "", name); sub(/ \[[0-9.]+m?s\]$/, "", name); sub(/[[:space:]]+$/, "", name)
      e = tolower(err)
      env = (e ~ /received: 40[13]|unable to connect|econnrefused|eaddrinuse|fetch failed|authentication|timed out/) ? 1 : 0
      cls = (e ~ /typeerror|is not a function|undefined is not an object|null is not an object|is not a constructor|cannot read propert/) ? "mock" : ((e ~ /expect\(received\)/) ? "assert" : "other")
      if (file != "" && P["(fail) " name] && !seen[name]++) { gsub(/\t/, " ", name); gsub(/\t/, " ", why); print file "\t" name "\t" env "\t" cls "\t" frame "\t" why }
      err = ""; why = ""; frame = ""; next
    }
    {
      err = err "\n" $0
      if ($0 ~ /^(error:|Expected|Received)/ && length(why) < 300) why = why (why == "" ? "" : " / ") substr($0, 1, 200)
      if (frame == "" && $0 !~ /node_modules/ && match($0, /src\/[A-Za-z0-9_.\/-]+\.[jt]sx?:[0-9]+/)) { f = substr($0, RSTART, RLENGTH); sub(/:[0-9]+$/, "", f); if (f !~ /\.test\.[jt]sx?$/) frame = f }
    }')"
  [ -n "$rows" ] || return 0
  local poll="${TEST_BASELINE_DIR:-/workspace/.test-baseline}/$v.polluted"
  [ "$(head -n1 "$poll" 2>/dev/null)" = "head=${head:0:10}" ] || printf 'head=%s\n' "${head:0:10}" > "$poll" 2>/dev/null || true
  rows="$(printf '%s\n' "$rows" | awk -F'\t' -v pf="$poll" 'BEGIN { while ((getline l < pf) > 0) G[l] = 1 } !($2 in G)')"
  [ -n "$rows" ] || return 0
  if [ -n "$dir" ]; then
    local keep="" utf
    while IFS= read -r utf; do
      [ -n "$utf" ] || continue
      if test_tracked "$dir" "$utf"; then keep="${keep}${utf}"$'\n'
      else log "$v: failing-test generator: $utf fails but is not tracked at ${head:0:10} (a build copy, or removed); not filed"; fi
    done <<< "$(printf '%s\n' "$rows" | cut -f1 | sort -u)"
    rows="$(printf '%s\n' "$rows" | awk -F'\t' -v k="$keep" 'BEGIN { n = split(k, K, "\n"); for (i = 1; i <= n; i++) if (K[i] != "") T[K[i]] = 1 } ($1 in T)')"
    [ -n "$rows" ] || return 0
  fi
  flags="{}"
  if [ -n "$dir" ]; then
    while IFS= read -r tf; do
      [ -n "$tf" ] && [ -f "$dir/$tf" ] || continue
      flags="$(printf '%s' "$flags" | jq -c --arg f "$tf" \
        --argjson m "$(command grep -qE 'mock\.module|spyOn|(^|[^A-Za-z_.])mock\(' "$dir/$tf" && echo true || echo false)" \
        --argjson g "$( { command grep -qE 'readFileSync\(|Bun\.file\(' "$dir/$tf" && command grep -qE 'import\.meta\.(dir|url)|/src/|["'"'"'`][^"'"'"'`]*[A-Za-z0-9_-]\.tsx?["'"'"'`]' "$dir/$tf"; } && echo true || echo false)" '. + {($f): {mocks: $m, guard: $g}}')"
    done <<< "$(printf '%s\n' "$rows" | cut -f1 | sort -u)"
  fi
  st="$(mktemp "${TMPDIR:-/tmp}/pullsync-gen-XXXXXX")" || return 0
  dev_resolve '{"impulse":{"pointer":{"type":"substrateGap","status":"open","limit":5000}}}' --max-time 30 > "$st" 2>/dev/null || true
  jq -e '.body.gaps | type == "array"' "$st" >/dev/null 2>&1 || { rm -f "$st"; log "$v: failing-test generator: gap store unreadable; nothing filed"; return 0; }
  payloads="$(printf '%s\n' "$rows" | jq -R -s -c --arg v "$v" --arg head "${head:0:10}" \
    --argjson flags "$flags" --argjson cap "${FAILTEST_GEN_PER_TICK:-3}" --argjson openmax "${FAILTEST_GEN_OPEN_MAX:-8}" --argjson infomax "${FAILTEST_GEN_INFO_MAX:-20}" --slurpfile st "$st" '
    ($st[0].body.gaps // []) as $g
    | ([$g[] | select((.classification_metadata.filed_by? // "") == "pull-sync failing-test generator")] | length) as $genall
    | ([$g[] | select((.classification_metadata.filed_by? // "") == "pull-sync failing-test generator") | select((.classification_metadata.disposition? // "") != "needs_information")] | length) as $genopen
    | ([$g[] | .classification_metadata.evidence_resolve? // empty | select(.shape? == "test_suite")
        | select(((.input.vessel // "") | sub("^repos/"; "")) == $v)]) as $ers
    | ([$ers[] | .input.test_file // empty]) as $tfiles
    | ([$ers[] | (.input.only_tests // [])[]]) as $tnames
    | split("\n") | map(select(length > 0) | split("\t") | {file: .[0], name: .[1], env: (.[2] == "1"), cls: .[3], frame: (.[4] // ""), why: (.[5] // "")})
    | map(select(.env | not) | select(.file as $f | $tfiles | index($f) | not) | select(.name as $n | $tnames | index($n) | not))
    | group_by(.file) | map(.[0].file as $f | ($flags[$f] // {mocks: false, guard: false}) as $fl
        | ([.[].cls] | unique) as $cs
        | {file: $f, guard: $fl.guard,
           cls: (if $fl.guard then "assert" elif ($cs | index("assert")) or ($cs | index("other")) then (if ($cs | index("assert")) then "assert" else "other" end)
                 elif ($fl.mocks | not) then "other" else "mock" end),
           frame: (if $fl.guard then "" else ([.[].frame | select(length > 0)] | first // "") end), t: .[:5]})
    | map(. + {actionable: (.cls == "mock" or (.cls == "assert" and .frame != ""))})
    | map(select(.actionable or $genall < $infomax))
    | sort_by([(if .actionable then 0 else 1 end), (.t | length)])
    | if $genopen >= $openmax then [] else .[: ([$cap, $openmax - $genopen] | min)] end
    | .[] | (.cls == "mock") as $mock | (.cls == "assert" and .frame != "") as $located
    | {impulse: {pointer: {type: "substrateGap_write", gap: ({
        id: ("failing-test-" + $v + "-" + (.file | ascii_downcase | gsub("[^a-z0-9]+"; "-") | sub("-+$"; "")) + "-gen-" + .cls),
        category: "failing_test", source: "substrate_detected", status: "open",
        # The repository the failing check belongs to, as a top-level fact of the row: the same $v its evidence_resolve
        # runs the suite in. The walk call preconditions compare top-level fields, so a clone for this gap can be held
        # to this repository (never parsed from the summary).
        repo: $v,
        summary: ("Failing test(s) in repos/" + $v + "/" + .file + ", detected by pull-sync at " + $head
          + " (red on two consecutive ticks under the checker env; not an environment failure): "
          + ([.t[] | (.name + (if .why != "" then " [" + .why + "]" else "" end))] | join(" ; "))
          + (if $mock then ". The failure is thrown from the test'\''s own doubles (mock/spy/factory), which no longer match the code'\''s call shape: update the doubles in the test so they model the current code. Keep every expect; do not skip or weaken a test."
             elif $located then ". An assertion fails against the source; the stack'\''s first source frame is repos/" + $v + "/" + .frame + ". The test is protected: fix the source so the named tests pass. If you conclude the expectation itself is outdated, do not edit it; say so, so the gap can be re-classified."
             else ". Not yet localized (no source frame in the stack, or an unclassified error): needs a diagnosis of whether the source or the test is wrong before any compose." end)
          + " Done when the named tests pass."),
        classification_metadata: ({
          falsifier: "class2",
          evidence_resolve: {shape: "test_suite", input: {vessel: $v, test_file: .file, only_tests: [.t[].name], timeout_ms: 180000}, zero_field: "requested_not_passing"},
          filed_by: "pull-sync failing-test generator", generator_head: $head, failure_class: .cls}
          + (if $mock then {edit_site: ("repos/" + $v + "/" + .file), region: (.t[0].name | split(" > ") | last)}
             elif $located then {edit_site: ("repos/" + $v + "/" + .frame), protected_files: [("repos/" + $v + "/" + .file)]}
             else {protected_files: [("repos/" + $v + "/" + .file)], disposition: "needs_information", localized: false}
                  + (if .guard then {source_text_guard: true} else {} end) end))})}}}' 2>/dev/null || true)"
  rm -f "$st"
  [ -n "$payloads" ] || return 0
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    id="$(printf '%s' "$p" | jq -r '.impulse.pointer.gap.id')"
    ex="$(dev_resolve "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap\",\"id\":\"$id\",\"limit\":1}}}" --max-time 30 2>/dev/null \
       | jq -c 'if (.body.gaps | type) == "array" then ((.body.gaps[0] // {}) | {s: (.status // ""), n: (.classification_metadata.evidence_resolve.input.only_tests // [])}) else {err: true} end' 2>/dev/null || true)"
    # FAIL CLOSED: an unreadable answer must not read as "no such id", or a CLOSED row would be rewritten open
    # with its closed_reason/falsifier_exercise carried forward. Unknown existence means: not this tick.
    if [ -z "$ex" ] || [ "$(printf '%s' "$ex" | jq -r '.err // false' 2>/dev/null)" != "false" ]; then log "$v: failing-test generator: existence of $id unknown (store read failed); not filing it this tick"; continue; fi
    exs="$(printf '%s' "$ex" | jq -r '.s' 2>/dev/null || true)"
    if [ "$exs" = "open" ]; then log "$v: failing-test generator: $id already open; skipped"; continue; fi
    if [ -n "$exs" ]; then
      # A re-failing name the closed gap named is a RECURRENCE (law-7 durability); a different set in the same
      # file is the REMAINDER the <=5 cap left out, never fixed, so it must not count as a reappearance.
      p="$(printf '%s' "$p" | jq -c --arg rid "$id-r$(date -u +%Y%m%d%H%M)" --arg of "$id" --argjson ex "$ex" '.impulse.pointer.gap.id = $rid
          | (if ([.impulse.pointer.gap.classification_metadata.evidence_resolve.input.only_tests[] | . as $n | $ex.n | index($n)] | any(. != null))
             then .impulse.pointer.gap.classification_metadata.recurrence_of = $of
             else .impulse.pointer.gap.classification_metadata.continuation_of = $of end)')"
      log "$v: failing-test generator: $id exists ($exs); filing a new row ($(printf '%s' "$p" | jq -r '.impulse.pointer.gap.classification_metadata | if .recurrence_of then "recurrence_of" else "continuation_of" end'))"
      id="$(printf '%s' "$p" | jq -r '.impulse.pointer.gap.id')"
    fi
    tf="$(printf '%s' "$p" | jq -r '.impulse.pointer.gap.classification_metadata.evidence_resolve.input.test_file')"
    if [ -n "${FAILTEST_GEN_DEADLINE:-}" ] && [ $(( $(date +%s) + 335 )) -gt "$FAILTEST_GEN_DEADLINE" ]; then log "$v: failing-test generator: tick budget spent; $id left for a later tick"; break; fi
    local ans keep passed
    # Red alone is the test runner's verdict, the same one the closer reads: local-tools' gap_check on this HEAD's tree,
    # asked through discovery, each name judged from the runner's report. A name filed here as red is one the closer
    # would keep open, and one green there is not filed only to be closed on the next tick. Not answered, refused, or
    # not run (unloadable alone, killed at the runner's bound) proves nothing: neither red nor polluted, and not filed.
    ans="$(dev_resolve "$(printf '%s' "$p" | jq -c --arg v "$v" --arg ref "$head" --arg br "$BRANCH" --arg tf "$tf" \
      '{impulse:{pointer:{type:"gap_check",repo:$v,ref:$ref,branch:$br,test_file:$tf,only_tests:.impulse.pointer.gap.classification_metadata.evidence_resolve.input.only_tests}}}')" --max-time 330 2>/dev/null \
      | jq -c '(.content // .) | select(type == "object" and .shape == "gapCheck") | {ran, signalled, why, names}' 2>/dev/null)"
    if [ "$(printf '%s' "$ans" | jq -r '.ran == true and .signalled == false' 2>/dev/null)" != true ]; then
      log "$v: failing-test generator: the test runner did not check $tf alone ($(printf '%s' "$ans" | jq -r '.why // empty' 2>/dev/null | cut -c1-200 | grep . || echo no answer)); not filing $id, not marking polluted"; continue
    fi
    keep="$(printf '%s' "$ans" | jq -c '[.names | to_entries[] | select(.value.result == "fail") | .key]')"
    passed="$(printf '%s' "$ans" | jq -r '.names | to_entries[] | select(.value.result == "pass") | .key')"
    [ -n "$passed" ] && printf '%s\n' "$passed" >> "$poll" 2>/dev/null
    if [ "$keep" = "[]" ] || [ -z "$keep" ]; then
      if [ -n "$passed" ]; then log "$v: failing-test generator: $tf passes when run ALONE (suite-only failure: cross-file mock pollution); not filing $id"
      else log "$v: failing-test generator: named tests of $tf neither failed nor passed alone (inconclusive); not filing $id"; fi
      continue
    fi
    p="$(printf '%s' "$p" | jq -c --argjson keep "$keep" '.impulse.pointer.gap.classification_metadata.evidence_resolve.input.only_tests = $keep | .impulse.pointer.gap.classification_metadata.red_alone = true')"
    if [ "${FAILTEST_GEN_DRYRUN:-0}" = "1" ]; then log "$v: failing-test generator DRYRUN would file: $p"; else emit_gap "$p"; log "$v: failing-test generator filed $id"; fi
    n=$((n + 1))
  done <<< "$payloads"
  [ "$n" -gt 0 ] && log "$v: failing-test generator: $n check-backed gap(s) this tick"
  return 0
}
# THE GENERATOR'S CLOSER. A gap the generator opened stays open until a row says its check passed, and nothing else
# wrote that row: the falsifier that re-ran evidence_resolve left with development-vessel. So a fixed test stayed an
# open gap forever, and records works an open detector gap as a request: the walk would never stop working it.
# For each of this vessel's open generator gaps, the gap's own check runs here as the generator ran it before filing
# (the test file ALONE, under the same scrubbed env and bounds): when every name the gap checks prints "(pass)" and
# none "(fail)", a closed row is filed under the same id. A run with no bun summary, or any name not passing, closes
# nothing. Runs only for a vessel the gate just tested (the generator's queue), so a landed fix is seen on the next
# tick; at most the cap it is given (its fourth argument, 3 when none) per vessel, within the generator's deadline. So that a gap behind ones that stay
# red is ever run, each run is remembered with the vessel HEAD it ran at and the closer's own code (in $v.closer beside
# the generator's baseline): a gap already run at this HEAD by this closer is not run again until either moves, and the
# rest go least recently run first. A test file several gaps check runs once per call.
close_failing_test_gaps() {
  local v="$1" head="$2" dir="${3:-}" cap="${4:-3}" st gaps g id tf names ao arc n=0 seen runs="{}" rcs="{}" reps="{}" code ev only ans why
  code="$(closer_code)"
  command -v jq >/dev/null 2>&1 || return 0
  [ -n "$dir" ] || return 0
  seen="${TEST_BASELINE_DIR:-/workspace/.test-baseline}/$v.closer"
  jq -e 'type == "object"' "$seen" >/dev/null 2>&1 || printf '{}' > "$seen" 2>/dev/null || true
  st="$(mktemp "${TMPDIR:-/tmp}/pullsync-close-XXXXXX")" || return 0
  dev_resolve '{"impulse":{"pointer":{"type":"substrateGap","status":"open","limit":5000}}}' --max-time 30 > "$st" 2>/dev/null || true
  gaps="$(jq -c --arg v "$v" --arg head "${head:0:10}" --arg code "$code" --slurpfile seen "$seen" '[(.body.gaps // empty)[]
    | select((.classification_metadata.filed_by? // "") == "pull-sync failing-test generator")
    | select(.classification_metadata.evidence_resolve.shape? == "test_suite")
    | select(((.classification_metadata.evidence_resolve.input.vessel // "") | sub("^repos/"; "")) == $v)
    | {id, tf: .classification_metadata.evidence_resolve.input.test_file, names: (.classification_metadata.evidence_resolve.input.only_tests // []),
       baseline: .classification_metadata.baseline, category, severity, meta: .classification_metadata,
       row: del(.classification_metadata)}
    | select((.tf // "") != "" and (.names | length) > 0)
    | . + {last: (($seen[0] // {})[.id] // {at: 0, head: ""})}
    | select(.last.head != $head or (.last.code // "") != $code)]
    | sort_by(.last.at) | .[] | del(.last)' "$st" 2>/dev/null | head -n "$cap")"
  rm -f "$st"
  [ -n "$gaps" ] || return 0
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    if [ -n "${FAILTEST_GEN_DEADLINE:-}" ] && [ $(( $(date +%s) + 335 )) -gt "$FAILTEST_GEN_DEADLINE" ]; then log "$v: failing-test closer: tick budget spent; the rest wait for a later tick"; break; fi
    id="$(printf '%s' "$g" | jq -r .id)"; tf="$(printf '%s' "$g" | jq -r .tf)"
    ev="$(closer_evidence "$dir" "" "" '[]')"
    # A test file not tracked at this HEAD (removed since the gap was filed, or a build copy the suite also ran, such as
    # dist/*.test.js) checks nothing this repository holds: no change to its source can make it pass, and a pass would
    # be a copy's. So every name it checks is absent, and the gap closes as one whose every named test is gone (below).
    local absent="[]" nm untracked=""
    if ! test_tracked "$dir" "$tf"; then
      untracked=1; absent="$(printf '%s' "$g" | jq -c '.names')"
      jq -c --arg id "$id" --arg head "${head:0:10}" --arg code "$code" --argjson at "$(date +%s%N)" '. + {($id): {head: $head, at: $at, code: $code}}' "$seen" > "$seen.new" 2>/dev/null && mv "$seen.new" "$seen"
      unsee() { jq -c --arg id "$id" 'del(.[$id])' "$seen" > "$seen.new" 2>/dev/null && mv "$seen.new" "$seen"; }
    else
      [ -f "$dir/$tf" ] || { log "$v: failing-test closer: $tf is not in the checkout; $id left open | evidence $ev"; continue; }
      ao="$(printf '%s' "$runs" | jq -r --arg tf "$tf" '.[$tf] // empty')"
      if [ -z "$ao" ]; then
        # The run is the test runner's, never this script's: local-tools' gap_check, asked through discovery, writes this
        # HEAD's tree out and runs the file as the shell user, every name the file's gaps here name at once, and judges
        # each name from the runner's own report. Neither the ask nor discovery writes a row: what it was asked and what
        # the runner answered go on the gap's row as its closer evidence when the verdict is written, and in the journal
        # line each time. Not answered, refused, or not run, nothing is judged here: the gap is left open and not seen,
        # so it is asked again the next time this vessel is gated. There is no run of its own to fall back to: a second
        # runner under other conditions gives a second verdict. The call is bounded above the runner's own step bound, so
        # the runner gives up first.
        only="$(printf '%s\n' "$gaps" | jq -sc --arg tf "$tf" '[.[] | select(.tf == $tf) | .names[]] | unique')"
        ans="$(dev_resolve "$(jq -nc --arg v "$v" --arg ref "$head" --arg br "$BRANCH" --arg tf "$tf" --argjson only "$only" \
          '{impulse:{pointer:{type:"gap_check",repo:$v,ref:$ref,branch:$br,test_file:$tf,only_tests:$only}}}')" --max-time 330 2>/dev/null)"
        ans="$(printf '%s' "$ans" | jq -c '(.content // .) | select(type == "object" and .shape == "gapCheck")' 2>/dev/null)"
        if [ "$(printf '%s' "$ans" | jq -r '.ran // false' 2>/dev/null)" != true ]; then
          why="$(printf '%s' "$ans" | jq -r '.why // empty' 2>/dev/null | cut -c1-200)"
          log "$v: failing-test closer: the test runner did not check $tf (${why:-no answer}); $id left open, asked again the next time $v is gated | evidence $ev"
          continue
        fi
        ao="$(printf '%s' "$ans" | jq -r '.out // ""' | sed 's/\x1b\[[0-9;]*m//g; s/ \[[0-9.]*m*s\]$//; s/[[:space:]]*$//')"
        arc="$(printf '%s' "$ans" | jq -r '.exit_code // "?"')"
        runs="$(printf '%s' "$runs" | jq_ao "$ao" -c --arg tf "$tf" '. + {($tf): $ao}')"
        rcs="$(printf '%s' "$rcs" | jq -c --arg tf "$tf" --arg rc "${arc:-?}" '. + {($tf): $rc}')"
        reps="$(printf '%s' "$reps" | jq -c --arg tf "$tf" --argjson a "$(printf '%s' "$ans" | jq -c '{signalled: (.signalled != false), names: (.names // {})}')" '. + {($tf): $a}')"
      fi
      ev="$(printf '%s' "$ao" | closer_evidence "$dir" "$(printf '%s' "$rcs" | jq -r --arg tf "$tf" '.[$tf] // "?"')" - "$(printf '%s' "$g" | jq -c .names)" \
        "$(printf '%s' "$reps" | jq -c --arg tf "$tf" '.[$tf].names // null')")"
      jq -c --arg id "$id" --arg head "${head:0:10}" --arg code "$code" --argjson at "$(date +%s%N)" '. + {($id): {head: $head, at: $at, code: $code}}' "$seen" > "$seen.new" 2>/dev/null && mv "$seen.new" "$seen"
      # A row this run was due to write and the store did not take is not seen: the gap runs again the next time this
      # vessel is gated, at this HEAD too (a budget deferral or a gate-only re-run), not only once the HEAD moves. The
      # closer runs only for a gated vessel, so at a converged HEAD that is no sooner than the next gate.
      unsee() { jq -c --arg id "$id" 'del(.[$id])' "$seen" > "$seen.new" 2>/dev/null && mv "$seen.new" "$seen"; }
      if ! command grep -qE '^ *[0-9]+ (pass|fail)$' <<<"$ao"; then log "$v: failing-test closer: alone run of $tf produced no result; $id left open | evidence $ev"; continue; fi
      # A named test the file no longer has (renamed or removed since the gap was filed) neither passes nor fails. Counted
      # as red, the gap could never close, and the walk was sent to change the source to make a test pass that does not
      # exist. So the closer says what it found, with the names it could not find and the HEAD it ran at: every name
      # gone, the gap closes; some, it is not checkable here (check_runnable false, which records' open-gap read leaves
      # out). Both are below. A name is absent only when the
      # runner's report says it is (in neither its passes nor its failures) AND the file's source does not hold its test's
      # title (the part after the last " > "): a file that fails to load names no test at all, and its gaps are red, not
      # absent. The report, not the output: the runner keeps only the output's end, so a long run's lines for a name can
      # be cut away, and a title built at run time is not in the source either. A name the report does not give is not
      # absent. And a run that broke before its tests (an error summary line, an unhandled error, a hook's "(unnamed)"
      # failure) proves nothing absent. Written once per set of names.
      command grep -qE '^ *[0-9]+ errors?$|^# Unhandled error|^\(fail\) .*\(unnamed\)$' <<<"$ao" \
        || while IFS= read -r nm; do
        [ -n "$nm" ] || continue
        [ "$(printf '%s' "$reps" | jq -r --arg tf "$tf" --arg n "$nm" '.[$tf].names[$n].result? // empty' 2>/dev/null)" = absent ] || continue
        command grep -qF -- "${nm##* > }" "$dir/$tf" && continue
        absent="$(printf '%s' "$absent" | jq -c --arg n "$nm" '. + [$n]')"
      done < <(printf '%s' "$g" | jq -r '.names[]')
    fi
    # Every named test gone (absent by the report with no title in the source, or the file not tracked): the gap closes
    # at this HEAD, as named_tests_absent. Nothing can make a test that does not exist pass, so left open it was worked
    # for ever; a test that checks it again, added later, is filed as a new gap. The close credits no one: no landing
    # fixed it (records' fold credits a detector's close only over a landing among the steps). Some names gone, the gap
    # still checks the rest: marked not checkable below, and worked again once its names are back. A gap a person ruled
    # on (against its claim, or for it: localized_by with no edit_site, as the walk's own site release always writes
    # one) never closes by the closer, as a person's gap never closes by itself: it is marked the same. The system's
    # own hold (operator_hold) is no person's, and closes.
    if [ "$absent" != "[]" ] && printf '%s' "$g" | jq -e --argjson a "$absent" '($a | unique) == (.names | unique)
        and .meta.claim_rejected_by == null and (.meta.localized_by == null or .meta.edit_site != null)' >/dev/null 2>&1; then
      emit_gap_checked "$(closer_fit "$(jq -cn --arg id "$id" --arg v "$v" --arg tf "$tf" --arg head "${head:0:10}" --argjson absent "$absent" --arg untracked "$untracked" \
        '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"failing_test",source:"substrate_detected",status:"closed",closed_reason:"named_tests_absent",
          summary:(if $untracked == "" then "Every test this gap checks (" + ($absent | join("; ")) + ") is gone from repos/" + $v + "/" + $tf + " at " + $head + ": closed, with nothing fixed."
            else "The test file repos/" + $v + "/" + $tf + " this gap checks is not tracked at " + $head + " (removed, or a build copy): closed, with nothing fixed." end),
          classification_metadata:{filed_by:"pull-sync failing-test generator",closed_at_head:$head,names_absent:$absent}}}}}')" "$ev")"
      if [ "$?" != 0 ]; then log "$v: failing-test closer: every test $id names is absent from $tf at ${head:0:10}; the closed row was NOT written; runs again the next time $v is gated (a new HEAD, or a re-gate of this one) | evidence $ev"; unsee; continue; fi
      log "$v: failing-test closer: closed $id (every named test absent from $tf at ${head:0:10}${untracked:+, the file not tracked}) | evidence $ev"
      n=$((n + 1)); continue
    fi
    if [ "$absent" != "[]" ]; then
      # Said once per set of names while the mark holds: a later row that made the gap checkable again (a person's r 1
      # release drops check_runnable) leaves names_absent as it was, and the names still absent are said again. A mark
      # that still says it waits for a person is written once more without it: no gap waits on a person.
      if [ "$(printf '%s' "$g" | jq -c '.meta.names_absent // null')" = "$absent" ] && [ "$(printf '%s' "$g" | jq -r '.meta.check_runnable')" = false ] && [ -z "$(printf '%s' "$g" | jq -r '.row.waits_for // empty')" ]; then log "$v: failing-test closer: $id names tests absent from $tf (already said); left open, not checkable | evidence $ev"; continue; fi
      emit_gap_checked "$(closer_fit "$(printf '%s' "$g" | jq -c --arg v "$v" --arg tf "$tf" --arg head "${head:0:10}" --argjson absent "$absent" --arg untracked "$untracked" \
        '{impulse:{pointer:{type:"substrateGap_write",gap:((.row // {} | del(.claim)) + {id:.id,category:(.category // "failing_test"),source:"substrate_detected",status:"open",
          check_runnable:false, waits_for:null,
          summary:(if $untracked == "" then "Not checkable here: the tests this gap names (" + ($absent | join("; ")) + ") are not in repos/" + $v + "/" + $tf
            + " at " + $head + ", so its check can neither pass nor fail. It is not worked until a test that checks it is named; the source is left as it is."
            else "Not checkable here: the test file repos/" + $v + "/" + $tf + " is not tracked at " + $head
            + " (removed, or a build copy), so its check can neither pass nor fail. It is not worked until a tracked test checks it; the source is left as it is." end),
          classification_metadata:((.meta // {}) + {check_runnable:false, names_absent:$absent, absent_at_head:$head})}
          + (if .severity then {severity:.severity} else {} end))}}}')" "$ev")"
      if [ "$?" = 0 ]; then log "$v: failing-test closer: $id names $(printf '%s' "$absent" | jq length) test(s) absent from $tf at ${head:0:10}${untracked:+ (the file is not tracked)}; marked not checkable | evidence $ev"
      else log "$v: failing-test closer: $id names tests absent from $tf at ${head:0:10}; the not-checkable row was NOT written; runs again the next time $v is gated (a new HEAD, or a re-gate of this one) | evidence $ev"; unsee; fi
      continue
    fi
    # A pass is the report's: every name the gap names passed in the runner's report of a run that was not killed. The
    # output is evidence only: it is the tested code's as much as the runner's, and the runner keeps only its end, so a
    # long run's "(pass)" lines may not be in it. Output that says pass where the report does not is red.
    if printf '%s' "$reps" | jq -e --arg tf "$tf" --argjson n "$(printf '%s' "$g" | jq -c .names)" \
        '.[$tf] as $r | $r != null and $r.signalled == false and ($n | all(. as $x | $r.names[$x].result? == "pass"))' >/dev/null 2>&1; then
      names=all
    else
      names="$(printf '%s' "$g" | jq_ao "$ao" -r '($ao | split("\n")) as $L
        | [.names[] | select(("(pass) " + .) as $x | $L | index($x)) | select(("(fail) " + .) as $x | $L | index($x) | not)] as $ok
        | if ($ok | length) == (.names | length) then "all" else "\($ok | length)/\(.names | length)" end')"
      [ "$names" = all ] && names="$(printf '%s' "$reps" | jq -r --arg tf "$tf" --argjson n "$(printf '%s' "$g" | jq -c .names)" \
        '.[$tf] as $r | "\([$n[] | select($r.names[.].result? == "pass")] | length)/\($n | length) by the runner'"'"'s report"')"
    fi
    if [ "$names" != "all" ]; then
      # Every name is there again but not all pass: a gap this closer marked not checkable is worked again, said once
      # (the mark ends by the closer's own row, so no gap stays out of the walk once its tests are back). Not a gap a
      # person ruled against (claim_rejected_by, lift_held_gaps): its check_runnable false is the person's, which only a
      # reviewed test fix ends, and this closer's mark ending does not end it.
      if [ "$(printf '%s' "$g" | jq -c '.meta.names_absent // null')" != null ] && [ "$(printf '%s' "$g" | jq -c '.meta.claim_rejected_by // null')" != null ]; then
        emit_gap_checked "$(closer_fit "$(printf '%s' "$g" | jq -c --arg v "$v" --arg tf "$tf" --arg head "${head:0:10}" \
          '{impulse:{pointer:{type:"substrateGap_write",gap:((.row // {} | del(.claim)) + {id:.id,category:(.category // "failing_test"),source:"substrate_detected",status:"open",
            check_runnable:false, waits_for:null,
            summary:("The tests this gap names are in repos/" + $v + "/" + $tf + " again at " + $head + " and do not all pass. A person ruled against its claim, so it stays not checkable until a reviewed test fix."),
            classification_metadata:((.meta // {}) + {check_runnable:false, names_absent:null, absent_at_head:null})}
            + (if .severity then {severity:.severity} else {} end))}}}')" "$ev")"
        if [ "$?" = 0 ]; then log "$v: failing-test closer: $id names its tests again and they are red ($names pass); a person ruled against its claim, so it stays not checkable | evidence $ev"
        else log "$v: failing-test closer: $id names its tests again and they are red; the row clearing its absent names was NOT written; runs again the next time $v is gated (a new HEAD, or a re-gate of this one) | evidence $ev"; unsee; fi
        continue
      fi
      if [ "$(printf '%s' "$g" | jq -c '.meta.names_absent // null')" != null ]; then
        emit_gap_checked "$(closer_fit "$(printf '%s' "$g" | jq -c --arg v "$v" --arg tf "$tf" --arg head "${head:0:10}" \
          '{impulse:{pointer:{type:"substrateGap_write",gap:((.row // {} | del(.waits_for)) + {id:.id,category:(.category // "failing_test"),source:"substrate_detected",status:"open",
            check_runnable:true,
            summary:("The tests this gap names are in repos/" + $v + "/" + $tf + " again at " + $head + " and do not all pass: it is checkable, and worked, again."),
            classification_metadata:((.meta // {}) + {check_runnable:true, names_absent:null, absent_at_head:null})}
            + (if .severity then {severity:.severity} else {} end))}}}')" "$ev")"
        if [ "$?" = 0 ]; then log "$v: failing-test closer: $id names its tests again and they are red ($names pass); checkable again | evidence $ev"
        else log "$v: failing-test closer: $id names its tests again and they are red; the checkable row was NOT written; runs again the next time $v is gated (a new HEAD, or a re-gate of this one) | evidence $ev"; unsee; fi
        continue
      fi
      log "$v: failing-test closer: $id still red alone ($names named tests pass); left open | evidence $ev"
      # The red verdict goes on the gap's row when what the run found changed (its exit code, counts, and each name's
      # result and assertion) or when it was found at another sha, never for the checkout alone: a red read again at a
      # new HEAD is the closer's verdict on whatever landed there, and a closing credits only a landing made after the
      # gap's last red verdict (records' fold), so a landing that left the test red must be followed by a red row. That
      # row moves the gap's root (the walk counts its stall and age from it): one row per red gap per vessel HEAD. The
      # same found again at the same sha writes nothing. The row is the gap's latest as it is, with its claim left out as
      # the closer's other marks leave it.
      local erow; erow="$(closer_fit "$(printf '%s' "$g" | jq -c '{impulse:{pointer:{type:"substrateGap_write",gap:((.row // {} | del(.claim)) + {id:.id, classification_metadata:(.meta // {})})}}}')" "$ev")"
      if ! printf '%s' "$g" | jq -e --argjson w "$erow" 'def p: {sha, rc, count, names: [(.names // [])[] | {name, result, error, got}], names_cut};
          ((.meta.closer_evidence // {}) | p) == (($w.impulse.pointer.gap.classification_metadata.closer_evidence // {}) | p)' >/dev/null 2>&1; then
        if emit_gap_checked "$erow"; then log "$v: failing-test closer: $id's row now says what its run found"
        else log "$v: failing-test closer: $id's evidence row was NOT written; runs again the next time $v is gated (a new HEAD, or a re-gate of this one)"; unsee; fi
      fi
      continue
    fi
    # A gap a person released carries the test file's size when released (lift_held_gaps): green by losing a case or
    # an expect is not a fix, so it stays open.
    if [ "$(printf '%s' "$g" | jq -r '.baseline | type')" = object ]; then
      local now; now="$(test_size "$dir/$tf")"
      if ! jq -en --argjson b "$(printf '%s' "$g" | jq -c .baseline)" --argjson n "$now" '$n.cases >= $b.cases and $n.expects >= $b.expects' >/dev/null; then
        log "$v: failing-test closer: $id passes alone but $tf has fewer cases or expects than when it was released ($now); left open | evidence $ev"; continue
      fi
    fi
    emit_gap_checked "$(closer_fit "$(jq -cn --arg id "$id" --arg v "$v" --arg tf "$tf" --arg head "${head:0:10}" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"failing_test",source:"substrate_detected",status:"closed",closed_reason:"named_tests_pass",
        summary:("Every test this gap checks in repos/" + $v + "/" + $tf + " passes when the file runs alone, at " + $head + "."),
        classification_metadata:{filed_by:"pull-sync failing-test generator",closed_at_head:$head}}}}}')" "$ev")"
    if [ "$?" != 0 ]; then log "$v: failing-test closer: $id passes alone at ${head:0:10}; the closed row was NOT written; runs again the next time $v is gated (a new HEAD, or a re-gate of this one) | evidence $ev"; unsee; continue; fi
    log "$v: failing-test closer: closed $id (named tests pass alone at ${head:0:10}) | evidence $ev"
    n=$((n + 1))
  done <<< "$gaps"
  [ "$n" -gt 0 ] && log "$v: failing-test closer: $n gap(s) closed this tick"
  return 0
}
# What a closer verdict was judged on, for its journal line and its gap's row: the checkout and the sha it ran in,
# whether the checkout has node_modules (without them an import fails, and the run says "0 pass, 0 fail, 1 error"), the
# alone run's exit code (124 or 137: the bound's timeout cut it), the run's count lines, and each named test as the run
# said it (pass, fail, or absent: named in neither). A failing one carries its assertion as the runner printed it before
# its result: the matcher line ("error: ...", else the first line holding "error", else the block's first line) and,
# after the matcher line, what the assertion got (its expected and received lines, or its diff, up to the stack), each
# bounded to 300 characters. The runner prints the failing source line first, so a test whose source names an error
# would otherwise be read as its own source, not as what the run returned. A verdict recorded without its input can't
# be rechecked by anyone reading it. With no exit code, nothing was run: only where. The run's output is read from stdin
# when its third argument is "-". Given the runner's report (its fifth argument, each name's result), a name's result is
# the report's, as the verdict's is: the output is cut to its end, so a name it does not show may have passed or failed.
# A failure the output still shows carries its lines from there; one it does not, the report's message.
closer_evidence() { # dir rc ("" when not run) "-"|"" names-json [report-names-json]
  local sha mods=false; sha="$(git -C "$1" rev-parse HEAD 2>/dev/null || echo none)"
  [ -e "$1/node_modules" ] && mods=true
  if [ -z "$2" ]; then jq -cn --arg dir "$1" --arg sha "$sha" --argjson mods "$mods" '{dir: $dir, sha: $sha, node_modules: $mods, ran: false}'; return 0; fi
  { [ "$3" = - ] && cat; } | jq -Rsc --arg dir "$1" --arg sha "$sha" --argjson mods "$mods" --arg rc "$2" --argjson names "$4" --argjson R "${5:-null}" '
    split("\n") as $L
    | {dir: $dir, sha: $sha, node_modules: $mods, rc: $rc,
       count: ([$L[] | select(test("^ *[0-9]+ (pass|fail|skip|todo|errors?)$")) | sub("^ +"; "")] | join(", ")),
       names: [$names[] as $n
         | ($L | index("(pass) " + $n)) as $p | ($L | index("(fail) " + $n)) as $f
         | ($R[$n].result? // null) as $r
         | if $r == "pass" or $r == "absent" then {name: $n[0:300], result: $r}
           elif $r == "fail" and $f == null then {name: $n[0:300], result: "fail", error: (($R[$n].error // "") | tostring | .[0:300])}
           elif $f != null then
             ([range(0; $f) | select($L[.] | test("^\\((pass|fail|skip|todo)\\) "))] | last // -1) as $s
             | ($L[($s + 1):$f] | map(select(length > 0))) as $B
             | ([range(0; $B | length) | select($B[.] | test("^error:"))] | first) as $m
             | ($B | map(select(test("error"; "i"))) | first) as $e
             | {name: $n[0:300], result: "fail", error: ((if $m != null then $B[$m] else ($e // $B[0] // "") end)[0:300])}
             + (if $m == null then {} else
                 ($B[($m + 1):] | (map(test("^ +at ")) | index(true)) as $at | (if $at == null then . else .[:$at] end) | join("\n")) as $g
                 | if $g == "" then {} else {got: $g[0:300]} end end)
           elif $p != null then {name: $n[0:300], result: "pass"}
           else {name: $n[0:300], result: "absent"} end]}'
}
# THE EVIDENCE GOES ON THE GAP'S ROW, so the walk's producers, which are shown a gap row whole, see what the check found:
# a gap that says only that it is still red gives a drafter nothing it can act on. A gap's metadata is stored whole only within
# 4096 characters (gap_resolve: past that it is cut, and with it what records and this closer read from it), so the
# evidence is fitted, never the metadata: at most 8 names (names_cut: how many there were), each error line within 160
# characters; past the bound, the error lines go first, then what each assertion got, then the names (evidence_cut):
# what the run returned is the fact a drafter can act on, and its matcher line is the least of it.
# Last, the run's own sha, exit and counts with no names (names_dropped): records reads a red verdict from the counts
# (closerRed), so a row that says what this run judged must carry them even where its names do not fit.
# Metadata past the bound even then gets no evidence, and never the evidence of an earlier run: a row whose verdict is
# this run's beside a run that is not would show a red run under an absent mark, and credit from a count it did not read.
# The journal keeps the whole evidence. A row left with none is said in a line naming the gap and its metadata's size
# (on stderr: the row is this function's output): such a red row does not move records' credit episode, so a count of
# these lines is the evidence for slimming classification_metadata.
closer_fit() { # gap-write-json evidence-json
  local _cf _cfn
  _cf="$(printf '%s' "$1" | jq -c --argjson e "$2" '
    . as $w | (.impulse.pointer.gap.classification_metadata // {}) as $m | ($e.names // null) as $N
    | ($e | if $N == null then . else .names = ($N[:8] | map(if .error then .error |= .[0:160] else . end))
        | (if ($N | length) > 8 then .names_cut = ($N | length) else . end) end) as $e0
    | [$e0] + (if $N == null then [] else [
        ($e0 | .names |= map(del(.error)) | .evidence_cut = true),
        ($e0 | .names |= map(del(.got, .error)) | .evidence_cut = true),
        ($e0 | .names = [] | .names_cut = ($N | length) | .evidence_cut = true)] end)
      + [($e | {sha, rc, count, ran} | with_entries(select(.value != null))
          | (if $N == null then . else (. + {names_cut: ($N | length), names_dropped: true, evidence_cut: true}) end))]
    | map($m + {closer_evidence: .}) | map(select(tostring | length <= 4096)) as $fit
    | $w | .impulse.pointer.gap.classification_metadata = ($fit[0] // ($m | del(.closer_evidence)))' 2>/dev/null)" \
    || { printf '%s' "$1"; return 0; }
  _cfn="$(jq -r '.impulse.pointer.gap | select(.classification_metadata | has("closer_evidence") | not)
    | "\(.id) \(.classification_metadata | tostring | length)"' <<<"$_cf" 2>/dev/null)"
  [ -z "$_cfn" ] || log "failing-test closer: ${_cfn%% *} carries no closer evidence: its metadata is ${_cfn##* } characters without it, past 4096 with even the run's sha, exit and counts" >&2
  printf '%s' "$_cf"
}
# The closer's own code, with every function whose result decides its verdict (close, absent, not checkable): a change to
closer_code() { declare -f close_failing_test_gaps test_tracked test_size jq_ao scrubbed_env | git hash-object --stdin 2>/dev/null | cut -c1-12; }
close_failing_test_gaps_each() {
  local cl="$1" vs v
  command -v jq >/dev/null 2>&1 || return 0
  vs="$(dev_resolve '{"impulse":{"pointer":{"type":"substrateGap","status":"open","limit":5000}}}' --max-time 30 2>/dev/null \
    | jq -r '[.body.gaps[]? | select((.classification_metadata.filed_by? // "") == "pull-sync failing-test generator")
        | (.classification_metadata.evidence_resolve.input.vessel // "") | sub("^repos/"; "") | select(. != "")] | unique | .[]' 2>/dev/null)"
  for v in $vs; do
    [ -d "$cl/$v" ] || continue
    git -C "$cl/$v" merge-base --is-ancestor HEAD "origin/$BRANCH" 2>/dev/null || { log "$v: failing-test closer: clone HEAD is not on origin/$BRANCH; its gaps wait"; continue; }
    close_failing_test_gaps "$v" "$(git -C "$cl/$v" rev-parse HEAD 2>/dev/null)" "$cl/$v" || true
  done
  return 0
}
test_size() {
  local c e
  c="$(command grep -oE '(^|[^A-Za-z0-9_.$])(it|test)(\.each\([^)]*\))?\(' "$1" 2>/dev/null | wc -l)"
  e="$(command grep -oE '(^|[^A-Za-z0-9_.$])expect\(' "$1" 2>/dev/null | wc -l)"
  printf '{"cases":%d,"expects":%d}' "$c" "$e"
}
test_sources() {
  local d="$1" tf="$2" v="$3" spec p c out
  out="$(command grep -oE "(from|import\()[[:space:]]*['\"]\.{1,2}/[^'\"]+['\"]" "$d/$tf" 2>/dev/null \
    | sed -E "s/^(from|import\()[[:space:]]*['\"]//; s/['\"]$//" | sort -u | while IFS= read -r spec; do
      p="$(realpath -m --relative-to="$d" "$d/$(dirname "$tf")/$spec")"
      for c in "$p" "$p.ts" "$p.tsx" "$p/index.ts" "${p%.js}.ts"; do
        case "$c" in ../*|/*|*.test.*) continue ;; esac
        [ -f "$d/$c" ] && { printf '%s\n' "$c"; break; }
      done
    done | jq -R --arg v "$v" '"repos/" + $v + "/" + .' | jq -sc 'unique')"
  # Always a list: a release that named none would be released again every tick, waiting for one.
  printf '%s' "${out:-[]}"
}
# THE SYSTEM FINDS A FAILING TEST'S EDIT SITE; A PERSON JUDGES WHEN IT CANNOT (the "The system finds it" ruling). The
lift_held_gaps() {
  local v="$1" head="$2" dir="${3:-}" gaps outs p src
  command -v jq >/dev/null 2>&1 && [ -n "$dir" ] || return 0
  gaps="$(dev_resolve '{"impulse":{"pointer":{"type":"record_read","shape":"gap","stored":true}}}' --max-time 30 2>/dev/null \
    | jq -c 'if type == "array" then . elif (.content | type) == "array" then .content else error("no rows") end' 2>/dev/null)"
  outs="$(dev_resolve '{"impulse":{"pointer":{"type":"record_read","shape":"outcome","where":{"role":"person"}}}}' --max-time 30 2>/dev/null \
    | jq -c 'if type == "array" then . elif (.content | type) == "array" then .content else error("no rows") end' 2>/dev/null)"
  local sites
  sites="$(dev_resolve '{"impulse":{"pointer":{"type":"record_read","shape":"change_wanted","where":{"role":"described"}}}}' --max-time 30 2>/dev/null \
    | jq -c 'if type == "array" then . elif (.content | type) == "array" then .content else error("no rows") end' 2>/dev/null)"
  [ -n "$gaps" ] && [ -n "$outs" ] && [ -n "$sites" ] || { log "$v: held-gap release: records unreadable; nothing released"; return 0; }
  local st decided rc ng nm
  st="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-held-XXXXXX")" || { log "$v: held-gap release: input unreadable (no scratch dir); nothing decided"; return 0; }
  printf '%s' "$gaps" > "$st/gaps.json"; printf '%s' "$outs" > "$st/outs.json"; printf '%s' "$sites" > "$st/sites.json"
  local unseq; unseq="$(printf '%s' "$gaps" | jq -r '[.[] | select(.shape == "gap" and .role == "detector" and (.seq | type) != "number") | .gap_id] | unique | join(", ")' 2>/dev/null)"
  [ -z "$unseq" ] || log "$v: held-gap release: gap rows with no seq ($unseq); those gaps are neither released nor given a claim"
  decided="$(jq -cn --arg v "$v" --slurpfile rows "$st/gaps.json" --slurpfile outs "$st/outs.json" --slurpfile sites "$st/sites.json" '
    $rows[0] as $rows | $outs[0] as $outs | $sites[0] as $sites
    | "Not yet localized (no source frame in the stack, or an unclassified error): needs a diagnosis of whether the source or the test is wrong before any compose." as $held
    | "A person judged the test right: fix the source so the named tests pass, keeping every case and expect." as $right
    | "The walk found where the change belongs (edit_site): fix the source there so the named tests pass, keeping every case and expect." as $found
    | "The walk searched and found no source file of the repo this failure comes from: a person judges whether the source or the test is wrong." as $none_was
    | "The walk searched and found no source file of the repo this failure comes from: whether the source or the test is wrong is still open." as $none
    | "A person judged the test wrong: a change must not edit the check that verifies it, so this gap is not worked here (check_runnable false); the test is fixed by a reviewed commit to the vessel, and the source is left as it is." as $wrong
    | ($outs | map(select(.role == "person" and (.r == 0 or .r == 1) and (.seq | type) == "number")) | map({id, seq, input_refs, r})) as $o
    | ($sites | map(select(.shape == "change_wanted" and .role == "described" and (.seq | type) == "number" and ((.wanted == true and (.edit_site | type) == "string" and .edit_site != "") or (.wanted == false and (.why | type) == "string" and .why != ""))))
         | map({id, seq, input_refs, site: (if .wanted == true then .edit_site else null end), why: .why})) as $w
    | $rows | map(select(.shape == "gap" and .role == "detector")) | group_by(.gap_id)[]
    | select(all(.[]; (.seq | type) == "number")) | sort_by(.seq) as $all | $all[-1] as $g
    | ($g.meta // {}) as $m
    | ($m.localized_by // $m.claim_rejected_by // $m.unlocalized_by) as $was
    | ($g.localized == false or $m.localized == false or ($m.operator_hold == true and (($m.operator_hold_reason // "") | startswith("needs_localization")))) as $unlocalized
    | select($g.status == "open" and ($unlocalized or $was != null) and $m.filed_by == "pull-sync failing-test generator")
    | select((($m.evidence_resolve.input.vessel // "") | sub("^repos/"; "")) == $v)
    | ($m.evidence_resolve.input.test_file // "") as $tf | select($tf != "")
    | ([$all | to_entries[] | select((.value.check_runnable == false or .value.meta.check_runnable == false) and .value.meta.names_absent != null) | .key] | last) as $mark
    | ([$all | to_entries[] | select($mark == null or .key > $mark) | .value.id] | map(tostring)) as $ids
    | def cites: select([(.input_refs // [])[] | tostring] | any(. as $x | $ids | index($x)));
      (([$o[] | cites] | sort_by(.seq) | last) // ([$w[] | cites] | sort_by(.seq) | last)) as $by
    | ($g | del(.shape, .id, .seq, .t, .writer, .role, .input_refs, .gap_id, .meta)) as $rest
    | ("repos/" + $v + "/" + $tf) as $file
    | {tf: $tf, was_site: (if $unlocalized then null else ($m.edit_site // null) end), by: (if $by == null then null elif $by.r != null then {id: $by.id, r: $by.r} elif $by.site != null then {id: $by.id, r: 1, site: $by.site} else {id: $by.id, none: $by.why} end),
       gap: ($rest + {id: $g.gap_id, classification_metadata: $m,
         claim: ("The test is right: the source must change so these tests in " + $file + " pass: "
           + (($m.evidence_resolve.input.only_tests // []) | join(" ; ")))})}
    | ($g.summary | split($held) | join("\u0000") | split($right) | join("\u0000") | split($wrong) | join("\u0000") | split($none) | join("\u0000") | split($none_was) | join("\u0000") | split($found) | join("\u0000")) as $s | (.by.site != null) as $at_site
    | if .by == null then select($was == null and $g.check_runnable != false and $m.check_runnable != false and (($g.claim // "") != .gap.claim or $g.waits_for != null or $g.localized != false))
        | .gap |= (.waits_for = null | .localized = false)
      elif .by.none != null then select(.by.id != $was or $g.waits_for != null)
        | .gap.classification_metadata |= (del(.operator_hold, .operator_hold_reason, .localized_by, .claim_rejected_by, .edit_site) + {localized: false, unlocalized_by: $by.id})
        | .gap |= (.localized = false | .waits_for = null) | .gap.claim = (.gap.claim + ". The walk found no place to change: " + .by.none)
        | .gap.summary = ($s | split("\u0000") | join($none))
      elif .by.r == 1 or .by.r == 0 then select(.by.id != $was or (.by.r == 1 and $m.sources == null) or $g.waits_for != null)
        | .gap.classification_metadata |= del(.operator_hold, .operator_hold_reason, .disposition, .localized, .localized_by, .claim_rejected_by, .unlocalized_by, .edit_site, .protected_files, .sources, .check_runnable)
        | .gap |= del(.localized)
        | if .by.r == 1 then .gap.classification_metadata += {protected_files: [$file], localized_by: $by.id} | .gap |= del(.check_runnable, .waits_for)
            | .gap.summary = ($s | split("\u0000") | join(if $at_site then $found else $right end))
          else .gap.classification_metadata += {protected_files: [$file], claim_rejected_by: $by.id, check_runnable: false} | .gap.check_runnable = false | .gap.waits_for = null
            | .gap.summary = ($s | split("\u0000") | join($wrong)) end
      else empty
      end' 2>"$st/err")"; rc=$?
  if [ "$rc" -ne 0 ]; then log "$v: held-gap release: input unreadable (jq exit $rc: $(head -c 200 "$st/err" | tr '\n' ' ')); nothing decided"; rm -rf "$st"; return 0; fi
  ng="$(jq '[.[] | select(.shape == "gap" and .role == "detector")] | length' "$st/gaps.json" 2>/dev/null)"
  nm="$(jq '[.[] | select(.role == "person" and (.r == 0 or .r == 1))] | length' "$st/outs.json" 2>/dev/null)"
  local nr=0 ns=0 np=0 nx=0 nw=0
  rm -rf "$st"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    local tf size
    tf="$(printf '%s' "$p" | jq -r '.tf')"
    test_tracked "$dir" "$tf" || { log "$v: held-gap release: $tf is not tracked at ${head:0:10}; $(printf '%s' "$p" | jq -r .gap.id) is not released (every test it names is gone: the failing-test closer closes it, or marks it where a person ruled)"; nx=$((nx + 1)); continue; }
    local site; site="$(printf '%s' "$p" | jq -r '.by.site // empty')"
    if [ -n "$site" ]; then
      local root at why=""
      root="$(realpath -e "$dir" 2>/dev/null)"; at=""
      case "$site" in "repos/$v/"*) at="$(realpath -e "$dir/${site#"repos/$v/"}" 2>/dev/null)" ;; *) why="outside repos/$v/" ;; esac
      if [ -z "$why" ]; then
        if [ -z "$root" ] || [ -z "$at" ] || [ ! -f "$at" ]; then why="not a file of the checkout"
        elif [ "${at#"$root"/}" = "$at" ]; then why="a path that leaves the checkout"
        elif [ "$at" = "$(realpath -m "$dir/$tf")" ]; then why="its own test file"; fi
      fi
      [ -z "$why" ] || { log "$v: held-gap release: $(printf '%s' "$p" | jq -r .gap.id) names $site, $why; nothing released"; nx=$((nx + 1)); continue; }
      site="repos/$v/${at#"$root"/}"
      if [ "$site" = "$(printf '%s' "$p" | jq -r '.was_site // empty')" ]; then
        log "$v: held-gap release: $(printf '%s' "$p" | jq -r .gap.id) is already released at $site; $(printf '%s' "$p" | jq -r .by.id) names the same site, nothing written"
        continue
      fi
      p="$(printf '%s' "$p" | jq -c --arg s "$site" '.by.site = $s | .gap.classification_metadata.edit_site = $s')"
    fi
    if [ "$(printf '%s' "$p" | jq -r '.by.r // empty')" != "" ] && [ "$(printf '%s' "$p" | jq -r '.gap.classification_metadata.baseline | type')" != object ]; then
      [ -f "$dir/$tf" ] || { log "$v: held-gap release: $tf is not in the checkout; $(printf '%s' "$p" | jq -r .gap.id) stays as it was"; nx=$((nx + 1)); continue; }
      size="$(test_size "$dir/$tf")"
      p="$(printf '%s' "$p" | jq -c --argjson s "$size" '.gap.classification_metadata.baseline = $s')"
    fi
    if [ "$(printf '%s' "$p" | jq -r '.by.r // empty')" = 1 ]; then
      src='[]'; [ -f "$dir/$tf" ] && src="$(test_sources "$dir" "$tf" "$v")"
      p="$(printf '%s' "$p" | jq -c --argjson s "$src" '.gap.classification_metadata.sources = $s')"
    fi
    if ! emit_gap_checked "$(printf '%s' "$p" | jq -c '{impulse: {pointer: {type: "substrateGap_write", gap: .gap}}}')"; then
      log "$v: held-gap release: $(printf '%s' "$p" | jq -r .gap.id) not written (the store refused it); decided again next tick"
      nw=$((nw + 1)); continue
    fi
    case "$(printf '%s' "$p" | jq -r 'if .by == null then "s" elif .by.none != null then "p" else "r" end')" in
      s) ns=$((ns + 1)) ;; p) np=$((np + 1)) ;; *) nr=$((nr + 1)) ;;
    esac
    log "$v: held-gap release: $(printf '%s' "$p" | jq -r 'if .by == null then "stated the claim of " + .gap.id elif .by.none != null then "the walk found no site for " + .gap.id + " (" + .by.id + ")" elif .by.site != null then "released " + .gap.id + " at " + .by.site + " by the walk'"'"'s change_wanted " + .by.id else "released " + .gap.id + " by outcome " + .by.id + " (r " + (.by.r | tostring) + ")" end')"
  done <<< "$decided"
  log "$v: held-gap release: read ${ng:-?} gap rows, ${nm:-?} person marks, released $nr, stated $ns, found no site $np, not released $nx, not written $nw"
  return 0
}
# Every tick, not only when the gate tests a new HEAD: a vessel whose held gap a person graded may not move again (its
# gap is held, so the walk does not work it). Each vessel with an open generator gap is released against its clone in
# <clones dir>/<vessel>, at the HEAD it sits on; a vessel with no clone there is skipped.
lift_held_gaps_each() {
  local cl="$1" vs v
  command -v jq >/dev/null 2>&1 || return 0
  vs="$(dev_resolve '{"impulse":{"pointer":{"type":"substrateGap","status":"open","limit":5000}}}' --max-time 30 2>/dev/null \
    | jq -r '[.body.gaps[]? | select((.classification_metadata.filed_by? // "") == "pull-sync failing-test generator")
        | (.classification_metadata.evidence_resolve.input.vessel // "") | sub("^repos/"; "") | select(. != "")] | unique | .[]' 2>/dev/null)"
  for v in $vs; do
    [ -d "$cl/$v" ] || { log "$v: held-gap release: no clone at $cl/$v; skipped"; continue; }
    lift_held_gaps "$v" "$(git -C "$cl/$v" rev-parse HEAD 2>/dev/null)" "$cl/$v" || true
  done
  return 0
}
# A test file is the repository's only if it is tracked at the checkout's HEAD: a file since removed, or a build copy the
# suite also ran (dist/*.test.js), checks nothing a change to the source can make pass. The generator, the closer and the
# held-gap release all read this one fact.
test_tracked() { git -C "$1" ls-files --error-unmatch -- "$2" >/dev/null 2>&1; }
# jq with a test run's whole output as $ao, read from a file. An argument is bounded by the kernel's argument size and a
# run's output is not: passed as --arg, a long one failed with "Argument list too long" (node1, 11-14 01:57, local-tools)
jq_ao() {
  local f rc
  f="$(mktemp "${TMPDIR:-/tmp}/pullsync-ao-XXXXXX")" || return 1
  printf '%s' "$1" > "$f"; shift
  jq --rawfile ao "$f" "$@"; rc=$?
  rm -f "${f:?}"
  return $rc
}
carry_gap_repo() {
  local gaps out p
  command -v jq >/dev/null 2>&1 || return 0
  gaps="$(dev_resolve '{"impulse":{"pointer":{"type":"record_read","shape":"gap","stored":true}}}' --max-time 30 2>/dev/null \
    | jq -c 'if type == "array" then . elif (.content | type) == "array" then .content else error("no rows") end' 2>/dev/null)"
  [ -n "$gaps" ] || { log "gap repo carry: records unreadable; nothing written"; return 0; }
  out="$(printf '%s' "$gaps" | jq -c '
    map(select(.shape == "gap" and .role == "detector")) | group_by(.gap_id)[] | (sort_by(.seq) | last) as $g
    | ($g.meta // {}) as $m
    | select($g.status == "open" and ($g.repo // "") == "" and $m.filed_by == "pull-sync failing-test generator")
    | (($m.evidence_resolve.input.vessel // "") | sub("^repos/"; "")) as $v | select($v != "")
    | {impulse: {pointer: {type: "substrateGap_write",
        gap: (($g | del(.shape, .id, .seq, .t, .writer, .role, .input_refs, .gap_id, .meta)) + {id: $g.gap_id, repo: $v, classification_metadata: $m})}}}' 2>&1)" \
    || { log "gap repo carry: jq failed, nothing written: $(printf '%s' "$out" | tr -d '\n' | cut -c1-200)"; return 0; }
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    emit_gap "$p"
    log "gap repo carry: $(printf '%s' "$p" | jq -r '.impulse.pointer.gap.id + " names repo " + .impulse.pointer.gap.repo')"
  done <<< "$out"
  return 0
}
close_passed_regressions() {
  local gaps g id v line vt vh vv
  command -v jq >/dev/null 2>&1 || return 0
  gaps="$(dev_resolve '{"impulse":{"pointer":{"type":"record_read","shape":"gap","stored":true}}}' --max-time 30 2>/dev/null \
    | jq -c 'if type == "array" then . elif (.content | type) == "array" then .content else error("no rows") end' 2>/dev/null)"
  [ -n "$gaps" ] || { log "regression close: records unreadable; nothing written"; return 0; }
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    id="$(printf '%s' "$g" | jq -r '.gap_id')"; v="${id#pull-sync-test-regression-}"
    [ -n "$v" ] && [ "$v" != "$id" ] || continue
    line="$(cat "$MARKER_DIR/$v.last-gate-verdict" 2>/dev/null || true)"
    read -r vt vh vv <<< "$line"
    [ "$vv" = passed ] || continue
    printf '%s' "$g" | jq -e --arg vt "$vt" '(.t // "" | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) as $gt
      | ($vt | try fromdateiso8601 catch null) as $pt | $gt != null and $pt != null and $pt > $gt' >/dev/null 2>&1 || continue
    emit_gap_checked "$(jq -n -c --arg id "$id" --arg v "$v" --arg head "$vh" --arg at "$vt" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"systematic_failure",source:"substrate_detected",status:"closed",closed_reason:"suite_passes_again",repo:$v,
        summary:("pull-sync test gate: " + $v + " passed its own suite again at " + $head + " (" + $at + "), after this regression was filed."),
        classification_metadata:{vessel:$v,head:$head,passed_at:$at}}}}}' 2>/dev/null)"
    if [ "$?" = 0 ]; then log "regression close: $id closed: $v passed at $vh ($vt)"
    else log "regression close: $id: $v passed at $vh, but the closed row was NOT written; tried again next tick"; fi
  done <<< "$(printf '%s' "$gaps" | jq -c 'map(select(.shape == "gap" and .role == "detector")) | group_by(.gap_id)[] | (sort_by(.seq) | last)
    | select(.status == "open" and ((.gap_id // "") | startswith("pull-sync-test-regression-")))' 2>/dev/null)"
  return 0
}
close_converged_divergence_gaps() {
  local gaps g id v d head remote
  command -v jq >/dev/null 2>&1 || return 0
  gaps="$(dev_resolve '{"impulse":{"pointer":{"type":"record_read","shape":"gap","stored":true}}}' --max-time 30 2>/dev/null \
    | jq -c 'if type == "array" then . elif (.content | type) == "array" then .content else error("no rows") end' 2>/dev/null)"
  [ -n "$gaps" ] || { log "divergence close: records unreadable; nothing written"; return 0; }
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    id="$(printf '%s' "$g" | jq -r '.gap_id')"
    case "$id" in
      pull-sync-diverged-super-repo)
        [ -d "${SUPER_DIR:-}/.git" ] || continue
        head="$(git -C "$SUPER_DIR" rev-parse HEAD 2>/dev/null || true)"
        remote="$(git -C "$SUPER_DIR" rev-parse "origin/$BRANCH" 2>/dev/null || true)"
        [ -n "$head" ] && [ "$head" = "$remote" ] || continue
        ;;
      pull-sync-diverged-*)
        v="${id#pull-sync-diverged-}"
        d="${CLONE_DIR:-}/$v"
        [ -n "$v" ] && [ -d "$d/.git" ] || continue
        head="$(git -C "$d" rev-parse HEAD 2>/dev/null || true)"
        remote="$(git -C "$d" rev-parse "origin/$BRANCH" 2>/dev/null || true)"
        [ -n "$head" ] && [ "$head" = "$remote" ] || continue
        ;;
      pull-sync-uncommitted-glue-*)
        [ -d "${SUPER_DIR:-}/.git" ] || continue
        git -C "$SUPER_DIR" rev-parse -q --verify "origin/$BRANCH" >/dev/null 2>&1 || continue
        [ -z "$(git -C "$SUPER_DIR" rev-list "origin/$BRANCH..HEAD" -- scripts/substrate 2>/dev/null)" ] || continue
        git -C "$SUPER_DIR" diff --quiet HEAD -- scripts/substrate 2>/dev/null || continue
        [ -z "$(git -C "$SUPER_DIR" ls-files --others --exclude-standard -- scripts/substrate 2>/dev/null)" ] || continue
        ;;
      *) continue ;;
    esac
    emit_gap_checked "$(jq -n -c --arg id "$id" --arg br "$BRANCH" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"source_divergence",source:"substrate_detected",status:"closed",closed_reason:"converged_to_origin",
        summary:("pull-sync: " + $id + " converged cleanly with origin/" + $br + ".")}}}}' 2>/dev/null)"
    if [ "$?" = 0 ]; then log "divergence close: $id closed (converged to origin/$BRANCH)"
    else log "divergence close: $id converged, but the closed row was NOT written; tried again next tick"; fi
  done <<< "$(printf '%s' "$gaps" | jq -c 'map(select(.shape == "gap" and .role == "detector")) | group_by(.gap_id)[] | (sort_by(.seq) | last)
    | select(.status == "open" and (((.gap_id // "") | startswith("pull-sync-diverged-")) or ((.gap_id // "") | startswith("pull-sync-uncommitted-glue-"))))' 2>/dev/null)"
  return 0
}
walk_trees_check() {
  local max="${1:-50}" k="${2:-3}" dir="${WALK_TREES_DIR:-/workspace/git/walk-trees}" n=0 d id="pull-sync-walk-trees-unreclaimed"
  local counts="${TEST_BASELINE_DIR:-/workspace/.test-baseline}/walk-trees.counts" st
  command -v jq >/dev/null 2>&1 || return 0
  for d in "$dir"/*; do [ -d "$d" ] && [ ! -L "$d" ] && [ -d "$d/.git" ] && [ ! -L "$d/.git" ] && n=$((n + 1)); done
  st="$(dev_resolve "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap\",\"id\":\"$id\",\"limit\":1}}}" --max-time 30 2>/dev/null \
    | jq -r 'if (.body.gaps | type) == "array" then (.body.gaps[0].status // "none") else "err" end' 2>/dev/null)"
  case "$st" in ""|err) log "walk-trees check: the gap store could not be read; nothing written"; return 0 ;; esac
  if [ "$n" -le "$max" ]; then
    if [ "$st" = open ]; then
      emit_gap "$(jq -cn --arg id "$id" --argjson max "$max" '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"systematic_failure",source:"substrate_detected",status:"closed",closed_reason:"clones_under_threshold",
        summary:("At most " + ($max | tostring) + " change clones remain under the walk'\''s clones directory."),classification_metadata:{filed_by:"pull-sync walk-trees check",threshold:$max}}}}}')"
      log "walk-trees check: $n clones (at most $max): closed $id"
    fi
    rm -f "$counts" "$counts.notified" 2>/dev/null
    return 0
  fi
  emit_gap "$(jq -cn --arg id "$id" --arg dir "$dir" --argjson max "$max" '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"systematic_failure",source:"substrate_detected",status:"open",
    summary:("More than " + ($max | tostring) + " change clones sit under " + $dir + ". walk_trees_reclaim removes the ones nothing will use again (landed, or unchanged with no open request). Done when at most " + ($max | tostring) + " remain."),
    classification_metadata:{filed_by:"pull-sync walk-trees check",threshold:$max}}}}}')"
  printf '%s\n' "$n" >> "$counts" 2>/dev/null
  log "walk-trees check: $n clones (more than $max): $id open"
  # Rising across the last <ticks> checks, with the gap open throughout: tell the person, once.
  if [ ! -e "$counts.notified" ] && [ "$(tail -n "$k" "$counts" 2>/dev/null | wc -l)" -ge "$k" ] \
     && tail -n "$k" "$counts" | awk 'NR > 1 && $1 <= prev { up = 1 } { prev = $1 } END { exit up }'; then
    dev_resolve "$(jq -cn --argjson n "$n" --argjson k "$k" --arg dir "$dir" '{impulse:{pointer:{type:"uiQuestion_write",id:"walk-trees-unreclaimed",kind:"notice",importance:"high",
      title:"The walk'\''s change clones keep piling up",
      body:("There are " + ($n | tostring) + " clones under " + $dir + ", more on each of the last " + ($k | tostring) + " checks, and the walk has not reclaimed them. They fill the disk if nothing removes them. Removing them by hand is yours to decide.")}}}')" --max-time 30 > /dev/null 2>&1 \
      && touch "$counts.notified" && log "walk-trees check: notice sent ($n clones, rising over $k checks)"
  fi
  return 0
}
# THE WALK'S GRADES. records counts a grade the walk writes only when it can stand (fold.ts), and drops the rest without a
# trace: for hours every grade of an answer was refused and the learning loop learned nothing, while nothing showed it.
# records now answers, on its posterior read, a running tally of the walk's grades (written and counted, answers and
# lapses apart). This compares the tally with the one it saw last tick: answer grades written since then and none counted
# opens one detector gap (it is work: records makes an open detector gap a root); the first tick an answer grade counts
# closes it. No threshold and no window: only what changed between two checks. A first check only keeps the tally; a
# tally that cannot be read writes nothing and keeps the last one.
grade_check() {
  local id="pull-sync-walk-grades-uncounted" seen="${TEST_BASELINE_DIR:-/workspace/.test-baseline}/walk-grades.tally" now st wrote counted
  command -v jq >/dev/null 2>&1 || return 0
  now="$(dev_resolve '{"impulse":{"pointer":{"type":"posterior","cells":[],"as_of_seq":9007199254740991}}}' --max-time 30 2>/dev/null \
    | jq -c '(.grades // .content.grades) | select(type == "object" and (.written.answer | type) == "number")' 2>/dev/null)"
  [ -n "$now" ] || { log "grade check: records' tally could not be read; nothing written"; return 0; }
  if ! jq -e '.written.answer | type == "number"' "$seen" >/dev/null 2>&1; then printf '%s\n' "$now" > "$seen"; return 0; fi
  wrote="$(jq -n --argjson a "$now" --slurpfile b "$seen" '$a.written.answer - $b[0].written.answer')"
  counted="$(jq -n --argjson a "$now" --slurpfile b "$seen" '$a.counted.answer - $b[0].counted.answer')"
  st="$(dev_resolve "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap\",\"id\":\"$id\",\"limit\":1}}}" --max-time 30 2>/dev/null \
    | jq -r 'if (.body.gaps | type) == "array" then (.body.gaps[0].status // "none") else "err" end' 2>/dev/null)"
  case "$st" in ""|err) log "grade check: the gap store could not be read; nothing written"; return 0 ;; esac
  if [ "$wrote" -gt 0 ] && [ "$counted" -eq 0 ]; then
    emit_gap "$(jq -cn --arg id "$id" '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"systematic_failure",source:"substrate_detected",status:"open",
      summary:"The walk writes grades of answers and records counts none of them, so selection learns nothing from them. records'\'' posterior read answers the tally of its grades with the reasons each was refused. Done when an answer grade counts.",
      classification_metadata:{filed_by:"pull-sync grade check"}}}}}')"
    log "grade check: $wrote answer grade(s) written since the last check, none counted: $id open"
  elif [ "$counted" -gt 0 ] && [ "$st" = open ]; then
    emit_gap "$(jq -cn --arg id "$id" '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"systematic_failure",source:"substrate_detected",status:"closed",closed_reason:"answer_grades_count",
      summary:"An answer grade the walk wrote counts again.",classification_metadata:{filed_by:"pull-sync grade check"}}}}}')"
    log "grade check: $counted answer grade(s) counted since the last check: closed $id"
  fi
  printf '%s\n' "$now" > "$seen"
  return 0
}
# A gap that fails to file is worse than no detector: the condition is real, the
# log line claims "(substrateGap)", and nothing is queryable afterwards. Observed
# the hub super-repo clone sat DIVERGED for hours, refusing every
# pull-sync run and freezing 25 commits out of the runtime, while the gap store
# held ZERO pull-sync-diverged rows — development-vessel resolves regularly take
# 8-9s under load, so the old --max-time 8 timed out and `|| true` erased it.
# Keep it non-fatal (a detector must never break convergence) but never silent.
emit_gap() {
  local body code
  body="$(dev_resolve "$1" --max-time 30 -w '\n%{http_code}' 2>/dev/null || printf '\n000')"
  code="${body##*$'\n'}"
  case "$code" in
    2*) ;;
    *) log "emit_gap FAILED http=${code:-000} — gap NOT filed (detector fired but nothing is queryable): $(printf '%s' "${body%$'\n'*}" | tr -d '\n' | cut -c1-200)" ;;
  esac
}
# GAPS THAT RECORD AN EVENT IN THE DEPLOYMENT, NOT A DEFECT IN A REPOSITORY'S CODE: a runtime tree pull-sync found
INFRA_GAP_TRUNCATED="runtime-source-truncated"
INFRA_GAP_DRIFT="pull-sync-drift-quarantined"
INFRA_GAP_MASK="secret-mask-probe"
INFRA_GAPS=("$INFRA_GAP_TRUNCATED" "$INFRA_GAP_DRIFT" "$INFRA_GAP_MASK")
emit_infra_gap() {
  local p="$1"
  command -v jq >/dev/null 2>&1 && p="$(printf '%s' "$1" | jq -c '.impulse.pointer.gap += {walkable: false, infra: true}' 2>/dev/null || printf '%s' "$1")"
  emit_gap "$p"
}
carry_infra_gaps() {
  local gaps out p
  command -v jq >/dev/null 2>&1 || return 0
  gaps="$(dev_resolve '{"impulse":{"pointer":{"type":"record_read","shape":"gap","stored":true}}}' --max-time 30 2>/dev/null \
    | jq -c 'if type == "array" then . elif (.content | type) == "array" then .content else error("no rows") end' 2>/dev/null)"
  [ -n "$gaps" ] || { log "infra gap mark: records unreadable; nothing written"; return 0; }
  out="$(printf '%s' "$gaps" | jq -c --argjson pre "$(printf '%s\n' "${INFRA_GAPS[@]}" | jq -R . | jq -s -c .)" '
    map(select(.shape == "gap" and .role == "detector")) | group_by(.gap_id)[] | (sort_by(.seq) | last) as $g
    | select($g.status == "open" and ($g | has("walkable") | not))
    | select(($g.gap_id | tostring) as $id | any($pre[]; . as $x | $id | startswith($x + "-")))
    | {impulse: {pointer: {type: "substrateGap_write",
        gap: (($g | del(.shape, .id, .seq, .t, .writer, .role, .input_refs, .gap_id, .meta)) + {id: $g.gap_id, walkable: false, infra: true}
          + (if $g.meta then {classification_metadata: $g.meta} else {} end))}}}' 2>&1)" \
    || { log "infra gap mark: jq failed, nothing written: $(printf '%s' "$out" | tr -d '\n' | cut -c1-200)"; return 0; }
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    emit_gap "$p"
    log "infra gap mark: $(printf '%s' "$p" | jq -r '.impulse.pointer.gap.id') is an infrastructure event: shown, not worked"
  done <<< "$out"
  return 0
}
emit_gap_checked() {
  local body code
  body="$(dev_resolve "$1" --max-time 30 -w '\n%{http_code}' 2>/dev/null || printf '\n000')"
  code="${body##*$'\n'}"
  case "$code" in
    2*) return 0 ;;
    *) log "emit_gap FAILED http=${code:-000} — gap NOT filed (detector fired but nothing is queryable): $(printf '%s' "${body%$'\n'*}" | tr -d '\n' | cut -c1-200)"; return 1 ;;
  esac
}
scrubbed_env() {
  local _se_root="$1"; shift
  local _se_nowhere="http://127.0.0.1:9" _se_cred="pull-sync-test-placeholder"
  local -a _se_services=(
    SURREALDB_URL="$_se_nowhere"
    SURREALDB_USERNAME="$_se_cred" SURREALDB_USER="$_se_cred" SURREAL_USER="$_se_cred"
    SURREALDB_PASSWORD="$_se_cred" SURREALDB_PASS="$_se_cred" SURREAL_PASS="$_se_cred"
    SURREALDB_NAMESPACE=pull-sync-test SURREALDB_NS=pull-sync-test
    SURREALDB_DATABASE=pull-sync-test SURREALDB_DB=pull-sync-test
    REDIS_URL="redis://127.0.0.1:9"
    ACTIVITY_API_ENDPOINT="$_se_nowhere" ACTIVITY_API_URL="$_se_nowhere" METABOB_ENDPOINT="$_se_nowhere"
    TUNING_PARAM_ENDPOINT="$_se_nowhere" TEST_API_URL="$_se_nowhere" SUBSTRATE_API_URL="$_se_nowhere"
    DISCOVERY_VESSEL_ENDPOINT="$_se_nowhere" DISCOVERY_ENDPOINT="$_se_nowhere"
    PRODUCER_DISCOVERY_ENDPOINT="$_se_nowhere" PEER_DISCOVERY_ENDPOINT="$_se_nowhere"
    IDENTITY_VESSEL_URL="$_se_nowhere"
    DEV_VESSEL_ENDPOINT="$_se_nowhere" DEVELOPMENT_VESSEL_ENDPOINT="$_se_nowhere" DEV_VESSEL_IMPULSES_URL="$_se_nowhere"
    DEV_VESSEL_SELF_ENDPOINT="$_se_nowhere" SELF_ENDPOINT="$_se_nowhere" SELF_RESOLVE_ENDPOINT="$_se_nowhere"
    GAP_STORE_ENDPOINT="$_se_nowhere" FEATURE_COMPOSE_ENDPOINT="$_se_nowhere"
    GOAL_HOST_VESSEL_ENDPOINT="$_se_nowhere" GOAL_HOST_ENDPOINT="$_se_nowhere"
    CONCEPT_DB_ENDPOINT="$_se_nowhere" CONCEPT_DB_URL="$_se_nowhere"
    CONCEPT_DB_CLUSTER_ENDPOINT="$_se_nowhere" CONCEPT_DB_EMBED_ENDPOINT="$_se_nowhere"
    LLM_RESOLVER_VESSEL_ENDPOINT="$_se_nowhere" LLM_TOOL_DISPATCH_ENDPOINT="$_se_nowhere"
    LLM_VESSEL_ENDPOINT="$_se_nowhere" LLM_ROUTER_API_ENDPOINT="$_se_nowhere"
    RELEVANCE_SINK_ENDPOINT="$_se_nowhere" EVENT_BUS_ENDPOINT="$_se_nowhere"
    LIGHT_DISPATCH_ENDPOINT="$_se_nowhere" LIGHT_DISPATCH_VESSEL_ENDPOINT="$_se_nowhere" LIGHT_DISPATCH_URL="$_se_nowhere"
    STATEFUL_UI_VESSEL_ENDPOINT="$_se_nowhere" HUMAN_SURFACE_ENDPOINT="$_se_nowhere"
    TRANSPORT_VESSEL_ENDPOINT="$_se_nowhere" FED_TRANSPORT_EGRESS="$_se_nowhere"
    OBSIDIAN_ENDPOINT="$_se_nowhere" OBSIDIAN_LEARN_ENDPOINT="$_se_nowhere"
    OBSIDIAN_PLUGIN_ENDPOINT="$_se_nowhere" OBSIDIAN_PROBE_ENDPOINT="$_se_nowhere"
  )
  local -a _se_state=() _se_watch=()
  local _se_n _se_p _se_t _se_rc _se_m _se_live="${PULL_SYNC_LIVE_ROOT:-/workspace}"
  while IFS=$'\t' read -r _se_n _se_p; do
    [ -n "$_se_n" ] && [ -n "$_se_p" ] || continue
    case "$_se_p" in /workspace|/workspace/|/workspace/git|/workspace/git/*) continue ;; esac
    _se_t="$_se_root/ws${_se_p#/workspace}"
    _se_state+=("$_se_n=$_se_t")
    case "${_se_p##*/}" in *.*) mkdir -p "$(dirname "$_se_t")" 2>/dev/null || true; [ -f "$_se_live${_se_p#/workspace}" ] && _se_watch+=("$_se_live${_se_p#/workspace}") ;; esac
  done < <(grep -rhoE "process\.env(\.[A-Z0-9_]+|\[[\"'][A-Z0-9_]+[\"']\])[[:space:]]*(\?\?|\|\|)[[:space:]]*[\"'\`]/workspace[^\"'\`]*" \
             --include='*.ts' --include='*.js' --exclude='*.test.ts' --exclude-dir=node_modules --exclude-dir=test --exclude-dir=tests src 2>/dev/null \
           | sed -E "s/^process\.env(\.|\[[\"'])([A-Z0-9_]+)([\"']\])?[[:space:]]*(\?\?|\|\|)[[:space:]]*[\"'\`]/\2\t/" | sort -u)
  while IFS= read -r _se_p; do [ -f "$_se_live${_se_p#/workspace}" ] && _se_watch+=("$_se_live${_se_p#/workspace}"); done < <(grep -rhoE "[\"'\`]/workspace/[A-Za-z0-9._/-]+\.(json|jsonl)[\"'\`]" \
             --include='*.ts' --exclude='*.test.ts' --exclude-dir=node_modules --exclude-dir=test --exclude-dir=tests src 2>/dev/null | tr -d "\"'\`" | /usr/bin/grep -v '^/workspace/git/' | sort -u)
  local -A _se_mt0=()
  for _se_p in "${_se_watch[@]}"; do _se_mt0["$_se_p"]="$(stat -c %y "$_se_p" 2>/dev/null)"; done
  mkdir -p "$_se_root/runtime" "$_se_root/parked-landings" "$_se_root/ws" 2>/dev/null || true
  env -i PATH="$PATH" HOME="${HOME:-/root}" NODE_ENV=test TZ=UTC "${_se_state[@]}" WORKSPACE_ROOT="$_se_root" MITOSIS_RUNTIME_DIR="$_se_root/runtime" PARKED_LANDINGS_DIR="$_se_root/parked-landings" \
    IAS_TRACE_SPOOL_DIR="$_se_root/trace-spool" SUBSTRATE_STATE_DIR="$_se_root/state" LIGHT_DISPATCH_WORKDIR="$_se_root/light-dispatch" "${_se_services[@]}" "$@"
  _se_rc=$?
  for _se_p in "${!_se_mt0[@]}"; do
    _se_m="$(stat -c %y "$_se_p" 2>/dev/null)"
    if [ "$_se_m" != "${_se_mt0[$_se_p]}" ]; then
      echo "[pull-sync] LIVE STATE MOVED during a scrubbed run: $_se_p (cwd $PWD)" >&2
      printf '{"at":"%s","path":"%s","cwd":"%s","mtime_before":"%s","mtime_after":"%s"}\n' "$(date -u +%FT%TZ)" "$_se_p" "$PWD" "${_se_mt0[$_se_p]}" "$_se_m" >> "${PULL_SYNC_LIVE_STATE_LEDGER:-/workspace/.pull-sync-live-state-moves.jsonl}" 2>/dev/null || true
    fi
  done
  return $_se_rc
}
DRIFT_QUARANTINE_DIR="${DRIFT_QUARANTINE_DIR:-/workspace/.drift-quarantine}"
DRIFT_QUARANTINE_KEEP="${DRIFT_QUARANTINE_KEEP:-3}"
drift_quarantine() {
  local v="$1" ts dest keep old n
  DQ_PATH=""; DQ_WHY=""
  ts="$(date -u +%Y%m%dT%H%M%S.%NZ)"
  dest="$DRIFT_QUARANTINE_DIR/$v-$ts"; n=0
  while [ -e "$dest" ]; do n=$((n+1)); dest="$DRIFT_QUARANTINE_DIR/$v-$ts-$n"; done
  if ! mkdir -p "$dest" 2>/dev/null; then DQ_WHY="cannot create $dest"; return 1; fi
  if ! tar -C "$RUNTIME_DIR" --exclude=node_modules -cf - "$v" 2>/dev/null | tar -C "$dest" -xf - 2>/dev/null; then DQ_WHY="copying $RUNTIME_DIR/$v into $dest failed"; rm -rf "$dest"; return 1; fi
  if ! diff -rq -x node_modules "$RUNTIME_DIR/$v" "$dest/$v" >/dev/null 2>&1; then DQ_WHY="the copy at $dest does not match $RUNTIME_DIR/$v"; rm -rf "$dest"; return 1; fi
  DQ_PATH="$dest/$v"
  keep="$DRIFT_QUARANTINE_KEEP"; case "$keep" in ''|*[!0-9]*) keep=3 ;; esac
  [ "$keep" -ge 1 ] || keep=1
  ls -1d "$DRIFT_QUARANTINE_DIR/$v"-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9].[0-9]*Z* 2>/dev/null | LC_ALL=C sort | head -n "-$keep" | while IFS= read -r old; do rm -rf "$old"; done
  return 0
}
COV_STATE=unloaded; COV_FROM=""; COV_SKIPPED=0; COV_WHY=""; COV_REFUSED_LOGGED=0
declare -A COV_LVL=() COV_BLOB=() COV_EXEMPT=()
cov_ready() {
  local m="$1/gate/coverage.json" rows s l b
  if [ "$COV_FROM" != "$m" ]; then
    COV_LVL=(); COV_BLOB=(); COV_EXEMPT=(); COV_STATE=invalid; COV_FROM="$m"
    if rows="$(jq -er '.paths | if type == "object" and length > 0 then to_entries[] | [.value.src, .value.level, (.value.src_blob // "")] | @tsv else error("no paths") end' "$m" 2>/dev/null)" && [ -n "$rows" ]; then
      while IFS=$'\t' read -r s l b; do [ -n "$s" ] && { COV_LVL[$s]="$l"; COV_BLOB[$s]="$b"; }; done <<< "$rows"
      COV_STATE=ok
      local exp; exp="$(jq -r '.converges_today_exempt.expires // empty' "$m" 2>/dev/null)"
      if [ -n "$exp" ]; then
        if [[ "$exp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && ! [[ "$(date -u +%F)" > "$exp" ]]; then
          while IFS= read -r s; do [ -n "$s" ] && COV_EXEMPT[$s]=1; done < <(jq -r '.paths as $p | (.converges_today_exempt.paths // [])[] | ($p[.].src // empty)' "$m" 2>/dev/null)
          log "coverage: converges_today_exempt is in force through $exp: its ${#COV_EXEMPT[@]} path(s) converge without a behaviour proof until then"
        else log "coverage: converges_today_exempt expired ($exp): its paths stay as baked until a fixture covers them"; fi
      fi
    fi
  fi
  [ "$COV_STATE" = ok ] && return 0
  if [ "$COV_REFUSED_LOGGED" = 0 ]; then
    COV_REFUSED_LOGGED=1
    log "coverage: !!! REFUSED: $m is missing, unreadable or has no paths; NO glue path is installed this tick (vessel code still converges)"
    emit_gap "$(jq -n -c --arg m "$m" \
      --arg s "pull-sync refused every glue install (units, tooling, active-scripts) because the coverage map $m is missing, unreadable or has no paths. Installs are gated on it (in-place-image-convergence 1.3), so nothing is installed until a readable map is staged; vessel code convergence is unaffected." \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:"pull-sync-coverage-map-unreadable",category:"service_failure",source:"substrate_detected",summary:$s,classification_metadata:{map:$m},status:"open"}}}}' 2>/dev/null)"
  fi
  return 1
}
cov_allows() {
  local s="$1" f="$2" b
  [ "$COV_STATE" = ok ] || { COV_WHY="coverage map not loaded"; return 1; }
  [ -n "${COV_EXEMPT[$s]:-}" ] && return 0
  [ "${COV_LVL[$s]:-}" = behaviour ] || { COV_WHY="level ${COV_LVL[$s]:-unmapped}"; return 1; }
  b="$(git hash-object "$f" 2>/dev/null)"
  if [ -z "$b" ] || [ "$b" != "${COV_BLOB[$s]:-}" ]; then COV_WHY="its behaviour proof is for blob ${COV_BLOB[$s]:0:12}, the staged file is ${b:0:12}; re-earn it with image-coverage-map.check.sh"; return 1; fi
  return 0
}
cov_skip() { COV_SKIPPED=$((COV_SKIPPED + 1)); log "coverage: NOT converged $1 ($COV_WHY): it stays as baked"; }
# INSTALL ONLY WHAT IS COMMITTED.
UNIT_DIR="${PULLSYNC_UNIT_DIR:-/usr/lib/systemd/system}"
BIN_DIR="${PULLSYNC_BIN_DIR:-/usr/local/bin}"
SHARE_DIR="${PULLSYNC_SHARE_DIR:-/usr/local/share/substrate}"
PULLSYNC_GLUE_STAGE=""
PULLSYNC_GLUE_KEY=""
PULLSYNC_GLUE_KEY_DIR=""
PULLSYNC_GLUE_STAGES=""
pullsync_glue_cleanup() { for _d in $PULLSYNC_GLUE_STAGES; do rm -rf "$_d"; done; PULLSYNC_GLUE_STAGES=""; }
Q_HELD=""; Q_BOUND=""; Q_CARRY=""
Q_PENDING_PORT=""
quiesce_release() {
  if [ -n "${Q_HELD:-}" ] && [ "${Q_CARRY:-}" != "$Q_HELD" ]; then rm -f "$Q_HELD" "$MARKER_DIR/${Q_HELD##*/}.quiesce-carry" 2>/dev/null; fi
  Q_HELD=""; Q_BOUND=""; Q_CARRY=""; Q_PENDING_PORT=""; return 0
}
quiesce_mark() {
  local _qm_exp
  if [ "${2:-}" = carry ]; then _qm_exp=$(( $(date +%s) + 1200 ))
  else _qm_exp=$(( ${PULLSYNC_T0:-$(date +%s)} + ${UNIT_TIMEOUT_S:-3600} )); fi
  printf '{"written_by":"pull-sync","pid":%s,"hold":"%s","expires_at":"%s"}\n' "$$" "${2:-tick}" "$(date -u -d "@$_qm_exp" +%Y-%m-%dT%H:%M:%SZ)" > "$1" 2>/dev/null || true
}
release_carried_hold() {
  _rc_f="$MARKER_DIR/$1.quiesce-carry"
  [ -s "$_rc_f" ] || return 0
  log "$1: releasing a carried quiesce hold — $2; admission reopened, the restart stays owed"
  rm -f "$(cat "$_rc_f" 2>/dev/null)" "$_rc_f" 2>/dev/null || true
}
CARRY_PASS_V=""; CARRY_HANDLED=""; PASS_LAST_LOG=""
carry_pass_end() {
  if [ -n "${CARRY_PASS_V:-}" ]; then
    _cp_said="${PASS_LAST_LOG:-}"; _cp_said="${_cp_said#"$CARRY_PASS_V: "}"
    [ -n "$_cp_said" ] && _cp_said="last word: $_cp_said" || _cp_said="it logged no reason"
    release_carried_hold "$CARRY_PASS_V" "its pass left the vessel loop before the owed path ($_cp_said)"
  fi
  CARRY_PASS_V=""; return 0
}
carry_pass_begin() {
  carry_pass_end
  CARRY_PASS_V="$(basename "$1")"; PASS_LAST_LOG=""
}
carry_sweep() {
  for _cs_f in "$MARKER_DIR"/*.quiesce-carry; do
    [ -s "$_cs_f" ] || continue
    _cs_v="$(basename "$_cs_f" .quiesce-carry)"
    case " ${CARRY_HANDLED:-} " in *" $_cs_v "*) continue ;; esac
    release_carried_hold "$_cs_v" "the vessel loop did not reach its owed path this tick (the run halted before it, or it has no clone)"
  done
  return 0
}
owed_hold_bound() {
  OH_LOSSY=""
  tuning_param pull_sync.owed_restart_max_hold_seconds 2700; _oh_max="$TP_VALUE"
  _oh_since="$(cat "$MARKER_DIR/$1.restart-owed-since" 2>/dev/null || true)"; case "$_oh_since" in ''|*[!0-9]*) return 1 ;; esac
  _oh_held=$(( $(date +%s) - _oh_since ))
  [ "$_oh_held" -ge "$_oh_max" ] 2>/dev/null || return 1
  RA_DEFER=0; OH_LOSSY=1
  RA_WHY="owed for ${_oh_held}s, past pull_sync.owed_restart_max_hold_seconds (${_oh_max}s), though still progressing (${RA_WHY})"
  log "$1: LOSSY owed restart — restarting into ${RA_INFLIGHT:-?} in-flight request(s) still progressing (last stage transition ${RA_PROGRESS:-?}ms ago) after holding the restart ${_oh_held}s (max hold ${_oh_max}s); attempt ${RA_PROGRESS_ID:-unknown} IS lost"
  printf '{"at":"%s","actor":"pull-sync","action":"forced_owed_restart_lossy","vessel":"%s","in_flight":%s,"held_s":%s,"max_hold_s":%s,"last_progress_ms":%s,"attempt":"%s"}\n' \
    "$(date -Iseconds)" "$1" "${RA_INFLIGHT:-0}" "$_oh_held" "$_oh_max" "${RA_PROGRESS:-null}" "${RA_PROGRESS_ID:-unknown}" >> "$DEFERRAL_LOG" 2>/dev/null || true
  return 0
}
trap 'pullsync_glue_cleanup; carry_pass_end; quiesce_release; restart_window_close' EXIT
restart_window_close
live_state_moves_report() {
  local _lm_l="${PULL_SYNC_LIVE_STATE_LEDGER:-/workspace/.pull-sync-live-state-moves.jsonl}" _lm_of="$MARKER_DIR/live-state-moves.offset" _lm_off _lm_size _lm_g _lm_p _lm_d _lm_n _lm_id _lm_s
  [ -s "$_lm_l" ] || return 0
  command -v jq >/dev/null 2>&1 || { log "live-state watch: jq missing, $_lm_l not reported"; return 0; }
  _lm_off="$(cat "$_lm_of" 2>/dev/null || echo 0)"; case "$_lm_off" in ''|*[!0-9]*) _lm_off=0 ;; esac
  _lm_size="$(stat -c %s "$_lm_l" 2>/dev/null || echo 0)"; [ "$_lm_size" -lt "$_lm_off" ] && _lm_off=0
  [ "$_lm_size" -gt "$_lm_off" ] || return 0
  while IFS= read -r _lm_g; do
    [ -n "$_lm_g" ] || continue
    _lm_p="$(printf '%s' "$_lm_g" | jq -r .path)"; _lm_d="$(printf '%s' "$_lm_g" | jq -r .day)"; _lm_n="$(printf '%s' "$_lm_g" | jq -r .count)"
    _lm_id="a-live-state-file-moved-during-a-scrubbed-suite-run-$(printf '%s' "${_lm_p#/workspace/}" | tr -c 'A-Za-z0-9' '-' | cut -c1-60)-${_lm_d//-/}"
    _lm_s="A live state file, $_lm_p, changed while a scrubbed suite run was in progress ($_lm_n time(s) on $_lm_d; run directories: $(printf '%s' "$_lm_g" | jq -r '.cwds | join(", ")')). scrubbed_env redirects every env-named /workspace default of the code under test, so a move means either a hard-coded path that cannot be redirected, a name outside the redirected set (the /workspace/git/* exception), or the live vessel's own write in the same window. Find which before trusting the table's counts."
    emit_gap "$(jq -n -c --arg id "$_lm_id" --arg s "$_lm_s" --arg at "$(printf '%s' "$_lm_g" | jq -r .first)" --argjson w "$_lm_g" '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"verification",source:"substrate_detected",status:"open",detected_at:$at,summary:$s,classification_metadata:{live_state_watch:$w}}}}}')"
    log "live-state watch: $_lm_p moved $_lm_n time(s) on $_lm_d during scrubbed runs; gap $_lm_id filed"
  done < <(tail -c +"$((_lm_off + 1))" "$_lm_l" | jq -s -c 'map(select(type == "object" and (.path | type) == "string")) | group_by([.path, (.at[0:10])]) | map({path: .[0].path, day: (.[0].at[0:10]), count: length, cwds: ([.[].cwd] | unique | .[0:5]), first: .[0].at, last: .[-1].at}) | .[]' 2>/dev/null)
  echo "$_lm_size" > "$_lm_of" 2>/dev/null || true
}
glue_divergence_gap() {
  local id summary
  id="pull-sync-uncommitted-glue-$(printf '%s' "$2" | tr -c 'A-Za-z0-9' '-' | cut -c1-80)"
  summary="pull-sync found $2 $3 in the super-repo clone $1 and installed the committed copy instead. A working-tree change under scripts/substrate is not a landing: on 10-01 an uncommitted edit there (written by a goal walk's fs_edit) was installed to /usr/local/bin and broke the node's deploys. Find the writer (git -C $1 diff -- $2), revert or land it through review, and ask which tool wrote into the live clone."
  if command -v jq >/dev/null 2>&1; then
    emit_gap "$(jq -n -c --arg id "$id" --arg s "$summary" '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"source_divergence",source:"substrate_detected",summary:$s,status:"open"}}}}')"
  else log "glue: jq missing — divergence gap $id NOT filed"; fi
}
gate_overlay() {
  local d="$1" sha="$2" rel g n=0 hit globs=()
  mapfile -t globs < <(jq -r '.gate_paths[]?' "$PULLSYNC_ACCEPTED_DIR/MANIFEST.json" 2>/dev/null)
  [ "${#globs[@]}" -gt 0 ] || { log "gate: !!! the accepted MANIFEST names no gate_paths"; return 1; }
  while IFS= read -r rel; do
    hit=1
    for g in "${globs[@]}"; do
      if [[ "$g" == '!'* ]]; then [[ "$rel" == ${g#!} ]] && { hit=1; break; }; else [[ "$rel" == $g ]] && hit=0; fi
    done
    [ "$hit" = 0 ] || continue
    if [ -e "$PULLSYNC_ACCEPTED_DIR/$rel" ] || [ -L "$PULLSYNC_ACCEPTED_DIR/$rel" ]; then
      if [ -L "$PULLSYNC_ACCEPTED_DIR/$rel" ] || [ -L "$d/$rel" ]; then
        [ "$(readlink "$PULLSYNC_ACCEPTED_DIR/$rel" 2>/dev/null)" = "$(readlink "$d/$rel" 2>/dev/null)" ] && continue
      else cmp -s "$PULLSYNC_ACCEPTED_DIR/$rel" "$d/$rel" && continue; fi
      rm -f "$d/$rel"; cp -P -p "$PULLSYNC_ACCEPTED_DIR/$rel" "$d/$rel" || return 1; n=$((n+1))
    else rm -f "$d/$rel" || return 1; n=$((n+1)); fi
  done < <(cd "$d" && find scripts ! -type d 2>/dev/null)
  while IFS= read -r rel; do
    [ -e "$d/$rel" ] || [ -L "$d/$rel" ] && continue
    mkdir -p "$d/$(dirname "$rel")" && cp -P -p "$PULLSYNC_ACCEPTED_DIR/$rel" "$d/$rel" || return 1; n=$((n+1))
  done < <(cd "$PULLSYNC_ACCEPTED_DIR" && find scripts ! -type d 2>/dev/null)
  [ "$n" -gt 0 ] && log "gate: $n gate path(s) in ${sha:0:10} differ from the accepted gate — installing the ACCEPTED copies; the candidate is judged by shadow evaluation"
  return 0
}
GATE_PUBLIC_DIR="${PULLSYNC_GATE_PUBLIC_DIR:-/workspace/.gate-public}"
publish_gate_public() {
  local d="$GATE_PUBLIC_DIR" g="${PULLSYNC_GATE_DIR:-/workspace/.gate}" gated=false src=none acc="" facts="" f h want have
  for f in accepted.sha accepted history ledger.jsonl bootstrapped; do [ -e "$g/$f" ] && gated=true; done
  mkdir -p "$d" 2>/dev/null && chmod 0755 "$d" 2>/dev/null || { log "gate-public: !!! cannot create $d — no marker this tick"; return 0; }
  if [ "$gated" = true ]; then
    acc="$(tr -d '[:space:]' 2>/dev/null < "$g/accepted.sha")"
    case "$acc" in *[!0-9a-f]*|'') acc="" ;; esac
    [ "${#acc}" = 40 ] || acc=""
    if [ -n "$acc" ] && [ -s "$g/accepted/scripts/substrate/self-facts.json" ] && jq -e . "$g/accepted/scripts/substrate/self-facts.json" >/dev/null 2>&1; then
      src=accepted; facts="$(cat "$g/accepted/scripts/substrate/self-facts.json")"
    else acc=""; fi
  else
    facts="$(git -C "${SUPER_DIR:-/workspace/git/super-repo}" show HEAD:scripts/substrate/self-facts.json 2>/dev/null)"
    if [ -n "$facts" ] && printf '%s' "$facts" | jq -e . >/dev/null 2>&1; then src=clone; else src=none; facts=""; fi
  fi
  h=""; [ -n "$facts" ] && h="$(printf '%s\n' "$facts" | sha256sum | cut -d' ' -f1)"
  want="$(jq -nc --argjson gated "$gated" --arg src "$src" --arg acc "$acc" --arg h "$h" \
    '{schema:1, gated:$gated, source:$src, accepted_sha:(if $acc=="" then null else $acc end), self_facts_sha256:(if $h=="" then null else $h end)}')"
  have="$(jq -c '{schema, gated, source, accepted_sha, self_facts_sha256}' "$d/source.json" 2>/dev/null)"
  if [ "$want" = "$have" ] && { [ -z "$h" ] || [ "$(sha256sum < "$d/self-facts.json" 2>/dev/null | cut -d' ' -f1)" = "$h" ]; }; then return 0; fi
  rm -f "$d/source.json"
  if [ -n "$facts" ]; then
    printf '%s\n' "$facts" > "$d/self-facts.json.tmp" && mv -f "$d/self-facts.json.tmp" "$d/self-facts.json" \
      || { log "gate-public: !!! could not write self-facts.json — marker withheld (a reader fails closed)"; return 0; }
  else rm -f "$d/self-facts.json"; fi
  jq -c --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '. + {writer:"pull-sync", written_at:$at}' <<<"$want" > "$d/source.json.tmp" && mv -f "$d/source.json.tmp" "$d/source.json" \
    && log "gate-public: published self-facts (gated=$gated source=$src${acc:+ accepted=${acc:0:12}})" || log "gate-public: !!! could not write source.json — a reader fails closed"
}
RUN_DIR="${PULLSYNC_RUN_DIR:-/workspace/active-scripts}"
reseed_run_dir_on_promote() {
  [ -n "$PULLSYNC_ACCEPTED_DIR" ] || return 0
  local r="$RUN_DIR" src="$PULLSYNC_ACCEPTED_DIR/scripts/substrate" acc have x
  acc="$(tr -d '[:space:]' 2>/dev/null < "${PULLSYNC_GATE_DIR:-/workspace/.gate}/accepted.sha")"
  case "$acc" in *[!0-9a-f]*|'') return 0 ;; esac; [ "${#acc}" = 40 ] || return 0
  have="$(cat "$r/.accepted.sha" 2>/dev/null)"; [ "$have" = "$acc" ] && return 0
  ls "$src"/*.ts >/dev/null 2>&1 || { log "run-dir: !!! accepted/ has no scripts/substrate/*.ts — run dir left as is"; return 0; }
  mkdir -p "$r" && cp -f "$src"/*.ts "$r"/ 2>/dev/null || { log "run-dir: !!! could not reseed $r from accepted ${acc:0:12}"; return 0; }
  for x in memory-budget-check.sh vessels.inventory.json; do [ -f "$src/$x" ] && cp -f "$src/$x" "$r/" 2>/dev/null; done
  [ -d "$src/units" ] && rm -rf "$r/units.new" && cp -r "$src/units" "$r/units.new" && rm -rf "$r/units" && mv "$r/units.new" "$r/units"
  echo "$acc" > "$r/.accepted.sha.tmp" && mv -f "$r/.accepted.sha.tmp" "$r/.accepted.sha"
  log "run-dir: reseeded from the accepted gate ${acc:0:12} (was ${have:0:12})"
}
gate_candidate() {
  local out line cs="$PULLSYNC_ACCEPTED_DIR/scripts/substrate/gate/candidate.sh"
  [ -f "$cs" ] || { log "gate: !!! no classifier in the accepted gate — gate candidates are NOT evaluated (and never installed)"; return 0; }
  local srow; srow="$(jq -r '.soak_ticks.row // "gate.soak_ticks"' "$PULLSYNC_ACCEPTED_DIR/scripts/substrate/gate/gate-policy.json" 2>/dev/null)"
  tuning_param "${srow:-gate.soak_ticks}" 0
  out="$(bash "$cs" --gate-dir "$PULLSYNC_GATE_DIR" --super "$SUPER_DIR" --candidate "$1" \
           --soak-row "${TP_VALUE:-}" --soak-row-why "${TP_WHY:-}" 2>&1)"
  while IFS= read -r line; do
    case "$line" in
      'GAP '*) emit_gap "${line#GAP }" ;;
      '') ;;
      *) log "gate: $line" ;;
    esac
  done <<< "$out"
}
stage_committed_glue() {
  local super="$1" ref sha unpushed dir dirty line path what
  PULLSYNC_GLUE_STAGE=""
  if ! git -C "$super" rev-parse --git-dir >/dev/null 2>&1; then log "glue: !!! $super is not a git checkout — installing NOTHING from it (only committed content is ever installed)"; return 1; fi
  ref=HEAD
  if git -C "$super" rev-parse -q --verify "origin/$BRANCH" >/dev/null 2>&1; then
    unpushed="$(git -C "$super" rev-list "origin/$BRANCH..HEAD" -- scripts/substrate 2>/dev/null | head -3 | tr '\n' ' ')"
    if [ -n "$unpushed" ]; then
      ref="origin/$BRANCH"
      log "glue: !!! DIVERGENCE — HEAD of $super carries local commit(s) touching scripts/substrate that origin/$BRANCH lacks (${unpushed% }); installing origin/$BRANCH's copy"
      glue_divergence_gap "$super" "scripts/substrate" "changed by local commit(s) not on origin/$BRANCH (${unpushed% })"
    fi
  fi
  sha="$(git -C "$super" rev-parse -q --verify "$ref^{commit}" 2>/dev/null)" || sha=""
  if [ -z "$sha" ]; then log "glue: !!! cannot resolve $ref in $super — installing NOTHING this tick"; return 1; fi
  if [ "$PULLSYNC_GLUE_KEY" = "$super@$sha" ] && [ -d "$PULLSYNC_GLUE_KEY_DIR" ]; then PULLSYNC_GLUE_STAGE="$PULLSYNC_GLUE_KEY_DIR"; return 0; fi
  dir="$(mktemp -d "${TMPDIR:-/tmp}/pull-sync-glue.XXXXXX")" || { log "glue: !!! mktemp failed — installing NOTHING this tick"; return 1; }
  PULLSYNC_GLUE_STAGES="$PULLSYNC_GLUE_STAGES $dir"
  if ! git -C "$super" archive "$sha" -- scripts/substrate 2>/dev/null | tar -x -C "$dir" 2>/dev/null || [ ! -d "$dir/scripts/substrate" ]; then
    log "glue: !!! could not stage the committed scripts/substrate from $ref (${sha:0:10}) — installing NOTHING this tick"
    return 1
  fi
  dirty="$(git -C "$super" diff --name-only "$sha" -- scripts/substrate 2>/dev/null; git -C "$super" ls-files --others --exclude-standard -- scripts/substrate 2>/dev/null)"
  if [ -n "$dirty" ]; then
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      if ! git -C "$super" ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then what="present but untracked"
      elif ! git -C "$super" diff --quiet HEAD -- "$path" 2>/dev/null; then what="modified in the working tree (uncommitted)"
      else what="changed by a local commit not on origin/$BRANCH"; fi
      log "glue: !!! DIVERGENCE — $path is $what in $super; NOT installed (the committed copy from ${sha:0:10} is)"
      glue_divergence_gap "$super" "$path" "$what"
    done <<< "$dirty"
  fi
  if [ -n "${PULLSYNC_ACCEPTED_DIR:-}" ] && ! gate_overlay "$dir" "$sha"; then log "glue: !!! could not overlay the accepted gate paths — installing NOTHING this tick"; return 1; fi
  PULLSYNC_GLUE_KEY="$super@$sha"
  PULLSYNC_GLUE_KEY_DIR="$dir"
  PULLSYNC_GLUE_STAGE="$dir"
  return 0
}
if [ "${SUBSTRATE_UPDATE_CHANNEL:-canary}" = hold ]; then
  _h_img_rev="$(head -n1 /etc/substrate/image-revision 2>/dev/null || true)"
  _h_super="$(cat "$LAST_GOOD_DIR/super-repo" 2>/dev/null || true)"; _h_super="${_h_super:-$_h_img_rev}"
  _h_vessels="{}"
  for _h_d in "$RUNTIME_DIR"/*/; do
    [ -d "$_h_d" ] || continue
    _h_v="$(basename "$_h_d")"
    case "$_h_v" in *-mitosis-*|packages) continue ;; esac
    _h_sha="$(cat "$LAST_GOOD_DIR/$_h_v" 2>/dev/null || true)"
    [ -n "$_h_sha" ] || _h_sha="$(awk -F= -v V="$_h_v" '$1 == V {print $2}' "$SHARE_DIR/vessel-revisions" 2>/dev/null | head -n1)"
    _h_vessels="$(jq -c --arg v "$_h_v" --arg s "$_h_sha" '. + {($v): (if $s == "" then null else $s end)}' <<<"$_h_vessels")"
  done
  if jq -n --arg sha "$_h_super" --argjson vessels "$_h_vessels" --arg at "$(date -Iseconds)" '{channel:"hold", ref:null, sha:(if $sha == "" then null else $sha end), vessels:$vessels, at:$at, ref_missing:false}' \
       > "$MARKER_DIR/channel.json.new" 2>/dev/null && mv -f "$MARKER_DIR/channel.json.new" "$MARKER_DIR/channel.json" 2>/dev/null; then
    log "update channel hold: converging nothing (vessels, super-repo glue, units and pull-sync itself stay as they run; super-repo ${_h_super:0:10}); recorded $MARKER_DIR/channel.json"
  else
    rm -f "$MARKER_DIR/channel.json.new" 2>/dev/null || true
    log "update channel hold: converging nothing; FAILED to write $MARKER_DIR/channel.json, so substrate-status will not confirm the hold"
    exit 1
  fi
  exit 0
fi
MITOSIS_DEFER_COUNT_FILE=/workspace/pull-sync-mitosis-defers
MITOSIS_MAX_CONSECUTIVE_DEFERS="${MITOSIS_MAX_CONSECUTIVE_DEFERS:-4}"
if [ "${PULLSYNC_REEXECED:-}" != 1 ] && [ -f "$MITOSIS_LOCK" ] && [ -n "$(find "$MITOSIS_LOCK" -mmin "-$MITOSIS_LOCK_TTL_MIN" 2>/dev/null)" ]; then
  _defers="$(cat "$MITOSIS_DEFER_COUNT_FILE" 2>/dev/null || echo 0)"
  case "$_defers" in ''|*[!0-9]*) _defers=0 ;; esac
  _defers=$((_defers + 1))
  echo "$_defers" > "$MITOSIS_DEFER_COUNT_FILE" 2>/dev/null || true
  if [ "$_defers" -le "$MITOSIS_MAX_CONSECUTIVE_DEFERS" ]; then
    log "mitosis cutover in flight ($MITOSIS_LOCK fresh) — skipping this run ($_defers/$MITOSIS_MAX_CONSECUTIVE_DEFERS)"
    echo "{\"at\":\"$(date -Iseconds)\",\"actor\":\"pull-sync\",\"action\":\"deferred_mitosis\",\"consecutive\":$_defers}" >> "$DEFERRAL_LOG" 2>/dev/null || true
    exit 0
  fi
  log "STARVATION BREAK: mitosis marker has deferred $_defers consecutive runs (> $MITOSIS_MAX_CONSECUTIVE_DEFERS) — converging anyway; the change-window lease still guards a genuine mid-swap"
  echo "{\"at\":\"$(date -Iseconds)\",\"actor\":\"pull-sync\",\"action\":\"starvation_break_mitosis\",\"consecutive\":$_defers}" >> "$DEFERRAL_LOG" 2>/dev/null || true
fi
rm -f "$MITOSIS_DEFER_COUNT_FILE" 2>/dev/null || true
CW_HELD="$(dev_resolve '{"impulse":{"type":"maintenanceLease","name":"change_window"}}' --max-time 5 2>/dev/null \
  | grep -o '"held":true' || true)"
if [ -n "$CW_HELD" ]; then
  log "change_window lease held — deferring this run"
  echo "{\"at\":\"$(date -Iseconds)\",\"actor\":\"pull-sync\",\"action\":\"deferred_change_window\"}" >> "$DEFERRAL_LOG" 2>/dev/null || true
  exit 0
fi
SUPER_DIR="${SUPER_REPO_DIR:-/workspace/git/super-repo}"
if [ "${PULLSYNC_REEXECED:-}" = 1 ] && [ -n "${PULLSYNC_SUPER_FETCH_OK:-}" ]; then
  SUPER_FETCH_OK="$PULLSYNC_SUPER_FETCH_OK"
else
  SUPER_FETCH_OK=0
  if [ -d "$SUPER_DIR/.git" ]; then
    if git -C "$SUPER_DIR" fetch -q origin "$BRANCH" 2>/dev/null; then
      SUPER_FETCH_OK=1
    else
      log "super-repo: FETCH FAILED — glue layer NOT converged this tick (scripts, federation wrapper, and pull-sync's own self-update all skipped); the clone stays at $(git -C "$SUPER_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    fi
  fi
fi
if [ "${PULLSYNC_REEXECED:-}" != 1 ] && [ "$SUPER_FETCH_OK" = 1 ]; then
  _se_head="$(git -C "$SUPER_DIR" rev-parse HEAD 2>/dev/null || true)"
  _se_remote="$(git -C "$SUPER_DIR" rev-parse "origin/$BRANCH" 2>/dev/null || true)"
  if [ -n "$_se_head" ] && [ -n "$_se_remote" ] && [ "$_se_head" != "$_se_remote" ] && git -C "$SUPER_DIR" merge-base --is-ancestor HEAD "origin/$BRANCH" 2>/dev/null; then
    git -C "$SUPER_DIR" checkout -q "$BRANCH" 2>/dev/null || true
    _se_err="$(git -C "$SUPER_DIR" pull -q --ff-only --no-rebase origin "$BRANCH" 2>&1)" \
      || log "super-repo: early ff-only pull FAILED — this tick's self-update reads $(git -C "$SUPER_DIR" rev-parse --short HEAD 2>/dev/null); git said: $(printf '%s' "$_se_err" | tr '\n' ' ' | cut -c1-300)"
  fi
  _se_self="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)"
  if [ -n "$_se_self" ] && [ -r "$_se_self" ] && stage_committed_glue "$SUPER_DIR"; then
    _se_src="$PULLSYNC_GLUE_STAGE/scripts/substrate"
    cov_ready "$_se_src" || _se_src=""
    _se_lib_from="$_se_src/lib/gap-tracked-red.sh"; _se_lib_to="$SHARE_DIR/lib/gap-tracked-red.sh"
    if [ -n "$_se_src" ] && [ -z "$PULLSYNC_ACCEPTED_DIR" ] && [ -f "$_se_lib_from" ] && ! cmp -s "$_se_lib_from" "$_se_lib_to" 2>/dev/null \
       && { cov_allows scripts/substrate/lib/gap-tracked-red.sh "$_se_lib_from" || { cov_skip scripts/substrate/lib/gap-tracked-red.sh; false; }; }; then
      if bash -n "$_se_lib_from" 2>/dev/null && mkdir -p "$SHARE_DIR/lib" 2>/dev/null && install -m 0644 "$_se_lib_from" "$_se_lib_to.new" 2>/dev/null && mv -f "$_se_lib_to.new" "$_se_lib_to" 2>/dev/null; then
        log "self: converged $_se_lib_to (the shared tracked-red predicate)"
      else log "self: !!! could not converge $_se_lib_to — the installed copy, if any, stays in use (none = no failing test is exempted)"; fi
    fi
    if [ -n "$PULLSYNC_ACCEPTED_DIR" ]; then
      for _se_pair in "mirror-to-live.sh:mirror-to-live" "self-recovery-tick.sh:self-recovery-tick"; do
        _se_from="$_se_src/${_se_pair%%:*}"; _se_to="$BIN_DIR/${_se_pair#*:}"
        [ -f "$_se_from" ] && [ -e "$_se_to" ] || continue
        cmp -s "$_se_from" "$_se_to" && continue
        cov_allows "scripts/substrate/${_se_pair%%:*}" "$_se_from" || { cov_skip "scripts/substrate/${_se_pair%%:*}"; continue; }
        install -m 0755 "$_se_from" "$_se_to.new" 2>/dev/null && mv -f "$_se_to.new" "$_se_to" 2>/dev/null && log "self: converged $(basename "$_se_to")"
      done
      gate_candidate "${PULLSYNC_GLUE_KEY##*@}"
    elif [ -n "$_se_src" ] && [ -f "$_se_src/substrate-pull-sync.sh" ] && ! cmp -s "$_se_src/substrate-pull-sync.sh" "$_se_self" \
         && { cov_allows scripts/substrate/substrate-pull-sync.sh "$_se_src/substrate-pull-sync.sh" || { cov_skip scripts/substrate/substrate-pull-sync.sh; false; }; }; then
      if ! _se_syn="$(bash -n "$_se_src/substrate-pull-sync.sh" 2>&1)"; then
        log "self: !!! the committed substrate-pull-sync.sh does not parse — NOT installed; this tick finishes on the running code: $(printf '%s' "$_se_syn" | tr '\n' ' ' | cut -c1-300)"
        emit_gap "$(jq -n -c --arg s "pull-sync refused to install the committed scripts/substrate/substrate-pull-sync.sh because bash -n rejects it: $(printf '%s' "$_se_syn" | tr '\n' ' ' | cut -c1-300). The node keeps converging on its installed copy until a parsing commit lands." \
          '{impulse:{pointer:{type:"substrateGap_write",gap:{id:"pull-sync-self-update-unparseable",category:"service_failure",source:"substrate_detected",summary:$s,status:"open"}}}}' 2>/dev/null)"
      else
        for _se_pair in "mirror-to-live.sh:mirror-to-live" "self-recovery-tick.sh:self-recovery-tick"; do
          _se_from="$_se_src/${_se_pair%%:*}"; _se_to="$BIN_DIR/${_se_pair#*:}"
          [ -f "$_se_from" ] && [ -e "$_se_to" ] || continue
          cmp -s "$_se_from" "$_se_to" && continue
          cov_allows "scripts/substrate/${_se_pair%%:*}" "$_se_from" || { cov_skip "scripts/substrate/${_se_pair%%:*}"; continue; }
          install -m 0755 "$_se_from" "$_se_to.new" 2>/dev/null && mv -f "$_se_to.new" "$_se_to" 2>/dev/null && log "self: converged $(basename "$_se_to")"
        done
        if install -m 0755 "$_se_src/substrate-pull-sync.sh" "$BIN_DIR/.substrate-pull-sync.new" 2>/dev/null && mv -f "$BIN_DIR/.substrate-pull-sync.new" "$BIN_DIR/substrate-pull-sync" 2>/dev/null; then
          log "self: the committed substrate-pull-sync differs from the running one — installed it; re-executing this tick on it (once)"
          pullsync_glue_cleanup
          shopt -s execfail
          exec env PULLSYNC_REEXECED=1 PULLSYNC_T0="$PULLSYNC_T0" PULLSYNC_SUPER_FETCH_OK="$SUPER_FETCH_OK" bash "$BIN_DIR/substrate-pull-sync" ${PULLSYNC_ARGS[@]+"${PULLSYNC_ARGS[@]}"}
          log "self: !!! exec of the new substrate-pull-sync FAILED — this tick finishes on the running code"
        else log "self: !!! could not install the committed substrate-pull-sync to $BIN_DIR — this tick finishes on the running code"; fi
      fi
    fi
  fi
elif [ "${PULLSYNC_REEXECED:-}" = 1 ]; then
  _se_self="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)"
  if [ -n "$_se_self" ] && stage_committed_glue "$SUPER_DIR" \
     && [ -f "$PULLSYNC_GLUE_STAGE/scripts/substrate/substrate-pull-sync.sh" ] && ! cmp -s "$PULLSYNC_GLUE_STAGE/scripts/substrate/substrate-pull-sync.sh" "$_se_self"; then
    log "self: still not the committed substrate-pull-sync after one re-exec — NOT re-executing again this tick (no loop); the next tick retries"
  fi
fi
publish_gate_public
reseed_run_dir_on_promote
GTR_MISSING_FIRST="$MARKER_DIR/gap-tracked-red-lib-missing.first_seen"
GTR_MISSING_TICKS="$MARKER_DIR/gap-tracked-red-lib-missing.ticks"
GTR_NODE="$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null)"; GTR_NODE="${GTR_NODE:-${HOSTNAME:-unknown}}"
GTR_MISSING_ID="pull-sync-gap-tracked-red-lib-missing-$(printf '%s' "$GTR_NODE" | tr -c 'A-Za-z0-9._-' '-')"
if ! gtr_try_load; then
  mkdir -p "$MARKER_DIR" 2>/dev/null
  [ -s "$GTR_MISSING_FIRST" ] || date -u +%Y-%m-%dT%H:%M:%SZ > "$GTR_MISSING_FIRST" 2>/dev/null
  _gm_n="$(cat "$GTR_MISSING_TICKS" 2>/dev/null)"; case "$_gm_n" in ''|*[!0-9]*) _gm_n=0 ;; esac; _gm_n=$((_gm_n + 1))
  echo "$_gm_n" > "$GTR_MISSING_TICKS" 2>/dev/null
  _gm_where="$(gtr_lib_candidates | tr '\n' ' ')"
  log "!!! TRACKED-RED LIB MISSING — gap-tracked-red.sh loads from neither ${_gm_where% }; NO-OP TICK: nothing is restarted, mirrored, written or installed (tick $_gm_n since $(cat "$GTR_MISSING_FIRST" 2>/dev/null)) — $GTR_MISSING_ID"
  emit_gap "$(jq -n -c --arg id "$GTR_MISSING_ID" --arg node "$GTR_NODE" \
      --arg first "$(cat "$GTR_MISSING_FIRST" 2>/dev/null)" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg n "$_gm_n" --arg where "${_gm_where% }" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"service_failure",source:"substrate_detected",status:"open",severity:"high",
        summary:("pull-sync on " + $node + " cannot load its tracked-red predicate (scripts/substrate/lib/gap-tracked-red.sh) from " + $where + ", so it is converging NOTHING: every tick is a no-op until the lib is present. Without the predicate an armed check-first red would be refused as a regression. Since " + $first + ", " + $n + " tick(s)."),
        classification_metadata:{node:$node,first_seen:$first,last_seen:$now,missing_ticks:($n|tonumber),looked_in:($where|split(" ")),edit_site:"scripts/substrate/substrate-pull-sync.sh"}}}}}' 2>/dev/null)"
  exit 0
fi
if [ -s "$GTR_MISSING_FIRST" ]; then
  log "tracked-red predicate loads again ($GTR_LIB) — closing $GTR_MISSING_ID"
  emit_gap "$(jq -n -c --arg id "$GTR_MISSING_ID" --arg first "$(cat "$GTR_MISSING_FIRST" 2>/dev/null)" --arg lib "$GTR_LIB" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"service_failure",source:"substrate_detected",status:"closed",closed_reason:"lib_loads_again",
        summary:("pull-sync loads its tracked-red predicate again from " + $lib + "; it was missing since " + $first + "."),
        classification_metadata:{first_seen:$first,loaded_from:$lib}}}}}' 2>/dev/null)"
  rm -f "$GTR_MISSING_FIRST" "$GTR_MISSING_TICKS"
fi
quiesce_drain() {
  QD_WHY=""
  _qd_dir="${QUIESCE_DIR:-/workspace/quiesce}"
  mkdir -p "$_qd_dir" 2>/dev/null || true
  quiesce_mark "$_qd_dir/$1"
  log "$1: owed restart QUIESCED (admission closed); waiting for in-flight work to finish"
  : "${GATE_T0:=$(date +%s)}"
  _qd_wait="${QUIESCE_WAIT_S:-900}"
  _qd_left=$(( ${UNIT_TIMEOUT_S:-3600} - ( $(date +%s) - GATE_T0 ) - ${QUIESCE_MARGIN_S:-120} ))
  [ "$_qd_left" -lt 0 ] && _qd_left=0
  [ "$_qd_wait" -gt "$_qd_left" ] && _qd_wait="$_qd_left"
  _qd_spent=0; _qd_now=1
  while :; do
    _qd_now="$(curl -s --max-time 5 "http://127.0.0.1:$2/health" 2>/dev/null \
      | grep -o '"in_flight"[[:space:]]*:[[:space:]]*[0-9][0-9]*' | grep -o '[0-9]*$' | head -1)"
    _qd_now="${_qd_now:-0}"; case "$_qd_now" in *[!0-9]*) _qd_now=0 ;; esac
    [ "$_qd_now" -eq 0 ] && break
    [ "$_qd_spent" -ge "$_qd_wait" ] && break
    sleep "${QUIESCE_STEP_S:-10}"; _qd_spent=$(( _qd_spent + ${QUIESCE_STEP_S:-10} ))
  done
  rm -f "$_qd_dir/$1" 2>/dev/null || true
  if [ "$_qd_now" -eq 0 ]; then QD_WHY="drained to 0 in ${_qd_spent}s, nothing lost"; log "$1: $QD_WHY"; return 0; fi
  QD_WHY="still $_qd_now in flight after ${_qd_spent}s (bound ${_qd_wait}s); restarting anyway, that run IS lost"
  log "$1: $QD_WHY"; return 1
}
loaded_code_stale() {
  LCS_WHY=""
  _lcs_m="$MARKER_DIR/$1.loaded"
  _lcs_at="$(systemctl show -p ActiveEnterTimestamp --value "$3" 2>/dev/null)"
  [ -n "$_lcs_at" ] || return 1
  _lcs_h="$(content_hash_nontest "$2")"
  [ -n "$_lcs_h" ] && [ "$_lcs_h" != none ] || return 1
  _lcs_rec="$(cat "$_lcs_m" 2>/dev/null || true)"
  if [ "${_lcs_rec%%	*}" != "$_lcs_at" ]; then printf '%s\t%s\n' "$_lcs_at" "$_lcs_h" > "$_lcs_m" 2>/dev/null || true; return 1; fi
  [ "${_lcs_rec#*	}" = "$_lcs_h" ] && return 1
  LCS_WHY="non-test content ${_lcs_rec#*	} -> $_lcs_h under a unit running since $_lcs_at"
  LCS_WHY="$(printf '%s' "$LCS_WHY" | sed -E 's/([0-9a-f]{10})[0-9a-f]{22}/\1/g')"
  return 0
}
vessel_unit() {
  if command -v jq >/dev/null 2>&1 && [ -f "$INV" ]; then
    jq -r --arg v "$1" '.vessels[] | select(.repo == $v) | .unit' "$INV" | head -1
  else echo "$1.service"; fi
}
health_port() {
  if command -v jq >/dev/null 2>&1 && [ -f "$INV" ]; then jq -r --arg v "$1" '.vessels[] | select(.repo == $v) | .health_port // empty' "$INV" | head -1; fi
}
restart_siblings() {
  local v="$1" primary="$2" u wd
  for u in $(systemctl list-units --type=service --state=active --no-legend --plain 2>/dev/null | awk '{print $1}'); do
    [ "$u" = "$primary" ] && continue
    wd="$(systemctl show "$u" -p WorkingDirectory --value 2>/dev/null)"
    case "$wd" in "/vessels/$v"|"/vessels/$v/") ;; *) continue ;; esac
    restart_breadcrumb "$v" "sibling unit $u runs the same source"
    log "$v: restarting $u, which runs the same source"
    systemctl restart "$u" 2>/dev/null || true
    sleep "$STAGGER_SECONDS"
  done
}
healthy() {
  curl -s -o /dev/null -w '%{http_code}' --max-time "${2:-5}" "http://127.0.0.1:$1/health" 2>/dev/null | grep -q '^200$'
}
converge_units() {
  _cu_super="$1"
  stage_committed_glue "$_cu_super" || return 0
  _cu_root="$PULLSYNC_GLUE_STAGE"
  [ -d "$_cu_root/scripts/substrate/units" ] || return 0
  _cu_rss="$_cu_root/scripts/substrate/render-secret-scope.sh"
  _cu_envdir="${PULLSYNC_SECRET_ENV_DIR:-/etc/substrate}"
  if [ -f "$_cu_rss" ] && [ -f "$_cu_envdir/env" ]; then
    if ! bash "$_cu_rss" --mode recover --env-dir "$_cu_envdir" >/dev/null 2>"$_cu_envdir/.secret-scope.err"; then
      log "units: !!! render-secret-scope failed ($(tail -n1 "$_cu_envdir/.secret-scope.err" 2>/dev/null)) — converging NO unit this tick, so no consumer is installed without its scoped file"
      return 0
    fi
  fi
  _cu_envfile_missing() {
    local _l _p
    while IFS= read -r _l; do
      _p="${_l#*=}"; _p="${_p#"${_p%%[![:space:]]*}"}"; _p="${_p%"${_p##*[![:space:]]}"}"
      _p="${_p#\"}"; _p="${_p%\"}"
      case "$_p" in ''|-*|*%*) continue ;; esac
      [ -e "$_p" ] || { printf '%s\n' "$_p"; return 0; }
    done < <(grep -E '^[[:space:]]*EnvironmentFile[[:space:]]*=' "$1" 2>/dev/null)
    return 1
  }
  _cu_refuse() {
    local _id
    _id="pull-sync-unit-envfile-missing-$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '-' | cut -c1-80)"
    log "units: !!! REFUSED $2 — it requires EnvironmentFile=$3, which does not exist; NOT installed (the installed copy, if any, stays) ($_id)"
    if command -v jq >/dev/null 2>&1; then
      emit_gap "$(jq -n -c --arg id "$_id" --arg u "$1" --arg f "$2" --arg p "$3" \
        --arg s "pull-sync refused to install $2 for unit $1: it loads EnvironmentFile=$3 without '-', and that file does not exist on this node after the secret-scope render, so systemd would refuse to start $1 on its next restart. Find who should render $3 (secrets-manifest.json / render-secret-scope.sh), or make the load optional with '-'." \
        '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"service_failure",source:"substrate_detected",summary:$s,classification_metadata:{unit:$u,file:$f,missing_environment_file:$p},status:"open"}}}}')"
    else log "units: jq missing — gap $_id NOT filed"; fi
  }
  UNITS_CHANGED=0
  cov_ready "$_cu_root/scripts/substrate" || return 0
  for uf in "$_cu_root"/scripts/substrate/units/*; do
    [ -e "$uf" ] || continue
    ubase="$(basename "$uf")"
    if [ -d "$uf" ]; then
      mkdir -p "$UNIT_DIR/$ubase" 2>/dev/null || true
      for cf in "$uf"/*; do
        [ -f "$cf" ] || continue
        dst="$UNIT_DIR/$ubase/$(basename "$cf")"
        if ! cmp -s "$cf" "$dst" 2>/dev/null; then
          cov_allows "${cf#"$_cu_root"/}" "$cf" || { cov_skip "${cf#"$_cu_root"/}"; continue; }
          if _cu_miss="$(_cu_envfile_missing "$cf")"; then _cu_refuse "${ubase%.d}" "$ubase/$(basename "$cf")" "$_cu_miss"; continue; fi
          install -m 0644 "$cf" "$dst" 2>/dev/null && { log "units: converged $ubase/$(basename "$cf")"; UNITS_CHANGED=1; }
        fi
      done
    else
      dst="$UNIT_DIR/$ubase"
      if ! cmp -s "$uf" "$dst" 2>/dev/null; then
        cov_allows "${uf#"$_cu_root"/}" "$uf" || { cov_skip "${uf#"$_cu_root"/}"; continue; }
        if _cu_miss="$(_cu_envfile_missing "$uf")"; then _cu_refuse "$ubase" "$ubase" "$_cu_miss"; continue; fi
        install -m 0644 "$uf" "$dst" 2>/dev/null && { log "units: converged $ubase"; UNITS_CHANGED=1; }
        if [ -f "/etc/systemd/system/$ubase" ] && [ ! -L "/etc/systemd/system/$ubase" ]; then
          log "units: !!! $ubase is SHADOWED by a real /etc/systemd/system/$ubase — the convergence above is INERT until that file is removed or re-rendered"
        fi
      fi
    fi
  done
  if [ "$UNITS_CHANGED" = "1" ]; then
    systemctl daemon-reload 2>/dev/null && log "units: daemon-reload done — TimeoutStopSec/Restart apply at the next stop; Environment= needs the unit to restart (next convergence)" \
      || log "units: !!! daemon-reload FAILED — unit changes are on disk but NOT active"
  fi
  if [ -f "$_cu_rss" ] && [ -f "$_cu_envdir/env" ]; then
    bash "$_cu_rss" --mode recover --strip-shared --retire-legacy --env-dir "$_cu_envdir" --unit-dirs "/etc/systemd/system /run/systemd/system $UNIT_DIR /lib/systemd/system" 2>&1 \
      | grep -E 'removed from the shared env|kept |retired |moved |created ' | while IFS= read -r _l; do log "units: $_l"; done || true
  fi
  _cu_smp="$_cu_root/scripts/substrate/secret-mask-probe.sh"
  if [ -f "$_cu_smp" ] && [ "${PULLSYNC_SECRET_MASK_PROBE:-1}" = 1 ] && [ "$_cu_envdir" = /etc/substrate ]; then
    _cu_smp_rc=0
    bash "$_cu_smp" check --env-dir "$_cu_envdir" > "$_cu_envdir/.secret-mask-probe.out" 2>&1 || _cu_smp_rc=$?
    if [ "$_cu_smp_rc" != 0 ]; then
      _cu_smp_lines="$(grep -E '^(VISIBLE|UNMASKED|FAIL|BLIND)' "$_cu_envdir/.secret-mask-probe.out" | head -n 20)"
      log "units: !!! secret-mask-probe rc=$_cu_smp_rc: $(printf '%s' "$_cu_smp_lines" | tr '\n' ';')"
      if command -v jq >/dev/null 2>&1; then
        case "$_cu_smp_rc" in 2) _cu_smp_kind=blind ;; 3) _cu_smp_kind=other-path-leak ;; *) _cu_smp_kind=leak ;; esac
        emit_infra_gap "$(jq -n -c --arg id "$INFRA_GAP_MASK-$_cu_smp_kind" --arg l "$_cu_smp_lines" --arg k "$_cu_smp_kind" \
          --arg s "secret-mask-probe found the scoped-secrets directory reachable from inside a unit namespace, or could not prove it is not ($_cu_smp_kind). A unit started before the mask existed needs a restart; an UNMASKED unit needs the default-deny drop-in or a declared exemption (units/service.d/EXEMPT). Findings name units and paths only." \
          '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"security",source:"substrate_detected",summary:$s,classification_metadata:{kind:$k,findings:$l},status:"open"}}}}')"
      fi
    fi
  fi
  for uf in "$_cu_root"/scripts/substrate/units/*.timer; do
    [ -f "$uf" ] || continue
    ubase="$(basename "$uf")"
    if [ "$(systemctl is-enabled "$ubase" 2>/dev/null)" = "disabled" ]; then
      systemctl enable --now "$ubase" >/dev/null 2>&1 && log "units: ENABLED $ubase — it was converged but disabled, so it had never fired" \
        || log "units: !!! failed to enable $ubase — the unit is on disk and will not fire"
    fi
  done
}
converge_fleet_defs() {
  _cf_super="$1"
  stage_committed_glue "$_cf_super" || return 0
  _cf_src="$PULLSYNC_GLUE_STAGE/scripts/substrate"
  [ -d "$_cf_src" ] || return 0
  cov_ready "$_cf_src" || return 0
  for _cf_pair in "render-secret-scope.sh:$BIN_DIR/render-secret-scope:0755" "secret-mask-probe.sh:$BIN_DIR/secret-mask-probe:0755" "secrets-manifest.json:$SHARE_DIR/secrets-manifest.json:0644"; do
    IFS=: read -r _cf_from _cf_to _cf_mode <<< "$_cf_pair"
    [ -f "$_cf_src/$_cf_from" ] || continue
    cmp -s "$_cf_src/$_cf_from" "$_cf_to" 2>/dev/null && continue
    cov_allows "scripts/substrate/$_cf_from" "$_cf_src/$_cf_from" || { cov_skip "scripts/substrate/$_cf_from"; continue; }
    install -m "$_cf_mode" "$_cf_src/$_cf_from" "$_cf_to.new" 2>/dev/null && mv -f "$_cf_to.new" "$_cf_to" 2>/dev/null \
      && log "fleet: converged $(basename "$_cf_to") (gen-env dependency; read at the next boot and by unit convergence)"
  done
  for _cf_pair in "apply-inventory.sh:$BIN_DIR/apply-inventory" "gen-env.sh:$BIN_DIR/gen-env" "render-unit.sh:$BIN_DIR/render-unit" \
    "vessel-ctl.sh:$BIN_DIR/vessel-ctl" "substrate-key.sh:$BIN_DIR/substrate-key" "seed-identity.ts:/vessels/seed-identity.ts" "setup-git-push.sh:$BIN_DIR/setup-git-push" "secrets.env.sh:$SHARE_DIR/secrets.env.sh"; do
    _cf_from="${_cf_pair%%:*}"
    _cf_to="${_cf_pair#*:}"
    [ -f "$_cf_src/$_cf_from" ] || continue
    [ -e "$_cf_to" ] || continue
    cmp -s "$_cf_src/$_cf_from" "$_cf_to" 2>/dev/null && continue
    cov_allows "scripts/substrate/$_cf_from" "$_cf_src/$_cf_from" || { cov_skip "scripts/substrate/$_cf_from"; continue; }
    case "$(basename "$_cf_to")" in
      vessel-ctl|gen-env|render-unit|substrate-key)
        _cf_when="takes effect on the NEXT INVOCATION — this is re-executed from disk each time" ;;
      apply-inventory) _cf_when="takes effect at next container start, or immediately via 'vessel-ctl apply'" ;;
      seed-identity.ts|setup-git-push)
        _cf_when="takes effect the next time its unit (identity-seeder / git-push-setup) runs" ;;
      *) _cf_when="takes effect at next container start — this runs pre-systemd" ;;
    esac
    install -m 0755 "$_cf_src/$_cf_from" "$_cf_to.new" 2>/dev/null && mv -f "$_cf_to.new" "$_cf_to" 2>/dev/null && log "fleet: converged $(basename "$_cf_to") ($_cf_when)"
  done
  _ps_src="$_cf_src/substrate-pull-sync.sh"
  _ps_dst="$BIN_DIR/substrate-pull-sync"
  if [ -f "$_ps_src" ] && [ -e "$_ps_dst" ] && ! cmp -s "$_ps_src" "$_ps_dst" 2>/dev/null \
     && { cov_allows scripts/substrate/substrate-pull-sync.sh "$_ps_src" || { cov_skip scripts/substrate/substrate-pull-sync.sh; false; }; }; then
    install -m 0755 "$_ps_src" "$_ps_dst.new" 2>/dev/null && mv -f "$_ps_dst.new" "$_ps_dst" 2>/dev/null \
      && log "fleet: converged substrate-pull-sync itself (takes effect on the NEXT tick — this run finishes on the old code)"
  fi
  for _cf_img in "$SHARE_DIR/secrets.env.sh" "$SHARE_DIR/super-repo/scripts/substrate/secrets.env.sh"
  do
    [ -f "$_cf_src/secrets.env.sh" ] && [ -f "$_cf_img" ] || continue
    cmp -s "$_cf_src/secrets.env.sh" "$_cf_img" 2>/dev/null && continue
    cov_allows scripts/substrate/secrets.env.sh "$_cf_src/secrets.env.sh" || { cov_skip scripts/substrate/secrets.env.sh; continue; }
    install -m 0755 "$_cf_src/secrets.env.sh" "$_cf_img.new" 2>/dev/null && mv -f "$_cf_img.new" "$_cf_img" 2>/dev/null && log "fleet: converged $_cf_img (persisted-secret writer)"
  done
  _cf_dir="${FLEET_DIR:-/workspace/substrate/fleet}"
  [ -d "$_cf_dir" ] || return 0
  for f in vessels.inventory.json vessels.manifest.json; do
    _cf_git="$_cf_src/$f"
    _cf_live="$_cf_dir/$f"
    _cf_mark="$_cf_dir/.$f.converged"
    [ -f "$_cf_git" ] || continue
    if ! cmp -s "$_cf_git" "$_cf_live" 2>/dev/null && ! cov_allows "scripts/substrate/$f" "$_cf_git"; then
      cov_skip "scripts/substrate/$f (fleet definition in $_cf_dir)"; continue; fi
    if [ ! -f "$_cf_live" ]; then install -m 0644 "$_cf_git" "$_cf_live" 2>/dev/null && cp -f "$_cf_git" "$_cf_mark" 2>/dev/null && log "fleet: installed $f from git (was absent)"; continue; fi
    cmp -s "$_cf_git" "$_cf_live" 2>/dev/null && { cp -f "$_cf_git" "$_cf_mark" 2>/dev/null; continue; }
    if [ -f "$_cf_mark" ] && cmp -s "$_cf_mark" "$_cf_live" 2>/dev/null; then
      install -m 0644 "$_cf_git" "$_cf_live" 2>/dev/null && cp -f "$_cf_git" "$_cf_mark" 2>/dev/null && log "fleet: converged $f from git (local copy was unmodified)"
    elif [ ! -f "$_cf_mark" ]; then
      cp -f "$_cf_live" "$_cf_mark" 2>/dev/null && log "fleet: $f differs from git; adopting the live copy as baseline (no sidecar yet) — will converge once it is unmodified"
    else log "fleet: $f was modified locally — leaving it alone (git version NOT applied; deleting $_cf_mark makes the next tick re-adopt the live copy and the tick after that replace it with git)"; fi
  done
}
tracked_output_dirs() {
  git -C "$1" ls-files 2>/dev/null \
    | awk '/^(src|sql|scripts|dist)\// || /(^|\/)node_modules\// {next}
           { n = index($0, "/dist/"); if (n > 0) print substr($0, 1, n + 4) }' \
    | LC_ALL=C sort -u
}
content_hash() {
  [ -d "$1" ] || { echo none; return; }
  _ch_base="$(cd "$1" && find src sql scripts -type f \( -name '*.ts' -o -name '*.json' -o -name '*.surql' -o -name '*.sh' \) -not -path '*/node_modules/*' 2>/dev/null | sort | xargs -r md5sum | md5sum | cut -d' ' -f1)"
  _ch_out="$(tracked_output_dirs "${2:-$1}")"
  [ -n "$_ch_out" ] || { echo "$_ch_base"; return; }
  if [ -e "$1/.git" ]; then
    _ch_outsum="$(cd "$1" && for _ch_d in $_ch_out; do git ls-files -- "$_ch_d"; done | LC_ALL=C sort | xargs -r md5sum | md5sum | cut -d' ' -f1)"
  else _ch_outsum="$(cd "$1" && for _ch_d in $_ch_out; do [ -d "$_ch_d" ] && find "$_ch_d" -type f; done | LC_ALL=C sort | xargs -r md5sum | md5sum | cut -d' ' -f1)"; fi
  echo "$_ch_base-$_ch_outsum"
}
test_only_range() {
  [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 1
  _tor_paths="$(git -C "$1" diff --no-renames --name-only "$2" "$3" 2>/dev/null)" || return 1
  [ -n "$_tor_paths" ] || return 1
  while IFS= read -r _tor_p; do
    case "$_tor_p" in
      *.test.ts|*.spec.ts|test/*|tests/*|*/test/*|*/tests/*) ;;
      src/*|sql/*|scripts/*|dist/*|*/node_modules/*) return 1 ;;
      */dist/*) ;;
      *) return 1 ;;
    esac
  done <<EOF
$_tor_paths
EOF
  return 0
}
revert_target_hashes() {
  RT_WANT=""; RT_LIVE=""; RT_WHY=""
  local wt
  wt="$(mktemp -d "${TMPDIR:-/tmp}/pull-sync-revert.XXXXXX")" || { RT_WHY="cannot create a temp dir"; return 1; }
  git -C "$1" worktree prune >/dev/null 2>&1 || true
  if ! git -C "$1" worktree add -q --detach "$wt" "$2" >/dev/null 2>&1; then rm -rf "$wt"; RT_WHY="cannot check out ${2:0:10} to hash its tree"; return 1; fi
  RT_WANT="$(content_hash "$wt")"; RT_LIVE="$(content_hash "$3" "$wt")"
  git -C "$1" worktree remove --force "$wt" >/dev/null 2>&1 || true
  rm -rf "$wt"; git -C "$1" worktree prune >/dev/null 2>&1 || true
  return 0
}
restore_last_good() {
  RL_WHY=""
  if [ -z "$3" ]; then RL_WHY="no last-good pin recorded"
  elif ! { if [ -n "${PULLSYNC_ACCEPTED_DIR:-}" ]; then bash "$MIRROR_BIN" "$1" "$CLONE_DIR" "$3" "$3"; else /usr/local/bin/mirror-to-live "$1" "$CLONE_DIR" "$3" "$3"; fi; }; then
    RL_WHY="mirror-to-live of ${3:0:10} failed"
  elif ! revert_target_hashes "$2" "$3" "$RUNTIME_DIR/$1"; then RL_WHY="$RT_WHY"
  elif [ "$RT_LIVE" != "$RT_WANT" ]; then RL_WHY="live content ${RT_LIVE:0:10} != ${3:0:10}'s tree ${RT_WANT:0:10}"
  fi
  echo "$(content_hash "$RUNTIME_DIR/$1" "$2")" > "$MARKER_DIR/$1.runtime-sha" 2>/dev/null || true
  [ -z "$RL_WHY" ]
}
fed_unit_runs_clone() {
  local wd; wd="$(systemctl show -p WorkingDirectory --value "$1" 2>/dev/null)"
  case "$wd" in "$SUPER_DIR"|"$SUPER_DIR"/*) return 0 ;; *) FED_UNIT_WD="${wd:-<unset>}"; return 1 ;; esac
}
unit_start_epoch() {
  local ts; ts="$(systemctl show -p ActiveEnterTimestamp --value "$1" 2>/dev/null)"
  [ -n "$ts" ] || return 0
  date -d "$ts" +%s 2>/dev/null || true
}
TIERB_DST=/usr/local/share/substrate/super-repo/scripts/substrate
TIERB_WORK=/usr/local/share/substrate/.tier-b
TIERB_STATE=unrun
tierb_image_owned() {
  case "$1" in node_modules/*|*/node_modules/*|federation-relay/package.json|federation-relay/bun.lock) return 0 ;; esac
  return 1
}
tierb_listing() {
  local root="$1" p i=0
  local -a ps=() reg=() hb=()
  mapfile -t ps < "$2"
  for p in "${ps[@]}"; do [ ! -L "$root/$p" ] && [ -f "$root/$p" ] && reg+=("$p"); done
  if [ "${#reg[@]}" -gt 0 ]; then mapfile -t hb < <(cd "$root" && printf '%s\n' "${reg[@]}" | git hash-object --no-filters --stdin-paths 2>/dev/null); [ "${#hb[@]}" = "${#reg[@]}" ] || return 1; fi
  for p in "${ps[@]}"; do
    if [ -L "$root/$p" ]; then printf '%s\t120000 %s\n' "$p" "$(printf '%s' "$(readlink "$root/$p")" | git hash-object --no-filters --stdin)"
    elif [ -f "$root/$p" ]; then
      if [ -x "$root/$p" ]; then printf '%s\t100755 %s\n' "$p" "${hb[$i]}"; else printf '%s\t100644 %s\n' "$p" "${hb[$i]}"; fi
      i=$((i + 1))
    else printf '%s\tabsent\n' "$p"; fi
  done
}
tierb_closure() {
  local root="$1" f d s c n seen=$'\n'
  local -a todo=("$2")
  while [ "${#todo[@]}" -gt 0 ]; do
    f="${todo[0]}"; todo=("${todo[@]:1}")
    case "$seen" in *$'\n'"$f"$'\n'*) continue ;; esac
    [ -f "$root/$f" ] || continue
    seen="$seen$f"$'\n'; d="$(dirname "$f")"
    while IFS= read -r s; do
      for c in "$s" "$s.ts" "$s.tsx" "$s.js" "$s.mjs" "$s/index.ts" "$s/index.js"; do
        n="$(realpath -m --relative-to="$root" "$root/$d/$c")"
        case "$n" in ..|../*) continue ;; esac
        [ -f "$root/$n" ] && { todo+=("$n"); break; }
      done
    done < <(grep -oE "(from|import|require)[[:space:]]*\(?[[:space:]]*['\"]\.\.?/[^'\"]+['\"]" "$root/$f" 2>/dev/null | sed -E "s/.*['\"](\.\.?\/[^'\"]+)['\"]$/\1/")
  done
  printf '%s' "${seen#$'\n'}" | LC_ALL=C sort
}
tierb_ready() {
  local u="$1" port="${2#-}" since="$3" st _
  for _ in 1 2 3 4 5; do
    st="$(unit_start_epoch "$u")"
    if [ -n "$st" ] && [ "$st" -ge "$since" ] && systemctl is-active "$u" >/dev/null 2>&1; then
      if [ -n "$port" ]; then healthy "$port" && return 0
      else sleep 4; [ "$(unit_start_epoch "$u")" = "$st" ] && systemctl is-active "$u" >/dev/null 2>&1 && return 0; fi
    fi
    sleep 4
  done
  return 1
}
tierb_restore() {
  local dst="$1" lg="$TIERB_WORK/last-good" f rc=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -e "$lg/tree/$f" ] || [ -L "$lg/tree/$f" ]; then rm -rf "$TIERB_WORK/restore.tmp"; cp -P -p "$lg/tree/$f" "$TIERB_WORK/restore.tmp" && mv -f -T "$TIERB_WORK/restore.tmp" "$dst/$f" || rc=1; fi
  done < "$lg/changed"
  while IFS= read -r f; do [ -n "$f" ] && { rm -f "$dst/$f" || rc=1; }; done < "$lg/added"
  return $rc
}
tierb_record() {
  local sha="$1" th="$2" n="$3" plan="$4" w="$5" name u entry port rs st dig
  while IFS=$'\t' read -r name u entry port rs; do
    st="$(unit_start_epoch "$u")"
    dig="$(tierb_listing "$TIERB_DST" "$w/acl.$name" | sha256sum | cut -c1-64)"
    jq -n -c --arg u "$u" --arg e "$entry" --arg d "$dig" --arg st "$st" --arg r "$rs" '{unit:$u, entry:$e, loaded_hash:$d, started_epoch:($st|tonumber? // null), restarted:($r=="1")}'
  done < "$plan" | jq -s -c --arg s "$sha" --arg t "$th" --arg dst "$TIERB_DST" --arg at "$(date -u +%FT%TZ)" --argjson n "$n" \
      '{accepted_sha:$s, tree_hash:$t, dst:$dst, at:$at, swapped:$n, units:.}' > "$MARKER_DIR/tier-b.json.tmp" 2>/dev/null && mv -f "$MARKER_DIR/tier-b.json.tmp" "$MARKER_DIR/tier-b.json" 2>/dev/null || true
}
converge_tier_b() {
  TIERB_STATE=unrun
  [ -n "${PULLSYNC_ACCEPTED_DIR:-}" ] || { TIERB_STATE=ungated; return 0; }
  local acc="$PULLSYNC_ACCEPTED_DIR" dst="$TIERB_DST" src sha why="" f nfx=0 a b w mf th n
  local name wd ex port u uwd rel entry rs t_swap bad="" dig want_dig st rec owed_prev=0
  src="$acc/scripts/substrate"; sha="$(jq -r '.sha // empty' "$acc/MANIFEST.json" 2>/dev/null)"
  [ -d "$dst" ] || { TIERB_STATE=absent; return 0; }
  [ -d "$src" ] || { TIERB_STATE=held; log "tier-b: held: the accepted gate has no scripts/substrate; $dst stays as it is"; return 0; }
  while IFS= read -r f; do
    case "$f" in ''|*/*|.*) why="tier_b names an invalid fixture '$f'"; break ;; esac
    [ -f "$acc/validation/scripts/gate/fixtures/$f" ] || { why="its fixture $f is not in the accepted corpus"; break; }
    nfx=$((nfx + 1))
  done < <(jq -r '(.tier_b.fixtures // []) | .[] | strings' "$src/gate/coverage.json" 2>/dev/null)
  [ -z "$why" ] && [ "$nfx" = 0 ] && why="the accepted coverage map names no behaviour fixture for it (tier_b.fixtures)"
  if [ -n "$why" ]; then TIERB_STATE=held; log "tier-b: held: $dst stays as it is: $why"; return 0; fi
  if [ -f "$src/federation-relay/package.json" ]; then
    a="$(jq -cS '(.dependencies // {}) | del(.["@avigopal/libp2p-federation-transport"])' "$src/federation-relay/package.json" 2>/dev/null)"
    b="$(jq -cS '(.dependencies // {}) | del(.["@avigopal/libp2p-federation-transport"])' "$dst/federation-relay/package.json" 2>/dev/null)"
    if [ -z "$a" ] || [ "$a" != "$b" ]; then
      TIERB_STATE=held
      log "tier-b: held: the accepted relay dependencies differ from the ones the image installed in $dst/federation-relay/node_modules; that change needs an image"
      return 0
    fi
  fi
  w="$(mktemp -d "${TMPDIR:-/tmp}/pull-sync-tierb.XXXXXX")" || { TIERB_STATE=held; log "tier-b: held: cannot create a temp dir"; return 0; }
  (cd "$src" && find . \( -type f -o -type l \) -print) | sed 's#^\./##' | while IFS= read -r f; do tierb_image_owned "$f" || printf '%s\n' "$f"; done | LC_ALL=C sort > "$w/paths"
  if ! { tierb_listing "$src" "$w/paths" > "$w/want" && tierb_listing "$dst" "$w/paths" > "$w/have"; } || [ ! -s "$w/want" ]; then
    TIERB_STATE=held; log "tier-b: held: !!! could not hash the accepted tree or $dst"; rm -rf "$w"; return 0
  fi
  th="$(sha256sum < "$w/want" | cut -c1-64)"
  mf="${FLEET_DIR:-/workspace/substrate/fleet}/vessels.manifest.json"
  [ -f "$mf" ] || mf=/usr/local/share/substrate/vessels.manifest.json
  jq -r --arg d "$dst" '.vessels[]? | select((.workdir // "") as $x | $x == $d or ($x | startswith($d + "/")))
      | [.name, .workdir, (.exec // "-"), ((.health_port // "-") | tostring)] | @tsv' "$mf" > "$w/units" 2>/dev/null
  awk -F'\t' 'NR == FNR { h[$1] = $2; next } h[$1] != $2 { print $1 }' "$w/have" "$w/want" > "$w/changed"
  n="$(wc -l < "$w/changed")"
  : > "$w/plan"
  while IFS=$'\t' read -r name wd ex port; do
    [ -n "$name" ] && [ "$ex" != - ] || continue
    u="$name.service"
    systemctl is-active "$u" >/dev/null 2>&1 || continue
    uwd="$(systemctl show -p WorkingDirectory --value "$u" 2>/dev/null)"
    [ "${uwd%/}" = "${wd%/}" ] || { log "tier-b: $u runs ${uwd:-<unset>}, not $wd; it is not restarted for this tree"; continue; }
    rel="${wd#"$dst"}"; rel="${rel#/}"; entry="${rel:+$rel/}$ex"
    tierb_closure "$src" "$entry" > "$w/acl.$name"
    { cat "$w/acl.$name"; tierb_closure "$dst" "$entry"; } | LC_ALL=C sort -u > "$w/cl.$name"
    rs=0; [ "$n" -gt 0 ] && grep -qxF -f "$w/changed" "$w/cl.$name" && rs=1
    if [ "$rs" = 0 ]; then
      st="$(unit_start_epoch "$u")"
      rec="$(jq -r --arg u "$u" '.units[]? | select(.unit == $u) | "\(.started_epoch) \(.loaded_hash)"' "$MARKER_DIR/tier-b.json" 2>/dev/null | head -1)"
      if grep -qxF "$u" "$MARKER_DIR/tier-b.owed" 2>/dev/null; then
        rs=1; log "tier-b: $u is owed a restart: a tick swapped its files and did not finish"
      elif [ -n "$st" ] && [ "${rec%% *}" = "$st" ] && [ "${rec#* }" != "$(tierb_listing "$dst" "$w/acl.$name" | sha256sum | cut -c1-64)" ]; then
        rs=1; log "tier-b: $u: its loaded set changed on disk under the running unit (started $st, not by this tick)"
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$u" "$entry" "$port" "$rs" >> "$w/plan"
  done < "$w/units"
  if [ "$n" = 0 ] && ! grep -q $'\t1$' "$w/plan"; then
    TIERB_STATE=current
    [ "$(jq -r '.tree_hash // empty' "$MARKER_DIR/tier-b.json" 2>/dev/null)" = "$th" ] || tierb_record "$sha" "$th" 0 "$w/plan" "$w"
    rm -rf "$w"; return 0
  fi
  [ -s "$MARKER_DIR/tier-b.owed" ] && owed_prev=1
  if [ "$(cut -f1 "$MARKER_DIR/tier-b.refused" 2>/dev/null)" = "$th" ]; then
    TIERB_STATE=refused
    log "tier-b: held: tree ${th:0:12} (accepted ${sha:0:10}) was refused on this node ($(cut -f3- "$MARKER_DIR/tier-b.refused")); it is tried again when the accepted tree changes"
    rm -rf "$w"; return 0
  fi
  probe_window_open && {
    TIERB_STATE=held; log "tier-b: held: $PW_WHY is open on this node; the tree is not swapped while restarts are held"
    rm -rf "$w"; return 0; }
  if [ "$n" -gt 0 ]; then
  rm -rf "$TIERB_WORK/stage" "$TIERB_WORK/last-good.new"
  mkdir -p "$TIERB_WORK/stage" "$TIERB_WORK/last-good.new/tree" || why="cannot create $TIERB_WORK"
  : > "$TIERB_WORK/last-good.new/added"
  [ -n "$why" ] || while IFS= read -r f; do
    mkdir -p "$TIERB_WORK/stage/$(dirname "$f")" && cp -P -p "$src/$f" "$TIERB_WORK/stage/$f" || { why="could not stage $f"; break; }
    if [ -e "$dst/$f" ] || [ -L "$dst/$f" ]; then
      mkdir -p "$TIERB_WORK/last-good.new/tree/$(dirname "$f")" && cp -P -p "$dst/$f" "$TIERB_WORK/last-good.new/tree/$f" || { why="could not keep the last-good copy of $f"; break; }
    else printf '%s\n' "$f" >> "$TIERB_WORK/last-good.new/added"; fi
  done < "$w/changed"
  if [ -z "$why" ]; then
    awk -F'\t' 'NR == FNR { c[$1] = 1; next } ($1 in c)' "$w/changed" "$w/want" > "$w/want.changed"
    tierb_listing "$TIERB_WORK/stage" "$w/changed" > "$w/staged" 2>/dev/null && cmp -s "$w/staged" "$w/want.changed" || why="the staged copy does not match the accepted tree"
  fi
  if [ -n "$why" ]; then TIERB_STATE=held; log "tier-b: held: !!! $why; $dst is untouched"; rm -rf "$TIERB_WORK/stage" "$TIERB_WORK/last-good.new" "$w"; return 0; fi
  cp "$w/changed" "$TIERB_WORK/last-good.new/changed"
  printf '%s\t%s\n' "$(jq -r '.accepted_sha // "image"' "$MARKER_DIR/tier-b.json" 2>/dev/null || echo image)" "$(sha256sum < "$w/have" | cut -c1-64)" > "$TIERB_WORK/last-good.new/from"
  rm -rf "$TIERB_WORK/last-good" && mv "$TIERB_WORK/last-good.new" "$TIERB_WORK/last-good" || { TIERB_STATE=held; log "tier-b: held: !!! could not keep last-good; $dst is untouched"; rm -rf "$w"; return 0; }
  fi
  awk -F'\t' '$5 == 1 { print $2 }' "$w/plan" > "$MARKER_DIR/tier-b.owed" 2>/dev/null || true
  [ "$n" -gt 0 ] && while IFS= read -r f; do
    mkdir -p "$dst/$(dirname "$f")" && mv -f -T "$TIERB_WORK/stage/$f" "$dst/$f" || { bad="could not swap $f"; break; }
  done < "$w/changed"
  t_swap="$(date +%s)"
  if [ -z "$bad" ]; then tierb_listing "$dst" "$w/paths" > "$w/now" 2>/dev/null && cmp -s "$w/now" "$w/want" || bad="$dst does not read as the accepted tree after the swap"; fi
  : > "$w/restarted"
  if [ -z "$bad" ]; then
    while IFS=$'\t' read -r name u entry port rs; do
      [ "$rs" = 1 ] || continue
      printf '%s\t%s\n' "$u" "$port" >> "$w/restarted"
      restart_breadcrumb "$name" "tier-b convergence to accepted ${sha:0:10}" 2>/dev/null || true
      systemctl restart "$u" 2>/dev/null || true
      log "tier-b: restarted $u: its loaded set (entry $entry) changed"
      sleep "$STAGGER_SECONDS"
      if ! tierb_ready "$u" "$port" "$t_swap"; then bad="$u did not come back ready on the new tree$([ "$port" != - ] && echo " (health :$port)")"; break; fi
      dig="$(tierb_listing "$dst" "$w/acl.$name" | sha256sum | cut -c1-64)"
      want_dig="$(tierb_listing "$src" "$w/acl.$name" | sha256sum | cut -c1-64)"
      [ "$dig" = "$want_dig" ] || { bad="$u loads ${dig:0:12}, not the accepted ${want_dig:0:12}"; break; }
    done < "$w/plan"
  fi
  if [ -n "$bad" ] && [ "$n" = 0 ] && [ "$owed_prev" = 0 ]; then
    TIERB_STATE=unready; failed=$((failed + 1)); rm -f "$MARKER_DIR/tier-b.owed"
    log "tier-b: !!! NOT converged: $bad (a restart owed for bytes that moved under the unit); nothing was swapped, so nothing is restored"
    tierb_record "$sha" "$th" 0 "$w/plan" "$w"
    emit_gap "$(jq -n -c --arg s "pull-sync restarted a unit that runs the baked super-repo tree ($dst) because its loaded files had changed on disk under it (not by tier-B convergence; a hand copy?), and it did not come back ready: $bad." \
      --arg sha "$sha" --arg th "$th" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:"pull-sync-tier-b-unit-unready-after-owed-restart",category:"service_failure",source:"substrate_detected",summary:$s,classification_metadata:{accepted_sha:$sha,tree_hash:$th},status:"open"}}}}' 2>/dev/null)"
    rm -rf "$w"; return 0
  fi
  if [ -n "$bad" ]; then
    TIERB_STATE=restored; failed=$((failed + 1)); rm -f "$MARKER_DIR/tier-b.owed"
    if tierb_restore "$dst"; then log "tier-b: !!! NOT converged: $bad; restored last-good ($n file(s))"
    else log "tier-b: !!! NOT converged: $bad; and restoring last-good FAILED for some file(s) under $dst"; fi
    while IFS=$'\t' read -r u port; do
      systemctl restart "$u" 2>/dev/null || true; sleep "$STAGGER_SECONDS"
      tierb_ready "$u" "$port" "$(( $(date +%s) - STAGGER_SECONDS - 1 ))" && log "tier-b: $u is back on last-good" \
        || log "tier-b: !!! $u is not ready on last-good either; self-recovery owns escalation"
    done < "$w/restarted"
    printf '%s\t%s\t%s\n' "$th" "$sha" "$bad" > "$MARKER_DIR/tier-b.refused" 2>/dev/null || true
    emit_gap "$(jq -n -c --arg s "pull-sync could not converge the baked super-repo tree ($dst) to the accepted gate ${sha:0:10} (tree ${th:0:12}): $bad. Last-good was restored and that tree is refused on this node until the accepted tree changes." \
      --arg sha "$sha" --arg th "$th" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:"pull-sync-tier-b-convergence-refused",category:"service_failure",source:"substrate_detected",summary:$s,classification_metadata:{accepted_sha:$sha,tree_hash:$th},status:"open"}}}}' 2>/dev/null)"
    rm -rf "$TIERB_WORK/stage" "$w"; return 0
  fi
  TIERB_STATE=converged; rm -f "$MARKER_DIR/tier-b.refused" "$MARKER_DIR/tier-b.owed"
  tierb_record "$sha" "$th" "$n" "$w/plan" "$w"
  log "tier-b: CONVERGED $dst to accepted ${sha:-unknown} (tree ${th:0:12}, $n file(s) swapped, last-good kept in $TIERB_WORK/last-good)"
  while IFS=$'\t' read -r name u entry port rs; do
    st="$(unit_start_epoch "$u")"
    log "tier-b: $u loads $entry set $(tierb_listing "$dst" "$w/acl.$name" | sha256sum | cut -c1-12) = accepted, started $( [ -n "$st" ] && date -u -d "@$st" +%FT%TZ ) ($( [ "$rs" = 1 ] && echo restarted || echo 'unchanged, not restarted'))"
  done < "$w/plan"
  rm -rf "$TIERB_WORK/stage" "$w"; return 0
}
owed_restart_settle() {
  local v="$1" d="$2" unit="$3" port="$4" head="$5" prev_start="$6" ok=1 pin pin_m why
  OWED_HALT=0
  if [ -n "$port" ]; then ok=0; for _ in 1 2 3 4 5; do healthy "$port" && { ok=1; break; }; sleep 4; done; fi
  if [ "$ok" = 1 ]; then
    if [ -n "$head" ] && [ "${CLONE_HASH:-}" = "${RUNTIME_HASH:-x}" ]; then
      echo "$head" > "$LAST_GOOD_DIR/$v"
      log "$v: owed-settle: healthy after the owed restart; last-good = ${head:0:10}"
    fi
    declare -F restart_siblings >/dev/null 2>&1 && restart_siblings "$v" || true
    return 0
  fi
  OWED_HALT=1
  pin="$(cat "$LAST_GOOD_DIR/$v" 2>/dev/null || true)"
  pin_m="$(stat -c %Y "$LAST_GOOD_DIR/$v" 2>/dev/null || echo 0)"
  if [ -z "$pin" ] || [ -z "$prev_start" ] || [ "$pin_m" -lt "$prev_start" ]; then
    why="last-good ${pin:-<none>} was recorded before the replaced process started, so it does not name what that process ran; reverting to it would roll back every load since"
    [ -z "$prev_start" ] && why="the replaced process's start time was unreadable, so the last-good pin cannot be dated against it"
    log "$v: owed-settle: UNHEALTHY after the owed restart of ${head:0:10}; NOT reverting ($why); HALTING run"
    emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-unhealthy-$v\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$v unhealthy after an owed restart onto ${head:0:10}; not reverted: $why. Halted the sync run.\",\"status\":\"open\"}}}}"
    return 0
  fi
  log "$v: owed-settle: UNHEALTHY after the owed restart of ${head:0:10}; reverting to last-good ${pin:0:10} (recorded for the replaced process) and HALTING run"
  why=""
  if ! { if [ -n "${PULLSYNC_ACCEPTED_DIR:-}" ]; then bash "$MIRROR_BIN" "$v" "$CLONE_DIR" "$pin" "$pin"; else /usr/local/bin/mirror-to-live "$v" "$CLONE_DIR" "$pin" "$pin"; fi; }; then
    why="mirror-to-live of ${pin:0:10} failed"
  elif ! revert_target_hashes "$d" "$pin" "$RUNTIME_DIR/$v"; then
    why="$RT_WHY"
  elif [ "$RT_LIVE" != "$RT_WANT" ]; then
    why="live content ${RT_LIVE:0:10} != ${pin:0:10}'s tree ${RT_WANT:0:10}"
  fi
  echo "$(content_hash "$RUNTIME_DIR/$v" "$d")" > "$MARKER_DIR/$v.runtime-sha" 2>/dev/null || true
  systemctl restart "$unit" 2>/dev/null || true
  if [ -z "$why" ]; then
    log "$v: owed-settle: reverted to ${pin:0:10}, verified: live content == its tree"
    emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-unhealthy-$v\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$v unhealthy after an owed restart onto ${head:0:10}; reverted to ${pin:0:10} (live content verified against its tree) and halted the sync run\",\"status\":\"open\"}}}}"
  else
    log "$v: owed-settle: revert FAILED: $why; $unit is still serving unhealthy code from ${head:0:10} (pull-sync-revert-failed-$v)"
    emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-revert-failed-$v\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$v unhealthy after an owed restart onto ${head:0:10}; revert to ${pin:0:10} FAILED ($why); still running the unhealthy code; halted the sync run\",\"status\":\"open\"}}}}"
  fi
  return 0
}
runtime_behind_alarm() {
  local _rb_v="$1" _rb_ch="$2" _rb_rh="$3" _rb_head="$4" _rb_f="$MARKER_DIR/$1.runtime-behind-since" _rb_t0="" _rb_rt="" _rb_al="" _rb_max _rb_age _rb_verdict _rb_why
  { read -r _rb_t0 _rb_rt _rb_al < "$_rb_f"; } 2>/dev/null || true
  case "$_rb_t0" in ''|*[!0-9]*) _rb_t0="" ;; esac
  if [ "$_rb_ch" = "$_rb_rh" ]; then
    [ -f "$_rb_f" ] || return 0
    rm -f "$_rb_f" 2>/dev/null || true
    if [ "$_rb_al" = alarmed ]; then
      log "$_rb_v: the runtime matches the clone again at ${_rb_head:0:10} — closing pull-sync-runtime-behind-clone-$_rb_v"
      emit_gap "$(jq -n -c --arg v "$_rb_v" --arg head "${_rb_head:0:10}" \
        '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-runtime-behind-clone-" + $v),category:"systematic_failure",source:"substrate_detected",status:"closed",closed_reason:"runtime_converged",
          summary:("pull-sync: " + $v + "'"'"'s runtime matches its clone again at " + $head + "."),classification_metadata:{vessel:$v,head:$head,evidence:"runtime content hash equals the clone content hash"}}}}}' 2>/dev/null)"
    fi
    return 0
  fi
  if [ -z "$_rb_t0" ] || [ "$_rb_rt" != "$_rb_rh" ]; then
    _rb_t0=$(date +%s); _rb_al=""; echo "$_rb_t0 $_rb_rh" > "$_rb_f" 2>/dev/null || true
  fi
  tuning_param pull_sync.runtime_behind_clone_alarm_seconds 21600; _rb_max="${TP_VALUE:-21600}"
  case "$_rb_max" in ''|*[!0-9]*) _rb_max=21600 ;; esac
  _rb_age=$(( $(date +%s) - _rb_t0 ))
  [ "$_rb_age" -ge "$_rb_max" ] || return 0
  _rb_verdict="$(cat "$MARKER_DIR/$_rb_v.last-gate-verdict" 2>/dev/null || true)"
  _rb_why="$(jq -r '.why // empty' "$MARKER_DIR/$_rb_v.suite-wall" 2>/dev/null || true)"
  log "$_rb_v: !!! RUNTIME BEHIND CLONE for ${_rb_age}s (bound ${_rb_max}s): runtime ${_rb_rh:0:10}, clone ${_rb_ch:0:10} at ${_rb_head:0:10}; last gate verdict: ${_rb_verdict:-none recorded} — filing pull-sync-runtime-behind-clone-$_rb_v"
  emit_gap "$(jq -n -c --arg v "$_rb_v" --arg rt "${_rb_rh:0:10}" --arg ch "${_rb_ch:0:10}" --arg head "${_rb_head:0:10}" --argjson age "$_rb_age" --argjson max "$_rb_max" --arg verdict "$_rb_verdict" --arg why "$_rb_why" \
    '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-runtime-behind-clone-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",severity:"high",
      summary:("Repair needed: " + $v + "'"'"'s runtime (content " + $rt + ") has stayed behind its clone (content " + $ch + ", HEAD " + $head + ") for " + ($age|tostring) + "s, past pull_sync.runtime_behind_clone_alarm_seconds (" + ($max|tostring) + "). Whatever holds it, the runtime still runs old code. Last gate verdict: " + (if $verdict == "" then "none recorded" else $verdict end) + "."),
      classification_metadata:{vessel:$v,runtime_hash:$rt,clone_hash:$ch,head:$head,behind_seconds:$age,bound_seconds:$max,last_gate_verdict:$verdict,wall_why:$why,edit_site:"scripts/substrate/substrate-pull-sync.sh"}}}}}' 2>/dev/null)"
  [ "$_rb_al" = alarmed ] || echo "$_rb_t0 $_rb_rh alarmed" > "$_rb_f" 2>/dev/null || true
}
pin_running_baseline() {
  local v="$1" unit="$2" port="$3" head="$4" old start now
  [ -n "$head" ] || return 0
  old="$(cat "$LAST_GOOD_DIR/$v" 2>/dev/null || true)"
  [ "$old" != "$head" ] || return 0
  [ -n "$unit" ] && systemctl is-active --quiet "$unit" 2>/dev/null || return 0
  start="$(unit_start_epoch "$unit")"; [ -n "$start" ] || return 0
  now="$(date +%s)"
  [ $(( now - start )) -ge "${BASELINE_MIN_S:-300}" ] || return 0
  [ -d "$RUNTIME_DIR/$v/src" ] || return 0
  [ -z "$(find "$RUNTIME_DIR/$v/src" -type f -newermt "@$start" 2>/dev/null | head -1)" ] || return 0
  [ -z "$port" ] || healthy "$port" || return 0
  echo "$head" > "$LAST_GOOD_DIR/$v"
  log "$v: last-good baseline: ${head:0:10} has run healthy for $(( (now - start) / 60 )) min (the pin read ${old:0:10}); pinned"
}
content_hash_nontest() {
  [ -d "$1" ] || { echo none; return; }
  (cd "$1" && find src sql scripts -type f \( -name '*.ts' -o -name '*.json' -o -name '*.surql' -o -name '*.sh' \) \
     -not -path '*/node_modules/*' -not -name '*.test.ts' -not -name '*.spec.ts' -not -path '*/test/*' -not -path '*/tests/*' 2>/dev/null | sort | xargs -r md5sum | md5sum | cut -d' ' -f1)
}
clone_dep_missing() {
  local _cdm_d="$1" _cdm_n _cdm_s
  command -v jq >/dev/null 2>&1 || return 0
  jq -r '[(.dependencies // {}), (.devDependencies // {})] | add // {} | to_entries[] | "\(.key)\t\(.value)"' "$_cdm_d/package.json" 2>/dev/null | while IFS=$'\t' read -r _cdm_n _cdm_s; do
        [ -n "$_cdm_n" ] || continue
        if ! { [ -e "$_cdm_d/node_modules/$_cdm_n" ] || [ -L "$_cdm_d/node_modules/$_cdm_n" ]; }; then printf '%s\n' "$_cdm_n"; continue; fi
        case "$_cdm_s" in file:*) [ -z "$(file_dep_unbuilt "$_cdm_d/node_modules/$_cdm_n")" ] || printf '%s\n' "$_cdm_n" ;; esac
      done
}
file_dep_unbuilt() {
  local _fu_p
  [ -f "$1/package.json" ] && command -v jq >/dev/null 2>&1 || return 0
  jq -r '[(.main // empty), (.exports // {} | if type == "string" then . else (.. | objects | to_entries[] | select(.key != "types" and .key != "typings") | .value | strings) end)] | unique[]' "$1/package.json" 2>/dev/null \
    | while IFS= read -r _fu_p; do
        case "$_fu_p" in ''|/*|*..*|*'*'*) continue ;; esac
        _fu_p="${_fu_p#./}"
        [ -e "$1/$_fu_p" ] || printf '%s\n' "$_fu_p"
      done
}
build_file_dep() {
  local _bf_v="$1" _bf_n="$2" _bf_t="$3" _bf_log _bf_root _bf_rc _bf_left
  BD_WHY=""
  _bf_left="$(file_dep_unbuilt "$_bf_t")"
  [ -n "$_bf_left" ] || return 0
  case "$(realpath -m "$_bf_t" 2>/dev/null || echo "$_bf_t")/" in "$(realpath -m "${RUNTIME_DIR:-/nonexistent}" 2>/dev/null)"/*)
    BD_WHY="its entry point(s) $(printf '%s' "$_bf_left" | tr '\n' ' ' | sed 's/ $//') are missing and it is a runtime package under ${RUNTIME_DIR:-} (built by the image, never by pull-sync)"; return 1 ;;
  esac
  if [ -n "$(git -C "$_bf_t" ls-files -- $(printf '%s\n' "$_bf_left" | sed 's#/.*##' | sort -u) 2>/dev/null | head -1)" ]; then
    BD_WHY="its entry point(s) $(printf '%s' "$_bf_left" | tr '\n' ' ' | sed 's/ $//') are missing from TRACKED output in $_bf_t (a checkout problem, not a build to run)"; return 1
  fi
  jq -e '.scripts.build' "$_bf_t/package.json" >/dev/null 2>&1 || { BD_WHY="its entry point(s) $(printf '%s' "$_bf_left" | tr '\n' ' ' | sed 's/ $//') are missing and its package.json has no build script"; return 1; }
  if [ -n "${CD_BUDGET_CHECK:-}" ] && declare -F gate_left >/dev/null && [ "$(gate_left)" -lt $(( ${CLONE_DEPS_BUILD_TIMEOUT_SECONDS:-180} + 15 + ${SUITE_COST_S:-270} )) ]; then
    CD_BUDGET_SHORT="building file: dependency $_bf_n"; BD_WHY="not started: the time left cannot fit it"; return 1
  fi
  _bf_log="$(mktemp "${TMPDIR:-/tmp}/pullsync-depbuild-XXXXXX")"
  log "$_bf_v: file: dependency $_bf_n ($_bf_t) has no built output ($(printf '%s' "$_bf_left" | tr '\n' ' ' | sed 's/ $//')) — building it in its clone before installing a copy (scrubbed env, ${CLONE_DEPS_BUILD_TIMEOUT_SECONDS:-180}s bound)"
  if [ ! -d "$_bf_t/node_modules" ]; then clone_deps_install "$_bf_t" "$_bf_log" || true; fi
  _bf_root="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-root-XXXXXX")"
  (cd "$_bf_t" && scrubbed_env "$_bf_root" timeout --kill-after=15 "${CLONE_DEPS_BUILD_TIMEOUT_SECONDS:-180}" "$BUN_BIN" run build) >> "$_bf_log" 2>&1; _bf_rc=$?
  rm -rf "$_bf_root" 2>/dev/null || true
  _bf_left="$(file_dep_unbuilt "$_bf_t")"
  if [ "$_bf_rc" -eq 0 ] && [ -z "$_bf_left" ]; then log "$_bf_v: built file: dependency $_bf_n in its clone"; rm -f "$_bf_log"; return 0; fi
  BD_WHY="building it in its clone failed (rc=$_bf_rc)${_bf_left:+; still missing: $(printf '%s' "$_bf_left" | tr '\n' ' ' | sed 's/ $//')}; output tail: $(grep -v '^[[:space:]]*$' "$_bf_log" 2>/dev/null | tail -5 | tr '\n' '|' | cut -c1-400)"
  rm -f "$_bf_log"; return 1
}
clone_deps_install() {
  local _cdi_root _cdi_rc
  _cdi_root="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-root-XXXXXX")" || return 1
  (cd "$1" && scrubbed_env "$_cdi_root" timeout --kill-after=15 "${CLONE_DEPS_INSTALL_TIMEOUT_SECONDS:-180}" "$BUN_BIN" install --silent --no-save --ignore-scripts) >> "$2" 2>&1; _cdi_rc=$?
  rm -rf "$_cdi_root" 2>/dev/null || true
  return "$_cdi_rc"
}
clone_deps_gap() {
  local _cg_json
  _cg_json="$(jq -n -c --arg id "$1$2" --arg why "$3" --arg lead "$4" \
    '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"systematic_failure",source:"substrate_detected",status:"open",summary:($lead + " " + $why)}}}}' 2>/dev/null)" \
    || _cg_json="{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"$1$2\",\"category\":\"systematic_failure\",\"source\":\"substrate_detected\",\"status\":\"open\",\"summary\":\"$4\"}}}}"
  emit_gap "$_cg_json"
}
tree_digest() {
  [ -d "$1" ] || { echo none; return; }
  (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r md5sum) | md5sum | cut -d' ' -f1
}
clone_file_deps() {
  local _cf_d="${1%/}" _cf_n _cf_s
  command -v jq >/dev/null 2>&1 || return 0
  jq -r '[(.dependencies // {}), (.devDependencies // {})] | add // {} | to_entries[] | "\(.key)\t\(.value)"' "$_cf_d/package.json" 2>/dev/null | while IFS=$'\t' read -r _cf_n _cf_s; do
        [ -n "$_cf_n" ] || continue
        case "$_cf_s" in file:*) ;; *) continue ;; esac
        printf '%s\t%s\n' "$_cf_n" "$(realpath -m "$_cf_d/${_cf_s#file:}" 2>/dev/null || echo "$_cf_d/${_cf_s#file:}")"
      done
}
file_dep_identity() {
  local _fi_main _fi_dir
  _fi_main="$(jq -r '.main // "dist/index.js"' "$1/package.json" 2>/dev/null)"; _fi_main="${_fi_main#./}"
  _fi_dir="$(dirname "${_fi_main:-dist/index.js}")"
  case "$_fi_dir" in .|''|/*|*..*) _fi_dir=dist ;; esac
  printf '%s %s\n' "$(git -C "$1" rev-parse HEAD 2>/dev/null || echo no-git)" "$(tree_digest "$1/$_fi_dir")"
}
clone_shared_packages() {
  local _sp_link _sp_src
  [ -n "${RUNTIME_DIR:-}" ] && [ -n "${CLONE_DIR:-}" ] || return 0
  _sp_link="$(dirname "${CLONE_DIR%/}")/packages"; _sp_src="${RUNTIME_DIR%/}/packages"
  [ -d "$_sp_src" ] || return 0
  [ -e "$_sp_link" ] || [ -L "$_sp_link" ] && return 0
  ln -s "$_sp_src" "$_sp_link" 2>/dev/null && log "clone layout: linked $_sp_link -> $_sp_src (the shared packages file:../../packages/<pkg> names, as the runtime resolves them)"
  return 0
}
ensure_clone_deps() {
  local _cd_v="$1" _cd_d="${2%/}" _cd_mark _cd_fail _cd_hash _cd_why="" _cd_missing _cd_log _cd_rc _cd_dirty_before _cd_dirty_after
  local _cd_name _cd_target _cd_unres="" _cd_aside _cd_fhash="" _cd_ftime="" _cd_now _cd_fdeps
  CD_STATE=ok; CD_WHY=""
  [ -f "$_cd_d/package.json" ] || return 0
  _cd_mark="$MARKER_DIR/$_cd_v.clone-deps"; _cd_fail="$MARKER_DIR/$_cd_v.clone-deps-failed"
  _cd_aside="$MARKER_DIR/$_cd_v.node_modules-prev"
  rm -rf "$_cd_d/node_modules.pullsync-prev" 2>/dev/null || true
  clone_shared_packages
  _cd_fdeps="$(clone_file_deps "$_cd_d")"
  while IFS=$'\t' read -r _cd_name _cd_target; do
    [ -n "$_cd_name" ] && [ -d "$_cd_target" ] || continue
    if ! build_file_dep "$_cd_v" "$_cd_name" "$_cd_target"; then
      if [ -n "${CD_BUDGET_SHORT:-}" ]; then CD_STATE=deferred; CD_WHY="$CD_BUDGET_SHORT"; return 2; fi
      CD_STATE=failed; CD_WHY="file: dependency $_cd_name ($_cd_target) has no built output and $BD_WHY"
      log "$_cd_v: !!! CLONE DEPENDENCY UNBUILT — $CD_WHY; NOT converging $_cd_v this tick (its tests would fail to load on it and blind the gate)"
      clone_deps_gap pull-sync-clone-dep-unbuilt- "$(printf '%s' "$_cd_name" | tr -c 'A-Za-z0-9._-' '-')" "$CD_WHY." \
        "Repair needed: pull-sync cannot build the file: dependency $_cd_name in its clone, so $_cd_v (and every other dependant) would install an empty copy whose imports fail to load and blind the test gate; $_cd_v is not converged until it builds."
      return 1
    fi
  done <<< "$_cd_fdeps"
  _cd_hash="$(cat "$_cd_d/package.json" "$_cd_d/bun.lock" "$_cd_d/bun.lockb" 2>/dev/null | md5sum | cut -d' ' -f1)"
  if [ -n "$_cd_fdeps" ]; then
    _cd_hash="$( { echo "$_cd_hash"; while IFS=$'\t' read -r _cd_name _cd_target; do
        printf '%s %s %s\n' "$_cd_name" "$_cd_target" "$( [ -d "$_cd_target" ] && file_dep_identity "$_cd_target" || echo missing)"
      done <<< "$_cd_fdeps"; } | md5sum | cut -d' ' -f1)"
  fi
  command -v jq >/dev/null 2>&1 || log "$_cd_v: jq missing — clone dependency presence unchecked; installing only on a missing node_modules or a manifest change"
  _cd_missing="$(clone_dep_missing "$_cd_d")"
  if [ ! -d "$_cd_d/node_modules" ]; then
    _cd_why="node_modules missing"
  elif [ -n "$_cd_missing" ]; then
    _cd_why="declared dependencies absent from node_modules: $(printf '%s' "$_cd_missing" | tr '\n' ' ' | sed 's/ $//')"
  elif [ -f "$_cd_mark" ] && [ "$(cat "$_cd_mark" 2>/dev/null)" != "$_cd_hash" ]; then
    _cd_why="package.json/bun.lock${_cd_fdeps:+ or the HEAD/built output of a file: dependency} changed since the last clone install"
  elif [ ! -f "$_cd_mark" ] && [ -n "$_cd_fdeps" ]; then
    _cd_why="no install recorded and file: dependencies present (a directory copy cannot be dated)"
  fi
  if [ -z "$_cd_why" ]; then
    if [ ! -f "$_cd_mark" ]; then echo "$_cd_hash" > "$_cd_mark" 2>/dev/null || true; CD_STATE=adopted; fi
    rm -f "$_cd_fail" 2>/dev/null || true
    return 0
  fi
  while IFS=$'\t' read -r _cd_name _cd_target; do
    [ -n "$_cd_name" ] || continue
    [ -d "$_cd_target" ] || _cd_unres="${_cd_unres}${_cd_unres:+, }$_cd_name -> $_cd_target"
  done <<< "$_cd_fdeps"
  if [ -n "$_cd_unres" ]; then
    CD_STATE=failed; CD_WHY="install needed ($_cd_why) but file: dependency target(s) do not exist: $_cd_unres"
    log "$_cd_v: !!! CLONE DEPENDENCIES UNSATISFIABLE — $CD_WHY; not fabricating them, NOT converging $_cd_v this tick"
    clone_deps_gap pull-sync-clone-dep-target-missing- "$_cd_v" "$CD_WHY." \
      "Repair needed: pull-sync cannot satisfy $_cd_v's clone node_modules, so its test gate cannot measure the candidate and $_cd_v is not converged until it can. The clone layout must provide every file: dependency the manifest names (a sibling clone, or the shared packages directory at that relative path)."
    return 1
  fi
  [ -f "$_cd_fail" ] && { read -r _cd_fhash _cd_ftime < "$_cd_fail"; } 2>/dev/null || true
  _cd_now="$(date +%s)"
  case "$_cd_ftime" in ''|*[!0-9]*) _cd_ftime="" ;; esac
  if [ -n "$_cd_ftime" ] && [ "$_cd_fhash" = "$_cd_hash" ] && [ $((_cd_now - _cd_ftime)) -lt "${CLONE_DEPS_RETRY_BACKOFF_SECONDS:-3600}" ]; then
    CD_STATE=suppressed; CD_WHY="install suppressed (same manifest failed at $(date -u -d "@$_cd_ftime" -Iseconds 2>/dev/null || echo "$_cd_ftime"); retry after ${CLONE_DEPS_RETRY_BACKOFF_SECONDS:-3600}s or a package.json/bun.lock change)"
    log "$_cd_v: $CD_WHY — still NOT converging $_cd_v this tick ($_cd_why)"
    return 1
  fi
  if [ -n "${CD_BUDGET_CHECK:-}" ] && declare -F gate_left >/dev/null && [ "$(gate_left)" -lt $(( 2 * (${CLONE_DEPS_INSTALL_TIMEOUT_SECONDS:-180} + 15) + ${SUITE_COST_S:-270} )) ]; then
    CD_STATE=deferred; CD_WHY="the clone dependency install ($_cd_why)"; CD_BUDGET_SHORT="$CD_WHY"; return 2
  fi
  _cd_log="$(mktemp "${TMPDIR:-/tmp}/pullsync-clonedeps-XXXXXX")"
  _cd_dirty_before="$(git -C "$_cd_d" status --porcelain -- package.json bun.lock bun.lockb 2>/dev/null || true)"
  log "$_cd_v: clone node_modules does not satisfy its manifest ($_cd_why) — bun install in the clone before the test gate (scrubbed env, --ignore-scripts)"
  while IFS=$'\t' read -r _cd_name _cd_target; do
    case "$_cd_name" in ''|*..*|/*) continue ;; esac
    rm -rf "$_cd_d/node_modules/$_cd_name" 2>/dev/null || true
  done <<< "$_cd_fdeps"
  clone_deps_install "$_cd_d" "$_cd_log"; _cd_rc=$?
  _cd_missing="$(clone_dep_missing "$_cd_d")"
  if { [ "$_cd_rc" -ne 0 ] || [ -n "$_cd_missing" ]; } && [ -d "$_cd_d/node_modules" ]; then
    rm -rf "$_cd_aside" 2>/dev/null || true
    if mv "$_cd_d/node_modules" "$_cd_aside" 2>/dev/null; then
      log "$_cd_v: in-place clone install left it unsatisfied (rc=$_cd_rc) — retrying clean with the old node_modules moved aside to $_cd_aside"
      clone_deps_install "$_cd_d" "$_cd_log"; _cd_rc=$?
      _cd_missing="$(clone_dep_missing "$_cd_d")"
      if [ "$_cd_rc" -eq 0 ] && [ -z "$_cd_missing" ] && [ -d "$_cd_d/node_modules" ]; then
        rm -rf "$_cd_aside" 2>/dev/null || true
      else
        rm -rf "$_cd_d/node_modules" 2>/dev/null || true
        mv "$_cd_aside" "$_cd_d/node_modules" 2>/dev/null || true
      fi
    fi
  fi
  _cd_dirty_after="$(git -C "$_cd_d" status --porcelain -- package.json bun.lock bun.lockb 2>/dev/null || true)"
  if [ -z "$_cd_dirty_before" ] && [ -n "$_cd_dirty_after" ]; then
    git -C "$_cd_d" checkout -- package.json bun.lock bun.lockb >/dev/null 2>&1 || git -C "$_cd_d" checkout -- package.json bun.lock >/dev/null 2>&1 || true
    log "$_cd_v: clone install modified tracked manifests ($(printf '%s' "$_cd_dirty_after" | tr '\n' ' ')) — restored so the ff-only pull stays clean"
  fi
  if [ "$_cd_rc" -eq 0 ] && [ -z "$_cd_missing" ] && [ -d "$_cd_d/node_modules" ]; then
    echo "$_cd_hash" > "$_cd_mark" 2>/dev/null || true
    rm -f "$_cd_fail" 2>/dev/null || true
    CD_STATE=installed; CD_WHY="$_cd_why"
    log "$_cd_v: clone dependencies installed ($_cd_why)"
    rm -f "$_cd_log" 2>/dev/null || true
    return 0
  fi
  echo "$_cd_hash $_cd_now" > "$_cd_fail" 2>/dev/null || true
  CD_STATE=failed
  CD_WHY="clone bun install rc=$_cd_rc ($_cd_why)${_cd_missing:+; still missing: $(printf '%s' "$_cd_missing" | tr '\n' ' ' | sed 's/ $//')}; output tail: $(grep -v '^[[:space:]]*$' "$_cd_log" 2>/dev/null | tail -5 | tr '\n' '|' | cut -c1-400)"
  rm -f "$_cd_log" 2>/dev/null || true
  log "$_cd_v: !!! CLONE DEPENDENCY INSTALL FAILED — $CD_WHY; NOT converging $_cd_v this tick (its test gate cannot measure the candidate); this manifest is not retried for ${CLONE_DEPS_RETRY_BACKOFF_SECONDS:-3600}s unless it changes"
  clone_deps_gap pull-sync-clone-deps-install-failed- "$_cd_v" "$CD_WHY" \
    "Repair needed: pull-sync could not install $_cd_v's clone node_modules before its test gate, so it refused to converge $_cd_v (a gate over unloadable test files measures nothing)."
  return 1
}
ensure_clone_nested_deps() {
  local _nd_v="$1" _nd_d="${2%/}" _nd_decl="" _nd_scan="" _nd_n _nd_p _nd_lock _nd_mark _nd_fail _nd_hash _nd_why
  local _nd_missing _nd_log _nd_rc _nd_root _nd_fhash _nd_ftime _nd_now _nd_dirty_before _nd_dirty_after _nd_id
  CD_NESTED=""
  [ -d "$_nd_d" ] || return 0
  if [ -f "${INV:-}" ] && command -v jq >/dev/null 2>&1; then
    _nd_decl="$(jq -r --arg v "$_nd_v" '.vessels[]? | select(.repo == $v) | .nested_packages[]? | strings' "$INV" 2>/dev/null \
      | sed 's#/*$##; s#^\./##' | grep -vE '^$|^/|(^|/)\.\.(/|$)|(^|/)(node_modules|\.git|dist)(/|$)' | LC_ALL=C sort -u || true)"
  fi
  _nd_scan="$(find "$_nd_d" -mindepth 1 -maxdepth 3 \( -name node_modules -o -name .git -o -name dist \) -prune -o -name package.json -type f -print 2>/dev/null \
    | while IFS= read -r _nd_p; do
        _nd_p="$(dirname "$_nd_p")"
        [ "$_nd_p" = "$_nd_d" ] && continue
        { [ -f "$_nd_p/bun.lock" ] || [ -f "$_nd_p/bun.lockb" ] || [ -f "$_nd_p/package-lock.json" ]; } && printf '%s\n' "${_nd_p#"$_nd_d"/}"
      done | LC_ALL=C sort -u || true)"
  while IFS= read -r _nd_n; do
    [ -n "$_nd_n" ] || continue
    grep -qxF -- "$_nd_n" <<<"$_nd_decl" \
      || log "$_nd_v: nested package $_nd_n (package.json + lockfile) is NOT declared in the inventory's nested_packages for $_nd_v — not installed; its tests cannot resolve what only it declares (declare it in vessels.inventory.json)"
  done <<< "$_nd_scan"
  while IFS= read -r _nd_n; do
    [ -n "$_nd_n" ] || continue
    _nd_p="$_nd_d/$_nd_n"
    if [ ! -f "$_nd_p/package.json" ]; then log "$_nd_v: declared nested package $_nd_n has no package.json at this HEAD — nothing to install there"; continue; fi
    _nd_id="$(printf '%s' "$_nd_n" | tr -c 'A-Za-z0-9._-' '-')"
    _nd_mark="$MARKER_DIR/$_nd_v.nested-$_nd_id"; _nd_fail="$MARKER_DIR/$_nd_v.nested-$_nd_id-failed"
    for _nd_lock in bun.lock bun.lockb package-lock.json ""; do [ -n "$_nd_lock" ] && [ -f "$_nd_p/$_nd_lock" ] && break; done
    if [ -z "$_nd_lock" ]; then
      CD_WHY="declared nested package $_nd_n has package.json but no lockfile (bun.lock, bun.lockb or package-lock.json), so a frozen install is impossible"
      log "$_nd_v: !!! CLONE NESTED DEPENDENCY INSTALL FAILED — $CD_WHY; NOT converging $_nd_v this tick (tests resolving its dependencies would fail to load and blind the gate)"
      clone_deps_gap pull-sync-clone-nested-deps-install-failed- "$_nd_v" "$CD_WHY." \
        "Repair needed: pull-sync could not install $_nd_v's nested package $_nd_n before its test gate, so it refused to converge $_nd_v (a gate over unloadable test files measures nothing)."
      return 1
    fi
    _nd_hash="$(cat "$_nd_p/package.json" "$_nd_p/$_nd_lock" 2>/dev/null | md5sum | cut -d' ' -f1)"
    _nd_missing="$(clone_dep_missing "$_nd_p")"; _nd_why=""
    if [ ! -d "$_nd_p/node_modules" ]; then _nd_why="node_modules missing"
    elif [ -n "$_nd_missing" ]; then _nd_why="declared dependencies absent from node_modules: $(printf '%s' "$_nd_missing" | tr '\n' ' ' | sed 's/ $//')"
    elif [ "$(cat "$_nd_mark" 2>/dev/null)" != "$_nd_hash" ]; then _nd_why="package.json/$_nd_lock changed since the last install (or none recorded)"
    fi
    if [ -z "$_nd_why" ]; then CD_NESTED="${CD_NESTED}${CD_NESTED:+ }$_nd_n"; rm -f "$_nd_fail" 2>/dev/null || true; continue; fi
    _nd_fhash=""; _nd_ftime=""
    [ -f "$_nd_fail" ] && { read -r _nd_fhash _nd_ftime < "$_nd_fail"; } 2>/dev/null || true
    _nd_now="$(date +%s)"
    case "$_nd_ftime" in ''|*[!0-9]*) _nd_ftime="" ;; esac
    if [ -n "$_nd_ftime" ] && [ "$_nd_fhash" = "$_nd_hash" ] && [ $((_nd_now - _nd_ftime)) -lt "${CLONE_DEPS_RETRY_BACKOFF_SECONDS:-3600}" ]; then
      CD_WHY="nested package $_nd_n install suppressed (same manifest failed at $(date -u -d "@$_nd_ftime" -Iseconds 2>/dev/null || echo "$_nd_ftime"); retry after ${CLONE_DEPS_RETRY_BACKOFF_SECONDS:-3600}s or a package.json/$_nd_lock change)"
      log "$_nd_v: $CD_WHY — still NOT converging $_nd_v this tick ($_nd_why)"
      return 1
    fi
    if [ -n "${CD_BUDGET_CHECK:-}" ] && declare -F gate_left >/dev/null && [ "$(gate_left)" -lt $(( ${CLONE_DEPS_INSTALL_TIMEOUT_SECONDS:-180} + 15 + ${SUITE_COST_S:-270} )) ]; then
      CD_BUDGET_SHORT="the nested package $_nd_n install ($_nd_why)"; return 2
    fi
    _nd_log="$(mktemp "${TMPDIR:-/tmp}/pullsync-nesteddeps-XXXXXX")"
    _nd_dirty_before="$(git -C "$_nd_d" status --porcelain -- "$_nd_n/package.json" "$_nd_n/$_nd_lock" 2>/dev/null || true)"
    log "$_nd_v: nested package $_nd_n does not satisfy its manifest ($_nd_why) — bun install in $_nd_n before the test gate (scrubbed env, --frozen-lockfile, --ignore-scripts)"
    _nd_root="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-root-XXXXXX")" || return 1
    (cd "$_nd_p" && scrubbed_env "$_nd_root" timeout --kill-after=15 "${CLONE_DEPS_INSTALL_TIMEOUT_SECONDS:-180}" "$BUN_BIN" install --no-save --frozen-lockfile --ignore-scripts) >> "$_nd_log" 2>&1; _nd_rc=$?
    rm -rf "$_nd_root" 2>/dev/null || true
    _nd_dirty_after="$(git -C "$_nd_d" status --porcelain -- "$_nd_n/package.json" "$_nd_n/$_nd_lock" 2>/dev/null || true)"
    if [ -z "$_nd_dirty_before" ] && [ -n "$_nd_dirty_after" ]; then
      git -C "$_nd_d" checkout -- "$_nd_n/package.json" "$_nd_n/$_nd_lock" >/dev/null 2>&1 || true
      log "$_nd_v: nested install modified tracked manifests in $_nd_n — restored so the ff-only pull stays clean"
    fi
    _nd_missing="$(clone_dep_missing "$_nd_p")"
    if [ "$_nd_rc" -eq 0 ] && [ -z "$_nd_missing" ] && [ -d "$_nd_p/node_modules" ]; then
      echo "$_nd_hash" > "$_nd_mark" 2>/dev/null || true; rm -f "$_nd_fail" "$_nd_log" 2>/dev/null || true
      CD_NESTED="${CD_NESTED}${CD_NESTED:+ }$_nd_n"
      log "$_nd_v: nested package $_nd_n dependencies installed ($_nd_why)"
      continue
    fi
    echo "$_nd_hash $_nd_now" > "$_nd_fail" 2>/dev/null || true
    CD_WHY="nested package $_nd_n: bun install --frozen-lockfile rc=$_nd_rc ($_nd_why)${_nd_missing:+; still missing: $(printf '%s' "$_nd_missing" | tr '\n' ' ' | sed 's/ $//')}; output tail: $(sed 's/\x1b\[[0-9;]*m//g' "$_nd_log" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -5 | tr '\n' '|' | cut -c1-400)"
    rm -f "$_nd_log" 2>/dev/null || true
    log "$_nd_v: !!! CLONE NESTED DEPENDENCY INSTALL FAILED — $CD_WHY; NOT converging $_nd_v this tick (its test gate cannot measure the candidate); this manifest is not retried for ${CLONE_DEPS_RETRY_BACKOFF_SECONDS:-3600}s unless it changes"
    clone_deps_gap pull-sync-clone-nested-deps-install-failed- "$_nd_v" "$CD_WHY" \
      "Repair needed: pull-sync could not install $_nd_v's nested package $_nd_n before its test gate, so it refused to converge $_nd_v (a gate over unloadable test files measures nothing). A frozen-lockfile mismatch means the committed lockfile does not match its package.json: commit the updated lockfile."
    return 1
  done <<< "$_nd_decl"
  return 0
}
young_authoring_marker() {
  local _ya_mk
  for _ya_mk in "${AUTHORING_MARKER_DIR:-/workspace/authoring-inflight}"/*-"$1".json; do
    [ -f "$_ya_mk" ] && [ -n "$(find "$_ya_mk" -mmin "-${AUTHORING_MARKER_TTL_MIN:-40}" 2>/dev/null)" ] && { printf '%s\n' "$_ya_mk"; return 0; }
  done
  return 0
}
sync_clone_dist() {
  local _sc_v="$1" _sc_d="${2%/}" _sc_rt="$RUNTIME_DIR/$1" _sc_stage _sc_busy
  SCD_STATE=skipped
  [ -d "$_sc_rt/dist" ] && [ -f "$_sc_d/package.json" ] || return 1
  [ "$(cat "$LAST_GOOD_DIR/$_sc_v" 2>/dev/null)" = "$(git -C "$_sc_d" rev-parse HEAD 2>/dev/null)" ] || return 1
  [ -z "$(git -C "$_sc_d" ls-files -- dist 2>/dev/null | head -1)" ] || return 1
  if [ "$(tree_digest "$_sc_rt/dist")" = "$(tree_digest "$_sc_d/dist")" ]; then SCD_STATE=current; return 0; fi
  _sc_busy="$(young_authoring_marker "$_sc_v")"
  if [ -n "$_sc_busy" ]; then SCD_STATE=busy; log "$_sc_v: authoring run in flight ($(basename "$_sc_busy")) — not swapping its clone dist this tick"; return 1; fi
  _sc_stage="$MARKER_DIR/$_sc_v.clone-dist-stage"; rm -rf "$_sc_stage" 2>/dev/null || true
  if cp -a "$_sc_rt/dist" "$_sc_stage" 2>/dev/null && rm -rf "$_sc_d/dist" && mv "$_sc_stage" "$_sc_d/dist"; then
    SCD_STATE=copied
    log "$_sc_v: clone dist was not the credited build of ${_sc_rt##*/} at $(git -C "$_sc_d" rev-parse --short HEAD 2>/dev/null) — copied the runtime build in, so file: dependants in $CLONE_DIR resolve current code"
    return 0
  fi
  rm -rf "$_sc_stage" 2>/dev/null || true
  SCD_STATE=failed; log "$_sc_v: !!! could not copy the runtime dist into the clone — its file: dependants keep resolving a stale build"
  return 1
}
refresh_clone_dependants() {
  local _rd_v="$1" _rd_c _rd_busy _rd_u _rd_left _rd_need
  _rd_u="$(vessel_unit "$_rd_v")"
  [ -z "$_rd_u" ] || [ "${_rd_u%.service}" = "$_rd_u" ] || return 0
  grep -q '"build"[[:space:]]*:' "$RUNTIME_DIR/$_rd_v/package.json" 2>/dev/null || return 0
  sync_clone_dist "$_rd_v" "$2" || return 0
  BUN_BIN="${BUN_BIN:-/root/.bun/bin/bun}"
  [ -x "$BUN_BIN" ] || BUN_BIN="$(command -v bun 2>/dev/null || true)"
  [ -n "$BUN_BIN" ] || return 0
  : "${GATE_T0:=$(date +%s)}"
  _rd_need=$(( 2 * ${CLONE_DEPS_INSTALL_TIMEOUT_SECONDS:-180} + ${QUIESCE_MARGIN_S:-120} ))
  for _rd_c in $(grep -lE "\"file:[^\"]*/$_rd_v/?\"" "$CLONE_DIR"/*/package.json 2>/dev/null | xargs -r -n1 dirname | xargs -r -n1 basename); do
    [ "$_rd_c" = "$_rd_v" ] && continue
    _rd_left=$(( ${UNIT_TIMEOUT_S:-3600} - ( $(date +%s) - GATE_T0 ) - ${QUIESCE_MARGIN_S:-120} ))
    if [ "$_rd_left" -lt "$_rd_need" ]; then log "$_rd_v: clone dependant refresh deferred to next tick — tick budget left ${_rd_left}s (one install needs up to ${_rd_need}s)"; return 0; fi
    _rd_busy="$(young_authoring_marker "$_rd_c")"
    if [ -n "$_rd_busy" ]; then log "$_rd_c: authoring run in flight ($(basename "$_rd_busy")) — not refreshing its clone's $_rd_v copy this tick"; continue; fi
    ensure_clone_deps "$_rd_c" "$CLONE_DIR/$_rd_c" || true
    [ "$CD_STATE" = installed ] && log "$_rd_c: clone's file: copy of $_rd_v refreshed after $_rd_v's build moved"
  done
  return 0
}
unresolved_modules() {
  printf '%s' "$1" | sed 's/\x1b\[[0-9;]*m//g' | grep -oE "Cannot find (module|package) ['\"][^'\"]+['\"]" | sed -E "s/^Cannot find (module|package) ['\"]//; s/['\"]\$//" | sort -u || true
}
mirror_quiesce_drain() {
  local _mq_port="$2"
  QDIR="${QUIESCE_DIR:-/workspace/quiesce}"
  mkdir -p "$QDIR" 2>/dev/null || true
  quiesce_mark "$QDIR/$1"
  QWAIT="${QUIESCE_WAIT_S:-900}"; QSTEP=10; QSPENT=0
  NOW="$(curl -s --max-time 5 "http://127.0.0.1:$_mq_port/health" 2>/dev/null \
    | grep -o '"in_flight"[[:space:]]*:[[:space:]]*[0-9][0-9]*' | grep -o '[0-9]*$' | head -1)"
  NOW="${NOW:-0}"; case "$NOW" in *[!0-9]*) NOW=0 ;; esac
  log "$1: test gate done; $NOW unit(s) in flight — QUIESCED (admission closed) until the restart; waiting for them to finish rather than restarting into them"
  : "${GATE_T0:=$(date +%s)}" ; GATE_BUDGET_SECONDS="${GATE_BUDGET_SECONDS:-${UNIT_TIMEOUT_S:-3600}}"
  _Q_LEFT=$(( ${UNIT_TIMEOUT_S:-3600} - ( $(date +%s) - GATE_T0 ) - ${QUIESCE_MARGIN_S:-120} ))
  [ "$_Q_LEFT" -lt 0 ] && _Q_LEFT=0
  if [ "$QWAIT" -gt "$_Q_LEFT" ]; then
    log "$1: quiesce wait capped ${QWAIT}s -> ${_Q_LEFT}s by what remains of TimeoutStartSec (${UNIT_TIMEOUT_S:-3600}s) less a ${QUIESCE_MARGIN_S:-120}s margin — an uncapped wait outlives the unit and converges nothing"
    QWAIT="$_Q_LEFT"
  fi
  while [ "$NOW" -gt 0 ] && [ "$QSPENT" -lt "$QWAIT" ]; do
    sleep "$QSTEP"; QSPENT=$((QSPENT+QSTEP))
    NOW="$(curl -s --max-time 5 "http://127.0.0.1:$_mq_port/health" 2>/dev/null \
      | grep -o '"in_flight"[[:space:]]*:[[:space:]]*[0-9][0-9]*' | grep -o '[0-9]*$' | head -1)"
    NOW="${NOW:-0}"; case "$NOW" in *[!0-9]*) NOW=0 ;; esac
    [ "$NOW" -eq 0 ] && break
  done
  if [ "${NOW:-0}" -eq 0 ]; then
    log "$1: drained to 0 in ${QSPENT}s under quiesce — converging with NOTHING in flight, so no run is lost and its outcome stays attributable"
  else
    log "$1: still $NOW in flight after ${QSPENT}s of quiesce (bound ${QWAIT}s) — converging anyway unless it is still progressing (decided at the restart); otherwise that run IS lost and its outcome will not be attributable"
    Q_BOUND=1
  fi
  quiesce_mark "$QDIR/$1"
  Q_HELD="$QDIR/$1"
}
link_entry_state() {
  local _le_src="$RUNTIME_DIR/$1/dist" _le_e="${2%/}" _le_real _le_f _le_r _le_bad=""
  LE_STATE=ok; LE_WHY=""; LE_SAME=0
  if [ ! -e "$_le_e/dist" ] && [ ! -L "$_le_e/dist" ] && [ ! -L "$_le_e" ]; then LE_STATE=absent; LE_WHY="no dist entry under node_modules (nothing installed to audit)"; return 0; fi
  if [ ! -s "$_le_src/index.js" ] || ! _le_real="$(realpath -e "$_le_src" 2>/dev/null)"; then LE_STATE=refuse; LE_WHY="the shared build $_le_src is absent or unbuilt (no index.js)"; return 0; fi
  if [ ! -d "$_le_e" ]; then LE_STATE=refuse; LE_WHY="entry $_le_e is not a directory (dangling link or file)"; return 0; fi
  if [ -L "$_le_e/dist" ] || [ -L "$_le_e" ]; then
    _le_r="$(realpath -e "$_le_e/dist" 2>/dev/null || true)"
    if [ "$_le_r" = "$_le_real" ]; then LE_SAME=1; return 0; fi
  fi
  if [ ! -d "$_le_e/dist" ] || [ ! -r "$_le_e/dist" ] || [ ! -x "$_le_e/dist" ]; then LE_STATE=refuse; LE_WHY="entry $_le_e/dist is not a readable directory"; return 0; fi
  while IFS= read -r -d '' _le_r; do
    case "$_le_r" in
      "$_le_real"/*) [ -e "$_le_r" ] || _le_bad="${_le_bad:-a dangling link to ${_le_r#"$_le_real"/}}" ;;
      *) _le_bad="${_le_bad:-$_le_r is a copy, not a link into the shared build}" ;;
    esac
  done < <(cd "$_le_e/dist" && find . -mindepth 1 \( -type f -o -type l \) -print0 2>/dev/null | xargs -0 -r realpath -z -m -- 2>/dev/null)
  if [ -z "$_le_bad" ]; then
    while IFS= read -r -d '' _le_f; do
      [ -e "$_le_e/dist/${_le_f#./}" ] || { _le_bad="${_le_f#./} is missing"; break; }
    done < <(cd "$_le_real" && find . -type f -print0 2>/dev/null)
  fi
  [ "$(cd "$_le_e/dist" && find -L . -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r md5sum | md5sum | cut -d' ' -f1)" = "$(tree_digest "$_le_real")" ] && LE_SAME=1
  [ -z "$_le_bad" ] || { LE_STATE=relink; LE_WHY="$_le_bad"; }
  return 0
}
shared_package_relink() {
  local _sr_src="$RUNTIME_DIR/$1/dist" _sr_e="${2%/}" _sr_stage _sr_f _sr_bad=""
  SPR_STALE=""; SPR_WHY=""
  _sr_stage="$_sr_e/.dist.relink"; rm -rf "$_sr_stage" 2>/dev/null
  mkdir -p "$_sr_stage" 2>/dev/null || { SPR_WHY="cannot create $_sr_stage"; return 1; }
  while IFS= read -r -d '' _sr_f; do
    _sr_f="${_sr_f#./}"
    if [ -d "$_sr_src/$_sr_f" ] && [ ! -L "$_sr_src/$_sr_f" ]; then mkdir -p "$_sr_stage/$_sr_f" 2>/dev/null || { _sr_bad="mkdir $_sr_f"; break; }
    else ln -s "$_sr_src/$_sr_f" "$_sr_stage/$_sr_f" 2>/dev/null || { _sr_bad="ln $_sr_f"; break; }; fi
  done < <(cd "$_sr_src" && find . -mindepth 1 -print0 2>/dev/null | LC_ALL=C sort -z)
  if [ -n "$_sr_bad" ] || [ ! -L "$_sr_stage/index.js" ]; then rm -rf "$_sr_stage" 2>/dev/null; SPR_WHY="staging the link layout failed (${_sr_bad:-no index.js})"; return 1; fi
  SPR_STALE="$(dirname "$_sr_e")/.$(basename "$_sr_e").stale-$(date -u +%Y%m%dT%H%M%SZ)"
  [ -e "$SPR_STALE" ] && SPR_STALE="$SPR_STALE-$$"
  if ! { mkdir -p "$SPR_STALE" && mv "$_sr_e/dist" "$SPR_STALE/dist"; } 2>/dev/null; then
    rm -rf "$_sr_stage" 2>/dev/null; rmdir "$SPR_STALE" 2>/dev/null; SPR_STALE=""; SPR_WHY="could not move the old dist aside"; return 1
  fi
  if ! mv "$_sr_stage" "$_sr_e/dist" 2>/dev/null; then
    mv "$SPR_STALE/dist" "$_sr_e/dist" 2>/dev/null; rmdir "$SPR_STALE" 2>/dev/null; rm -rf "$_sr_stage" 2>/dev/null
    SPR_STALE=""; SPR_WHY="could not move the link layout in (old dist put back)"; return 1
  fi
  return 0
}
LA_OK=0; LA_RELINKED=0; LA_DEFERRED=0; LA_REFUSED=0; LA_ABSENT=0; LA_REFUSED_LIST=""
shared_package_link_audit() {
  local GATE_T0="${GATE_T0:-${PULLSYNC_T0:-$(date +%s)}}"
  local _la_v _la_d _la_c _la_cpkg _la_e _la_pb _la_cu _la_cp _la_n _la_nf _la_fail _la_dig _la_drain _la_ok _la_halt _la_why
  LA_OK=0; LA_RELINKED=0; LA_DEFERRED=0; LA_REFUSED=0; LA_ABSENT=0; LA_REFUSED_LIST=""
  for _la_d in "$RUNTIME_DIR"/*/; do
    _la_v="$(basename "$_la_d")"
    case "$_la_v" in *-mitosis-*|packages) continue ;; esac
    grep -q '"build"[[:space:]]*:' "$_la_d/package.json" 2>/dev/null || continue
    _la_cu="$(vessel_unit "$_la_v")"
    [ -z "$_la_cu" ] || [ "${_la_cu%.service}" = "$_la_cu" ] || continue
    _la_halt=""
    for _la_c in $(grep -lE "file:[^\"]*/$_la_v\"" "$RUNTIME_DIR"/*/package.json 2>/dev/null | xargs -r -n1 dirname | xargs -r -n1 basename | grep -vx "$_la_v"); do
      _la_cpkg="$(sed -nE 's/.*"([^"]+)"[[:space:]]*:[[:space:]]*"file:[^"]*\/'"$_la_v"'".*/\1/p' "$RUNTIME_DIR/$_la_c/package.json" 2>/dev/null | head -1)"
      [ -n "$_la_cpkg" ] || continue
      _la_e="$RUNTIME_DIR/$_la_c/node_modules/$_la_cpkg"; _la_pb="$(basename "$_la_cpkg")"
      _la_nf="$MARKER_DIR/$_la_c.link-audit-$_la_pb.deferrals"; _la_fail="$MARKER_DIR/$_la_c.link-audit-$_la_pb.failed"
      link_entry_state "$_la_v" "$_la_e"
      case "$LE_STATE" in
        ok) rm -f "$_la_nf" "$_la_fail" 2>/dev/null; LA_OK=$((LA_OK+1)); log "link-audit: $_la_c $_la_cpkg ok"; continue ;;
        absent) LA_ABSENT=$((LA_ABSENT+1)); log "link-audit: $_la_c $_la_cpkg absent — $LE_WHY"; continue ;;
      esac
      _la_why="$LE_WHY"
      _la_dig="$(tree_digest "$RUNTIME_DIR/$_la_v/dist")"
      if [ "$LE_STATE" = relink ] && [ -n "$_la_halt" ]; then
        LE_STATE=refuse; _la_why="$_la_why; another consumer of $_la_v came up unhealthy on this build this tick, so no further consumer is relinked"
      elif [ "$LE_STATE" = relink ] && [ -s "$_la_fail" ] && [ "$(cat "$_la_fail" 2>/dev/null)" = "$_la_dig" ]; then
        LE_STATE=refuse; _la_why="$_la_why; a relink onto this same build (${_la_dig:0:10}) left $_la_c unhealthy and was restored, so it is not retried until the build moves"
      fi
      if [ "$LE_STATE" = relink ] && [ "$LE_SAME" = 1 ]; then
        if shared_package_relink "$_la_v" "$_la_e"; then
          rm -f "$_la_nf" "$_la_fail" 2>/dev/null; LA_RELINKED=$((LA_RELINKED+1))
          log "link-audit: $_la_c $_la_cpkg relinked ($_la_why; content identical to the shared build, no restart; old copy at $SPR_STALE)"; continue
        fi
        LE_STATE=refuse; _la_why="$_la_why; $SPR_WHY"
      fi
      if [ "$LE_STATE" = relink ]; then
        _la_cu="$(vessel_unit "$_la_c")"; _la_cp="$(health_port "$_la_c")"
        if [ -z "$_la_cu" ] || [ "${_la_cu%.service}" = "$_la_cu" ] || ! systemctl is-active "$_la_cu" >/dev/null 2>&1; then
          if shared_package_relink "$_la_v" "$_la_e"; then
            rm -f "$_la_nf" 2>/dev/null; LA_RELINKED=$((LA_RELINKED+1))
            log "link-audit: $_la_c $_la_cpkg relinked ($_la_why; no active service unit, so nothing to restart; old copy at $SPR_STALE)"; continue
          fi
          LE_STATE=refuse; _la_why="$_la_why; $SPR_WHY"
        fi
      fi
      if [ "$LE_STATE" = relink ]; then
        _la_n="$(cat "$_la_nf" 2>/dev/null || echo 0)"; case "$_la_n" in ''|*[!0-9]*) _la_n=0 ;; esac
        restart_age_defer "$_la_cp" "$_la_n"; _la_drain=""
        if [ "$RA_PROBE" = 1 ]; then
          LA_DEFERRED=$((LA_DEFERRED+1))
          log "link-audit: $_la_c $_la_cpkg deferred — $_la_why; $RA_WHY; nothing touched"; continue
        elif [ "$RA_DEFER" = 1 ] && [ "$_la_n" -lt "${RESTART_DEFER_MAX:-3}" ] 2>/dev/null; then
          echo "$((_la_n + 1))" > "$_la_nf" 2>/dev/null || true; LA_DEFERRED=$((LA_DEFERRED+1))
          log "link-audit: $_la_c $_la_cpkg deferred — $_la_why; the relink needs a restart and $RA_WHY; nothing touched, owed to a later tick ($((_la_n + 1))/${RESTART_DEFER_MAX:-3})"; continue
        elif [ "$RA_DEFER" = 1 ] || { [ -n "$RA_INFLIGHT" ] && [ "$RA_INFLIGHT" -gt 0 ] 2>/dev/null; }; then
          _la_drain=1
        fi
        if [ -n "$_la_drain" ] && ! quiesce_drain "$_la_c" "$_la_cp"; then
          echo "$((_la_n + 1))" > "$_la_nf" 2>/dev/null || true; LA_DEFERRED=$((LA_DEFERRED+1))
          log "link-audit: $_la_c $_la_cpkg deferred — $_la_why; the drain did not reach 0 ($QD_WHY), so the link audit does NOT restart it; admission reopened, owed to a later tick"; continue
        fi
        if ! shared_package_relink "$_la_v" "$_la_e"; then
          LE_STATE=refuse; _la_why="$_la_why; $SPR_WHY"
        else
          restart_breadcrumb "$_la_c" "link audit relinked $_la_cpkg to the shared build" "${RA_INFLIGHT:-0}"
          systemctl restart "$_la_cu" 2>/dev/null || true; sleep "$STAGGER_SECONDS"
          _la_ok=1
          if [ -n "$_la_cp" ]; then _la_ok=0; for _ in 1 2 3 4 5; do healthy "$_la_cp" && { _la_ok=1; break; }; sleep 4; done; fi
          rm -f "$_la_nf" 2>/dev/null
          if [ "$_la_ok" = 1 ]; then
            rm -f "$_la_fail" 2>/dev/null; restart_siblings "$_la_c" "$_la_cu"; LA_RELINKED=$((LA_RELINKED+1))
            log "link-audit: $_la_c $_la_cpkg relinked ($_la_why; restarted onto the shared build, healthy; old copy at $SPR_STALE)"; continue
          fi
          rm -rf "$_la_e/dist" 2>/dev/null; mv "$SPR_STALE/dist" "$_la_e/dist" 2>/dev/null && rmdir "$SPR_STALE" 2>/dev/null
          systemctl restart "$_la_cu" 2>/dev/null || true
          echo "$_la_dig" > "$_la_fail" 2>/dev/null || true; _la_halt=1
          LE_STATE=refuse; _la_why="$_la_why; relinked and restarted, but $_la_c came up UNHEALTHY, so its old copy was restored and it was restarted again"
        fi
      fi
      LA_REFUSED=$((LA_REFUSED+1)); LA_REFUSED_LIST="${LA_REFUSED_LIST:+$LA_REFUSED_LIST }$_la_c:$_la_pb"
      log "link-audit: $_la_c $_la_cpkg refused — $_la_why"
      emit_gap "$(jq -n -c --arg id "pull-sync-link-audit-refused-$_la_c-$_la_pb" --arg c "$_la_c" --arg p "$_la_cpkg" --arg v "$_la_v" --arg w "$_la_why" \
        '{impulse:{pointer:{type:"substrateGap_write",gap:{id:$id,category:"service_failure",source:"substrate_detected",status:"open",
          summary:("pull-sync link audit: the node_modules entry of " + $c + " for " + $p + " does not resolve into the shared build of " + $v + ", and it could not be relinked safely: " + $w + ". Until it is, " + $c + " runs (and its landings typecheck against) a copy that the fan-out cannot update."),
          classification_metadata:{consumer:$c,package:$p,package_vessel:$v,why:$w}}}}}' 2>/dev/null)"
    done
  done
  jq -n -c --arg at "$(date -Iseconds)" --argjson ok "$LA_OK" --argjson re "$LA_RELINKED" --argjson de "$LA_DEFERRED" --argjson rf "$LA_REFUSED" --argjson ab "$LA_ABSENT" --arg l "$LA_REFUSED_LIST" \
    '{at:$at, ok:$ok, relinked:$re, deferred:$de, refused:$rf, absent:$ab, refused_entries:($l | split(" ") | map(select(. != "")))}' \
    > "$MARKER_DIR/link-audit.json.new" 2>/dev/null && mv -f "$MARKER_DIR/link-audit.json.new" "$MARKER_DIR/link-audit.json" 2>/dev/null || rm -f "$MARKER_DIR/link-audit.json.new" 2>/dev/null
  return 0
}
pass_order() {
  local _po_d _po_s _po_v _po_st
  for _po_d in "$CLONE_DIR"/*/; do
    _po_v="$(basename "$_po_d")"; _po_st=1
    [ -s "$MARKER_DIR/$_po_v.testgate-starved" ] && _po_st=0
    [ "$_po_st" = 0 ] || [ -s "$MARKER_DIR/$_po_v.testgate-budget-defers" ] || continue
    _po_s="$(cat "$MARKER_DIR/$_po_v.testgate-slot" 2>/dev/null || echo 0)"
    case "$_po_s" in ''|*[!0-9]*) _po_s=0 ;; esac
    printf '%s\t%s\t%s\n' "$_po_st" "$_po_s" "$_po_d"
  done | sort -s -n -k1,1 -k2,2 | cut -f3-
  for _po_d in "$CLONE_DIR"/*/; do
    _po_v="$(basename "$_po_d")"
    [ -s "$MARKER_DIR/$_po_v.testgate-budget-defers" ] || [ -s "$MARKER_DIR/$_po_v.testgate-starved" ] || printf '%s\n' "$_po_d"
  done
  return 0
}
synced=0; skipped=0; deferred=0; failed=0
shared_package_link_audit; failed=$((failed + LA_REFUSED))
mapfile -t PASS_ORDER < <(pass_order)
for d in "${PASS_ORDER[@]}"; do
  quiesce_release
  carry_pass_begin "$d"
  v="$(basename "$d")"
  [ -d "$d/.git" ] || continue
  if probe_window_open; then
    [ -n "${PW_LOGGED:-}" ] || { log "$PW_WHY open on this node — holding ALL vessel convergence (no fetch, mirror or restart) until it closes"; PW_LOGGED=1; }
    release_carried_hold "$v" "$PW_WHY is open: the restart cannot be taken until it closes, and closed admission would refuse the probes' own work"
    skipped=$((skipped+1)); continue
  fi
  # 1. Fetch + classify vs origin.
  if ! git -C "$d" fetch -q origin "$BRANCH" 2>/dev/null; then log "$v: fetch failed (network/PAT?) — skipping"; skipped=$((skipped+1)); continue; fi
  HEAD="$(git -C "$d" rev-parse HEAD 2>/dev/null || true)"
  REMOTE="$(git -C "$d" rev-parse "origin/$BRANCH" 2>/dev/null || true)"
  [ -n "$HEAD" ] && [ -n "$REMOTE" ] || { skipped=$((skipped+1)); continue; }
  if [ "$HEAD" != "$REMOTE" ]; then
    if git -C "$d" merge-base --is-ancestor "origin/$BRANCH" HEAD 2>/dev/null; then
      log "$v: clone ahead of origin (unpushed cutover commits) — leaving for the push side"
      skipped=$((skipped+1)); continue
    elif git -C "$d" merge-base --is-ancestor HEAD "origin/$BRANCH" 2>/dev/null; then
      git -C "$d" reset --hard -q HEAD 2>/dev/null || true
      git -C "$d" clean -fd -q 2>/dev/null || true
      git -C "$d" checkout -q "$BRANCH" 2>/dev/null || git -C "$d" checkout -qB "$BRANCH" "origin/$BRANCH" 2>/dev/null || true
      if ! git -C "$d" pull --ff-only --no-rebase -q origin "$BRANCH" 2>/dev/null; then log "$v: ff-only pull failed — skipping"; skipped=$((skipped+1)); continue; fi
      HEAD="$(git -C "$d" rev-parse HEAD)"
    else
      SELF_ID="${SUBSTRATE_GIT_AUTHOR_NAME:-Substrate Autonomous}"
      SYS_ID="$(git -C "$d" config user.name 2>/dev/null || true)"
      FOREIGN=""
      while IFS= read -r ident; do
        [ -n "$ident" ] || continue
        [ "$ident" = "$SELF_ID" ] && continue
        [ -n "$SYS_ID" ] && [ "$ident" = "$SYS_ID" ] && continue
        FOREIGN="$ident"; break
      done < <(git -C "$d" log --format='%an%n%cn' "origin/$BRANCH..HEAD" 2>/dev/null | sort -u)
      REBASED=""
      if [ -z "$FOREIGN" ]; then
        git -C "$d" reset --hard -q HEAD 2>/dev/null || true
        git -C "$d" clean -fd -q 2>/dev/null || true
        if git -C "$d" pull --rebase -q origin "$BRANCH" 2>/dev/null && git -C "$d" push -q origin "HEAD:$BRANCH" 2>/dev/null; then
          REBASED=1
          HEAD="$(git -C "$d" rev-parse HEAD)"
          log "$v: DIVERGED with only substrate-authored local commits — rebased onto origin/$BRANCH and pushed (now ${HEAD:0:10})"
        fi
      fi
      if [ -z "$REBASED" ]; then
        CONFLICT_FILES="$(git -C "$d" diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
        git -C "$d" rebase --abort >/dev/null 2>&1 || true
        if [ -n "$FOREIGN" ]; then
          REASON="local-only commits include non-substrate author/committer '$(echo "$FOREIGN" | tr -d '"\\')' — refusing to auto-rebase"
        elif [ -n "$CONFLICT_FILES" ]; then
          REASON="auto-rebase hit conflicts in: $CONFLICT_FILES — rebase aborted cleanly"
        else
          REASON="auto-rebase/push failed (push rejection or transport) — rebase aborted cleanly"
        fi
        log "$v: clone DIVERGED from origin/$BRANCH — $REASON (substrateGap)"
        emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-diverged-$v\",\"category\":\"source_divergence\",\"source\":\"substrate_detected\",\"summary\":\"$v clone at $CLONE_DIR diverged from origin/$BRANCH; $REASON; pull-sync refuses to force — needs triage\",\"status\":\"open\"}}}}"
        failed=$((failed+1)); continue
      fi
    fi
  fi
  # 2. Mirror when the live runtime's CONTENT lags the clone. A marker that
  # records a git sha can lie about a tree it doesn't describe (marker == HEAD
  # while /vessels never received the mirror -> stale runtime forever); so the
  # skip decision compares the trees themselves, and the marker records the
  # last ATTEMPTED content hash — its only remaining job is re-attempt
  # suppression after an unhealthy revert (the substrateGap owns escalation).
  MARKER="$MARKER_DIR/$v.sha"
  LAST="$(cat "$MARKER" 2>/dev/null || true)"
  CLONE_HASH="$(content_hash "$d")"
  [ -d "$RUNTIME_DIR/$v" ] || { echo "$CLONE_HASH" > "$MARKER"; continue; }  # not part of this runtime
  RUNTIME_HASH="$(content_hash "$RUNTIME_DIR/$v" "$d")"
  # dist-freshness retry: a shared package whose src is already mirrored but whose
  # last fan-out was rolled back (an unhealthy consumer) leaves dist STALE vs src
  # with no retry — the src-only comparison below never re-enters 2c. Detect the
  # skew (last successful fan-out HEAD != current HEAD) and force a re-fan-out,
  # suppressed to once per HEAD via $v.fanout-fail so a persistently-unhealthy
  # consumer cannot cause a rebuild/revert loop (a new src change clears it).
  DIST_RETRY=""; TG_GATE_ONLY=""
  SELF_UNIT="$(vessel_unit "$v")"
  # A vessel no inventory names any more (retired since its clone was made) has no unit by the inventory, which reads
  # as a shared package with no unit of its own, so the masked check below never saw it: its leftover clone was
  # fetched and its suite run every tick, holding the gate lock. Its unit by name, when that unit is masked, is the
  # unit the check reads. A shared package has no unit of its own name, so nothing changes for one.
  [ -z "$SELF_UNIT" ] && [ "$(systemctl is-enabled "$v.service" 2>/dev/null)" = masked ] && SELF_UNIT="$v.service"
  # A MASKED VESSEL MUST NOT BE CONVERGED AT ALL — NOT EVEN TESTED.
  #
  # The re-attempt suppression below already refuses to re-mirror a masked vessel,
  # but that only fires when the content is UNCHANGED. Give a masked vessel a NEW
  # commit and it sails past, straight into the test gate at 3-pre, which runs the
  # CLONE's suite before deciding anything.
  #
  # Measured on this spoke, one tick after the suppression fix landed:
  #
  #   11:52:22  activity-api: ... is MASKED — keeping suppression ...
  #   [11 minutes of silence]
  #   CGroup: ... timeout 240 /root/.bun/bin/bun test   (cwd /workspace/git/vessels/activity-api)
  #           CPU: 5.2s across 11 minutes, 6 open sockets
  #
  # activity-api's suite blocks on services that do not run here — because the unit
  # is masked — so the gate burns the whole per-tick budget on a vessel this
  # deployment will never start, and the unit is SIGKILLed at TimeoutStartSec before
  # the vessels that DO run are reached. Same starvation as before, one step earlier
  # in the loop.
  #
  # Skipping is safe and complete: mirroring source for a unit that cannot start
  # changes nothing observable, and if the role later unmasks it, the very next tick
  # converges it normally because this test is evaluated fresh each pass.
  if [ -n "$SELF_UNIT" ] && [ "${SELF_UNIT%.service}" != "$SELF_UNIT" ] \
     && [ "$(systemctl is-enabled "$SELF_UNIT" 2>/dev/null)" = masked ]; then
    log "$v: SKIPPED — $SELF_UNIT is MASKED on this deployment; not fetching, not testing, not mirroring (its suite would spend the tick budget on a vessel that cannot start)"
    release_carried_hold "$v" "$SELF_UNIT is MASKED, so nothing will restart it"
    skipped=$((skipped+1)); continue
  fi
  runtime_behind_alarm "$v" "$CLONE_HASH" "$RUNTIME_HASH" "$HEAD"   # before every hold below, so each one is covered
  if { [ -z "$SELF_UNIT" ] || [ "${SELF_UNIT%.service}" = "$SELF_UNIT" ]; } \
     && [ -d "$RUNTIME_DIR/$v/dist" ] \
     && grep -q '"build"[[:space:]]*:' "$RUNTIME_DIR/$v/package.json" 2>/dev/null \
     && [ "$(cat "$LAST_GOOD_DIR/$v" 2>/dev/null || true)" != "$HEAD" ] \
     && [ "$(cat "$MARKER_DIR/$v.fanout-fail" 2>/dev/null || true)" != "$HEAD" ]; then
    DIST_RETRY=1
  fi
  # AN OWED RESTART OUTRANKS THE CONTENT SHORT-CIRCUIT. Content is already equal by
  # the time a restart is owed (the mirror ran), so without this the vessel is skipped
  # forever and mirrored code is never loaded. Bun does not hot-reload, and no health
  # signal can see the difference: the discriminator is unit start time vs file mtime.
  #
  # OWED MEANS OWED, WHATEVER THE CONTENT IS NOW. The marker used to count only when
  # it equalled the current CLONE_HASH, but the clone can move between the hash and
  # the mirror in the same tick (the mirror copies the newer commit). The marker then
  # named a hash that no longer exists, never matched again, and the restart was
  # stranded: measured, development-vessel deferred at 10:52, later ticks
  # said nothing, and the unit kept serving 10:26 code under green health. A restart
  # loads whatever is on disk, so any recorded marker is owed. And because a marker
  # can be lost by any other path too, the effect is checked directly: non-test
  # runtime content that changed while the unit kept running means the loaded code
  # is not the code on disk, and that alone owes a restart (loaded_code_stale).
  PENDING_FILE="$MARKER_DIR/$v.restart-pending"
  # When the restart was first owed (epoch s), for the max-hold bound below. The pending marker cannot be
  # the clock: the mirror path rewrites it on every deferral. A clock with no pending marker is stale.
  OWED_SINCE_FILE="$MARKER_DIR/$v.restart-owed-since"
  CARRY_PASS_V=""; CARRY_HANDLED="${CARRY_HANDLED:-} $v"   # the owed path below owns the carried hold now
  P_CARRY_FILE="$MARKER_DIR/$v.quiesce-carry"
  if [ ! -s "$PENDING_FILE" ]; then   # nothing owed: no hold clock, and no carried admission hold
    rm -f "$OWED_SINCE_FILE" 2>/dev/null || true
    if [ -s "$P_CARRY_FILE" ]; then
      log "$v: dropping a carried quiesce hold — no restart is owed any more; admission reopened"
      rm -f "$(cat "$P_CARRY_FILE" 2>/dev/null)" "$P_CARRY_FILE" 2>/dev/null || true
    fi
  fi
  P_UNIT="$(vessel_unit "$v")"; P_OWED=""
  if [ -s "$PENDING_FILE" ]; then
    P_OWED="restart recorded as pending (for content $(cut -c1-10 < "$PENDING_FILE" 2>/dev/null); clone now ${CLONE_HASH:0:10})"
  elif [ -n "$P_UNIT" ] && systemctl is-active --quiet "$P_UNIT" 2>/dev/null \
       && loaded_code_stale "$v" "$RUNTIME_DIR/$v" "$P_UNIT"; then
    P_OWED="loaded code is older than the code on disk ($LCS_WHY)"
    echo "$CLONE_HASH" > "$PENDING_FILE" 2>/dev/null || true
  fi
  if [ -n "$P_OWED" ]; then
    P_PORT="$(health_port "$v")"
    P_DEFER_FILE="$MARKER_DIR/$v.restart-deferrals"
    P_DEFERRED_N="$(cat "$P_DEFER_FILE" 2>/dev/null || echo 0)"
    case "$P_DEFERRED_N" in ''|*[!0-9]*) P_DEFERRED_N=0 ;; esac
    # A CARRIED HOLD (see quiesce_release): keep admission closed while this tick decides, re-touched so
    # the vessel's QUIESCE_MAX_MS staleness never reopens it under a hold that is still live.
    P_CARRIED=""
    if [ -s "$P_CARRY_FILE" ]; then
      P_CARRIED="$(cat "$P_CARRY_FILE" 2>/dev/null)"; Q_HELD="$P_CARRIED"
      quiesce_mark "$Q_HELD"
    fi
    restart_age_defer "$P_PORT" "$P_DEFERRED_N"; P_INFLIGHT="$RA_INFLIGHT"; P_LOSSY=""; P_HOLD=""
    # PROGRESS MAY HOLD AN OWED RESTART, BUT NOT FOREVER. A past-ceiling request that is still making stage
    # transitions is deferred (restart_age_defer), and so is any request under a carried quiesce hold that
    # still publishes fresh progress; owed_hold_bound ends either at the max hold, LOSSY. A carried hold whose
    # compose is no longer progressing restarts, as the quiesce that carried it announced. A probe window is
    # not progress and is never overridden here.
    if [ "$RA_DEFER" = 1 ] && [ "$RA_PROBE" != 1 ]; then
      if [ "${RA_PROGRESSING:-0}" = 1 ] || { [ -n "$P_CARRIED" ] && [ "${RA_FRESH:-0}" = 1 ]; }; then
        P_HOLD=1
        if owed_hold_bound "$v"; then P_HOLD=""; P_LOSSY=1; fi
      elif [ -n "$P_CARRIED" ]; then
        RA_DEFER=0; RA_WHY="carried quiesce hold, but no fresh progress ($RA_WHY) — restarting as the quiesce announced"
      fi
    fi
    # AN OWED RESTART MUST NOT BE STARVED BY A BUSY VESSEL. The age ceiling resets with
    # every new request, so a vessel that is never idle (the compose lane picks again as
    # soon as a draft ends) defers its owed restart on every tick, forever: measured
    # development-vessel held a mirrored fix unloaded from 13:54 on while
    # each tick logged "owed restart still deferred". After RESTART_DEFER_MAX deferrals,
    # close admission and drain (the mirror path's quiesce) instead of deferring again.
    # A PROGRESS deferral does not count toward this: the drain's bound would kill the progressing run at
    # deferral N, pre-empting the max-hold bound above, which is the one hard bound for progress.
    if [ "$RA_DEFER" = 1 ] && [ "$RA_PROBE" != 1 ] && [ -z "$P_HOLD" ] && [ "$P_DEFERRED_N" -ge "${RESTART_DEFER_MAX:-3}" ] 2>/dev/null; then
      quiesce_drain "$v" "$P_PORT"
      RA_DEFER=0
      RA_WHY="owed restart deferred ${P_DEFERRED_N} time(s); quiesced: $QD_WHY"
    fi
    if [ "$RA_DEFER" = 1 ]; then
      # A progress hold is not a busy-vessel deferral: it neither counts toward RESTART_DEFER_MAX nor
      # resets it (owed_hold_bound is its bound). Counting it ran the counter to the cap, so the first
      # ordinary deferral after progress stopped went straight to quiesce_drain.
      [ -n "$P_HOLD" ] || echo "$((P_DEFERRED_N + 1))" > "$P_DEFER_FILE" 2>/dev/null || true
      [ -s "$OWED_SINCE_FILE" ] || date +%s > "$OWED_SINCE_FILE" 2>/dev/null || true
      if [ -n "$P_HOLD" ] && [ -n "$P_CARRIED" ]; then
        Q_CARRY="$Q_HELD"; quiesce_mark "$Q_HELD" carry; RA_WHY="$RA_WHY; admission stays closed (carried quiesce hold, marker re-touched)"
      fi
      log "$v: owed restart still deferred — $RA_WHY ($P_OWED)"
    else
      P_REASON="owed restart after deferral"
      if [ -n "$RA_WHY" ]; then
        log "$v: owed restart proceeding — $RA_WHY"
        [ -n "$RA_OLDEST" ] && P_REASON="owed restart: oldest in-flight ${RA_OLDEST}ms exceeded ceiling"
        [ -n "$P_LOSSY" ] && P_REASON="owed restart LOSSY: held past max hold while attempt ${RA_PROGRESS_ID:-unknown} was progressing"
      fi
      log "$v: taking OWED restart for already-mirrored content ${CLONE_HASH:0:10} — $P_OWED"
      rm -f "$P_DEFER_FILE" "$PENDING_FILE" "$OWED_SINCE_FILE" 2>/dev/null || true
      if [ -n "$P_UNIT" ] && systemctl is-active --quiet "$P_UNIT" 2>/dev/null; then
        restart_breadcrumb "$v" "$P_REASON" "$P_INFLIGHT"
        P_PREV_START="$(unit_start_epoch "$P_UNIT")"
        RESTART_INSTALL="$(jq -nc --arg r "$v" --arg c "${HEAD:-}" 'if $c == "" then null else {repo: $r, commit: $c} end')" systemctl restart "$P_UNIT" 2>/dev/null || true
        Q_CARRY=""; quiesce_release   # a carried hold ends with the restart: the new process must find admission open
        sleep "$STAGGER_SECONDS"
        owed_restart_settle "$v" "${d:-}" "$P_UNIT" "${P_PORT:-}" "${HEAD:-}" "$P_PREV_START"
        [ "${OWED_HALT:-0}" = 1 ] && { failed=$(( ${failed:-0} + 1 )); break; }
      fi
      Q_CARRY=""; quiesce_release     # and with the owed restart dropped for an inactive unit
    fi
  fi
  if [ "$CLONE_HASH" = "$RUNTIME_HASH" ]; then
    # A RUNTIME THAT MATCHES THE CLONE IS NOT A GATED ONE. A cutover writes the runtime and commits into the
    # clone itself, so the next tick found runtime == clone and skipped the gate: the ungated sha ran, and a
    # quiet tick later it was pinned last-good. Whether HEAD was gated is its own record ($v.gated-sha, written
    # when the gate passes; an absent record reads the last-good pin, so an upgraded node at its pin is not
    # re-gated). A HEAD that differs from it goes through the gate now: GATE-ONLY, nothing is mirrored or
    # restarted, and a pass records it (the next tick then takes this short-circuit and pins it).
    TG_GATED="$(cat "$MARKER_DIR/$v.gated-sha" 2>/dev/null || cat "${LAST_GOOD_DIR:-/nonexistent}/$v" 2>/dev/null || true)"
    if [ -z "$DIST_RETRY" ] && [ -n "$TG_GATED" ] && [ "$TG_GATED" != "$HEAD" ]; then
      TG_GATE_ONLY=1
      log "$v: UNGATED RUNTIME — the runtime already runs the clone's tree at ${HEAD:0:10}, but the last gated sha is ${TG_GATED:0:10}; gating ${HEAD:0:10} now (gate only: nothing to mirror or restart)"
    fi
    if [ -z "$DIST_RETRY" ] && [ -z "${TG_GATE_ONLY:-}" ]; then
      [ "$LAST" = "$CLONE_HASH" ] || echo "$CLONE_HASH" > "$MARKER"
      [ "$(cat "$MARKER_DIR/$v.runtime-sha" 2>/dev/null)" = "$CLONE_HASH" ] || echo "$CLONE_HASH" > "$MARKER_DIR/$v.runtime-sha" 2>/dev/null || true
      # Say so when the clone moved but nothing mirrored changed: this branch used to
      # skip in silence, which is how a scripts-only landing sat unrun for hours with
      # `synced=0` and no line naming the vessel. Once per HEAD.
      if [ "$(cat "$MARKER_DIR/$v.noop-head" 2>/dev/null)" != "$HEAD" ]; then
        log "$v: clone at ${HEAD:0:10}, but the mirrored trees (src/ sql/ scripts/ + tracked build output) already match the runtime — nothing to mirror"
        echo "$HEAD" > "$MARKER_DIR/$v.noop-head" 2>/dev/null || true
      fi
      refresh_clone_dependants "$v" "$d"   # a converged shared package: its clone dist and file: dependants follow the build
      pin_running_baseline "$v" "$(vessel_unit "$v")" "$(health_port "$v")" "$HEAD"
      continue
    fi
    [ -n "${TG_GATE_ONLY:-}" ] || log "$v: src converged but dist stale (last-good != ${HEAD:0:10}) — re-running fan-out"
  fi
  # Re-attempt suppression: this exact content was already attempted (unhealthy ->
  # reverted), so don't mirror/revert loop. BUT the suppression is keyed on content
  SUPPRESS_REATTEMPT=1
  if [ -n "$SELF_UNIT" ] && [ "${SELF_UNIT%.service}" != "$SELF_UNIT" ] && ! systemctl is-active "$SELF_UNIT" >/dev/null 2>&1; then
    if [ "$(systemctl is-enabled "$SELF_UNIT" 2>/dev/null)" = masked ]; then
      log "$v: content already attempted and $SELF_UNIT is MASKED — this deployment does not run it; keeping suppression so it cannot starve the vessels that do"
    elif [ "$RUNTIME_HASH" != none ] && [ "$RUNTIME_HASH" = "$(cat "$MARKER_DIR/$v.reverted" 2>/dev/null)" ]; then
      log "$v: $SELF_UNIT is not active, but the live tree is the verified revert and the attempted content already failed — keeping suppression (not re-mirroring ${HEAD:0:10})"
    else
      SUPPRESS_REATTEMPT=""
      log "$v: content already attempted but $SELF_UNIT is not active — overriding re-attempt suppression to restore service"
    fi
  fi
  if [ -n "$SUPPRESS_REATTEMPT" ] && [ "$LAST" = "$CLONE_HASH" ]; then
    TRUNCATED=""
    while IFS= read -r cf; do
      rf="$RUNTIME_DIR/$v/${cf#"$d/"}"
      [ -f "$rf" ] || continue
      cs=$(wc -c <"$cf" 2>/dev/null || echo 0)
      rs=$(wc -c <"$rf" 2>/dev/null || echo 0)
      if [ "$cs" -gt 1000 ] && [ $((rs * 10)) -lt "$cs" ]; then TRUNCATED="${rf#"$RUNTIME_DIR/"} ($rs vs $cs bytes)"; break; fi
    done <<EOF
$(find "$d/src" -name '*.ts' -type f 2>/dev/null)
EOF
    if [ -z "$TRUNCATED" ] && [ -z "$(ls "$AUTHORING_MARKER_DIR"/*-"$v".json 2>/dev/null)" ]; then
      RUNTIME_HASH="$(content_hash "$RUNTIME_DIR/$v" "$d")"
      if [ "$RUNTIME_HASH" != none ] && [ "$RUNTIME_HASH" = "$(cat "$MARKER_DIR/$v.reverted" 2>/dev/null)" ]; then
        log "$v: live content is the verified revert to last-good (${RUNTIME_HASH:0:10}), not drift — holding it; clone ${HEAD:0:10} stays unmirrored (the pull-sync-unhealthy gap owns escalation)"
      elif [ "$RUNTIME_HASH" != none ] && [ "$CLONE_HASH" != none ] && [ "$RUNTIME_HASH" != "$CLONE_HASH" ] \
         && [ "$HEAD" != "$(git -C "$d" rev-parse "origin/$BRANCH" 2>/dev/null)" ]; then
        log "$v: live content drifts from the clone, but the clone (${HEAD:0:10}) is not origin/$BRANCH — NOT repairing toward it"
      elif [ "$RUNTIME_HASH" != none ] && [ "$CLONE_HASH" != none ] && [ "$RUNTIME_HASH" != "$CLONE_HASH" ]; then
        TRUNCATED="content drift (live ${RUNTIME_HASH%"${RUNTIME_HASH#??????????}"} != clone ${CLONE_HASH%"${CLONE_HASH#??????????}"})"
      fi
    fi
    if [ -n "$TRUNCATED" ]; then
      SUPPRESS_REATTEMPT=""
      log "$v: RUNTIME SOURCE TRUNCATED — $TRUNCATED — overriding re-attempt suppression to restore it from the clone"
      emit_infra_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"$INFRA_GAP_TRUNCATED-$v\",\"category\":\"systematic_failure\",\"source\":\"substrate_detected\",\"summary\":\"pull-sync found live source under $RUNTIME_DIR/$v collapsed to a fraction of its git content ($TRUNCATED) while the unit was still active. A write tool truncated running vessel source; the vessel kept serving from its in-memory module, so nothing else noticed. Re-mirrored from the clone. Ops are applied against RUNTIME_ROOT (live source) rather than a scratch copy — that is the class to close.\",\"status\":\"open\"}}}}"
    fi
  fi
  if [ -z "$DIST_RETRY" ] && [ -z "${TG_GATE_ONLY:-}" ] && [ -n "$SUPPRESS_REATTEMPT" ] && [ "$LAST" = "$CLONE_HASH" ]; then continue; fi
  DEFER_MARKER=""
  MARKER_GLOB="$AUTHORING_MARKER_DIR/*-$v.json"
  IS_AUTHORING_HOST=""
  if [ "$v" = "${AUTHORING_HOST_VESSEL:-development-vessel}" ]; then MARKER_GLOB="$AUTHORING_MARKER_DIR/*.json"; IS_AUTHORING_HOST=1; fi
  for mk in $MARKER_GLOB; do
    [ -f "$mk" ] || continue
    MPID="$(grep -o '"pid":[[:space:]]*[0-9][0-9]*' "$mk" 2>/dev/null | grep -o '[0-9]*$' | head -1)"
    PID_DEAD=""
    if [ -n "$MPID" ] && ! kill -0 "$MPID" 2>/dev/null; then PID_DEAD=1; fi
    if [ -n "$PID_DEAD" ] || [ -z "$(find "$mk" -mmin "-$STALE_AUTHORING_MARKER_MIN" 2>/dev/null)" ]; then
      log "$v: REAPING leaked authoring marker $(basename "$mk") (pid=${MPID:-none}${PID_DEAD:+ DEAD}, older-than-${STALE_AUTHORING_MARKER_MIN}m=$([ -z "$(find "$mk" -mmin "-$STALE_AUTHORING_MARKER_MIN" 2>/dev/null)" ] && echo yes || echo no)) — no matching run in flight; proceeding with sync"
      printf '{"at":"%s","actor":"pull-sync","action":"reaped_marker","vessel":"%s","marker":"%s"}\n' "$(date -Iseconds)" "$v" "$(basename "$mk")" >> "$DEFERRAL_LOG" 2>/dev/null || true
      rm -f "$mk" 2>/dev/null || true
      continue
    fi
    [ -n "$(find "$mk" -mmin "-$AUTHORING_MARKER_TTL_MIN" 2>/dev/null)" ] || continue
    DEFER_MARKER="$mk"; break
  done
  if [ -z "$DEFER_MARKER" ]; then
    IFPORT="$(health_port "$v")"
    if [ -n "$IFPORT" ]; then
      INFLIGHT="$(curl -s --max-time 5 "http://127.0.0.1:$IFPORT/health" 2>/dev/null \
        | grep -o '"in_flight"[[:space:]]*:[[:space:]]*[0-9][0-9]*' | grep -o '[0-9]*$' | head -1)"
      INFLIGHT="${INFLIGHT:-0}"
      case "$INFLIGHT" in *[!0-9]*) INFLIGHT=0 ;; esac
      DRAINMS="$(curl -s --max-time 5 "http://127.0.0.1:$IFPORT/health" 2>/dev/null \
        | grep -o '"drain_ms"[[:space:]]*:[[:space:]]*[0-9][0-9]*' | grep -o '[0-9]*$' | head -1)"
      DRAINMS="${DRAINMS:-0}"
      case "$DRAINMS" in *[!0-9]*) DRAINMS=0 ;; esac
      if [ "$INFLIGHT" -gt 0 ] && [ "$DRAINMS" -ge "${MIN_TRUSTED_DRAIN_MS:-15000}" ]; then
        Q_PENDING_PORT="$IFPORT"
        log "$v: $INFLIGHT unit(s) in flight and the vessel drains — gating with admission OPEN (the gate reads only the clone); it is quiesced after the gate, before the mirror"
        INFLIGHT=0
      fi
      if [ "$INFLIGHT" -gt 0 ]; then
        DEFER_MARKER="in-flight:$INFLIGHT"
        IS_AUTHORING_HOST=1
        log "$v: $INFLIGHT unit(s) of work in flight — a restart would destroy them; deferring convergence"
      else [ "$v" = "${AUTHORING_HOST_VESSEL:-development-vessel}" ] || rm -f "$MARKER_DIR/$v.authoring-host-defers" 2>/dev/null || true; fi
    fi
  fi
  if [ -n "$DEFER_MARKER" ] && [ -n "$IS_AUTHORING_HOST" ]; then
    AH_FILE="$MARKER_DIR/$v.authoring-host-defers"
    AH="$(cat "$AH_FILE" 2>/dev/null || echo 0)"; case "$AH" in ''|*[!0-9]*) AH=0 ;; esac
    AH=$((AH + 1)); echo "$AH" > "$AH_FILE" 2>/dev/null || true
    if [ "$AH" -gt "${AUTHORING_HOST_MAX_DEFERS:-6}" ]; then
      log "$v: authoring-host deferral STARVATION BREAK — deferred $AH consecutive ticks on live markers ($(basename "$DEFER_MARKER")); converging anyway, an in-flight authoring run may be lost"
      emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-authoring-host-starved-$v\",\"category\":\"systematic_failure\",\"source\":\"substrate_detected\",\"summary\":\"pull-sync deferred converging the authoring host $v for $AH consecutive ticks because markers were always live; converged anyway to avoid an indefinitely stale deploy channel. An in-flight authoring run may have been killed. The durable fix is a SIGTERM drain in $v, which it does not have.\",\"status\":\"open\"}}}}"
      DEFER_MARKER=""
      rm -f "$AH_FILE" 2>/dev/null || true
    fi
  elif [ -n "$IS_AUTHORING_HOST" ]; then
    rm -f "$MARKER_DIR/$v.authoring-host-defers" 2>/dev/null || true
  fi
  if [ -n "$DEFER_MARKER" ]; then
    log "$v: authoring run in flight ($DEFER_MARKER) — deferring convergence to next tick"
    printf '{"deferred_at":"%s","vessel":"%s","marker":"%s","head":"%s"}\n' \
      "$(date -Iseconds)" "$v" "$DEFER_MARKER" "$HEAD" >> "$DEFERRAL_LOG" 2>/dev/null || true
    emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-deferred-$v\",\"category\":\"convergence_deferral\",\"source\":\"substrate_detected\",\"summary\":\"pull-sync deferred converging $v to ${HEAD:0:10}: authoring marker $(basename "$DEFER_MARKER") is live (fresh or pid alive); retrying next tick instead of killing the in-flight run\",\"status\":\"open\"}}}}"
    skipped=$((skipped+1)); continue
  fi
  # 3-pre. TEST GATE ON THE DEPLOYING CHANNEL. This script is the ONLY channel by
  TEST_BASELINE_DIR="${TEST_BASELINE_DIR:-/workspace/.test-baseline}"
  mkdir -p "$TEST_BASELINE_DIR"
  BUN_BIN="${BUN_BIN:-/root/.bun/bin/bun}"
  [ -x "$BUN_BIN" ] || BUN_BIN="$(command -v bun 2>/dev/null || true)"
  : "${GATE_T0:=$(date +%s)}" ; GATE_BUDGET_SECONDS="${GATE_BUDGET_SECONDS:-${UNIT_TIMEOUT_S:-3600}}"
  BD_FILE="$MARKER_DIR/$v.testgate-budget-defers"
  gate_left() {
    local _gl_now _gl_a _gl_b
    _gl_now=$(date +%s)
    _gl_a=$(( GATE_BUDGET_SECONDS - (_gl_now - GATE_T0) ))
    _gl_b=$(( ${UNIT_TIMEOUT_S:-3600} - ${GATE_UNIT_MARGIN_S:-${QUIESCE_MARGIN_S:-120}} - (_gl_now - ${PULLSYNC_T0:-$GATE_T0}) ))
    if [ "$_gl_a" -lt "$_gl_b" ]; then echo "$_gl_a"; else echo "$_gl_b"; fi
  }
  SUITE_WALL_FILE="$MARKER_DIR/$v.suite-wall"
  if declare -F testgate_run_cap >/dev/null 2>&1; then testgate_run_cap; _sw_cap="$RUN_CAP_S"
  else _sw_cap=$(( ( ${UNIT_TIMEOUT_S:-3600} - ${GATE_UNIT_MARGIN_S:-${QUIESCE_MARGIN_S:-120}} ) / 4 - ${TEST_KILL_GRACE_SECONDS:-30} )); fi
  _sw_floor="${SUITE_WALL_FLOOR_S:-240}"
  [ "$_sw_cap" -lt "$_sw_floor" ] && _sw_cap="$_sw_floor"
  _sw_last="$(jq -r '.last_completed_wall_s // empty' "$SUITE_WALL_FILE" 2>/dev/null || true)"
  case "$_sw_last" in ''|*[!0-9]*) _sw_last="" ;; esac
  _sw_kill="$(jq -r '.last_killed_wall_s // empty' "$SUITE_WALL_FILE" 2>/dev/null || true)"
  case "$_sw_kill" in ''|*[!0-9]*) _sw_kill="" ;; esac
  if [ -n "$_sw_last" ]; then
    SUITE_WALL_S=$(( (_sw_last * 3 + 1) / 2 )); [ "$SUITE_WALL_S" -lt "$_sw_floor" ] && SUITE_WALL_S="$_sw_floor"; [ "$SUITE_WALL_S" -gt "$_sw_cap" ] && SUITE_WALL_S="$_sw_cap"
    SUITE_WALL_WHY="last completed full run ${_sw_last}s x1.5, floor ${_sw_floor}s, cap ${_sw_cap}s"
    if [ -n "$_sw_kill" ] && [ $(( (_sw_kill * 3 + 1) / 2 )) -gt "$SUITE_WALL_S" ]; then
      SUITE_WALL_S=$(( (_sw_kill * 3 + 1) / 2 )); [ "$SUITE_WALL_S" -gt "$_sw_cap" ] && SUITE_WALL_S="$_sw_cap"
      SUITE_WALL_WHY="GROWN: the last run was killed at its ${_sw_kill}s wall, x1.5 (cap ${_sw_cap}s), over the last completed full run ${_sw_last}s x1.5, floor ${_sw_floor}s"
    fi
  else SUITE_WALL_S="$_sw_cap"; SUITE_WALL_WHY="no completed full run measured yet: the cap ${_sw_cap}s (the per-run cap, testgate_run_cap)"; fi
  if [ -n "${TEST_TIMEOUT_SECONDS:-}" ]; then
    log "$v: per-run wall ${TEST_TIMEOUT_SECONDS}s (TEST_TIMEOUT_SECONDS set; the derived wall would be ${SUITE_WALL_S}s: $SUITE_WALL_WHY)"
  else log "$v: per-run wall ${SUITE_WALL_S}s ($SUITE_WALL_WHY)"; fi
  jq -n -c --argjson w "${TEST_TIMEOUT_SECONDS:-$SUITE_WALL_S}" --argjson d "$SUITE_WALL_S" --argjson c "$_sw_cap" --arg why "$SUITE_WALL_WHY" \
    --argjson last "${_sw_last:-null}" --argjson killed "${_sw_kill:-null}" --arg at "$(date -u +%FT%TZ)" \
    '{effective_wall_s:$w, derived_wall_s:$d, cap_s:$c, last_completed_wall_s:$last, why:$why, at:$at} + (if $killed == null then {} else {last_killed_wall_s:$killed} end)' > "$SUITE_WALL_FILE.tmp" 2>/dev/null \
    && mv -f "$SUITE_WALL_FILE.tmp" "$SUITE_WALL_FILE" 2>/dev/null || true
  record_suite_wall() {
    local _rw_rc _rw_w
    _rw_rc="$(printf '%s' "$1" | sed -n 's/^__PULLSYNC_RC=\([0-9]*\) wall=\([0-9]*\)s$/\1/p' | tail -1)"
    _rw_w="$(printf '%s' "$1" | sed -n 's/^__PULLSYNC_RC=\([0-9]*\) wall=\([0-9]*\)s$/\2/p' | tail -1)"
    case "$_rw_rc" in 124|137|'') return 0 ;; esac
    [ -n "$_rw_w" ] && [ -n "$(count_pf "$1" pass)" ] || return 0
    jq -c --argjson w "$_rw_w" '.last_completed_wall_s = $w | .measured_at = (now | todate) | del(.last_killed_wall_s)' "$SUITE_WALL_FILE" > "$SUITE_WALL_FILE.tmp" 2>/dev/null \
      && mv -f "$SUITE_WALL_FILE.tmp" "$SUITE_WALL_FILE" 2>/dev/null || true
  }
  record_suite_kill() {
    [ -z "${TEST_TIMEOUT_SECONDS:-}" ] || return 0
    jq -c --argjson k "$SUITE_WALL_S" '.last_killed_wall_s = $k | .killed_at = (now | todate)' "$SUITE_WALL_FILE" > "$SUITE_WALL_FILE.tmp" 2>/dev/null \
      && mv -f "$SUITE_WALL_FILE.tmp" "$SUITE_WALL_FILE" 2>/dev/null || true
  }
  killed_at_wall() { grep -qE '^__PULLSYNC_RC=(124|137) ' <<<"$1"; }
  SUITE_EFF_WALL_S="${TEST_TIMEOUT_SECONDS:-$SUITE_WALL_S}"; SUITE_WALL_CAP_S="$_sw_cap"; SUITE_WALL_LAST_S="${_sw_last:-null}"
  SUITE_COST_S=$(( SUITE_EFF_WALL_S + ${TEST_KILL_GRACE_SECONDS:-30} ))
  SLOW_GLOBS=""; declare -F slow_test_globs >/dev/null 2>&1 && slow_test_globs "$v"
  if [ -n "$SLOW_GLOBS" ]; then
    _sl_nslow="$(slow_split "$d" slow | grep -c . || true)"; _sl_nfast="$(slow_split "$d" fast | grep -c . || true)"
    if [ "${_sl_nfast:-0}" -gt 0 ]; then log "$v: slow lane: the gate runs ${_sl_nfast} fast test file(s); ${_sl_nslow} slow file(s) ($SLOW_GLOBS) run once after convergence"
    else log "$v: slow lane: nothing to split (${_sl_nslow:-0} slow, ${_sl_nfast:-0} fast file(s) for $SLOW_GLOBS); the gate runs the whole suite"; fi
  fi
  testgate_key() { testgate_key_lines "$@" | md5sum | cut -d' ' -f1; }
  testgate_key_lines() {
    local _tk_fd _tk_n _tk_t _tk_wall="${TEST_TIMEOUT_SECONDS:-${SUITE_WALL_S:-240}} "
    [ "${1:-}" = carry ] && _tk_wall=""
    _tk_fd="$(clone_file_deps "$d" 2>/dev/null || true)"
    {
      echo "head $HEAD"
      echo "outstanding $(sort -u "$TEST_BASELINE_DIR/$v.outstanding" 2>/dev/null | md5sum | cut -d' ' -f1)"
      echo "manifest $(cat "$d/package.json" "$d/bun.lock" "$d/bun.lockb" 2>/dev/null | md5sum | cut -d' ' -f1)"
      echo "installed $(cat "$MARKER_DIR/$v.clone-deps" 2>/dev/null || echo none)"
      while IFS=$'\t' read -r _tk_n _tk_t; do
        [ -n "$_tk_n" ] && echo "filedep $_tk_n $( [ -d "$_tk_t" ] && file_dep_identity "$_tk_t" || echo missing)"
      done <<< "$_tk_fd"
      echo "env $("$BUN_BIN" --version 2>/dev/null || echo none) ${_tk_wall}${TEST_KILL_GRACE_SECONDS:-30} ${PROTECTED_TEST_TIMEOUT_SECONDS:-120}"
      [ -z "${SLOW_GLOBS:-}" ] || echo "slow $SLOW_GLOBS"
    }
  }
  TG_NEED_FILE="$MARKER_DIR/$v.testgate-need"; TG_REMEASURE=""
  GV_T0=$(date +%s)
  PROT_COST_S=$(( ${PROTECTED_TEST_TIMEOUT_SECONDS:-120} + ${TEST_KILL_GRACE_SECONDS:-30} ))
  tg_verdict() { echo "$(date -u +%FT%TZ) ${HEAD:0:10} $1" > "$MARKER_DIR/$v.last-gate-verdict" 2>/dev/null || true; }
  testgate_budget_defer() {
    local BD_HEAD="" BD_N=0 BD_MAX _gl
    _gl="$(gate_left)"
    { read -r BD_HEAD BD_N < "$BD_FILE"; } 2>/dev/null || true
    case "$BD_N" in ''|*[!0-9]*) BD_N=0 ;; esac
    [ "$BD_HEAD" = "$HEAD" ] || BD_N=0
    BD_N=$((BD_N + 1)); echo "$HEAD $BD_N" > "$BD_FILE" 2>/dev/null || true
    tuning_param pull_sync.testgate_budget_defer_max 3; BD_MAX="$TP_VALUE"
    local _tn_need _tn_key _tn_okey="" _tn_oneed=0 _tn_os=0
    _tn_need=$(( $(date +%s) - GV_T0 + $2 )); _tn_key="${TG_KEY:-$(testgate_key)}"
    { read -r _tn_okey _tn_oneed _tn_os < "$TG_NEED_FILE"; } 2>/dev/null || true
    case "$_tn_oneed" in ''|*[!0-9]*) _tn_oneed=0 ;; esac
    [ -z "${TG_REMEASURE:-}" ] && [ "$_tn_okey" = "$_tn_key" ] && [ "$_tn_oneed" -gt "$_tn_need" ] && _tn_need="$_tn_oneed"
    echo "$_tn_key $_tn_need ${TG_SKIPS:-0}" > "$TG_NEED_FILE" 2>/dev/null || true
    tg_verdict "deferred: $1 (${3:-budget})"
    if [ -n "${3:-}" ]; then log "$v: TEST GATE DEFERRED — $1 not started: $3 (deferral $BD_N at ${HEAD:0:10}); the candidate holds, never converges ungated"; else log "$v: TEST GATE DEFERRED — $1 needs up to ${2}s but ${_gl}s remain (gate budget ${GATE_BUDGET_SECONDS}s, capped by the unit's TimeoutStartSec ${UNIT_TIMEOUT_S:-3600}s less ${GATE_UNIT_MARGIN_S:-${QUIESCE_MARGIN_S:-120}}s from the tick's start); NOT converging ${HEAD:0:10} this tick (consecutive budget deferral $BD_N of this candidate, bound $BD_MAX); it gates FIRST next tick with a fresh budget"; fi
    if [ "$BD_N" -ge "$BD_MAX" ]; then
      log "$v: !!! TEST GATE BUDGET-STARVED — filing pull-sync-testgate-budget-starved-$v ($BD_N consecutive deferrals at ${HEAD:0:10}, bound $BD_MAX)"
      echo "$HEAD $BD_N" > "$MARKER_DIR/$v.testgate-starved" 2>/dev/null || true
      emit_gap "$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" --arg n "$BD_N" --arg max "$BD_MAX" --arg b "$GATE_BUDGET_SECONDS" --argjson ew "${SUITE_EFF_WALL_S:-240}" --arg why "${SUITE_WALL_WHY:-}" --arg cause "${3:-budget}" \
        '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-budget-starved-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",severity:"high",
          summary:("Repair needed: pull-sync deferred " + $v + " at " + $head + " " + $n + " consecutive ticks because the per-tick test-gate budget (" + $b + "s, capped by the unit timeout) was too short for its gate to finish its runs, past pull_sync.testgate_budget_defer_max (" + $max + "). It is NOT converged ungated: a gate that did not measure never promotes. Repair the capability: a faster suite, a larger budget, or a gate sharded across ticks." + (if $cause == "budget" then "" else (" CAUSE OF THESE DEFERRALS: " + $cause + " (host contention, not the budget).") end)),
          classification_metadata:{defer_cause:$cause,vessel:$v,head:$head,consecutive_deferrals:($n | tonumber),bound:($max | tonumber),budget_seconds:($b | tonumber),effective_wall_s:$ew,wall_why:$why}}}}}' 2>/dev/null)"
    fi
    local _sv_file="$MARKER_DIR/$v.testgate-starve-since" _sv_t0="" _sv_lg="" _sv_cur _sv_after _sv_el
    _sv_cur="$(cat "$LAST_GOOD_DIR/$v" 2>/dev/null || echo none)"
    { read -r _sv_t0 _sv_lg < "$_sv_file"; } 2>/dev/null || true
    case "$_sv_t0" in ''|*[!0-9]*) _sv_t0="" ;; esac
    if [ -z "$_sv_t0" ] || [ "$_sv_lg" != "$_sv_cur" ]; then _sv_t0=$(date +%s); echo "$_sv_t0 $_sv_cur" > "$_sv_file" 2>/dev/null || true; fi
    tuning_param pull_sync.testgate_starve_after_seconds 3600; _sv_after="$TP_VALUE"
    _sv_el=$(( $(date +%s) - _sv_t0 ))
    if [ "$BD_N" -lt "$BD_MAX" ] && [ "$_sv_el" -ge "$_sv_after" ]; then
      log "$v: !!! TEST GATE BUDGET-STARVED (per vessel) — filing pull-sync-testgate-budget-starved-$v (deferred for ${_sv_el}s since its last convergence ${_sv_cur:0:10}, across candidates; bound ${_sv_after}s)"
      echo "$HEAD $BD_N" > "$MARKER_DIR/$v.testgate-starved" 2>/dev/null || true
      emit_gap "$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" --arg el "$_sv_el" --arg after "$_sv_after" --arg lg "${_sv_cur:0:10}" --arg b "$GATE_BUDGET_SECONDS" --argjson ew "${SUITE_EFF_WALL_S:-240}" --arg why "${SUITE_WALL_WHY:-}" \
        '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-budget-starved-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",severity:"high",
          summary:("Repair needed: pull-sync has deferred " + $v + " for " + $el + "s since its last convergence (" + $lg + "), across successive candidates (now " + $head + "), because the per-tick test-gate budget (" + $b + "s, capped by the unit timeout) is too short for its gate; past pull_sync.testgate_starve_after_seconds (" + $after + "). It is NOT converged ungated. Repair the capability: a faster suite, a larger budget, or a gate sharded across ticks."),
          classification_metadata:{vessel:$v,head:$head,starved_seconds:($el | tonumber),bound_seconds:($after | tonumber),last_converged:$lg,budget_seconds:($b | tonumber),keyed:"vessel",effective_wall_s:$ew,wall_why:$why}}}}}' 2>/dev/null)"
    fi
  }
  if declare -F host_contended >/dev/null 2>&1 && host_contended && { ! declare -F host_contention_settle >/dev/null 2>&1 || host_contention_settle "$v: the suite run" "$SUITE_COST_S"; }; then testgate_budget_defer "the suite run" "$SUITE_COST_S" "$HC_WHY"; skipped=$((skipped + 1)); continue; fi
  if [ "$(gate_left)" -lt "$SUITE_COST_S" ]; then testgate_budget_defer "the suite run" "$SUITE_COST_S"; skipped=$((skipped + 1)); continue; fi
  TG_KEY="$(testgate_key)"; TG_SKIPS=0
  TG_CARRY_FILE="$MARKER_DIR/$v.testgate-carry"; TG_CARRY=""; TG_CARRY_AGE=""; TG_L_RAN=""; TG_T2_RAN=""
  _tc_tree="$(git -C "$d" rev-parse --verify --quiet "$HEAD^{tree}" 2>/dev/null || echo notree)"; _tc_env="$(declare -f scrubbed_env 2>/dev/null | md5sum | cut -d' ' -f1)"
  TG_CARRY_ID="$(testgate_key carry) $_tc_tree $_tc_env"
  TG_CARRY_PARTS="$({ testgate_key_lines carry; echo "tree $_tc_tree"; echo "scrubbed_env $_tc_env"; } | jq -R -s -c 'split("\n") | map(select(length > 0)) | group_by(split(" ")[0]) | map({key: (.[0] | split(" ")[0]), value: join("\n")}) | from_entries' 2>/dev/null || echo '{}')"
  printf '%s' "$TG_CARRY_PARTS" | jq -e 'type == "object"' >/dev/null 2>&1 || TG_CARRY_PARTS='{}'
  if [ -s "$TG_CARRY_FILE" ]; then
    _tc_id="$(jq -r '.id // empty' "$TG_CARRY_FILE" 2>/dev/null || true)"; _tc_at="$(jq -r '.at // empty' "$TG_CARRY_FILE" 2>/dev/null || true)"
    case "$_tc_at" in ''|*[!0-9]*) _tc_at="" ;; esac
    if [ -n "$_tc_id" ] && [ -n "$_tc_at" ] && [ "$_tc_id" = "$TG_CARRY_ID" ]; then
      TG_CARRY=1; TG_CARRY_AGE=$(( $(date +%s) - _tc_at ))
      log "$v: TEST GATE RESUMING from a carried candidate result (age ${TG_CARRY_AGE}s, ${HEAD:0:10}, same gate key, tree and environment): the candidate runs are not repeated; the deferred overlay runs next"
    else
      _tc_diff="$(jq -r --argjson now "$TG_CARRY_PARTS" '.key_parts as $old | if ($old | type) == "object" then ([($old | keys[]), ($now | keys[])] | unique | map(select(($now[.] // null) != ($old[.] // null))) | if length == 0 then "none named" else join(", ") end) else "parts unknown (older carry)" end' "$TG_CARRY_FILE" 2>/dev/null || echo "parts unknown (unreadable carry)")"
      log "$v: carried candidate result DISCARDED — it was taken for a different candidate, tree or test environment (changed: $_tc_diff); the gate runs from scratch"
      rm -f "$TG_CARRY_FILE" 2>/dev/null || true
    fi
  fi
  if [ -s "$TG_NEED_FILE" ] && [ -z "$TG_CARRY" ]; then
    _tg_okey=""; _tg_need=0; _tg_skips=0; { read -r _tg_okey _tg_need _tg_skips < "$TG_NEED_FILE"; } 2>/dev/null || true
    case "$_tg_need" in ''|*[!0-9]*) _tg_need=0 ;; esac
    case "$_tg_skips" in ''|*[!0-9]*) _tg_skips=0 ;; esac
    tuning_param pull_sync.testgate_skip_recheck_ticks 6; _tg_recheck="$TP_VALUE"
    _tg_max=$(( ${UNIT_TIMEOUT_S:-3600} - ${GATE_UNIT_MARGIN_S:-${QUIESCE_MARGIN_S:-120}} ))
    [ "$GATE_BUDGET_SECONDS" -lt "$_tg_max" ] && _tg_max="$GATE_BUDGET_SECONDS"
    if [ "$_tg_okey" = "$TG_KEY" ] && [ "$_tg_need" -gt "$_tg_max" ]; then
      TG_REMEASURE=1
      log "$v: TEST GATE RE-MEASURE — the last measured attempt at this key needed ${_tg_need}s, more than any tick can give (max gate budget ${_tg_max}s): a skip could never end, so the gate runs now within the $(gate_left)s left and its measurement replaces the old need; the candidate holds, never converges ungated"
    elif [ "$_tg_okey" = "$TG_KEY" ] && [ "$(gate_left)" -lt "$_tg_need" ] && [ "$_tg_skips" -lt "$_tg_recheck" ]; then
      GV_T0=$(date +%s); TG_SKIPS=$((_tg_skips + 1))
      testgate_budget_defer "its gate (skipped WITHOUT a run: the last measured attempt at this HEAD, outstanding set, dependency identity and test environment needed ${_tg_need}s)" "$_tg_need"
      skipped=$((skipped + 1)); continue
    fi
  fi
  GATE_BLIND_WHY=""; U_EXCL=0; U_MODS=""; U_SHARED=""; U_GAP_JSON=""
  if [ -n "$BUN_BIN" ]; then
    CD_BUDGET_SHORT=""; CD_BUDGET_CHECK=1 ensure_clone_deps "$v" "$d"; _cd_grc=$?
    [ "$_cd_grc" -eq 0 ] && { CD_BUDGET_CHECK=1 ensure_clone_nested_deps "$v" "$d"; _cd_grc=$?; }
    if [ "$_cd_grc" -eq 2 ]; then
      testgate_budget_defer "$CD_BUDGET_SHORT" "$(( 2 * (${CLONE_DEPS_INSTALL_TIMEOUT_SECONDS:-180} + 15) + SUITE_COST_S ))"; skipped=$((skipped + 1)); continue
    elif [ "$_cd_grc" -ne 0 ]; then skipped=$((skipped + 1)); continue; fi
  fi
  count_pf() { printf '%s' "$1" | grep -oE "^ *[0-9]+ $2" | grep -oE '[0-9]+' | tail -1 || true; }
  fail_names() {
    printf '%s' "$1" | sed 's/\x1b\[[0-9;]*m//g' | grep -E '^\(fail\)|^✗' | sed 's/ \[[0-9.]*m*s\]$//' | sed 's/[[:space:]]*$//' | sort -u || true
  }
  ran_names() {
    printf '%s' "$1" | sed 's/\x1b\[[0-9;]*m//g' | grep -E '^\((pass|fail|skip|todo)\)|^[✓✗]' | sed -E 's/^\((pass|skip|todo)\)/(fail)/; s/^✓/✗/' | sed 's/ \[[0-9.]*m*s\]$//' | sed 's/[[:space:]]*$//' | sort -u || true
  }
  run_suite() { (cd "$d" && _rs_fast=() && { ! declare -F slow_split >/dev/null 2>&1 || mapfile -t _rs_fast < <(slow_split . fast); } && _rs_root="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-root-XXXXXX")" && _rs_out="$(mktemp "${TMPDIR:-/tmp}/pullsync-out-XXXXXX")" && _rs_t0=$(date +%s) && scrubbed_env "$_rs_root" timeout --kill-after="${TEST_KILL_GRACE_SECONDS:-30}" "${TEST_TIMEOUT_SECONDS:-${SUITE_WALL_S:-240}}" "$BUN_BIN" test ${_rs_fast[@]+"${_rs_fast[@]}"} > "$_rs_out" 2>&1; _rs_rc=$?; cat "$_rs_out"; echo "__PULLSYNC_RC=$_rs_rc wall=$(( $(date +%s) - _rs_t0 ))s"; case "$_rs_rc" in 124|137) log "$v: !!! suite run KILLED at TEST_TIMEOUT_SECONDS=${TEST_TIMEOUT_SECONDS:-${SUITE_WALL_S:-240}} (wall $(( $(date +%s) - _rs_t0 ))s, rc $_rs_rc): not a result" >&2 ;; esac; rm -rf "$_rs_root" "$_rs_out" 2>/dev/null) || true; }
  run_suite_at() {
    local _rsa_ref="$1" _rsa_wt="" _rsa_out="" _rsa_n
    find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'pullsync-base-*' -type d -mmin +60 -exec rm -rf {} + 2>/dev/null || true
    git -C "$d" worktree prune >/dev/null 2>&1 || true
    _rsa_wt="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-base-XXXXXX" 2>/dev/null || true)"
    [ -n "$_rsa_wt" ] || return 1
    if ! git -C "$d" worktree add --detach "$_rsa_wt" "$_rsa_ref" >/dev/null 2>&1; then rm -rf "$_rsa_wt" 2>/dev/null || true; return 1; fi
    [ -d "$d/node_modules" ] && ln -s "$d/node_modules" "$_rsa_wt/node_modules" 2>/dev/null || true
    for _rsa_n in ${CD_NESTED:-}; do
      [ -d "$d/$_rsa_n/node_modules" ] && [ -d "$_rsa_wt/$_rsa_n" ] && [ ! -e "$_rsa_wt/$_rsa_n/node_modules" ] && ln -s "$d/$_rsa_n/node_modules" "$_rsa_wt/$_rsa_n/node_modules" 2>/dev/null || true
    done
    _rsa_out="$( (cd "$_rsa_wt" && _rs_fast=() && { ! declare -F slow_split >/dev/null 2>&1 || mapfile -t _rs_fast < <(slow_split . fast); } && _rs_root="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-root-XXXXXX")" && _rs_out="$(mktemp "${TMPDIR:-/tmp}/pullsync-out-XXXXXX")" && _rs_t0=$(date +%s) && scrubbed_env "$_rs_root" timeout --kill-after="${TEST_KILL_GRACE_SECONDS:-30}" "${TEST_TIMEOUT_SECONDS:-${SUITE_WALL_S:-240}}" "$BUN_BIN" test ${_rs_fast[@]+"${_rs_fast[@]}"} > "$_rs_out" 2>&1; _rs_rc=$?; cat "$_rs_out"; echo "__PULLSYNC_RC=$_rs_rc wall=$(( $(date +%s) - _rs_t0 ))s"; case "$_rs_rc" in 124|137) log "$v: !!! suite run at ${_rsa_ref:0:10} KILLED at TEST_TIMEOUT_SECONDS=${TEST_TIMEOUT_SECONDS:-${SUITE_WALL_S:-240}} (wall $(( $(date +%s) - _rs_t0 ))s, rc $_rs_rc): not a result" >&2 ;; esac; rm -rf "$_rs_root" "$_rs_out" 2>/dev/null) || true )"
    git -C "$d" worktree remove --force "$_rsa_wt" >/dev/null 2>&1 || rm -rf "$_rsa_wt" 2>/dev/null || true
    git -C "$d" worktree prune >/dev/null 2>&1 || true
    printf '%s' "$_rsa_out"
  }
  REG=""; REG_F=""; REG_P=""; REG_U=""; REG_NAMED=""; CONF_SET=""; OUT_STILL=""; OVL_KILLED=""; PROT_RED=""; OVL_CLEARED=""
  if [ -z "$BUN_BIN" ]; then
    _nr_node="${GTR_NODE:-$(hostname 2>/dev/null || echo unknown)}"
    log "$v: !!! TEST GATE BLIND — no test runner available (bun missing from BUN_BIN and PATH); this is not 'no tests', it is no instrument. HOLDING $v (not converged; runtime keeps its current code)"
    emit_gap "$(jq -n -c --arg v "$v" --arg node "$_nr_node" --arg nid "$(printf '%s' "$_nr_node" | tr -c 'A-Za-z0-9._-' '-')" --arg head "${HEAD:0:10}" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-no-runner-" + $nid),category:"systematic_failure",source:"substrate_detected",status:"open",severity:"high",
        summary:("Repair needed: pull-sync on node " + $node + " has no test runner (bun is missing from BUN_BIN and PATH), so no vessel test gate can run and every vessel is HELD, not converged (" + $v + " at " + $head + " among them). Repair the capability by putting bun on PATH in the convergence environment."),
        classification_metadata:{node:$node,vessel:$v,head:$head}}}}}' 2>/dev/null)"
    tg_verdict "blind: no test runner"; skipped=$((skipped + 1)); continue
  else
    if declare -F testgate_start_jitter >/dev/null 2>&1 && testgate_start_jitter "$v"; then
      if declare -F host_contended >/dev/null 2>&1 && host_contended && { ! declare -F host_contention_settle >/dev/null 2>&1 || host_contention_settle "$v: the suite run" "$SUITE_COST_S"; }; then testgate_budget_defer "the suite run" "$SUITE_COST_S" "$HC_WHY"; skipped=$((skipped + 1)); continue; fi
    fi
    if [ "$(gate_left)" -lt "$SUITE_COST_S" ]; then testgate_budget_defer "the suite run" "$SUITE_COST_S"; skipped=$((skipped + 1)); continue; fi
    date +%s > "$MARKER_DIR/$v.testgate-slot" 2>/dev/null || true
    SC_WHY=""; _sc_file="$(mktemp "${TMPDIR:-/tmp}/pullsync-contention-XXXXXX" 2>/dev/null || true)"; _sc_pid=""
    if [ -n "$_sc_file" ] && declare -F host_contended >/dev/null 2>&1; then
      _sc_every=$(( ${SUITE_EFF_WALL_S:-240} / 4 )); [ "$_sc_every" -ge 1 ] || _sc_every=1
      ( trap 'kill "$_sc_sl" 2>/dev/null; exit 0' TERM
        while :; do sleep "$_sc_every" & _sc_sl=$!; wait "$_sc_sl"; host_contended && { [ -s "$_sc_file" ] || echo "mid-run: $HC_WHY" > "$_sc_file"; }; done ) &
      _sc_pid=$!
    fi
    if [ -n "$TG_CARRY" ]; then T_OUT="$(jq -r '.t_out // ""' "$TG_CARRY_FILE" 2>/dev/null)"; T_FAIL="$(count_pf "$T_OUT" fail)"; T_PASS="$(count_pf "$T_OUT" pass)"
    else T_OUT="$(run_suite)"; T_FAIL="$(count_pf "$T_OUT" fail)"; T_PASS="$(count_pf "$T_OUT" pass)"; record_suite_wall "$T_OUT"; fi
    if [ -n "$_sc_pid" ]; then kill "$_sc_pid" 2>/dev/null; wait "$_sc_pid" 2>/dev/null || true; fi
    [ -n "$_sc_file" ] && { SC_WHY="$(head -1 "$_sc_file" 2>/dev/null)"; rm -f "$_sc_file" 2>/dev/null; }
    if [ -z "$SC_WHY" ] && declare -F host_contended >/dev/null 2>&1 && host_contended; then SC_WHY="at the end: $HC_WHY"; fi
    if [ -n "$T_FAIL" ]; then
      U_MODS="$(unresolved_modules "$T_OUT")"
      if [ -n "$U_MODS" ]; then
        U_PARENT_REF="$(git -C "$d" rev-parse --verify --quiet "${HEAD}^" 2>/dev/null || true)"
        U_P_MODS=""
        if [ -n "$U_PARENT_REF" ] && [ "$(gate_left)" -lt "$SUITE_COST_S" ]; then testgate_budget_defer "the parent's unresolved-module run" "$SUITE_COST_S"; skipped=$((skipped + 1)); continue; fi
        [ -n "$U_PARENT_REF" ] && U_P_MODS="$(unresolved_modules "$(run_suite_at "$U_PARENT_REF" || true)")"
        U_SHARED="$(comm -12 <(printf '%s\n' "$U_MODS") <(printf '%s\n' "$U_P_MODS") 2>/dev/null | grep . || true)"
        if [ -n "$U_SHARED" ]; then
          U_EXCL="$(printf '%s' "$T_OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep -oE "Cannot find (module|package) ['\"][^'\"]+['\"]" \
            | sed -E "s/^Cannot find (module|package) ['\"]//; s/['\"]\$//" | grep -cxF -f <(printf '%s\n' "$U_SHARED") || true)"
          case "$U_EXCL" in ''|*[!0-9]*) U_EXCL=0 ;; esac
          U_WHY="test files cannot resolve module(s) at both the parent ${U_PARENT_REF:0:10} and the candidate ${HEAD:0:10}: $(printf '%s' "$U_SHARED" | tr '\n' ' ' | sed 's/ $//')"
          if [ "${T_PASS:-0}" -eq 0 ] && [ -z "$(fail_names "$T_OUT")" ]; then
            GATE_BLIND_WHY="$U_WHY; no test file loaded at all"
            log "$v: no test file loaded at all ($U_WHY) — the gate is blind; held below as an environment red"
          else
            log "$v: $U_WHY — excluding $U_EXCL file(s) that fail to load on them from the unnamed-failure count; the files that loaded are still gated"
          fi
          # Filed after the verdict (below), not here: when this tick turns out to be an ENVIRONMENT
          # hold, the per-(node, vessel) environment gap replaces it, so one cause files one gap.
          U_GAP_JSON="$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" --arg why "$U_WHY" --arg mode "$([ -n "$GATE_BLIND_WHY" ] && echo "The gate is BLIND: no test file loaded, so $v is held." || echo "The $U_EXCL file(s) failing on them are excluded from the gate; files that loaded are still judged.")" --arg mods "$(printf '%s' "$U_SHARED" | tr '\n' ',' | sed 's/,$//')" \
            '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-unresolvable-modules-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",
              summary:("Repair needed: pull-sync test gate for " + $v + " at " + $head + ": " + $why + ". Every test file importing them fails to load and hides its tests, so neither side measured them. " + $mode + " Usually the clone node_modules does not satisfy package.json, or a dependency needs a build step the pre-gate install (scripts disabled) does not run."),
              classification_metadata:{unresolvable_modules:($mods | split(",")),head:$head}}}}}' 2>/dev/null)"
        fi
      fi
    fi
    if [ -n "$GATE_BLIND_WHY" ]; then
      : # blind (above): no verdict, no baseline write
    elif [ -z "$T_FAIL" ] && [ -n "$SC_WHY" ] && killed_at_wall "$T_OUT"; then
      # A SUITE KILLED AT ITS WALL ON A CONTENDED HOST DID NOT MEASURE THE COMMIT, IT MEASURED THE HOST (the
      # principle of the protected retry): DEFERRED through the counted path, not HELD as blind; the next tick re-runs it.
      log "$v: suite run KILLED at its wall (TEST_TIMEOUT_SECONDS=${TEST_TIMEOUT_SECONDS:-${SUITE_WALL_S:-240}}) while the host was contended ($SC_WHY): not a blind verdict about ${HEAD:0:10}; deferring"
      testgate_budget_defer "the suite run (killed at its wall under contention)" "$SUITE_COST_S" "suite killed at its wall under contention ($SC_WHY)"; skipped=$((skipped + 1)); continue
    elif [ -z "$T_FAIL" ]; then
      killed_at_wall "$T_OUT" && record_suite_kill
      log "$v: !!! TEST GATE BLIND — suite produced no countable result ($(killed_at_wall "$T_OUT" && echo "killed_at_wall: TEST_TIMEOUT_SECONDS=${TEST_TIMEOUT_SECONDS:-${SUITE_WALL_S:-240}}" || echo "errored or absent")); HOLDING $v (a gate that did not measure never promotes; runtime keeps its current code)"
      # A blind verdict that discards its output cannot be diagnosed: the same command run
      # by hand, in the unit's cgroup, TasksMax and PATH, printed a summary every time, so
      _blind_tail="$(printf '%s' "$T_OUT" | grep -v '^[[:space:]]*$' | tail -5 | cut -c1-240)"
      log "$v: blind output bytes=${#T_OUT} tail: $(printf '%s' "$_blind_tail" | tr '\n' '|')"
      if command -v jq >/dev/null 2>&1; then
        emit_gap "$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" --arg bytes "${#T_OUT}" --arg tail "$_blind_tail" \
          '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-blind-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",
            summary:("Repair needed: pull-sync HELD " + $v + " at " + $head + " (not converged) because its test suite produced no countable pass/fail summary (" + $bytes + " bytes of output). The run ended without bun printing its totals, so no test was consulted, and a gate that did not measure never promotes. Output tail: " + $tail),
            classification_metadata:{blind_output_bytes:($bytes|tonumber),blind_output_tail:$tail,head:$head}}}}}')"
      fi
      tg_verdict "blind: no countable result"; skipped=$((skipped + 1)); continue
    else
      B_NAMES_FILE="$TEST_BASELINE_DIR/$v.failnames"
      T_NAMES="$(fail_names "$T_OUT")"
      OUT_FILE="$TEST_BASELINE_DIR/$v.outstanding"
      tg_minus_outstanding() { comm -23 <(printf '%s\n' "$1" | sort -u) <(sort -u "$OUT_FILE" 2>/dev/null) 2>/dev/null | grep . || true; }
      tg_write_failnames() { printf '%s\n' "$(tg_minus_outstanding "$1")" > "$B_NAMES_FILE"; }
      TG_OUTSTANDING_ESCALATE_SECONDS=259200
      OUT_SINCE="$OUT_FILE-since"
      tg_stamp_outstanding() {
        local now; now="$(date +%s)"
        { cat "$OUT_SINCE" 2>/dev/null || true; } | awk -F'\t' -v now="$now" -v outf="$OUT_FILE" 'BEGIN{while((getline l < outf)>0) if(l!="") O[l]=1}
          ($2 in O) && !($2 in S) && $1 ~ /^[0-9]+$/ {S[$2]=$1}
          END{for(n in O) printf "%s\t%s\n", ((n in S)?S[n]:now), n}' | sort -t$'\t' -k2 > "$OUT_SINCE.tmp" \
          && mv "$OUT_SINCE.tmp" "$OUT_SINCE"
      }
      tg_emit_outstanding() {
        tg_stamp_outstanding
        local now aged; now="$(date +%s)"
        aged="$(awk -F'\t' -v now="$now" -v w="$TG_OUTSTANDING_ESCALATE_SECONDS" '$1 ~ /^[0-9]+$/ && now - $1 > w {print $2}' "$OUT_SINCE" 2>/dev/null || true)"
        if [ -n "$aged" ]; then
          log "$v: !!! OUTSTANDING REGRESSION AGED — $(printf '%s' "$aged" | grep -c .) test(s) live and failing for longer than ${TG_OUTSTANDING_ESCALATE_SECONDS}s, escalating the gap to severity high: $(printf '%s' "$aged" | tr '\n' ';' | cut -c1-400)"
        fi
        emit_gap "$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" --arg names "$1" --arg aged "$aged" --arg w "$TG_OUTSTANDING_ESCALATE_SECONDS" \
          --argjson since "$(jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t") | {key: .[1], value: (.[0] | tonumber | todate)}) | from_entries' "$OUT_SINCE" 2>/dev/null || echo '{}')" \
          '($names | split("\n") | map(select(length > 0))) as $n | ($aged | split("\n") | map(select(length > 0))) as $a | {impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-outstanding-regression-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",
            severity:(if ($a | length) > 0 then "high" else "medium" end),
            summary:("Repair needed: pull-sync converged " + $v + " past its test gate on a starvation break, so " + ($n | length | tostring) + " regressed test(s) are LIVE and still failing at " + $head + ": " + ($n | join("; ")) + ". They are held outstanding, never written into the baseline: later commits are judged against the pre-regression baseline, and this closes only when the named tests pass again." + (if ($a | length) > 0 then " ESCALATED: " + ($a | length | tostring) + " outstanding for longer than " + $w + "s." else "" end)),
            classification_metadata:{vessel:$v,outstanding_tests:$n,outstanding_since:($since | with_entries(select(.key as $k | $n | index($k)))),aged_tests:$a,escalate_after_seconds:($w | tonumber),head:$head}}}}}' 2>/dev/null)"
      }
      tg_close_outstanding() {
        emit_gap "$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" --arg names "$1" \
          '($names | split("\n") | map(select(length > 0))) as $n | {impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-outstanding-regression-" + $v),category:"systematic_failure",source:"substrate_detected",status:"closed",closed_reason:"outstanding_tests_passed",
            summary:("pull-sync test gate: every outstanding regressed test of " + $v + " passes again at " + $head + ": " + ($n | join("; "))),
            classification_metadata:{vessel:$v,outstanding_tests:[],cleared_tests:$n,head:$head}}}}}' 2>/dev/null)"
      }
      if [ -s "$OUT_FILE" ]; then
        OUT_STILL="$(comm -12 <(sort -u "$OUT_FILE") <(printf '%s\n' "$T_NAMES" | sort -u) 2>/dev/null | grep . || true)"
        OUT_CLEARED="$(comm -23 <(sort -u "$OUT_FILE") <(printf '%s\n' "$T_NAMES" | sort -u) 2>/dev/null | grep . || true)"
        [ -n "$OUT_CLEARED" ] && log "$v: outstanding regression(s) cleared — no longer failing at ${HEAD:0:10}: $(printf '%s' "$OUT_CLEARED" | tr '\n' ';' | cut -c1-400)"
        if [ -n "$OUT_STILL" ]; then
          printf '%s\n' "$OUT_STILL" > "$OUT_FILE"
          log "$v: $(printf '%s' "$OUT_STILL" | grep -c .) outstanding regression(s) still failing at ${HEAD:0:10} (deployed by a starvation break; never absorbed into the baseline): $(printf '%s' "$OUT_STILL" | tr '\n' ';' | cut -c1-400)"
          tg_emit_outstanding "$OUT_STILL"
        else
          tg_close_outstanding "$OUT_CLEARED"
          rm -f "$OUT_FILE" "$OUT_SINCE" 2>/dev/null || true
        fi
      fi
      B_REF="$( { cat "$B_NAMES_FILE" 2>/dev/null; printf '%s\n' "$OUT_STILL"; } | grep . | sort -u || true)"
      _gq="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-genq-XXXXXX")" && printf '%s' "$T_OUT" > "$_gq/out" && cp "$B_NAMES_FILE" "$_gq/prev" 2>/dev/null \
        && GEN_QUEUE="${GEN_QUEUE}${v}|${_gq}|${HEAD}|${d}"$'\n' || rm -rf "${_gq:-/nonexistent-genq}" 2>/dev/null || true
      B_NAMED="$(grep -c . "$B_NAMES_FILE" 2>/dev/null || true)"; B_NAMED="${B_NAMED:-0}"
      T_NAMED="$(printf '%s' "$T_NAMES" | grep -c . || true)"; T_NAMED="${T_NAMED:-0}"
      T_UNNAMED=$((T_FAIL - T_NAMED - U_EXCL)); [ "$T_UNNAMED" -ge 0 ] || T_UNNAMED=0
      B_SUM_FAIL="$(awk 'NR==1{print $1}' "$TEST_BASELINE_DIR/$v" 2>/dev/null || true)"
      B_UNNAMED="$(awk 'NR==1{print $3}' "$TEST_BASELINE_DIR/$v" 2>/dev/null || true)"
      case "$B_SUM_FAIL" in ''|*[!0-9]*) B_SUM_FAIL="" ;; esac
      case "$B_UNNAMED" in ''|*[!0-9]*) B_UNNAMED="" ;; esac
      if [ -z "$B_UNNAMED" ] && [ -n "$B_SUM_FAIL" ] && [ "$B_SUM_FAIL" -ge "$B_NAMED" ]; then B_UNNAMED=$((B_SUM_FAIL - B_NAMED)); fi
      if [ -s "$B_NAMES_FILE" ] && [ -n "$B_UNNAMED" ]; then
        if [ "$T_UNNAMED" -gt "$B_UNNAMED" ]; then
          if [ -n "$TG_CARRY" ] && jq -e 'has("l_out")' "$TG_CARRY_FILE" >/dev/null 2>&1; then L_OUT="$(jq -r '.l_out' "$TG_CARRY_FILE" 2>/dev/null)"
          else
            if [ "$(gate_left)" -lt "$SUITE_COST_S" ]; then testgate_budget_defer "the unnamed-rise re-run" "$SUITE_COST_S"; skipped=$((skipped + 1)); continue; fi
            L_OUT="$(run_suite)"
          fi
          TG_L_RAN=1; L_FAIL="$(count_pf "$L_OUT" fail)"
          L_NAMED="$(fail_names "$L_OUT" | grep -c . || true)"; L_NAMED="$(( ${L_NAMED:-0} + U_EXCL ))"
          if [ -n "$L_FAIL" ] && [ $((L_FAIL - L_NAMED)) -gt "$B_UNNAMED" ]; then
            REG="test file(s) no longer load: unnamed failures $B_UNNAMED -> $T_UNNAMED, $((L_FAIL - L_NAMED)) on a re-run (a file that fails to load hides its failing names and drops its passing tests; pass ${T_PASS:-?})"
            REG_F="$T_FAIL"; REG_P="${T_PASS:-0}"; REG_U="$T_UNNAMED"
          else
            log "$v: unnamed failures rose $B_UNNAMED -> $T_UNNAMED but not on a re-run — flake"
            if [ -n "$L_FAIL" ] && [ $((L_FAIL - L_NAMED)) -lt "$T_UNNAMED" ]; then T_UNNAMED=$((L_FAIL - L_NAMED)); [ "$T_UNNAMED" -ge 0 ] || T_UNNAMED=0; fi
          fi
        fi
      fi
      if [ -n "$REG" ]; then
        log "$v: load-error gate — $REG"
      elif [ ! -s "$B_NAMES_FILE" ]; then
        log "$v: test baseline recorded — $T_FAIL fail / ${T_PASS:-?} pass, $(printf '%s' "$T_NAMES" | grep -c . || true) named failing tests (no gate on first observation)"
        tg_write_failnames "$T_NAMES"
        echo "$T_FAIL ${T_PASS:-0} $T_UNNAMED" > "$TEST_BASELINE_DIR/$v"
      elif [ -n "$(comm -23 <(printf '%s\n' "$T_NAMES") <(printf '%s\n' "$B_REF") 2>/dev/null | grep -c . | grep -v '^0$')" ]; then
        if [ -n "$TG_CARRY" ] && jq -e 'has("t2_out")' "$TG_CARRY_FILE" >/dev/null 2>&1; then T2_OUT="$(jq -r '.t2_out' "$TG_CARRY_FILE" 2>/dev/null)"; F2="$(count_pf "$T2_OUT" fail)"; P2="$(count_pf "$T2_OUT" pass)"
        else
          if [ "$(gate_left)" -lt "$SUITE_COST_S" ]; then testgate_budget_defer "the T2 confirmation run" "$SUITE_COST_S"; skipped=$((skipped + 1)); continue; fi
          T2_OUT="$(run_suite)"; F2="$(count_pf "$T2_OUT" fail)"; P2="$(count_pf "$T2_OUT" pass)"; record_suite_wall "$T2_OUT"
        fi
        TG_T2_RAN=1
        BEST_F="$T_FAIL"; BEST_P="$T_PASS"
        if [ -n "$F2" ] && [ "$F2" -lt "$BEST_F" ]; then BEST_F="$F2"; fi
        if [ -n "$P2" ] && { [ -z "$BEST_P" ] || [ "$P2" -gt "$BEST_P" ]; }; then BEST_P="$P2"; fi
        if [ -n "$F2" ] && [ "$F2" != "$T_FAIL" ]; then log "$v: FLAKY suite — $T_FAIL then $F2 fail on identical source; using $BEST_F. Deltas narrower than that spread are not admissible evidence."; fi
        T2_NAMES="$(fail_names "$T2_OUT")"
        NEW1="$(comm -23 <(printf '%s\n' "$T_NAMES") <(printf '%s\n' "$B_REF") 2>/dev/null || true)"
        NEW2="$(comm -23 <(printf '%s\n' "$T2_NAMES") <(printf '%s\n' "$B_REF") 2>/dev/null || true)"
        CONFIRMED="$(comm -12 <(printf '%s\n' "$NEW1" | sort -u) <(printf '%s\n' "$NEW2" | sort -u) 2>/dev/null | grep -c . || true)"
        CONF_SET="$(comm -12 <(printf '%s\n' "$NEW1" | sort -u) <(printf '%s\n' "$NEW2" | sort -u) 2>/dev/null || true)"
        TRACKED_ONLY=""
        if [ "${CONFIRMED:-0}" -gt 0 ]; then
          _tf_base="$(cat "$LAST_GOOD_DIR/$v" 2>/dev/null || true)"
          { [ -n "$_tf_base" ] && git -C "$d" merge-base --is-ancestor "$_tf_base" "$HEAD" 2>/dev/null; } || _tf_base="${HEAD}^"
          TRACKED="$(tracked_fail_names "$v" "$(git -C "$d" diff --name-only "$_tf_base" "$HEAD" 2>/dev/null || true)")"; TFN_RC=$?
          if [ "$TFN_RC" -eq 2 ]; then
            log "$v: credential refused (401) — key stale? the gap store refused the node key, so whether the ${CONFIRMED} newly-failing test(s) at ${HEAD:0:10} are tracked by open gaps is UNKNOWN (environment fault, not a regression) — HOLDING $v this tick: no refusal counted, no regression gap, runtime keeps its current code"
            tg_verdict "unknown: the gap store refused the credential"; skipped=$((skipped + 1)); continue
          fi
          if [ -n "$TRACKED" ]; then
            SUBTRACTED="$(gtr_select tracked "$TRACKED" "${CONF_SET:-}")"
            UNTRACKED="$(gtr_select untracked "$TRACKED" "${CONF_SET:-}")"
            N_LEFT="$(printf '%s' "$UNTRACKED" | grep -c . || true)"
            if [ "${N_LEFT:-0}" -lt "$CONFIRMED" ]; then
              log "$v: $((CONFIRMED - ${N_LEFT:-0})) newly-failing test(s) are tracked by open gaps (evidence_resolve.only_tests), not counted as a regression: $(printf '%s' "$SUBTRACTED" | tr '\n' ';' | cut -c1-400)"
              CONF_SET="$UNTRACKED"; CONFIRMED="${N_LEFT:-0}"
              [ "$CONFIRMED" -eq 0 ] && TRACKED_ONLY=1
            fi
          fi
        fi
        if [ "${CONFIRMED:-0}" -gt 0 ]; then
          PARENT_REF="$(cat "${LAST_GOOD_DIR:-/nonexistent}/$v" 2>/dev/null || true)"
          { [ -n "$PARENT_REF" ] && [ "$PARENT_REF" != "$HEAD" ] && git -C "$d" merge-base --is-ancestor "$PARENT_REF" "$HEAD" 2>/dev/null; } \
            || PARENT_REF="$(git -C "$d" rev-parse --verify --quiet "${HEAD}^" 2>/dev/null || true)"
          if [ -n "$PARENT_REF" ]; then
            if [ "$(gate_left)" -lt $((2 * SUITE_COST_S)) ]; then
              testgate_budget_defer "the parent/candidate overlay (two runs)" "$((2 * SUITE_COST_S))"
              _tc_tmp="$TG_CARRY_FILE.tmp.$$"
              if printf '%s' "$T_OUT" > "$_tc_tmp.t" && printf '%s' "${L_OUT:-}" > "$_tc_tmp.l" && printf '%s' "${T2_OUT:-}" > "$_tc_tmp.t2" \
                 && jq -n --arg id "$TG_CARRY_ID" --argjson kp "$TG_CARRY_PARTS" --arg head "$HEAD" --argjson at "$(date +%s)" --rawfile t "$_tc_tmp.t" \
                   --rawfile l "$_tc_tmp.l" --arg lr "$TG_L_RAN" --rawfile t2 "$_tc_tmp.t2" --arg t2r "$TG_T2_RAN" \
                   '{id:$id, key_parts:$kp, head:$head, at:$at, t_out:$t} + (if $lr == "1" then {l_out:$l} else {} end) + (if $t2r == "1" then {t2_out:$t2} else {} end)' > "$_tc_tmp" 2>/dev/null \
                 && mv -f "$_tc_tmp" "$TG_CARRY_FILE"; then
                log "$v: candidate result CARRIED to the next tick (T1$([ -n "$TG_L_RAN" ] && echo ", the unnamed-rise re-run")$([ -n "$TG_T2_RAN" ] && echo ", T2")${TG_CARRY:+; itself carried, age ${TG_CARRY_AGE}s}): the overlay resumes there without re-running the candidate"
              else log "$v: could not write the carried candidate result ($TG_CARRY_FILE); the next tick re-runs the candidate"; fi
              rm -f "$_tc_tmp" "$_tc_tmp.t" "$_tc_tmp.l" "$_tc_tmp.t2" 2>/dev/null || true
              skipped=$((skipped + 1)); continue
            fi
            [ -n "$TG_CARRY" ] && { rm -f "$TG_CARRY_FILE" 2>/dev/null || true; log "$v: overlay starting on the carried candidate result (age ${TG_CARRY_AGE}s); the carry is consumed"; }
            P_OUT="$(run_suite_at "$PARENT_REF" || true)"
            C_OUT="$(run_suite_at "$HEAD" || true)"
            P_PASS="$(count_pf "$P_OUT" pass)"; C_PASS="$(count_pf "$C_OUT" pass)"
            if [ -n "${P_PASS:-}" ] && [ "${P_PASS:-0}" -gt 0 ] && [ -n "${C_PASS:-}" ] && [ "${C_PASS:-0}" -gt 0 ]; then
              P_NAMES="$(fail_names "$P_OUT")"; C_NAMES="$(fail_names "$C_OUT")"
              OVL_NEW="$(comm -23 <(printf '%s\n' "$C_NAMES" | sort -u) <(printf '%s\n' "$P_NAMES" | sort -u) 2>/dev/null || true)"
              _ovl_pre="$CONF_SET"
              _ovl_newtests="$(comm -23 <(printf '%s\n' "$_ovl_pre" | grep . | sort -u) <(ran_names "$P_OUT") 2>/dev/null || true)"
              CONF_SET="$(comm -12 <(printf '%s\n' "$CONF_SET" | sort -u) <(printf '%s\n' "$OVL_NEW" | sort -u) 2>/dev/null || true)"
              CONF_SET="$(printf '%s\n%s\n' "$CONF_SET" "$_ovl_newtests" | grep . | sort -u || true)"
              CONFIRMED="$(printf '%s' "$CONF_SET" | grep -c . || true)"
              OVL_CLEARED="$(comm -23 <(printf '%s\n' "$_ovl_pre" | grep . | sort -u) <(printf '%s\n' "$CONF_SET" | grep . | sort -u) 2>/dev/null || true)"
              [ -n "$_ovl_newtests" ] && log "$v: overlay kept $(printf '%s' "$_ovl_newtests" | grep -c .) test(s) the parent does not have, failing in both candidate runs: $(printf '%s\n' "$_ovl_newtests" | head -n 20 | tr '\n' ';' | cut -c1-400)"
              [ -n "$OVL_CLEARED" ] && log "$v: cleared by overlay (failing in both candidate runs, but at the parent too or not at the candidate under identical conditions): $(printf '%s\n' "$OVL_CLEARED" | head -n 20 | tr '\n' ';' | cut -c1-400)"
              log "$v: overlay comparison ${PARENT_REF:0:10} (last converged, or the parent) -> ${HEAD:0:10} under identical conditions — $(printf '%s' "$P_NAMES" | grep -c . || true) failing at parent, $(printf '%s' "$C_NAMES" | grep -c . || true) at candidate, ${CONFIRMED:-0} attributable to this commit"
            else
              killed_at_wall "$P_OUT" && OVL_KILLED="parent"; killed_at_wall "$C_OUT" && OVL_KILLED="${OVL_KILLED:+$OVL_KILLED+}candidate"
              log "$v: overlay re-measure UNUSABLE (parent pass=$(killed_at_wall "$P_OUT" && echo "killed_at_wall" || echo "${P_PASS:-none}"), candidate pass=$(killed_at_wall "$C_OUT" && echo "killed_at_wall" || echo "${C_PASS:-none}")) — keeping the stored-baseline verdict rather than failing open$([ -n "${OVL_KILLED:-}" ] && echo "; a run killed at the per-run wall (${TEST_TIMEOUT_SECONDS:-${SUITE_WALL_S:-240}}s) is not a measurement, so a refusal on it is not counted")"
            fi
          fi
        fi
        if [ "${CONFIRMED:-0}" -gt 0 ]; then
          FIRST_NEW="$(printf '%s' "${CONF_SET:-}" | grep -m1 . || true)"
          REG="$CONFIRMED test(s) newly failing in both candidate runs and attributable to this commit, e.g. ${FIRST_NEW:-?} (counts: $B_NAMED -> $BEST_F fail)"
          REG_F="$BEST_F"; REG_P="${BEST_P:-0}"; REG_U="$T_UNNAMED"; REG_NAMED=1
        else
          if [ -n "$TRACKED_ONLY" ]; then
            log "$v: every newly-failing test is tracked by an open gap — converging"
          else
            if [ -n "$OVL_CLEARED" ]; then
              log "$v: newly-failing tests reproduced in both runs but the overlay cleared them (named above) — converging"
            else
              log "$v: newly-failing tests did not reproduce on re-run — flake, converging (run1 $(printf '%s' "$NEW1" | grep -c . || true) new, run2 $(printf '%s' "$NEW2" | grep -c . || true) new, intersection 0)"
            fi
            log "$v: flake names — run1 new: $(printf '%s\n' "$NEW1" | grep . | head -n 20 | tr '\n' ';' | cut -c1-400); run2 new: $(printf '%s\n' "$NEW2" | grep . | head -n 20 | tr '\n' ';' | cut -c1-400); both: $(comm -12 <(printf '%s\n' "$NEW1" | grep . | sort -u) <(printf '%s\n' "$NEW2" | grep . | sort -u) 2>/dev/null | head -n 20 | tr '\n' ';' | cut -c1-400)"
          fi
          tg_write_failnames "$T_NAMES"
          echo "$T_FAIL ${T_PASS:-0} $T_UNNAMED" > "$TEST_BASELINE_DIR/$v"
        fi
      else
        if [ "$(tg_minus_outstanding "$T_NAMES")" != "$(grep . "$B_NAMES_FILE" 2>/dev/null)" ]; then
          log "$v: no newly-failing test; refreshing baseline ($B_NAMED -> $T_NAMED named failing; $T_FAIL fail in the summary)"
          tg_write_failnames "$T_NAMES"
          echo "$T_FAIL ${T_PASS:-0} $T_UNNAMED" > "$TEST_BASELINE_DIR/$v"
        fi
      fi
    fi
  fi
  if { [ -n "$REG" ] && [ -z "$REG_NAMED" ] && [ -n "${U_SHARED:-}" ]; } || [ -n "${GATE_BLIND_WHY:-}" ]; then
    REG="${REG:-$GATE_BLIND_WHY}"
    _env_node="${GTR_NODE:-$(hostname 2>/dev/null || echo unknown)}"
    _env_mods="$(printf '%s' "$U_SHARED" | tr '\n' ',' | sed 's/,$//')"
    log "$v: !!! TEST GATE BLIND — ENVIRONMENT at ${HEAD:0:10}: $REG, and test files cannot resolve $(printf '%s' "$U_SHARED" | tr '\n' ' ' | sed 's/ $//') at the parent ${U_PARENT_REF:0:10} and the candidate alike — the environment, not the commit, fails to load them; HOLDING $v (no refusal counted, no starvation break, no convergence; runtime keeps its current code)"
    emit_gap "$(jq -n -c --arg v "$v" --arg node "$_env_node" --arg nid "$(printf '%s' "$_env_node" | tr -c 'A-Za-z0-9._-' '-')" --arg head "${HEAD:0:10}" --arg reg "$REG" --arg mods "$_env_mods" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-environment-" + $nid + "-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",severity:"high",
        summary:("Repair needed: pull-sync test gate for " + $v + " on node " + $node + " is BLIND — environment: test files cannot resolve " + $mods + " at the parent and at the candidate " + $head + " (" + $reg + "). The clone environment, not the commit, fails to load them, so " + $v + " is HELD (not converged, not refused) until they resolve. Usually the clone node_modules copy of a file: dependency has no built output (its sibling clone dist is untracked and was never built or synced)."),
        classification_metadata:{class:"gate_blind_environment",node:$node,vessel:$v,unresolvable_modules:($mods | split(",")),head:$head,regression:$reg}}}}}' 2>/dev/null)"
    tg_verdict "blind: environment"; skipped=$((skipped + 1)); continue
  fi
  if [ -z "${PROTECTED_SCOPE_FILE:-}" ]; then
    for _psf in "${PULLSYNC_ACCEPTED_DIR:+$PULLSYNC_ACCEPTED_DIR/scripts/substrate/autonomy-scope.json}" "${PULLSYNC_SELF_DIR:-.}/autonomy-scope.json" "${SUPER_DIR:-/workspace/git/super-repo}/scripts/substrate/autonomy-scope.json"; do
      [ -n "$_psf" ] && [ -f "$_psf" ] && { PROTECTED_SCOPE_FILE="$_psf"; break; }
    done
  fi
  PROTECTED_SCOPE_FILE="${PROTECTED_SCOPE_FILE:-${PULLSYNC_SELF_DIR:-.}/autonomy-scope.json}"
  PT_FILE="$MARKER_DIR/$v.testgate-protected-retry"
  prot_alone_run() {
    _pa_out="$( (cd "$d" && _rs_root="$(mktemp -d "${TMPDIR:-/tmp}/pullsync-root-XXXXXX")" && _rs_o="$(mktemp "${TMPDIR:-/tmp}/pullsync-out-XXXXXX")" && scrubbed_env "$_rs_root" timeout --kill-after="${TEST_KILL_GRACE_SECONDS:-30}" "${PROTECTED_TEST_TIMEOUT_SECONDS:-120}" "$BUN_BIN" test "./$1" > "$_rs_o" 2>&1; echo "__PROT_RC=$?" >> "$_rs_o"; cat "$_rs_o"; rm -rf "$_rs_root" "$_rs_o" 2>/dev/null) || true )"
    _pa_rc="$(printf '%s' "$_pa_out" | sed -n 's/^__PROT_RC=//p' | tail -1)"
    _pa_pass="$(count_pf "$_pa_out" pass)"; _pa_fail="$(count_pf "$_pa_out" fail)"
  }
  prot_alone_green() { [ "${_pa_rc:-x}" = 0 ] && [ -n "$_pa_pass" ] && [ "$_pa_pass" -gt 0 ] && [ "${_pa_fail:-0}" = 0 ]; }
  prot_timeout_only() {
    [ "$2" = 1 ] || return 1
    case "$3" in ''|*[!0-9]*) return 1 ;; esac
    [ "$3" -gt 0 ] || return 1
    local _pto; _pto="$(printf '%s\n' "$1" | sed 's/\x1b\[[0-9;]*m//g')"
    grep -q '^# Unhandled error between tests' <<<"$_pto" && return 1
    printf '%s\n' "$_pto" | awk -v n="$3" '/^\(fail\) /{f++; prev=1; next} { if (prev && $0 ~ /^[[:space:]]*\^ this test timed out after [0-9]+ms/) t++; prev=0 } END{exit !(f > 0 && f == t && f == n)}'
  }
  prot_retry_settle() { [ -f "$PT_FILE" ] && { grep -vxF "$HEAD $1" "$PT_FILE" > "$PT_FILE.tmp" 2>/dev/null; mv -f "$PT_FILE.tmp" "$PT_FILE" 2>/dev/null; } || true; }
  prot_pressure() { echo "load $(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || echo '?'); psi $(grep '^some' "${PSI_CPU_FILE:-/proc/pressure/cpu}" 2>/dev/null | head -1 || echo '?')"; }
  if [ -z "$REG" ] && [ -n "$BUN_BIN" ]; then
    PROT_RED=""; PROT_DEFER=""; PROT_DEFER_WHY=""
    if ! PROT_FILES="$(jq -er --arg p "repos/$v/" '[.autonomyScope.excluded_paths[]? | select(type == "string" and startswith($p) and test("\\.test\\.(ts|tsx|js|mjs)$")) | ltrimstr($p)] | .[]' "$PROTECTED_SCOPE_FILE" 2>/dev/null)" \
      && ! jq -e '.autonomyScope.excluded_paths | type == "array"' "$PROTECTED_SCOPE_FILE" >/dev/null 2>&1; then
      PROT_RED="protected-set unreadable ($PROTECTED_SCOPE_FILE)"
    fi
    while IFS= read -r _pf; do
      [ -n "$_pf" ] || continue
      if [ ! -f "$d/$_pf" ]; then PROT_RED="${PROT_RED:+$PROT_RED; }$_pf deleted at the candidate"; continue; fi
      if [ "$(gate_left)" -lt "$PROT_COST_S" ]; then [ -z "$PROT_RED" ] && PROT_DEFER="$_pf"; break; fi
      if declare -F host_contended >/dev/null 2>&1 && host_contended && { ! declare -F host_contention_settle >/dev/null 2>&1 || host_contention_settle "$v: protected run of $_pf" "$PROT_COST_S"; }; then [ -z "$PROT_RED" ] && { PROT_DEFER="$_pf"; PROT_DEFER_WHY="$HC_WHY"; }; break; fi
      prot_alone_run "$_pf"
      _pt_owed=0; grep -qxF "$HEAD $_pf" "$PT_FILE" 2>/dev/null && _pt_owed=1
      if prot_alone_green; then
        [ "$_pt_owed" = 1 ] && { prot_retry_settle "$_pf"; log "$v: protected retry of $_pf at ${HEAD:0:10} (owed after a timeout under contention) is GREEN alone ($(prot_pressure)): it counts"; }
        continue
      fi
      if [ "$_pt_owed" = 0 ] && [ -z "$PROT_RED" ] && prot_timeout_only "$_pa_out" "$_pa_rc" "$_pa_fail"; then
        _pt_why=""; if declare -F host_contended >/dev/null 2>&1 && host_contended; then _pt_why="$HC_WHY"; fi
        if [ -n "$_pt_why" ]; then
          log "$v: protected judge test $_pf at ${HEAD:0:10}: run 1 red alone ONLY on bun per-test timeouts (${_pa_fail:-?} timed out, ${_pa_pass:-?} pass) and the host was contended at its end ($_pt_why; $(prot_pressure)) — protected retry after timeout under contention, once, on a quiet host"
          printf '{"at":"%s","actor":"pull-sync","action":"protected_retry_after_timeout_under_contention","vessel":"%s","head":"%s","file":"%s","why":"%s"}\n' \
            "$(date -Iseconds)" "$v" "$HEAD" "$_pf" "$(printf '%s' "$_pt_why" | tr -d '"\\')" >> "$DEFERRAL_LOG" 2>/dev/null || true
          echo "$HEAD $_pf" >> "$PT_FILE" 2>/dev/null || true
          if declare -F host_contended >/dev/null 2>&1 && host_contended && { ! declare -F host_contention_settle >/dev/null 2>&1 || host_contention_settle "$v: protected retry of $_pf" "$PROT_COST_S"; }; then
            # Never retried hot: the candidate is DEFERRED through the counted path, and the next tick's run of this
            PROT_DEFER="$_pf"; PROT_DEFER_WHY="protected retry after timeout under contention owed for $_pf, and the host is still contended ($HC_WHY)"; break
          fi
          if [ "$(gate_left)" -lt "$PROT_COST_S" ]; then PROT_DEFER="$_pf"; break; fi
          prot_alone_run "$_pf"
          prot_retry_settle "$_pf"
          if prot_alone_green; then log "$v: protected retry of $_pf at ${HEAD:0:10} (run 2, quiet host) is GREEN alone ($(prot_pressure)): it counts"; continue; fi
          log "$v: protected retry of $_pf at ${HEAD:0:10} (run 2, quiet host) is RED alone (rc ${_pa_rc:-?}, ${_pa_pass:-?} pass / ${_pa_fail:-?} fail; $(prot_pressure)): it counts"
        else log "$v: protected judge test $_pf at ${HEAD:0:10} red alone only on bun per-test timeouts on an uncontended host ($(prot_pressure)): not retried, a timeout on a quiet host counts"; fi
      elif [ "$_pt_owed" = 0 ] && [ -z "$PROT_RED" ]; then
        log "$v: protected judge test $_pf at ${HEAD:0:10} red alone on a failure that is not only bun per-test timeouts: not retried"
      fi
      if [ "$_pt_owed" = 1 ]; then prot_retry_settle "$_pf"; log "$v: protected retry of $_pf at ${HEAD:0:10} (owed after a timeout under contention) is RED alone ($(prot_pressure)): it counts"; fi
      PROT_RED="${PROT_RED:+$PROT_RED; }$_pf red alone (rc ${_pa_rc:-?}, ${_pa_pass:-?} pass / ${_pa_fail:-?} fail$( [ -z "$_pa_pass" ] && echo ', no countable result'))"
    done <<< "${PROT_FILES:-}"
    if [ -n "$PROT_DEFER" ]; then testgate_budget_defer "the protected judge test $PROT_DEFER alone" "$PROT_COST_S" "$PROT_DEFER_WHY"; skipped=$((skipped + 1)); continue; fi
    if [ -n "$PROT_RED" ]; then
      REG="protected judge test(s) not green when run ALONE at the candidate, independent of the full-suite diff: $PROT_RED"
      REG_NAMED=1
      log "$v: protected judge tests at ${HEAD:0:10} — $PROT_RED"
    fi
  fi
  rm -f "$BD_FILE" "$TG_NEED_FILE" "${PT_FILE:-}" "$TG_CARRY_FILE" 2>/dev/null || true
  [ -n "${U_GAP_JSON:-}" ] && emit_gap "$U_GAP_JSON"
  if [ -n "$REG" ] && [ -n "${OVL_KILLED:-}" ] && [ -z "${PROT_RED:-}" ]; then
    log "$v: HOLDING ${HEAD:0:10} without counting a refusal — the overlay was killed at the per-run wall ($OVL_KILLED, wall ${TEST_TIMEOUT_SECONDS:-${SUITE_WALL_S:-240}}s), so the stored-baseline verdict ($REG) is not attributable; runtime keeps its current code"
    _um_head=""; _um_n=0; { read -r _um_head _um_n < "$MARKER_DIR/$v.testgate-unmeasured"; } 2>/dev/null || true
    case "$_um_n" in ''|*[!0-9]*) _um_n=0 ;; esac; [ "$_um_head" = "$HEAD" ] || _um_n=0
    _um_n=$((_um_n + 1)); echo "$HEAD $_um_n" > "$MARKER_DIR/$v.testgate-unmeasured" 2>/dev/null || true
    if [ "$_um_n" -ge "${TEST_GATE_MAX_REFUSALS:-3}" ]; then
      log "$v: !!! UNMEASURABLE — ${_um_n} consecutive ticks held ${HEAD:0:10} without a measurement (runs killed at the ${SUITE_EFF_WALL_S}s wall, cap ${SUITE_WALL_CAP_S}s) — filing pull-sync-testgate-unmeasurable-$v"
      emit_gap "$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" --argjson ew "${SUITE_EFF_WALL_S:-240}" --argjson cap "${SUITE_WALL_CAP_S:-240}" --argjson last "${SUITE_WALL_LAST_S:-null}" --argjson n "$_um_n" --arg why "${SUITE_WALL_WHY:-}" --arg killed "$OVL_KILLED" \
        '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-unmeasurable-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",severity:"high",
          summary:("Repair needed: pull-sync cannot measure " + $v + " at " + $head + ": for " + ($n|tostring) + " consecutive ticks its suite runs were killed at the per-run wall (" + ($ew|tostring) + "s; cap " + ($cap|tostring) + "s, the per-run cap; killed: " + $killed + "), so the candidate is held without a verdict. The unit budget must grow or the suite must shrink."),
          classification_metadata:{vessel:$v,head:$head,effective_wall_s:$ew,cap_s:$cap,last_completed_wall_s:$last,consecutive_holds:$n,wall_why:$why,edit_site:"scripts/substrate/substrate-pull-sync.sh"}}}}}' 2>/dev/null)"
    fi
    tg_verdict "held: overlay killed at the wall"; skipped=$((skipped + 1)); continue
  fi
  if [ -s "$MARKER_DIR/$v.testgate-unmeasured" ]; then
    _um_n=0; { read -r _ _um_n < "$MARKER_DIR/$v.testgate-unmeasured"; } 2>/dev/null || true
    rm -f "$MARKER_DIR/$v.testgate-unmeasured" 2>/dev/null || true
    case "$_um_n" in ''|*[!0-9]*) _um_n=0 ;; esac
    if [ "$_um_n" -ge "${TEST_GATE_MAX_REFUSALS:-3}" ]; then
      log "$v: the gate measured again at ${HEAD:0:10} — closing pull-sync-testgate-unmeasurable-$v"
      emit_gap "$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" \
        '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-unmeasurable-" + $v),category:"systematic_failure",source:"substrate_detected",status:"closed",closed_reason:"testgate_measured",
          summary:("pull-sync test gate: " + $v + " measured again at " + $head + "."),classification_metadata:{vessel:$v,head:$head,evidence:"a gate run completed and produced a verdict"}}}}}' 2>/dev/null)"
    fi
  fi
  if [ -n "$REG" ]; then
    RC_FILE="$MARKER_DIR/$v.testgate-refusals"
    RC="$(cat "$RC_FILE" 2>/dev/null || echo 0)"; case "$RC" in ''|*[!0-9]*) RC=0 ;; esac
    RC=$((RC + 1)); echo "$RC" > "$RC_FILE" 2>/dev/null || true
    if [ -n "${TG_GATE_ONLY:-}" ]; then
      TG_RESTORE="$(cat "${LAST_GOOD_DIR:-/nonexistent}/$v" 2>/dev/null || true)"
      [ "$TG_RESTORE" != "$HEAD" ] || TG_RESTORE="${TG_GATED:-}"
      [ "$TG_RESTORE" != "$HEAD" ] || TG_RESTORE=""
      if restore_last_good "$v" "$d" "$TG_RESTORE"; then
        log "$v: !!! REFUSED GATE-ONLY PASS — the runtime ran ${HEAD:0:10} ungated and the gate refused it: restored last-good ${TG_RESTORE:0:10} on the runtime (verified: live content == its tree); restarting; dev and the clone are untouched"
        if [ -n "$SELF_UNIT" ] && [ "${SELF_UNIT%.service}" != "$SELF_UNIT" ] && systemctl is-active --quiet "$SELF_UNIT" 2>/dev/null; then systemctl restart "$SELF_UNIT" 2>/dev/null || true; fi
      else
        log "$v: !!! REFUSED GATE-ONLY PASS — restoring last-good FAILED ($RL_WHY); the runtime still runs the refused ${HEAD:0:10} (pull-sync-revert-failed-$v)"
        emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-revert-failed-$v\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$v runs ${HEAD:0:10}, written to its runtime outside the test gate, and the gate refused it; restoring last-good ${TG_RESTORE:0:10} FAILED ($RL_WHY), so the refused tree is still live\",\"status\":\"open\"}}}}"
      fi
    fi
    # A TEST-ONLY RANGE NEVER TAKES THE STARVATION BREAK.
    REG_EVIDENCE="$(regression_evidence "$v" "$( [ "${CONFIRMED:-0}" -gt 0 ] && printf '%s' "${CONF_SET:-}")")"
    [ -n "$REG_EVIDENCE" ] || REG_EVIDENCE="$(jq -n -c --arg v "$v" '{shape: "test_suite", input: {vessel: $v, only_tests: []}}')"
    TG_PREV_GOOD="$(cat "${LAST_GOOD_DIR:-/nonexistent}/$v" 2>/dev/null || true)"
    TG_TESTONLY=""
    test_only_range "$d" "$TG_PREV_GOOD" "$HEAD" && TG_TESTONLY=1
    if [ -n "$TG_TESTONLY" ]; then
      emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-test-regression-$v\",\"category\":\"systematic_failure\",\"source\":\"substrate_detected\",\"summary\":\"pull-sync test gate: $v at ${HEAD:0:10} regressed its own suite ($REG), confirmed on a second run. The range ${TG_PREV_GOOD:0:10}..${HEAD:0:10} changes only tests, so it is refused until repaired (refusal $RC); the starvation break never applies to a test-only range, which changes no runtime code.\",\"status\":\"open\",\"repo\":\"$v\",\"classification_metadata\":{\"evidence_resolve\":$REG_EVIDENCE,\"vessel\":\"$v\",\"effective_wall_s\":${SUITE_EFF_WALL_S:-240},\"wall_why\":\"${SUITE_WALL_WHY:-}\"}}}}}"
      log "$v: TEST REGRESSION at ${HEAD:0:10} ($REG) — REFUSING to converge (refusal $RC; ${TG_PREV_GOOD:0:10}..${HEAD:0:10} is test-only, so no starvation break); runtime keeps running its current code"
      tg_verdict "refused: $REG"; skipped=$((skipped + 1)); continue
    fi
    if [ "$RC" -le "${TEST_GATE_MAX_REFUSALS:-3}" ]; then
      emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-test-regression-$v\",\"category\":\"systematic_failure\",\"source\":\"substrate_detected\",\"summary\":\"pull-sync test gate: $v at ${HEAD:0:10} regressed its own suite ($REG), confirmed on a second run. Refusal $RC of ${TEST_GATE_MAX_REFUSALS:-3}; the runtime stays on the code it is already running until this is repaired.\",\"status\":\"open\",\"repo\":\"$v\",\"classification_metadata\":{\"evidence_resolve\":$REG_EVIDENCE,\"vessel\":\"$v\",\"effective_wall_s\":${SUITE_EFF_WALL_S:-240},\"wall_why\":\"${SUITE_WALL_WHY:-}\"}}}}}"
      log "$v: TEST REGRESSION at ${HEAD:0:10} ($REG) — REFUSING to converge ($RC/${TEST_GATE_MAX_REFUSALS:-3}); runtime keeps running its current code"
      tg_verdict "refused: $REG"; skipped=$((skipped + 1)); continue
    fi
    emit_gap "$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" --arg reg "$REG" --arg rc "$RC" --arg max "${TEST_GATE_MAX_REFUSALS:-3}" --argjson ew "${SUITE_EFF_WALL_S:-240}" --arg why "${SUITE_WALL_WHY:-}" --argjson er "$REG_EVIDENCE" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-test-regression-" + $v),category:"systematic_failure",source:"substrate_detected",status:"open",severity:"high",repo:$v,
        summary:("Repair needed (ESCALATED): pull-sync test gate has refused " + $v + " " + $rc + " consecutive runs, past the bound of " + $max + ", at " + $head + " (" + $reg + "). The starvation break defers convergence; it never promotes past red, so the runtime stays on its current code until the regression is repaired."),
        classification_metadata:{evidence_resolve:$er,vessel:$v,head:$head,refusals:($rc | tonumber),refusal_bound:($max | tonumber),escalated:true,regression:$reg,effective_wall_s:$ew,wall_why:$why}}}}}' 2>/dev/null)"
    log "$v: TEST REGRESSION at ${HEAD:0:10} ($REG) — REFUSING to converge (refusal $RC, past the bound ${TEST_GATE_MAX_REFUSALS:-3}: gap ESCALATED; the starvation break defers, it never promotes past red); runtime keeps running its current code"
    tg_verdict "refused past the bound: $REG"; skipped=$((skipped + 1)); continue
  fi
  tg_verdict "passed"
  [ -z "${SLOW_GLOBS:-}" ] || SLOW_QUEUE="${SLOW_QUEUE:-}${v}|${HEAD}|${d}|${SLOW_GLOBS}"$'\n'
  rm -f "$MARKER_DIR/$v.testgate-refusals" 2>/dev/null || true
  if [ -s "$MARKER_DIR/$v.testgate-starved" ]; then
    log "$v: test gate finished within the budget at ${HEAD:0:10} after budget starvation — closing pull-sync-testgate-budget-starved-$v"
    emit_gap "$(jq -n -c --arg v "$v" --arg head "${HEAD:0:10}" \
      '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-testgate-budget-starved-" + $v),category:"systematic_failure",source:"substrate_detected",status:"closed",closed_reason:"testgate_budget_recovered",
        summary:("pull-sync test gate: " + $v + " gated within the per-tick budget again at " + $head + " after budget starvation."),
        classification_metadata:{vessel:$v,head:$head,evidence:"gate finished and passed within the budget"}}}}}' 2>/dev/null)"
    rm -f "$MARKER_DIR/$v.testgate-starved" 2>/dev/null || true
  fi
  echo "$HEAD" > "$MARKER_DIR/$v.gated-sha" 2>/dev/null || true
  if [ -n "${TG_GATE_ONLY:-}" ]; then
    Q_PENDING_PORT=""
    log "$v: gate passed at ${HEAD:0:10}, whose tree the runtime already runs — recorded as gated; nothing to mirror"
    continue
  fi
  # The owed quiesce (Q_PENDING_PORT, set before the gate): only now that the gate has passed.
  if [ -n "${Q_PENDING_PORT:-}" ]; then mirror_quiesce_drain "$v" "$Q_PENDING_PORT"; fi
  PREV_GOOD="$(cat "$LAST_GOOD_DIR/$v" 2>/dev/null || true)"
  DQ_WROTE="$(cat "$MARKER_DIR/$v.runtime-sha" 2>/dev/null || true)"
  if [ -n "${LAST:-}" ] && [ "$RUNTIME_HASH" != none ] && [ "$RUNTIME_HASH" != "$LAST" ] && [ "$RUNTIME_HASH" != "$DQ_WROTE" ]; then
    if ! drift_quarantine "$v"; then
      log "$v: live content ${RUNTIME_HASH:0:10} is not what pull-sync last wrote, and quarantining it failed ($DQ_WHY) — NOT overwriting it"
      emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-drift-quarantine-failed-$v\",\"category\":\"systematic_failure\",\"source\":\"substrate_detected\",\"summary\":\"pull-sync would have overwritten live content under $RUNTIME_DIR/$v (content $RUNTIME_HASH, not a tree pull-sync wrote) with the clone (content $CLONE_HASH, git $HEAD), but could not copy it aside ($DQ_WHY), so it refused the overwrite. $v is held off the clone until the copy succeeds or the live tree is reconciled by hand.\",\"status\":\"open\"}}}}"
      failed=$((failed+1)); continue
    fi
    log "$v: live content ${RUNTIME_HASH:0:10} is not what pull-sync last wrote — QUARANTINED to $DQ_PATH before overwriting it with the clone (${CLONE_HASH:0:10}, git ${HEAD:0:10})"
    emit_infra_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"$INFRA_GAP_DRIFT-$v\",\"category\":\"source_divergence\",\"source\":\"substrate_detected\",\"summary\":\"pull-sync overwrote live content under $RUNTIME_DIR/$v that it had not written (live content $RUNTIME_HASH) with the clone (content $CLONE_HASH, git $HEAD). The live tree was copied first to $DQ_PATH. If it held a change newer than origin (a hand deploy that was never pushed), recover it from there and land it through git; if it was a stray draft, nothing is lost.\",\"classification_metadata\":{\"vessel\":\"$v\",\"quarantine_path\":\"$DQ_PATH\",\"runtime_hash\":\"$RUNTIME_HASH\",\"clone_hash\":\"$CLONE_HASH\",\"clone_head\":\"$HEAD\"},\"status\":\"open\"}}}}"
  fi
  RUNTIME_NONTEST="$(content_hash_nontest "$RUNTIME_DIR/$v")"; CLONE_NONTEST="$(content_hash_nontest "$d")"
  log "$v: content ${RUNTIME_HASH:0:10} -> ${CLONE_HASH:0:10} (git ${HEAD:0:10}) — mirroring into $RUNTIME_DIR"
  mirror_gated() { if [ -n "${PULLSYNC_ACCEPTED_DIR:-}" ]; then bash "$MIRROR_BIN" "$v" "$CLONE_DIR" "$1" "$1"; else /usr/local/bin/mirror-to-live "$v" "$CLONE_DIR" "$1" "$1"; fi; }
  if ! mirror_gated "$HEAD"; then log "$v: mirror failed — skipping"; failed=$((failed+1)); continue; fi
  MM_WHY=""
  if ! revert_target_hashes "$d" "$HEAD" "$RUNTIME_DIR/$v"; then MM_WHY="$RT_WHY"
  elif [ "$RT_LIVE" != "$RT_WANT" ]; then
    log "$v: !!! MIRROR MISMATCH — mirror exited 0 but live ($RT_LIVE) != the gated ${HEAD:0:10}'s tree ($RT_WANT); retrying from the gated sha"
    if ! mirror_gated "$HEAD"; then MM_WHY="the retry's mirror-to-live failed"
    elif ! revert_target_hashes "$d" "$HEAD" "$RUNTIME_DIR/$v"; then MM_WHY="$RT_WHY"
    elif [ "$RT_LIVE" != "$RT_WANT" ]; then MM_WHY="live $RT_LIVE != ${HEAD:0:10}'s tree $RT_WANT after a retry"; fi
  fi
  if [ -n "$MM_WHY" ]; then
    MM_RESTORE="no last-good to restore"
    if [ -n "$PREV_GOOD" ]; then
      if mirror_gated "$PREV_GOOD" && revert_target_hashes "$d" "$PREV_GOOD" "$RUNTIME_DIR/$v" && [ "$RT_LIVE" = "$RT_WANT" ]; then
        MM_RESTORE="restored last-good ${PREV_GOOD:0:10}, verified"
      else MM_RESTORE="restoring last-good ${PREV_GOOD:0:10} FAILED"; fi
    fi
    log "$v: !!! MIRROR MISMATCH — ${HEAD:0:10} did not land ($MM_WHY); $MM_RESTORE; NOT converging (no restart, last-good unchanged)"
    echo "$(content_hash "$RUNTIME_DIR/$v" "$d")" > "$MARKER_DIR/$v.runtime-sha" 2>/dev/null || true
    emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-mirror-mismatch-$v\",\"category\":\"systematic_failure\",\"source\":\"substrate_detected\",\"summary\":\"pull-sync mirrored $v at ${HEAD:0:10} but the live tree did not match that commit's tree ($MM_WHY); $MM_RESTORE. Not converged; the next tick retries from the gated sha.\",\"status\":\"open\"}}}}"
    failed=$((failed+1)); continue
  fi
  echo "$CLONE_HASH" > "$MARKER"
  _rt_after="$(content_hash "$RUNTIME_DIR/$v" "$d")"
  echo "$_rt_after" > "$MARKER_DIR/$v.runtime-sha" 2>/dev/null || true
  rm -f "$MARKER_DIR/$v.reverted" 2>/dev/null || true
  SELF_UNIT="$(vessel_unit "$v")"
  if { [ -z "$SELF_UNIT" ] || [ "${SELF_UNIT%.service}" = "$SELF_UNIT" ]; } && [ -d "$RUNTIME_DIR/$v/dist" ] && grep -q '"build"[[:space:]]*:' "$RUNTIME_DIR/$v/package.json" 2>/dev/null; then
    CONSUMERS="$(grep -lE "file:[^\"]*/$v\"" "$RUNTIME_DIR"/*/package.json 2>/dev/null | xargs -r -n1 dirname | xargs -r -n1 basename | grep -vx "$v" || true)"
    if [ -n "$CONSUMERS" ]; then
      log "$v: shared package changed -- rebuilding dist for consumers: $(echo $CONSUMERS | tr '\n' ' ')"
      BQ_FILE="$MARKER_DIR/$v.bounce-deferrals"; BQ_SINCE_FILE="$MARKER_DIR/$v.bounce-deferred-since"
      BQ_N="$(cat "$BQ_FILE" 2>/dev/null || echo 0)"; case "$BQ_N" in ''|*[!0-9]*) BQ_N=0 ;; esac
      BQ_SINCE="$(cat "$BQ_SINCE_FILE" 2>/dev/null || true)"; case "$BQ_SINCE" in ''|*[!0-9]*) BQ_SINCE="" ;; esac
      BQ_BUSY=""; BQ_WHY=""; BQ_PROBE=0
      for c in $CONSUMERS; do
        CU="$(vessel_unit "$c")"; CP="$(health_port "$c")"
        [ -n "$CU" ] && [ "${CU%.service}" != "$CU" ] && [ -n "$CP" ] || continue
        systemctl is-active "$CU" >/dev/null 2>&1 || continue
        restart_age_defer "$CP" "$BQ_N"
        [ -n "$RA_WHY" ] && log "$v: consumer $c — $RA_WHY"
        [ "$RA_DEFER" = 1 ] && { BQ_BUSY="$BQ_BUSY $c"; BQ_WHY="${BQ_WHY:+$BQ_WHY; }$c: $RA_WHY"; }
        [ "$RA_PROBE" = 1 ] && BQ_PROBE=1
      done
      if [ -n "$BQ_BUSY" ]; then
        tuning_param pull_sync.bounce_defer_max_ticks 6; BQ_MAX_TICKS="$TP_VALUE"
        tuning_param pull_sync.bounce_defer_max_seconds 5400; BQ_MAX_S="$TP_VALUE"
        BQ_AGE=0; [ -n "$BQ_SINCE" ] && BQ_AGE=$(( $(date +%s) - BQ_SINCE ))
        if [ "$BQ_PROBE" != 1 ] && { [ "$BQ_N" -ge "$BQ_MAX_TICKS" ] || { [ -n "$BQ_SINCE" ] && [ "$BQ_AGE" -ge "$BQ_MAX_S" ]; }; }; then
          log "$v: dependency bounce FORCED-AFTER-DEFER — deferred $BQ_N tick(s) over ${BQ_AGE}s (bounds ${BQ_MAX_TICKS} ticks / ${BQ_MAX_S}s); bouncing anyway, in-flight work on$BQ_BUSY may be lost ($BQ_WHY)"
          printf '{"at":"%s","actor":"pull-sync","action":"forced_dependency_bounce","vessel":"%s","busy":"%s","deferrals":%s,"age_s":%s}\n' \
            "$(date -Iseconds)" "$v" "${BQ_BUSY# }" "$BQ_N" "$BQ_AGE" >> "$DEFERRAL_LOG" 2>/dev/null || true
          emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-bounce-forced-$v\",\"category\":\"convergence_deferral\",\"source\":\"substrate_detected\",\"summary\":\"pull-sync forced the $v dependency bounce after deferring it $BQ_N tick(s) over ${BQ_AGE}s because consumers$BQ_BUSY always had young in-flight work; in-flight work may have been lost. A fleet with no idle tick needs a drain that does not depend on one.\",\"status\":\"open\"}}}}"
        else
          [ -n "$BQ_SINCE" ] || date +%s > "$BQ_SINCE_FILE" 2>/dev/null || true
          echo "$((BQ_N + 1))" > "$BQ_FILE" 2>/dev/null || true
          log "$v: DEFERRING dependency bounce of$(echo " "$CONSUMERS | tr '\n' ' ') — in flight on$BQ_BUSY ($BQ_WHY); bounce recorded as PENDING (last-good withheld) and will be taken on a later tick ($((BQ_N + 1))/${BQ_MAX_TICKS})"
          printf '{"at":"%s","actor":"pull-sync","action":"deferred_dependency_bounce_inflight","vessel":"%s","busy":"%s","deferral":%s}\n' \
            "$(date -Iseconds)" "$v" "${BQ_BUSY# }" "$((BQ_N + 1))" >> "$DEFERRAL_LOG" 2>/dev/null || true
          deferred=$((deferred+1)); continue
        fi
      fi
      rm -f "$BQ_FILE" "$BQ_SINCE_FILE" 2>/dev/null || true
      STAGE="$RUNTIME_DIR/$v/.dist.stage"; rm -rf "$STAGE"
      (cd "$RUNTIME_DIR/$v" && /root/.bun/bin/bun run tsc --project tsconfig.build.json --outDir "$STAGE") || true
      if [ ! -s "$STAGE/index.js" ]; then
        BUILD_TMP="$RUNTIME_DIR/$v/.build.tmp"; rm -rf "$BUILD_TMP" "$STAGE"; mkdir -p "$BUILD_TMP"
        (cd "$RUNTIME_DIR/$v" && tar --exclude=./node_modules --exclude=./dist --exclude=./.dist.stage --exclude=./.dist.prev --exclude=./.build.tmp -cf - .) | (cd "$BUILD_TMP" && tar -xf -) \
          && ln -s "$RUNTIME_DIR/$v/node_modules" "$BUILD_TMP/node_modules" && (cd "$BUILD_TMP" && PATH="/root/.bun/bin:$PATH" /root/.bun/bin/bun run build) && mv "$BUILD_TMP/dist" "$STAGE" || true
        rm -rf "$BUILD_TMP"
      fi
      if [ ! -s "$STAGE/index.js" ]; then
        log "$v: BUILD FAILED -- keeping live dist, no consumer touched"; rm -rf "$STAGE"
        emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-build-$v\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$v build failed at ${HEAD:0:10}; live dist kept, no consumer touched\",\"status\":\"open\"}}}}"
        failed=$((failed+1)); continue
      fi
      rm -rf "$RUNTIME_DIR/$v/.dist.prev"; mv "$RUNTIME_DIR/$v/dist" "$RUNTIME_DIR/$v/.dist.prev"; mv "$STAGE" "$RUNTIME_DIR/$v/dist"
      for c in $CONSUMERS; do
        CPKG="$(grep -lE "file:[^\"]*/$v\"" "$RUNTIME_DIR/$c/package.json" 2>/dev/null >/dev/null \
                && sed -nE 's/.*"([^"]+)"[[:space:]]*:[[:space:]]*"file:[^"]*\/'"$v"'".*/\1/p' "$RUNTIME_DIR/$c/package.json" | head -1)"
        [ -n "$CPKG" ] || continue
        CDIST="$RUNTIME_DIR/$c/node_modules/$CPKG/dist"
        [ -d "$CDIST" ] || continue
        link_entry_state "$v" "$RUNTIME_DIR/$c/node_modules/$CPKG"
        if [ "$LE_STATE" = relink ]; then
          log "$v: consumer $c does not resolve the shared dist ($LE_WHY) — relinking it (swap alone is invisible to it)"
          shared_package_relink "$v" "$RUNTIME_DIR/$c/node_modules/$CPKG" || { log "$v: consumer $c relink failed: $SPR_WHY"; bad="$c"; break; }
          log "link-audit: $c $CPKG relinked (fan-out of $v; old copy at $SPR_STALE)"
        fi
      done
      BOUNCED=""; bad="${bad:-}"
      for c in $CONSUMERS; do
        [ -z "$bad" ] || break
        CU="$(vessel_unit "$c")"; CP="$(health_port "$c")"
        [ -n "$CU" ] && [ "${CU%.service}" != "$CU" ] || continue
        systemctl is-active "$CU" >/dev/null 2>&1 || continue
        restart_breadcrumb "$c" "dependency bounce after $v converged"; RESTART_INSTALL="$(jq -nc --arg r "$v" --arg c "$HEAD" '{repo: $r, commit: $c}')" systemctl restart "$CU" 2>/dev/null || true; BOUNCED="$BOUNCED $c"; sleep "$STAGGER_SECONDS"
        if [ -n "$CP" ]; then ok=0; for _ in 1 2 3 4 5; do healthy "$CP" && { ok=1; break; }; sleep 4; done; [ "$ok" = 1 ] || { bad="$c"; break; }; fi
      done
      if [ -n "$bad" ]; then
        log "$v: consumer $bad UNHEALTHY after fan-out -- restoring prior dist, restarting bounced, HALTING"
        rm -rf "$RUNTIME_DIR/$v/dist"; mv "$RUNTIME_DIR/$v/.dist.prev" "$RUNTIME_DIR/$v/dist"
        for c in $BOUNCED; do restart_breadcrumb "$c" "dependency re-bounce after $v converged"; systemctl restart "$(vessel_unit "$c")" 2>/dev/null || true; done
        echo "$HEAD" > "$MARKER_DIR/$v.fanout-fail"
        emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-fanout-$v\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$v fan-out to ${HEAD:0:10} left $bad unhealthy; dist reverted, run halted\",\"status\":\"open\"}}}}"
        failed=$((failed+1)); break
      fi
      SHARED_SUM="$(md5sum "$RUNTIME_DIR/$v/dist/index.js" 2>/dev/null | cut -d' ' -f1)"
      UNPROP=""
      for c in $CONSUMERS; do
        CPKG="$(sed -nE 's/.*"([^"]+)"[[:space:]]*:[[:space:]]*"file:[^"]*\/'"$v"'".*/\1/p' "$RUNTIME_DIR/$c/package.json" 2>/dev/null | head -1)"
        [ -n "$CPKG" ] || continue
        CIDX="$RUNTIME_DIR/$c/node_modules/$CPKG/dist/index.js"
        [ -e "$CIDX" ] || continue
        [ "$(md5sum "$CIDX" 2>/dev/null | cut -d' ' -f1)" = "$SHARED_SUM" ] || UNPROP="$UNPROP $c"
      done
      if [ -n "$UNPROP" ]; then
        log "$v: FAN-OUT UNPROPAGATED to$UNPROP — healthy but running OLD code; withholding last-good so the next tick retries"
        emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-unpropagated-$v\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$v fan-out at ${HEAD:0:10} left consumers$UNPROP resolving a stale dist while reporting healthy; a built artifact that no consumer resolves is inert, and health cannot witness it\",\"status\":\"open\"}}}}"
        failed=$((failed+1)); continue
      fi
      rm -rf "$RUNTIME_DIR/$v/.dist.prev"; echo "$HEAD" > "$LAST_GOOD_DIR/$v"; rm -f "$MARKER_DIR/$v.fanout-fail"; log "$v: fan-out healthy AND propagated across$BOUNCED"
      refresh_clone_dependants "$v" "$d"
      synced=$((synced+1)); continue
    fi
  fi
  # 3. Restart + health-gate (only for active long-running units).
  UNIT="$(vessel_unit "$v")"
  case "$UNIT" in
    *.service) ;;
    *) if systemctl is-active "$v.service" >/dev/null 2>&1; then
         log "$v: inventory unit $UNIT is not a service, but $v.service is active — restarting it so the mirrored source takes effect"
         UNIT="$v.service"
       fi ;;
  esac
  PORT="$(health_port "$v")"
  UNIT_ACTIVE_STATE="$(systemctl is-active "$UNIT" 2>/dev/null || true)"
  if [ -n "$UNIT" ] && [ "${UNIT%.service}" != "$UNIT" ] && case "$UNIT_ACTIVE_STATE" in active|activating|failed) true ;; *) false ;; esac \
     && case "$(systemctl is-enabled "$UNIT" 2>/dev/null)" in masked|masked-runtime) true ;; *) false ;; esac; then
    MP="$(systemctl show "$UNIT" -p MainPID --value 2>/dev/null || echo '?')"
    log "$v: !!! MASKED AND $UNIT_ACTIVE_STATE — $UNIT is masked (MainPID $MP); it cannot be restarted, recovered, or updated"
    emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"unit-masked-while-active-$v\",\"category\":\"systematic_failure\",\"source\":\"substrate_detected\",\"summary\":\"Repair needed: $UNIT is MASKED and in state ${UNIT_ACTIVE_STATE} (MainPID $MP). A masked unit cannot be restarted, cannot be recovered by Restart=on-failure, and cannot receive converged code, so this process is serving traffic that no mechanism can update or revive — while is-active reports it healthy. Repair the capability by unmasking it if this deployment should run it (the running process is untouched by unmask), or by stopping it if the role excludes it.\",\"status\":\"open\"}}}}"
  fi
  if [ -n "$UNIT" ] && [ "${UNIT%.service}" != "$UNIT" ] && systemctl is-active "$UNIT" >/dev/null 2>&1 && ! { [ "$RUNTIME_NONTEST" != none ] && [ "$RUNTIME_NONTEST" = "$CLONE_NONTEST" ] \
            && [ ! -e "$MARKER_DIR/$v.restart-pending" ] && test_only_range "$d" "$PREV_GOOD" "$HEAD" \
            && log "$v: restart SKIPPED — ${PREV_GOOD:0:10}..${HEAD:0:10} is test-only (mirrored; $UNIT keeps running identical non-test code)"; }; then
    RESTART_DEFER_MAX="${RESTART_DEFER_MAX:-3}"
    DEFER_FILE="$MARKER_DIR/$v.restart-deferrals"
    DEFERRED_N="$(cat "$DEFER_FILE" 2>/dev/null || echo 0)"
    case "$DEFERRED_N" in ''|*[!0-9]*) DEFERRED_N=0 ;; esac
    [ -n "${Q_HELD:-}" ] && quiesce_mark "$Q_HELD"
    restart_age_defer "$PORT" "$DEFERRED_N"; INFLIGHT="$RA_INFLIGHT"
    if [ -n "${Q_BOUND:-}" ] && [ "$RA_DEFER" = 1 ] && [ "$RA_PROBE" != 1 ]; then
      if [ "${RA_FRESH:-0}" = 1 ]; then
        if ! owed_hold_bound "$v"; then
          Q_CARRY="$Q_HELD"; quiesce_mark "$Q_HELD" carry; echo "$Q_HELD" > "$MARKER_DIR/$v.quiesce-carry" 2>/dev/null || true
          RA_WHY="quiesce bound reached this tick, but the compose is progressing ($RA_WHY) — holding admission closed across ticks instead of restarting into it"
        fi
      else RA_DEFER=0; RA_WHY="quiesce bound reached this tick, $RA_WHY — restarting as the quiesce announced"; fi
    fi
    if [ "$RA_DEFER" = 1 ]; then
      { [ "${RA_PROGRESSING:-0}" = 1 ] || [ -n "${Q_CARRY:-}" ]; } || echo "$((DEFERRED_N + 1))" > "$DEFER_FILE" 2>/dev/null || true
      echo "$CLONE_HASH" > "$MARKER_DIR/$v.restart-pending" 2>/dev/null || true
      [ -s "$MARKER_DIR/$v.restart-owed-since" ] || date +%s > "$MARKER_DIR/$v.restart-owed-since" 2>/dev/null || true
      log "$v: DEFERRING restart — $RA_WHY; restart recorded as PENDING and will be taken on a later tick"
      printf '{"at":"%s","actor":"pull-sync","action":"deferred_restart_inflight","vessel":"%s","in_flight":%s,"deferral":%s}\n' \
        "$(date -Iseconds)" "$v" "$INFLIGHT" "$((DEFERRED_N + 1))" >> "$DEFERRAL_LOG" 2>/dev/null || true
      deferred=$((deferred+1)); continue
    fi
    [ -n "$RA_WHY" ] && log "$v: restarting — $RA_WHY"
    rm -f "$DEFER_FILE" 2>/dev/null || true
    rm -f "$MARKER_DIR/$v.restart-pending" "$MARKER_DIR/$v.restart-owed-since" 2>/dev/null || true
    restart_breadcrumb "$v" "converged to origin/dev${RA_OLDEST:+ (oldest in-flight ${RA_OLDEST}ms)}" "$INFLIGHT"
    RESTART_INSTALL="$(jq -nc --arg r "$v" --arg c "$HEAD" '{repo: $r, commit: $c}')" systemctl restart "$UNIT" 2>/dev/null || true
    Q_CARRY=""; quiesce_release
    sleep "$STAGGER_SECONDS"
    if [ -n "$PORT" ]; then
      ok=0
      for _ in 1 2 3 4 5; do healthy "$PORT" && { ok=1; break; }; sleep 4; done
      if [ "$ok" = 0 ]; then
        log "$v: UNHEALTHY after mirror+restart — reverting to last-good ${PREV_GOOD:0:10} and HALTING run"
        REVERT_OK=0; REVERT_WHY=""; REVERT_HEALTH=""
        if [ -z "$PREV_GOOD" ]; then
          REVERT_WHY="no last-good pin recorded"
        elif ! { if [ -n "${PULLSYNC_ACCEPTED_DIR:-}" ]; then bash "$MIRROR_BIN" "$v" "$CLONE_DIR" "$PREV_GOOD" "$PREV_GOOD"; else /usr/local/bin/mirror-to-live "$v" "$CLONE_DIR" "$PREV_GOOD" "$PREV_GOOD"; fi; }; then
          REVERT_WHY="mirror-to-live of ${PREV_GOOD:0:10} failed"
        elif ! revert_target_hashes "$d" "$PREV_GOOD" "$RUNTIME_DIR/$v"; then
          REVERT_WHY="$RT_WHY"
        elif [ "$RT_LIVE" != "$RT_WANT" ]; then
          REVERT_WHY="live content ${RT_LIVE:0:10} != ${PREV_GOOD:0:10}'s tree ${RT_WANT:0:10}"
        else REVERT_OK=1; fi
        [ "$(git -C "$d" symbolic-ref -q --short HEAD 2>/dev/null)" = "$BRANCH" ] || git -C "$d" checkout -q "$BRANCH" 2>/dev/null || true
        git -C "$d" reset --hard -q "$HEAD" 2>/dev/null || true
        _rv_rt="$(content_hash "$RUNTIME_DIR/$v" "$d")"
        echo "$_rv_rt" > "$MARKER_DIR/$v.runtime-sha" 2>/dev/null || true
        if [ "$REVERT_OK" = 1 ]; then
          echo "$_rv_rt" > "$MARKER_DIR/$v.reverted" 2>/dev/null || true
          log "$v: reverted to ${PREV_GOOD:0:10} — verified: live content ${RT_LIVE:0:10} == its tree"
        else
          rm -f "$MARKER_DIR/$v.reverted" 2>/dev/null || true
          log "$v: revert FAILED — $REVERT_WHY; $UNIT is still serving unhealthy code from ${HEAD:0:10} (pull-sync-revert-failed-$v)"
          emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-revert-failed-$v\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$v went unhealthy after pull-sync to ${HEAD:0:10} and the revert to last-good ${PREV_GOOD:0:10} did NOT land: $REVERT_WHY. The live tree under $RUNTIME_DIR/$v is not the last-good tree, so the unit is still running the code that failed its health check.\",\"classification_metadata\":{\"vessel\":\"$v\",\"attempted_head\":\"$HEAD\",\"prev_good\":\"$PREV_GOOD\",\"runtime_hash\":\"$_rv_rt\",\"prev_good_hash\":\"${RT_WANT:-}\"},\"status\":\"open\"}}}}"
        fi
        systemctl restart "$UNIT" 2>/dev/null || true
        if [ "$REVERT_OK" = 1 ]; then
          sleep "$STAGGER_SECONDS"; REVERT_HEALTH=unhealthy
          for _ in 1 2 3 4 5; do healthy "$PORT" && { REVERT_HEALTH=healthy; break; }; sleep 4; done
          if [ "$REVERT_HEALTH" = healthy ]; then
            log "$v: reverted and healthy on ${PREV_GOOD:0:10}"
          else log "$v: reverted to ${PREV_GOOD:0:10} but STILL UNHEALTHY — ${HEAD:0:10} may not be (the only) cause"; fi
        fi
        if [ "$REVERT_OK" = 1 ]; then
          _rv_sum="$v unhealthy after pull-sync to ${HEAD:0:10}; reverted to ${PREV_GOOD:0:10} (live content verified against its tree; $REVERT_HEALTH after the revert restart) and halted the sync run"
        else _rv_sum="$v unhealthy after pull-sync to ${HEAD:0:10}; revert to ${PREV_GOOD:-<none>} FAILED ($REVERT_WHY) — still running the unhealthy code; halted the sync run"; fi
        emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-unhealthy-$v\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$_rv_sum\",\"status\":\"open\"}}}}"
        failed=$((failed+1))
        break
      fi
    fi
    restart_siblings "$v" "$UNIT"
  fi
  echo "$HEAD" > "$LAST_GOOD_DIR/$v"
  synced=$((synced+1))
done
quiesce_release
carry_pass_end
carry_sweep
live_state_moves_report   # the leak watch's reader: one gap per (live file, day) that moved during a scrubbed run

SUPER_MARKER="$MARKER_DIR/super-repo.sha"
if [ "$SUPER_FETCH_OK" = 1 ]; then
  SHEAD="$(git -C "$SUPER_DIR" rev-parse HEAD 2>/dev/null || true)"
  SREMOTE="$(git -C "$SUPER_DIR" rev-parse "origin/$BRANCH" 2>/dev/null || true)"
  SLAST="$(cat "$SUPER_MARKER" 2>/dev/null || true)"
  if [ -n "$SHEAD" ] && [ -n "$SREMOTE" ] && [ "$SREMOTE" != "$SLAST" ]; then
    if [ "$SHEAD" != "$SREMOTE" ]; then
      if git -C "$SUPER_DIR" merge-base --is-ancestor "origin/$BRANCH" HEAD 2>/dev/null; then
        log "super-repo: clone ahead of origin (unpushed commits) — leaving for the push side"
      elif git -C "$SUPER_DIR" merge-base --is-ancestor HEAD "origin/$BRANCH" 2>/dev/null; then
        git -C "$SUPER_DIR" checkout -q "$BRANCH" 2>/dev/null || true
        _sp_err="$(git -C "$SUPER_DIR" pull --ff-only --no-rebase origin "$BRANCH" 2>&1)"
        if [ $? -eq 0 ]; then
          SHEAD="$(git -C "$SUPER_DIR" rev-parse HEAD)"
        else
          log "super-repo: ff-only pull FAILED — glue layer stays at $(git -C "$SUPER_DIR" rev-parse --short HEAD 2>/dev/null) while origin is ${SREMOTE:0:10}; git said: $(printf '%s' "$_sp_err" | tr '\n' ' ' | cut -c1-300)"
        fi
      else
        log "super-repo: clone DIVERGED from origin/$BRANCH — refusing (substrateGap)"
        emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-diverged-super-repo\",\"category\":\"source_divergence\",\"source\":\"substrate_detected\",\"summary\":\"super-repo clone at $SUPER_DIR diverged from origin/$BRANCH; pull-sync refuses to force — needs triage\",\"status\":\"open\"}}}}"
        failed=$((failed+1))
      fi
    fi
    if [ "$SHEAD" = "$SREMOTE" ] && [ "$SHEAD" != "$SLAST" ]; then
      SPREV="$(cat "$LAST_GOOD_DIR/super-repo" 2>/dev/null || true)"
      if [ -n "$SLAST" ]; then
        CHANGED="$(git -C "$SUPER_DIR" diff --name-only "$SLAST..$SHEAD" 2>/dev/null || echo all)"
      else CHANGED="all"; fi
      echo "$SHEAD" > "$SUPER_MARKER"
      log "super-repo: ${SLAST:-none} -> ${SHEAD:0:10} — refreshing glue layer"
      _sm_lag=""
      for _sm in $(git -C "$SUPER_DIR" config --file .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null | awk '{print $2}'); do
        [ -d "$SUPER_DIR/$_sm" ] || continue
        if [ -n "$(git -C "$SUPER_DIR/$_sm" status --porcelain --untracked-files=no 2>/dev/null)" ]; then _sm_lag="$_sm_lag $_sm"; continue; fi
        git -C "$SUPER_DIR" submodule update --init --quiet -- "$_sm" 2>/dev/null || _sm_lag="$_sm_lag $_sm(checkout-failed)"
      done
      [ -n "$_sm_lag" ] && log "super-repo: submodule worktrees left at old pointers (uncommitted work — NOT discarded):$_sm_lag"
      _sg_ok=0; stage_committed_glue "$SUPER_DIR" && _sg_ok=1
      _sg_src="$PULLSYNC_GLUE_STAGE/scripts/substrate"
      [ "$_sg_ok" = 1 ] && cov_ready "$_sg_src" && {
        for _rd_f in "$_sg_src"/*.ts "$_sg_src/memory-budget-check.sh" "$_sg_src/vessels.inventory.json"; do
          [ -f "$_rd_f" ] || continue
          cmp -s "$_rd_f" "/workspace/active-scripts/$(basename "$_rd_f")" 2>/dev/null && continue
          cov_allows "scripts/substrate/$(basename "$_rd_f")" "$_rd_f" || { cov_skip "scripts/substrate/$(basename "$_rd_f") (active-scripts)"; continue; }
          cp -f "$_rd_f" /workspace/active-scripts/ 2>/dev/null && _rd_copied="${_rd_copied:-} $(basename "$_rd_f")"
        done
        _rd_all=1
        for _rd_u in $(find "$_sg_src/units" -type f 2>/dev/null); do cov_allows "scripts/substrate/${_rd_u#"$_sg_src"/}" "$_rd_u" || { _rd_all=0; break; }; done
        [ "$_rd_all" = 1 ] && [ -d "$_sg_src/units" ] && rm -rf /workspace/active-scripts/units.new && cp -r "$_sg_src/units" /workspace/active-scripts/units.new \
          && rm -rf /workspace/active-scripts/units && mv /workspace/active-scripts/units.new /workspace/active-scripts/units; } || true
      _mf="${FLEET_DIR:-/workspace/substrate/fleet}/vessels.manifest.json"
      [ -f "$_mf" ] || _mf=/usr/local/share/substrate/vessels.manifest.json
      if [ -f "$_mf" ] && command -v jq >/dev/null 2>&1; then
        for _sv in $(jq -r '.vessels[] | select((.workdir // "") | startswith("$REPO_ROOT/repos/")) | .name' "$_mf" 2>/dev/null); do
          systemctl is-active "$_sv.service" >/dev/null 2>&1 || continue
          _svdir="$(jq -r --arg n "$_sv" '.vessels[] | select(.name==$n) | .workdir' "$_mf" 2>/dev/null | head -1)"
          _svdir="${_svdir##*/repos/}"
          [ -n "$_svdir" ] || continue
          if [ "$CHANGED" != "all" ] && ! grep -q "^repos/$_svdir/" <<<"$CHANGED"; then continue; fi
          restart_breadcrumb "$_sv" "super-repo convergence to ${SHEAD:0:10}" 2>/dev/null || true
          systemctl restart "$_sv.service" 2>/dev/null || true
          log "super-repo: restarted $_sv — it runs from repos/$_svdir in this clone and bun does not hot-reload a pulled change"
          sleep "$STAGGER_SECONDS"
          _svport="$(jq -r --arg n "$_sv" '.vessels[] | select(.name==$n) | .health_port // empty' "$_mf" 2>/dev/null | head -1)"
          if [ -n "$_svport" ]; then
            _ok=0
            for _ in 1 2 3 4 5; do healthy "$_svport" && { _ok=1; break; }; sleep 4; done
            [ "$_ok" = 0 ] && log "super-repo: $_sv did NOT return healthy on :$_svport after restart — left running; self-recovery owns escalation"
          fi
        done
      fi
      # The relay is restarted ONLY on a real relay.ts change (never on first convergence).
      if [ "$CHANGED" != "all" ] && grep -q '^scripts/substrate/federation-relay/relay\.ts$' <<<"$CHANGED" && systemctl is-active federation-relay.service >/dev/null 2>&1; then
        if fed_unit_runs_clone federation-relay.service; then
          systemctl restart federation-relay.service 2>/dev/null || true
        else
          log "super-repo: relay.ts changed in the clone but is NOT live: federation-relay runs ${FED_UNIT_WD} (the image bake), so a restart would reload the old file; not restarting (once the gate accepts it, converge_tier_b installs it there and restarts the relay)"
        fi
      fi
      _fed_changed=0; { [ "$CHANGED" = "all" ] || grep -q '^scripts/substrate/federation-relay/' <<<"$CHANGED"; } && _fed_changed=1
      _fed_clone=1
      if [ "$_fed_changed" = 1 ] && systemctl is-active federation-transport-vessel.service >/dev/null 2>&1 \
         && ! fed_unit_runs_clone federation-transport-vessel.service; then
        _fed_clone=0
        log "super-repo: scripts/substrate/federation-relay/ changed in the clone but is NOT live: federation-transport-vessel runs ${FED_UNIT_WD} (the image bake), so a restart would reload the old files and drop every circuit; not restarting (once the gate accepts it, converge_tier_b installs it there and restarts the transport)"
      fi
      if [ "$_fed_changed" = 1 ] && [ "$_fed_clone" = 1 ] && systemctl is-active federation-transport-vessel.service >/dev/null 2>&1; then
        systemctl restart federation-transport-vessel.service 2>/dev/null || true
        sleep "$STAGGER_SECONDS"
        ok=0
        for _ in 1 2 3 4 5; do healthy 8401 && { ok=1; break; }; sleep 4; done
        if [ "$ok" = 0 ]; then
          log "super-repo: federation-transport UNHEALTHY after convergence — reverting clone to ${SPREV:0:10} (marker keeps ${SHEAD:0:10}; substrateGap owns escalation)"
          [ -n "$SPREV" ] && git -C "$SUPER_DIR" reset --hard -q "$SPREV" 2>/dev/null || true
          systemctl restart federation-transport-vessel.service 2>/dev/null || true
          emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"pull-sync-unhealthy-super-repo\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"federation-transport-vessel unhealthy after super-repo convergence to ${SHEAD:0:10}; clone reverted to ${SPREV:0:10}\",\"status\":\"open\"}}}}"
          failed=$((failed+1))
        else
          echo "$SHEAD" > "$LAST_GOOD_DIR/super-repo"
          synced=$((synced+1))
        fi
      else
        echo "$SHEAD" > "$LAST_GOOD_DIR/super-repo"
        synced=$((synced+1))
      fi
    fi
  fi
fi
if [ -z "$PULLSYNC_ACCEPTED_DIR" ] && [ "$SUPER_FETCH_OK" = 1 ] && stage_committed_glue "${SUPER_REPO_DIR:-/workspace/git/super-repo}"; then
  _gr_src="$PULLSYNC_GLUE_STAGE/scripts/substrate/gate/gate-runner.sh"
  if [ -f "$_gr_src" ] && ! cmp -s "$_gr_src" "$GATE_LIBEXEC_DIR/gate-runner" 2>/dev/null && cov_ready "$PULLSYNC_GLUE_STAGE/scripts/substrate" \
     && { cov_allows scripts/substrate/gate/gate-runner.sh "$_gr_src" || { cov_skip scripts/substrate/gate/gate-runner.sh; false; }; }; then
    if _gr_syn="$(sh -n "$_gr_src" 2>&1)" && mkdir -p "$GATE_LIBEXEC_DIR" 2>/dev/null \
       && install -m 0755 "$_gr_src" "$GATE_LIBEXEC_DIR/.gate-runner.new" 2>/dev/null \
       && mv -f "$GATE_LIBEXEC_DIR/.gate-runner.new" "$GATE_LIBEXEC_DIR/gate-runner" 2>/dev/null; then
      log "gate: installed $GATE_LIBEXEC_DIR/gate-runner — the next tick runs the accepted gate (bootstrap)"
      mkdir -p -m 0700 /workspace/.gate 2>/dev/null || true
    else log "gate: !!! could not install $GATE_LIBEXEC_DIR/gate-runner ${_gr_syn:+(sh -n: $(printf '%s' "$_gr_syn" | tr '\n' ' ' | cut -c1-200))}"; fi
  fi
fi
seed_units() {
  local dir="${PULLSYNC_UNIT_DIR:-/usr/lib/systemd/system}" f
  for f in "$dir"/*.service; do
    [ -f "$f" ] || continue
    grep -qx 'Type=oneshot' "$f" && grep -qx 'RemainAfterExit=yes' "$f" || continue
    grep -E '^ExecStart=' "$f" | grep -qE '(^ExecStart=|[[:space:]])(\$\{SUBSTRATE_RUN_DIR\}|/workspace/active-scripts)/[A-Za-z0-9._-]+([[:space:]]|$)' || continue
    echo "${f##*/}"
  done
}
seed_script() {
  grep -E '^ExecStart=' "${PULLSYNC_UNIT_DIR:-/usr/lib/systemd/system}/$1" | grep -oE '(\$\{SUBSTRATE_RUN_DIR\}|/workspace/active-scripts)/[A-Za-z0-9._-]+' | head -1 | sed 's|.*/||'
}
seed_inputs() {
  local r="${PULLSYNC_RUN_DIR:-/workspace/active-scripts}" b
  b="$(seed_script "$1")"; [ -n "$b" ] || return 1
  printf '%s %s\n' "$(git hash-object "$r/$b" 2>/dev/null || echo none)" "$(git hash-object "$r/vessels.inventory.json" 2>/dev/null || echo none)"
}
seed_runs_here() {
  local sc="${PULLSYNC_SYSTEMCTL:-systemctl}" st
  [ "$($sc is-enabled "$1" 2>/dev/null)" = enabled ] && return 0
  st="$($sc show "$1" -p ActiveState --value 2>/dev/null)"
  [ "$st" = active ] || [ "$st" = failed ]
}
seed_skipped() {
  local u="$1"
  [ "$(cat "$MARKER_DIR/seed-skip.$u" 2>/dev/null)" = "$2" ] && return 0
  log "seeds: $(seed_script "$u") changed; $u is neither enabled nor started on this node (not placed here), so not run"
  printf '%s\n' "$2" > "$MARKER_DIR/seed-skip.$u" 2>/dev/null || true
}
apply_changed_seeds() {
  local sc="${PULLSYNC_SYSTEMCTL:-systemctl}" u now was changed=""
  for u in $(seed_units); do
    [ "$($sc show "$u" -p ConditionResult --value 2>/dev/null)" = no ] && continue
    now="$(seed_inputs "$u")" || continue
    was="$(cat "$MARKER_DIR/seed-blob.$u" 2>/dev/null)"
    [ "$now" = "$was" ] && continue
    if seed_runs_here "$u"; then changed="$changed $(seed_script "$u")"; else seed_skipped "$u" "$now"; fi
  done
  [ -n "$changed" ] && apply_reseeded_seeds $changed
  return 0
}
apply_reseeded_seeds() {
  local sc="${PULLSYNC_SYSTEMCTL:-systemctl}" u b blob inv
  [ $# -gt 0 ] || return 0
  for u in $(seed_units); do
    seed_runs_here "$u" || { log "seeds: $* copied; $u is neither enabled nor started here (not placed), so not run"; continue; }
    b="$(seed_script "$u")"
    blob="$(git hash-object "${PULLSYNC_RUN_DIR:-/workspace/active-scripts}/$b" 2>/dev/null || echo unknown)"
    inv="$($sc show "$u" -p InvocationID --value 2>/dev/null)"
    $sc reset-failed "$u" 2>/dev/null || true
    if $sc restart --no-block "$u" 2>/dev/null; then
      log "seeds: $* copied; $u run again over $b (blob $blob), so the rows it writes follow what was accepted"
      printf '%s %s %s\n' "$b" "$blob" "${inv:--}" > "$MARKER_DIR/seed-apply.$u" 2>/dev/null || true
      seed_inputs "$u" > "$MARKER_DIR/seed-blob.$u" 2>/dev/null || true
    else
      log "seeds: !!! could not run $u again over $b (blob $blob)"
      seed_gap "$u" "$b" "$blob" open "The accepted $b (blob $blob) could not be run again through $u (the restart was not queued): the rows the walk reads are not those of the accepted script" "" "not-queued" \
        || log "seeds: !!! the gap row for $u was not taken; the next copy runs it again"
    fi
  done
}
seed_gap() {
  local u="$1" base idf cur="" cst="" id rof=""
  base="pull-sync-seed-not-applied-$(printf '%s' "$u" | sed 's/[^A-Za-z0-9._-]/-/g')"
  idf="$MARKER_DIR/seed-gap-id.$u"; [ -f "$idf" ] && read -r cur cst < "$idf"
  if [ "$4" = open ]; then
    if [ -z "$cur" ]; then id="$base"
    elif [ "$cst" = closed ]; then id="$base-r$(date -u +%s)"; rof="$cur"
    else id="$cur"; fi
  else
    [ -n "$cur" ] && [ "$cst" = open ] || return 0
    id="$cur"
  fi
  emit_gap_checked "$(jq -n -c --arg id "$id" --arg rof "$rof" --arg u "$u" --arg b "$2" --arg blob "$3" --arg status "$4" --arg sum "$5" --arg st "${6:-}" --arg res "${7:-}" \
    '{impulse:{pointer:{type:"substrateGap_write",gap:({id:$id,category:"service_failure",source:"substrate_detected",status:$status,severity:"high",
      summary:$sum,classification_metadata:{class:"seed_not_applied",unit:$u,script:$b,blob:$blob,active_state:$st,result:$res}}
      + (if $rof == "" then {} else {recurrence_of:$rof} end))}}}')" || return 1
  printf '%s %s\n' "$id" "$4" > "$idf" 2>/dev/null || true
}
check_seed_applies() {
  local sc="${PULLSYNC_SYSTEMCTL:-systemctl}" f u st res b="" blob="" before="" filed
  for f in "$MARKER_DIR"/seed-apply.*.service; do
    [ -e "$f" ] || continue; u="${f##*/seed-apply.}"
    read -r b blob before < "$f" 2>/dev/null || true
    filed="$(cat "$f.gap" 2>/dev/null)"
    [ -n "$($sc show "$u" -p Job --value 2>/dev/null)" ] && continue
    if [ "$($sc show "$u" -p ConditionResult --value 2>/dev/null)" = no ]; then log "seeds: $u's condition is false here, so $b was not run; not applicable on this node"; rm -f "$f" "$f.gap"; continue; fi
    if [ -n "$before" ] && [ "$before" != "-" ] && [ "$($sc show "$u" -p InvocationID --value 2>/dev/null)" = "$before" ]; then
      if seed_gap "$u" "$b" "$blob" open "The accepted $b (blob $blob) was to be run again through $u, but its job was dropped without running: the rows the walk reads are not those of the accepted script" "" "job_dropped"; then
        log "seeds: !!! $u's rerun over $b (blob $blob) was dropped without running; gap filed"
        rm -f "$f" "$f.gap"
      else log "seeds: !!! $u's rerun over $b (blob $blob) was dropped; the gap row was not taken, filed again next tick"; fi
      continue
    fi
    st="$($sc show "$u" -p ActiveState --value 2>/dev/null)"; res="$($sc show "$u" -p Result --value 2>/dev/null)"
    case "$st" in activating|reloading) continue ;; esac
    if [ "$st" = active ] && [ "$res" = success ]; then
      log "seeds: $u applied $b (blob $blob)"
      seed_gap "$u" "$b" "$blob" closed "$u ran $b (blob $blob) to the end: its rows follow the accepted script" && rm -f "$f" "$f.gap"
      continue
    fi
    [ "$filed" = "$blob" ] && continue
    if seed_gap "$u" "$b" "$blob" open "The accepted $b (blob $blob) was run again through $u and did not finish well ($st, $res): the rows the walk reads are not those of the accepted script" "$st" "$res"; then
      printf '%s' "$blob" > "$f.gap" 2>/dev/null || true
      log "seeds: !!! $u did not apply $b (blob $blob): $st, $res; gap filed"
    else log "seeds: !!! $u did not apply $b (blob $blob): $st, $res; the gap row was not taken, filed again next tick"; fi
  done
}
revive_failed_timers() {
  local sc="${PULLSYNC_SYSTEMCTL:-systemctl}" t svc d why n f revived=" "
  for t in $($sc list-units --type=timer --state=failed --no-legend --plain 2>/dev/null | awk '{print $1}'); do
    case "$t" in *.timer) ;; *) continue ;; esac
    [ "$($sc is-enabled "$t" 2>/dev/null)" = enabled ] || continue
    svc="$($sc show "$t" -p Unit --value 2>/dev/null)"; [ -n "$svc" ] || svc="${t%.timer}.service"
    why=""
    [ "$($sc show "$svc" -p LoadState --value 2>/dev/null)" = loaded ] || why="$svc does not load"
    for d in $($sc show "$svc" -p Requires -p Requisite --value 2>/dev/null | tr ' ' '\n' | grep .); do
      case "$($sc show "$d" -p LoadState --value 2>/dev/null)" in loaded) ;; *) why="${why:+$why; }$svc requires $d, which does not load (masked or missing)" ;; esac
    done
    if [ -n "$why" ]; then log "timers: $t stays failed — $why"; continue; fi
    f="$MARKER_DIR/timer-revive.$t"; n=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 ))
    if $sc reset-failed "$t" 2>/dev/null && $sc start "$t" 2>/dev/null; then
      log "timers: revived $t (failed; its service $svc now loads and its requirements load) — revive $n"
      echo "$n" > "$f" 2>/dev/null || true; revived="$revived$t "
      if [ "$n" -ge 3 ]; then
        emit_gap "$(jq -n -c --arg t "$t" --arg s "$svc" --arg n "$n" \
          '{impulse:{pointer:{type:"substrateGap_write",gap:{id:("pull-sync-timer-keeps-failing-" + ($t|gsub("[^A-Za-z0-9._-]";"-"))),category:"service_failure",source:"substrate_detected",status:"open",summary:("pull-sync revived the failed timer " + $t + " on " + $n + " consecutive ticks and it failed again each time, although " + $s + " loads and its requirements load. The cause is in the service run itself or a dependency that fails at start; read journalctl -u " + $t + " -u " + $s + ".")}}}}' 2>/dev/null)"
      fi
    else log "timers: !!! could not reset/start $t"; fi
  done
  for f in "$MARKER_DIR"/timer-revive.*.timer; do
    [ -e "$f" ] || continue; t="${f##*/timer-revive.}"
    case "$revived" in *" $t "*) continue ;; esac
    [ "$($sc is-failed "$t" 2>/dev/null)" = failed ] || [ "$($sc show "$t" -p ActiveState --value 2>/dev/null)" = failed ] || rm -f "$f"
  done
}
converge_units "${SUPER_REPO_DIR:-/workspace/git/super-repo}"
revive_failed_timers
apply_changed_seeds
check_seed_applies
converge_fleet_defs "${SUPER_REPO_DIR:-/workspace/git/super-repo}"
converge_tier_b
while IFS='|' read -r gv gq gh gd; do
  [ -n "$gv" ] || continue
  gleft=$(( ${UNIT_TIMEOUT_S:-3600} - ( $(date +%s) - PULLSYNC_T0 ) - ${FAILTEST_GEN_MARGIN_S:-240} ))
  if [ "$gleft" -lt 200 ]; then log "$gv: failing-test generator deferred to a later tick (${gleft}s of tick budget left)"; rm -rf "$gq"; continue; fi
  FAILTEST_GEN_DEADLINE=$(( $(date +%s) + gleft )) close_failing_test_gaps "$gv" "$gh" "$gd" || true
  gleft=$(( ${UNIT_TIMEOUT_S:-3600} - ( $(date +%s) - PULLSYNC_T0 ) - ${FAILTEST_GEN_MARGIN_S:-240} ))
  FAILTEST_GEN_DEADLINE=$(( $(date +%s) + gleft )) gen_failing_test_gaps "$gv" "$(cat "$gq/out" 2>/dev/null)" "$gq/prev" "$gh" "$gd" || true
  rm -rf "$gq"
done <<< "$GEN_QUEUE"
lift_held_gaps_each "$CLONE_DIR" || true
# A changed closer, over every vessel's open gaps (see close_failing_test_gaps_each).
gleft=$(( ${UNIT_TIMEOUT_S:-3600} - ( $(date +%s) - PULLSYNC_T0 ) - ${FAILTEST_GEN_MARGIN_S:-240} ))
if [ "$gleft" -ge 200 ]; then FAILTEST_GEN_DEADLINE=$(( $(date +%s) + gleft )) close_failing_test_gaps_each "$CLONE_DIR" || true; fi
carry_gap_repo || true
carry_infra_gaps || true
close_passed_regressions || true
close_converged_divergence_gaps || true
walk_trees_check 50 3 || true
grade_check || true
while IFS='|' read -r sl_v sl_h sl_d sl_g; do
  [ -n "$sl_v" ] || continue
  slow_lane_run "$sl_v" "$sl_h" "$sl_d" "$sl_g" || true
done <<< "${SLOW_QUEUE:-}"
log "done — synced=$synced skipped=$skipped deferred=$deferred failed=$failed coverage_skipped=$COV_SKIPPED coverage_map=$COV_STATE link_audit=ok:$LA_OK/relinked:$LA_RELINKED/deferred:$LA_DEFERRED/refused:$LA_REFUSED/absent:$LA_ABSENT tier_b=$TIERB_STATE"
if [ "$failed" -gt 0 ]; then log "exiting non-zero: $failed repo(s) did not converge"; exit 1; fi
exit 0
