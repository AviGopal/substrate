#!/usr/bin/env bash
set -uo pipefail
LEVELS="live seeded served usable connected"
KNOWN_ANSWER_GOAL="How many vessels are currently registered in the discovery registry? Report the number."
OPERATOR_TAG="operator:substrate-status"
REQ_LEVEL=""; WAIT=0; TIMEOUT=900; QUICK=0; JSON=0; SERVICES_ONLY=0; REPORT=0; PROBE=""; PLANT_ASK=0; ASK_ROWS=""
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
  case "$1" in
    --level) REQ_LEVEL="${2:-}"; shift 2 ;;
    --wait) REQ_LEVEL="${2:-}"; WAIT=1; shift 2 ;;
    --timeout) TIMEOUT="${2:-}"; shift 2 ;;
    --quick) QUICK=1; shift ;;
    --json) JSON=1; shift ;;
    --services-only) SERVICES_ONLY=1; shift ;;
    --report) REPORT=1; shift ;;
    --probe) PROBE="${2:-}"; shift 2 ;;
    --plant-ask) PLANT_ASK=1; shift ;;
    --ask-rows) ASK_ROWS="${2:-}"; [ -n "$ASK_ROWS" ] || { echo "[status] --ask-rows needs an ask id" >&2; exit 2; }; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[status] unknown arg: $1" >&2; exit 2 ;;
  esac
done
case "$TIMEOUT" in ''|*[!0-9]*) echo "[status] --timeout needs a number of seconds" >&2; exit 2 ;; esac
if [ -n "$REQ_LEVEL" ]; then
  case " $LEVELS " in *" $REQ_LEVEL "*) ;; *) echo "[status] unknown level '$REQ_LEVEL' (one of: $LEVELS)" >&2; exit 2 ;; esac
fi
case "$PROBE" in ''|llm|goal) ;; *) echo "[status] unknown probe '$PROBE' (llm|goal)" >&2; exit 2 ;; esac
command -v jq >/dev/null 2>&1 || { echo "[status] jq required" >&2; exit 2; }
command -v curl >/dev/null 2>&1 || { echo "[status] curl required" >&2; exit 2; }
ENV_FILE="${SUBSTRATE_ENV_FILE:-/etc/substrate/env}"
envval() {
  local k="$1" v=""
  if [ -r "$ENV_FILE" ]; then v="$(grep -m1 "^$k=" "$ENV_FILE" 2>/dev/null | cut -d= -f2- | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")"; fi
  if [ -z "$v" ]; then v="$(printenv "$k" 2>/dev/null || true)"; fi
  printf '%s' "$v"
}
launchval() {
  local k="$1" d="${2:-}" v
  v="$(printenv "$k" 2>/dev/null || true)"
  [ -n "$v" ] || v="$(envval "$k")"
  if [ -z "$v" ] && [ -r /proc/1/environ ]; then v="$(tr '\0' '\n' </proc/1/environ 2>/dev/null | grep -m1 "^$k=" | cut -d= -f2- || true)"; fi
  printf '%s' "${v:-$d}"
}
load_endpoints() {
  KEY="$(envval METABOB_API_KEY)"
  IDENTITY_EP="$(envval IDENTITY_VESSEL_URL)"; IDENTITY_EP="${IDENTITY_EP:-http://127.0.0.1:8101}"
  DISCOVERY_EP="$(envval DISCOVERY_ENDPOINT)"; DISCOVERY_EP="${DISCOVERY_EP:-http://127.0.0.1:8100}"
  HUB_DISCOVERY="$(envval HUB_DISCOVERY_URL)"
}
load_endpoints
PORT_PREFIX="$(launchval SUBSTRATE_PORT_PREFIX 18)"
PREFIX_PASSED=0; [ -n "$(launchval SUBSTRATE_PORT_PREFIX)" ] && PREFIX_PASSED=1
BY_MANIFEST=0
if printenv SUBSTRATE_PORT_PREFIX >/dev/null 2>&1 \
  || { [ -r /proc/1/environ ] && tr '\0' '\n' </proc/1/environ 2>/dev/null | grep -q '^SUBSTRATE_PORT_PREFIX='; }; then
  BY_MANIFEST=1
fi
port_alias() {
  case "$1" in
    8080) echo ACTIVITY_API_PORT ;; 8090) echo DEV_VESSEL_PORT ;; 8100) echo DISCOVERY_PORT ;;
    8101) echo IDENTITY_PORT ;;
    8260) echo CONCEPT_DB_PORT ;; 8270) echo STATEFUL_UI_PORT ;; 8310) echo HUMAN_SURFACE_PORT ;;
    30333) echo RELAY_PORT ;;
  esac
}
host_port_for() {
  local a v=""
  a="$(port_alias "$1")"
  [ -n "$a" ] && v="$(launchval "$a")"
  if [ -n "$v" ]; then printf '%s' "$v"; else printf '%s%s' "$PORT_PREFIX" "${1: -3}"; fi
}
ALIASES_USED=""
for _p in 8080 8090 8100 8101 8260 8270 8310 30333; do
  _a="$(port_alias "$_p")"
  [ -n "$(launchval "$_a")" ] && ALIASES_USED="${ALIASES_USED:+$ALIASES_USED }$_a"
done
unset _p _a
TRACE_HOST_PORT="$(host_port_for 8080)"
DISCOVERY_HOST_PORT="$(host_port_for 8100)"
IS_SPOKE=0; [ -n "$HUB_DISCOVERY" ] && IS_SPOKE=1
case ",$(envval ENABLED_ROLES)," in *,spoke,*) IS_SPOKE=1 ;; esac
PROFILE="$(envval PROFILE_EFFECTIVE)"
[ -n "$PROFILE" ] || PROFILE="$(envval PROFILE)"
if [ -z "$PROFILE" ]; then
  if [ -n "$(envval ENABLED_ROLES)$(envval ENABLED_VESSELS)" ]; then PROFILE="custom"
  elif [ "$IS_SPOKE" = 1 ]; then PROFILE="spoke"
  else PROFILE="standalone"; fi
fi
ENGINE="unknown"
if [ -e /run/.containerenv ]; then ENGINE="podman"; elif [ -e /.dockerenv ]; then ENGINE="docker"; fi
IMAGE_REVISION="$(head -n1 /etc/substrate/image-revision 2>/dev/null || true)"
IMAGE_REVISION="${IMAGE_REVISION:-unknown}"
INV="${VESSELS_INVENTORY:-}"
if [ -z "$INV" ]; then
  for c in /workspace/substrate/fleet/vessels.inventory.json /usr/local/share/substrate/vessels.inventory.json "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/vessels.inventory.json"; do
    [ -f "$c" ] && { INV="$c"; break; }
  done
fi
READY_BIN="${SUBSTRATE_READY_BIN:-}"
if [ -z "$READY_BIN" ]; then
  for c in /usr/local/bin/substrate-ready "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/substrate-ready.sh"; do [ -x "$c" ] && { READY_BIN="$c"; break; }; done
fi
MANIFEST="${SUBSTRATE_MANIFEST:-/usr/local/share/substrate/docker-compose.yml}"
auth_hdr() { printf 'Authorization: ApiKey %s' "$KEY"; }
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time "${2:-5}" "$1" 2>/dev/null || true; }
unit_prop() { systemctl show "$1" -p "$2" --value 2>/dev/null || true; }
unit_active() { [ "$(systemctl is-active "$1" 2>/dev/null || true)" = "active" ]; }
unit_is_job() {
  [ "$(systemctl show -p Type --value "$1" 2>/dev/null)" = oneshot ] && [ -n "$(systemctl show -p TriggeredBy --value "$1" 2>/dev/null)" ]
}
level_index() { local i=0 l; for l in $LEVELS; do [ "$l" = "$1" ] && { echo "$i"; return; }; i=$((i+1)); done; echo 99; }
LLM_PASSED_ONCE=0; LLM_EVID_CACHE=""; LLM_FAIL_AT=0; LLM_FAIL_EVID=""; LLM_FAIL_TERMINAL=""
LLM_RETRY_AFTER="${STATUS_LLM_RETRY_AFTER:-60}"
TERMINAL=""
probe_llm() {
  P_VAL=unknown; P_EVID=""
  if [ "$LLM_PASSED_ONCE" = 1 ]; then P_VAL=pass; P_EVID="$LLM_EVID_CACHE (cached for this wait)"; return; fi
  if [ "$LLM_FAIL_AT" -gt 0 ] && [ $(( $(date +%s) - LLM_FAIL_AT )) -lt "$LLM_RETRY_AFTER" ]; then
    P_VAL=fail; P_EVID="$LLM_FAIL_EVID (held; re-probed after ${LLM_RETRY_AFTER}s)"
    [ -n "$LLM_FAIL_TERMINAL" ] && TERMINAL="$LLM_FAIL_TERMINAL"
    return
  fi
  local ports="" f p u tried=0 ok=0 why="" lr
  for f in /etc/systemd/system/llm-*.service /usr/lib/systemd/system/llm-*.service; do
    [ -f "$f" ] || continue
    u="$(basename "$f")"
    unit_active "$u" || continue
    p="$(grep -m1 '^Environment=PORT=' "$f" 2>/dev/null | cut -d= -f3 | tr -dc '0-9')"
    [ -n "$p" ] && case " $ports " in *" $p "*) ;; *) ports="$ports $p" ;; esac
  done
  [ -n "$ports" ] || ports="8221 8223 8225"
  for p in $ports; do
    [ "$(http_code "http://127.0.0.1:$p/health" 3)" = "200" ] || continue
    tried=$((tried+1))
    lr="$(curl -s --max-time 45 -X POST "http://127.0.0.1:$p/resolve" -H 'Content-Type: application/json' -H "$(auth_hdr)" \
          -d '{"type":"llm_completion","prompt":"reply with the single word ok","max_tokens":16,"task_type":"install_probe"}' 2>/dev/null || true)"
    case "$lr" in
      *'"resolved":true'*) ok=$((ok+1)) ;;
      *) [ -n "$why" ] || why="$(printf '%s' "$lr" | tr -d '\n' | head -c 160)" ;;
    esac
  done
  if [ "$ok" -gt 0 ]; then P_VAL=pass; P_EVID="$ok/$tried local llm arm(s) answered a real completion"; LLM_PASSED_ONCE=1; LLM_EVID_CACHE="$P_EVID"; return; fi
  lr="$(curl -s --max-time 60 -X POST "$DISCOVERY_EP/resolve" -H 'Content-Type: application/json' -H "$(auth_hdr)" \
        -d '{"pointer":{"type":"llm_completion","prompt":"reply with the single word ok","max_tokens":16,"task_type":"install_probe"}}' 2>/dev/null || true)"
  if printf '%s' "$lr" | jq -e '(.resolved == true) or ((.content // .body.content // "") | tostring | length > 0)' >/dev/null 2>&1 && ! printf '%s' "$lr" | jq -e '.error' >/dev/null 2>&1; then
    P_VAL=pass; P_EVID="llm_completion answered through discovery ($DISCOVERY_EP); $tried local arm(s) listening"
    LLM_PASSED_ONCE=1; LLM_EVID_CACHE="$P_EVID"; return
  fi
  local keys="" k
  for k in ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY GOOGLE_API_KEY GROQ_API_KEY MISTRAL_API_KEY CHUTES_API_KEY VLLM_BASE_URL VLLM_ENDPOINTS RUNPOD_ENDPOINT_ID; do
    [ -n "$(envval "$k")" ] && keys="$keys $k"
  done
  if [ -z "$lr" ] && [ "$tried" = 0 ] && { [ -n "$keys" ] || [ "$IS_SPOKE" = 1 ]; }; then
    P_VAL=unknown; P_EVID="no local arm listening and discovery ($DISCOVERY_EP) did not answer llm_completion"
  else
    P_VAL=fail
    if [ -z "$keys" ]; then
      P_EVID="no LLM arm completed: no provider key is set (ANTHROPIC_API_KEY, OPENAI_API_KEY, ...) and no federated arm answered"
      [ "$IS_SPOKE" = 1 ] || [ -n "$(envval PEER_DISCOVERY_ENDPOINTS)" ] || TERMINAL="no provider key is set and no peer is configured to federate an arm from"
    else P_EVID="no LLM arm completed ($tried local arm(s) tried; providers configured:$keys); first error: ${why:-$(printf '%s' "$lr" | tr -d '\n' | head -c 160)}"; fi
    LLM_FAIL_AT="$(date +%s)"; LLM_FAIL_EVID="$P_EVID"; LLM_FAIL_TERMINAL="$TERMINAL"
  fi
}
GOAL_NOT_ASKED=""; GOAL_COUNTS=""
GOAL_DISPATCHES=0; GOAL_DISPATCH_ID=""; GOAL_ROUTE=""; GOAL_LAST_EVID=""
GOAL_LAST_ID=""; GOAL_LAST_EXEC=""
WAIT_DEADLINE=0
GOAL_MAX_DISPATCHES="${STATUS_GOAL_MAX_DISPATCHES:-3}"
GOAL_BOUND="${STATUS_GOAL_TIMEOUT:-180}"
registry_count() {
  records_call '{"type":"vesselRegistry"}' | jq -r 'if type == "object" and (.vessels | type) == "array" then (.vessels | length) else empty end' 2>/dev/null || true
}
records_call() {
  curl -s --max-time 30 -X POST "$DISCOVERY_EP/resolve" -H 'Content-Type: application/json' -H "$(auth_hdr)" -d "$(jq -nc --argjson p "$1" '{pointer:$p}')" 2>/dev/null \
    | jq -c 'if type == "object" and has("body") and (has("failure") | not) then .body elif type == "object" and has("content") and (has("failure") | not) then .content else . end' 2>/dev/null || true
}
probe_goal() {
  P_VAL=unknown; P_EVID=""
  local resp id outs r deadline
  GOAL_ROUTE="walk"
  if [ -z "$GOAL_DISPATCH_ID" ]; then
    if [ "$GOAL_DISPATCHES" -ge "$GOAL_MAX_DISPATCHES" ]; then
      P_VAL=fail; P_EVID="known-answer goal did not reach after $GOAL_DISPATCHES ask(s); last: ${GOAL_LAST_EVID:-none}"
      TERMINAL="the known-answer goal's ask budget ($GOAL_MAX_DISPATCHES) is spent"
      return
    fi
    if [ "$(envval SUBSTRATE_ACCEPTANCE)" != 1 ] && [ "$PLANT_ASK" != 1 ]; then
      GOAL_NOT_ASKED="the known-answer goal is an ask the walk works in this fleet's live records until it lapses; it is written only on a declared acceptance install (SUBSTRATE_ACCEPTANCE=1) or with --plant-ask"
      P_VAL=unknown; P_EVID="not asked: $GOAL_NOT_ASKED"
      return
    fi
    if [ "$(systemctl is-active substrate-pull-sync.service 2>/dev/null)" = activating ]; then
      P_VAL=unknown
      P_EVID="pull-sync is converging this node's vessels and restarts the ones it moves; the known-answer goal is asked once it finishes"
      return
    fi
    GOAL_COUNTS="$(registry_count)"
    if [ -z "$GOAL_COUNTS" ]; then P_VAL=unknown; P_EVID="discovery's registry could not be read, so there is no known answer to check the walk's against; not asked"; return; fi
    resp="$(records_call "$(jq -nc --arg g "$KNOWN_ANSWER_GOAL" --arg t "$OPERATOR_TAG" \
      '{type:"record_write", row:{shape:"world_changed", what:$g, tags:[$t,"install_probe"]}, writer:"substrate-status", role:"owner"}')")"
    id="$(printf '%s' "$resp" | jq -r 'if type == "object" and .shape == "world_changed" then (.id // empty) else empty end' 2>/dev/null || true)"
    if [ -z "$id" ]; then
      case "$resp" in
        *"never a person's, an operator's or this node's owner rows"*)
          P_VAL=unknown; P_EVID="this node's records is another node's, which takes no owner's ask from here; the known-answer goal is walked where records runs" ;;
        "") P_VAL=unknown; P_EVID="records could not be reached through discovery to write the known-answer goal" ;;
        *) P_VAL=fail; P_EVID="records did not take the known-answer goal: $(printf '%s' "$resp" | tr -d '\n' | head -c 160)" ;;
      esac
      return
    fi
    GOAL_DISPATCH_ID="$id"; GOAL_DISPATCHES=$((GOAL_DISPATCHES+1))
  fi
  id="$GOAL_DISPATCH_ID"; GOAL_LAST_ID="$id"
  deadline=$(( $(date +%s) + GOAL_BOUND ))
  [ "$WAIT_DEADLINE" -gt 0 ] && [ "$WAIT_DEADLINE" -lt "$deadline" ] && deadline="$WAIT_DEADLINE"
  r=""
  while :; do
    outs="$(records_call "$(jq -nc --arg id "$id" '{type:"record_read", shape:"outcome", where:{event_ref:$id}}')" \
      | jq -c 'if type == "array" then [.[] | select(.role == "described")] else [] end' 2>/dev/null || echo '[]')"
    r="$(printf '%s' "$outs" | jq -r 'if any(.[]; .r == 1) then "1" elif any(.[]; .r == 0) then "0" else "" end' 2>/dev/null || true)"
    GOAL_LAST_EXEC="$(printf '%s' "$outs" | jq -r '([.[] | select(.r == 1)] + .) | (.[0].id // empty)' 2>/dev/null || true)"
    [ -n "$r" ] && break
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep 5
  done
  case "$r" in
    1)
      GOAL_DISPATCH_ID=""
      local cited texts n said=""
      cited="$(printf '%s' "$outs" | jq -c '[.[] | select(.r == 1) | (.evidence_refs // [])[]] | unique' 2>/dev/null || echo '[]')"
      texts="$(records_call "$(jq -nc --argjson ids "$cited" '{type:"record_read", ids:$ids}')" \
        | jq -r 'if type == "array" then .[] | select(.shape == "answer") | (.text // "") else empty end' 2>/dev/null || true)"
      GOAL_COUNTS="$GOAL_COUNTS $(registry_count)"
      for n in $GOAL_COUNTS; do
        grep -Eq "(^|[^0-9])$n([^0-9]|\$)" <<<"$texts" && { said="$n"; break; }
      done
      if [ -n "$said" ]; then
        P_VAL=pass; P_EVID="known-answer goal reached: the walk graded ask $id r 1 (outcome ${GOAL_LAST_EXEC:-?}) and its answer states the registry's $said vessels"
      else
        P_VAL=fail; P_EVID="known-answer goal NOT reached: the walk graded ask $id r 1 (outcome ${GOAL_LAST_EXEC:-?}) but no answer it cites states the registry's count ($(printf '%s' "$GOAL_COUNTS" | xargs)): a hollow completion"
        GOAL_LAST_EVID="$P_EVID"
      fi ;;
    0)
      GOAL_DISPATCH_ID=""
      P_VAL=fail; P_EVID="known-answer goal NOT reached: the walk graded ask $id r 0 (outcome ${GOAL_LAST_EXEC:-?})"
      GOAL_LAST_EVID="$P_EVID" ;;
    *) P_VAL=unknown; P_EVID="ask $id has no outcome yet at the poll bound (${GOAL_BOUND}s)" ;;
  esac
}
ASK_ROWS_ROUNDS=3
ASK_ROWS_IDS=200
if [ -n "$ASK_ROWS" ]; then
  read_lines() {
    local a; a="$(records_call "$1")"
    printf '%s\n' "${a:-null}" | jq -c --argjson q "$1" 'if type == "array" then .[] else {read_failed: $q, answer: .} end' 2>/dev/null \
      || jq -nc --argjson q "$1" --arg a "${a:0:200}" '{read_failed: $q, answer_unparsed: $a}'
  }
  rows="$(for q in "$(jq -nc --arg id "$ASK_ROWS" '{type:"record_read", ids:[$id]}')" \
                   "$(jq -nc --arg id "$ASK_ROWS" '{type:"record_read", where:{root:$id}}')" \
                   "$(jq -nc --arg id "$ASK_ROWS" '{type:"record_read", root:$id, calls:"all"}')"; do read_lines "$q"; done)"
  asked='[]'; unread=0; failed=""
  for round in $(seq 1 "$ASK_ROWS_ROUNDS") cut; do
    want="$(printf '%s\n' "$rows" | jq -sc --argjson asked "$asked" '
      map(select(type == "object" and (has("read_failed") | not))) as $r
      | [$r[] | (([.input_refs] | flatten | .[]), ([.uses] | flatten | .[]), ([.evidence_refs] | flatten | .[]), .event_ref, .selection_ref)
          | select(type == "string" and length > 0)] | unique - ($r | map(.id // empty)) - $asked' 2>/dev/null)" \
      || { failed="the cited ids could not be taken from the rows read"; break; }
    [ "$want" = '[]' ] && break
    room=$(( ASK_ROWS_IDS - $(jq 'length' <<<"$asked") ))
    if [ "$round" = cut ] || [ "$room" -le 0 ]; then unread="$(jq 'length' <<<"$want")"; break; fi
    take="$(jq -c --argjson n "$room" '.[:$n]' <<<"$want")" && asked="$(jq -c --argjson t "$take" '. + $t' <<<"$asked")" || { failed="the cited ids to read could not be listed"; break; }
    rows="$rows
$(read_lines "$(jq -nc --argjson ids "$take" '{type:"record_read", ids:$ids}')")"
  done
  printf '%s\n' "$rows" | jq -sc --argjson u "${unread:-0}" --arg f "$failed" '(.[] | select(type == "object" and has("read_failed"))),
    (if $f != "" then {closure_failed: $f} else empty end),
    (if $u > 0 then {cited_unread: $u} else empty end),
    (map(select(type == "object" and (has("read_failed") | not))) | unique_by(.id // .call_id) | sort_by(.seq // 0) | .[])' \
    || { printf '%s\n' "$rows"; printf '%s\n' '{"closure_failed": "the rows read could not be ordered: printed as read"}'; }
  exit 0
fi
if [ -n "$PROBE" ]; then
  case "$PROBE" in llm) probe_llm ;; goal) probe_goal ;; esac
  if [ "$JSON" = 1 ]; then
    if [ "$PROBE" = goal ]; then
      jq -nc --arg p "$PROBE" --arg v "$P_VAL" --arg e "$P_EVID" --arg d "$GOAL_LAST_ID" --arg r "$GOAL_ROUTE" --arg x "$GOAL_LAST_EXEC" \
        '{probe:$p, value:$v, evidence:$e, dispatch_id:(if $d=="" then null else $d end),
          route:(if $r=="" then null else $r end), execution_id:(if $x=="" then null else $x end)}'
    else jq -nc --arg p "$PROBE" --arg v "$P_VAL" --arg e "$P_EVID" '{probe:$p, value:$v, evidence:$e}'; fi
  else printf '%-8s %-7s %s\n' "$PROBE" "$P_VAL" "$P_EVID"; fi
  case "$P_VAL" in pass) exit 0 ;; fail) exit 1 ;; *) exit 3 ;; esac
fi
READY_JSON=""
run_ready() {
  local args="--json"
  if [ "$QUICK" = 1 ]; then args="$args --quick"; else args="$args --once"; fi
  [ "$SERVICES_ONLY" = 1 ] && args="$args --services-only"
  READY_JSON="$("$READY_BIN" $args 2>/dev/null)"; READY_RC=$?
}
core_units() { jq -r '.vessels[] | select(.core == true) | .unit' "$INV" 2>/dev/null; }
row_status() { printf '%s' "$READY_JSON" | jq -r --arg u "$1" '.vessels[] | select(.unit == $u) | .status' 2>/dev/null | head -n1; }
boot_jobs_sample() {
  local l; l="$(systemctl list-jobs --no-legend 2>/dev/null)"
  jobs_q="$(printf '%s\n' "$l" | grep -c .)"
  jobs_r="$(printf '%s\n' "$l" | awk '$4=="running"' | grep -c .)"
}
eval_live() {
  if [ -z "$READY_BIN" ] || [ -z "$INV" ]; then V=unknown; E="substrate-ready or the vessel inventory is missing from this image"; return; fi
  if [ ! -d /run/systemd/system ]; then V=unknown; E="systemd is not running here, so unit state cannot be read"; return; fi
  local sys_state; sys_state="$(systemctl is-system-running 2>/dev/null || true)"
  local boot_note="" jobs_q jobs_r
  case "$sys_state" in
    initializing|starting)
      boot_jobs_sample
      if [ "$sys_state" = starting ] && [ "${jobs_r:-0}" -eq 0 ]; then
        local _i
        for _i in 1 2 3 4 5; do
          sleep "${BOOT_STALL_SAMPLE_S:-2}"
          sys_state="$(systemctl is-system-running 2>/dev/null || true)"
          case "$sys_state" in initializing|starting) ;; *) break ;; esac
          boot_jobs_sample
          [ "${jobs_r:-0}" -gt 0 ] && break
        done
      fi
    ;;
  esac
  case "$sys_state" in
    initializing|starting)
      if [ "${jobs_r:-0}" -eq 0 ] || [ "$sys_state" = initializing ]; then V=fail; E="systemd is still $sys_state ($jobs_q job(s) queued, $jobs_r running)"; return; fi
      boot_note=" (boot still finishing: $jobs_r one-shot job(s) running)" ;;
  esac
  run_ready
  if ! printf '%s' "$READY_JSON" | jq -e '.vessels' >/dev/null 2>&1; then V=unknown; E="substrate-ready produced no verdict (exit $READY_RC)"; return; fi
  local down="" u s n units scope
  if [ "$QUICK" = 1 ]; then
    units="$(printf '%s' "$READY_JSON" | jq -r '.vessels[].unit' 2>/dev/null)"
    scope="core and ported unit(s)"
  else
    units="$(core_units)"
    scope="core unit(s)"
  fi
  while read -r u; do
    [ -n "$u" ] || continue
    s="$(row_status "$u")"
    if [ "$s" = "down" ]; then
      n="$(unit_prop "$u" NRestarts)"
      a="$(systemctl is-active "$u" 2>/dev/null || true)"
      if [ "$a" = active ] && [ "${n:-0}" = 0 ]; then
        down="$down $u(running, health check not answering)"
      else down="$down $u($a, NRestarts=${n:-?})"; fi
    fi
  done <<<"$units"
  local window="restart counts watched over ${READY_LOOP_WINDOW:-25}s"
  [ "$QUICK" = 1 ] && window="single sample, restart stability not observed"
  if [ -n "$down" ]; then
    V=fail; E="$scope not serving:$down"
  else V=pass; E="every selected $scope active ($window)$boot_note"; fi
}
eval_seeded() {
  KEY="$(envval METABOB_API_KEY)"
  local st=""
  if [ "$(systemctl is-enabled identity-seeder.service 2>/dev/null || true)" != "masked" ]; then
    st="$(unit_prop identity-seeder.service ActiveState)"
    case "$st" in activating|reloading) V=fail; E="identity seeding in progress (identity-seeder.service $st) — the key may still be replaced"; return ;; esac
  fi
  if [ -z "$KEY" ]; then
    V=fail; E="no METABOB_API_KEY in $ENV_FILE — nothing for a client to use"
    local exited load
    load="$(unit_prop identity-seeder.service LoadState)"
    exited="$(unit_prop identity-seeder.service ExecMainExitTimestampMonotonic)"
    if [ -z "$st" ] || [ "$load" = "not-found" ] || { [ -n "$exited" ] && [ "$exited" != 0 ]; }; then TERMINAL="identity seeding finished without a client key"; fi
    return
  fi
  local v valid xff=()
  case "$IDENTITY_EP" in http://127.0.0.1:*|http://localhost:*) xff=(-H 'X-Forwarded-For: 127.0.0.1') ;; esac
  v="$(curl -s --max-time 8 -X POST "$IDENTITY_EP/v1/keys/validate" -H 'Content-Type: application/json' "${xff[@]}" \
       -d "$(jq -nc --arg k "$KEY" '{api_key:$k}')" 2>/dev/null || true)"
  valid="$(printf '%s' "$v" | jq -r 'if ((.data | type) == "object") and (.data | has("valid")) then .data.valid else .valid end | tostring' 2>/dev/null || true)"
  case "$valid" in
    true)
      KEY_ID="$(printf '%s' "$v" | jq -r '.data.key_id // empty' 2>/dev/null || true)"
      V=pass; E="the client key validates against $IDENTITY_EP (key_id ${KEY_ID:-?}, org $(printf '%s' "$v" | jq -r '.data.org_id // "?"'))" ;;
    false)
      V=fail; E="the client key is REJECTED by $IDENTITY_EP: $(printf '%s' "$v" | jq -r '.data.error // .error // "no reason given"' 2>/dev/null)"
      [ "$IS_SPOKE" = 1 ] && E="$E — this spoke has not joined; issue a key on the hub" ;;
    *) V=unknown; E="identity at $IDENTITY_EP did not give a verdict: $(printf '%s' "${v:-no answer}" | tr -d '\n' | head -c 120)" ;;
  esac
}
published_ports() {
  if [ -n "${SUBSTRATE_PUBLISHED_PORTS:-}" ]; then printf '%s\n' $SUBSTRATE_PUBLISHED_PORTS; return; fi
  if [ -f "$MANIFEST" ]; then
    awk '/^[[:space:]]*ports:/{p=1; next} p && /^[[:space:]]*[a-z_]+:/{p=0} p' "$MANIFEST" | sed -n -E 's/^[[:space:]]*-[[:space:]]*"?[^"#]*:([0-9]{2,5})(\/tcp)?"?[[:space:]]*(#.*)?$/\1/p' | sort -un
  else printf '%s\n' 8080 8090 8100 8101 8260 8270 8310; fi
}
port_unit() {
  local u
  u="$(jq -r --argjson p "$1" '.vessels[] | select(.health_port == $p) | .unit' "$INV" 2>/dev/null | head -n1)"
  if [ -z "$u" ]; then
    case "$1" in 30333|8333) u="federation-relay.service" ;; esac
  fi
  printf '%s' "$u"
}
bind_class() {
  local hex any_nl=0 any_lo=0 a
  hex="$(printf '%04X' "$1")"
  while read -r a; do
    [ -n "$a" ] || continue
    case "$a" in
      ????????) case "$a" in ??????7F) any_lo=1 ;; *) any_nl=1 ;; esac ;;
      00000000000000000000000001000000) any_lo=1 ;;
      0000000000000000FFFF0000??????7F) any_lo=1 ;;
      *) any_nl=1 ;;
    esac
  done < <(awk -v P="$hex" '$4 == "0A" { n = split($2, a, ":"); if (a[n] == P) print a[1] }' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
  if [ "$any_nl" = 1 ]; then echo nonloopback; elif [ "$any_lo" = 1 ]; then echo loopback; else echo none; fi
}
eval_served() {
  if [ -z "$READY_JSON" ]; then V=unknown; E="no unit matrix (live was not evaluated)"; return; fi
  local down n_ok
  local maint_roles='["infra","autonomy","seed"]' all_down maint_down=""
  all_down="$(printf '%s' "$READY_JSON" | jq -r '[.vessels[] | select(.status == "down") | .unit] | join(" ")' 2>/dev/null)"
  down=""
  for u in $all_down; do
    if jq -e --arg u "$u" --argjson m "$maint_roles" '[.vessels[] | select(.unit == $u) | .role] | any(. as $r | $m | index($r))' "$INV" >/dev/null 2>&1 || unit_is_job "$u"; then
      maint_down="$maint_down $u"
    else down="$down $u"; fi
  done
  down="${down# }"
  n_ok="$(printf '%s' "$READY_JSON" | jq -r '[.vessels[] | select(.status == "ok")] | length' 2>/dev/null)"
  if [ -n "$down" ]; then V=fail; E="selected unit(s) not serving: $down"; return; fi
  local p u s b bad="" checked=""
  while read -r p; do
    [ -n "$p" ] || continue
    u="$(port_unit "$p")"
    if [ -n "$u" ]; then
      s="$(row_status "$u")"
      if [ -z "$s" ]; then unit_active "$u" && s=ok || s=skipped; fi
      [ "$s" = "ok" ] || continue
    fi
    b="$(bind_class "$p")"
    if [ -z "$u" ] && [ "$b" = "none" ]; then continue; fi
    checked="$checked $p"
    case "$b" in
      nonloopback) ;;
      loopback) bad="$bad ${u:-port}:$p(bound to loopback only — the published port cannot reach it)" ;;
      none) bad="$bad ${u:-port}:$p(not listening)" ;;
    esac
  done < <(published_ports)
  local host_note q hp=""
  if [ "$BY_MANIFEST" = 1 ]; then
    for q in $checked; do hp="$hp $(host_port_for "$q")"; done
    host_note="host ports the manifest maps them to:${hp:- none}; prefix $PORT_PREFIX"
    [ "$PREFIX_PASSED" = 1 ] || host_note="$host_note (default — SUBSTRATE_PORT_PREFIX empty)"
    [ -n "$ALIASES_USED" ] && host_note="$host_note; deprecated alias(es) set: $ALIASES_USED"
  else host_note="launched outside the launch manifest, so the host mapping is unknown from here"; fi
  if [ -n "$bad" ]; then
    V=fail; E="container port(s) the manifest publishes are unreachable from outside:$bad"
  else
    V=pass; E="${n_ok:-?} selected unit(s) up; container ports the manifest publishes bound non-loopback:${checked:- none selected} ($host_note)"
    [ -n "$maint_down" ] && E="$E; self-maintenance unit(s) or job(s) failing, not counted against serving:$maint_down"
  fi
}
eval_usable() {
  probe_llm
  if [ "$P_VAL" != pass ]; then V="$P_VAL"; E="$P_EVID"; return; fi
  local llm_e="$P_EVID"
  probe_goal
  V="$P_VAL"; E="$llm_e; $P_EVID"
}
to_epoch() { [ -n "$1" ] && date -d "$1" +%s 2>/dev/null || true; }
eval_connected() {
  local f="${SUBSTRATE_INSTALL_DIR:-/workspace/.install}/connected.json" rec first remote kid started enter_s started_s
  if ! unit_active activity-api.service; then
    V=unknown; E="activity-api does not run in this fleet; client connections are observed where the trace store runs"
    [ "$IS_SPOKE" = 1 ] && E="$E (the hub)"
    return
  fi
  if [ ! -f "$f" ]; then V=unknown; E="no authenticated request from outside the container has been observed yet — connect a client (substrate-connect), then make one cockpit call"; return; fi
  if ! jq -e 'type == "object"' "$f" >/dev/null 2>&1; then V=unknown; E="$f is unreadable"; return; fi
  rec=""
  if [ -n "${KEY_ID:-}" ]; then rec="$(jq -c --arg k "$KEY_ID" '(.by_key_id // {})[$k] // empty' "$f" 2>/dev/null || true)"; fi
  [ -n "$rec" ] || rec="$(jq -c '{first_at, remote, key_id, process_started_at}' "$f" 2>/dev/null || true)"
  first="$(printf '%s' "$rec" | jq -r '.first_at // empty' 2>/dev/null || true)"
  if [ -z "$first" ]; then V=unknown; E="$f records no request"; return; fi
  remote="$(printf '%s' "$rec" | jq -r '.remote // "?"' 2>/dev/null)"; kid="$(printf '%s' "$rec" | jq -r '.key_id // empty' 2>/dev/null)"
  started="$(printf '%s' "$rec" | jq -r '.process_started_at // empty' 2>/dev/null || true)"
  [ -n "$started" ] || started="$(jq -r '.process_started_at // empty' "$f" 2>/dev/null || true)"
  enter_s="$(to_epoch "$(systemctl show -p UserspaceTimestamp --value 2>/dev/null)")"
  [ -n "$enter_s" ] || enter_s="$(to_epoch "$(unit_prop activity-api.service ActiveEnterTimestamp)")"
  started_s="$(to_epoch "${first:-$started}")"
  if [ -n "$enter_s" ] && [ -n "$started_s" ] && [ "$started_s" -lt $((enter_s - 5)) ]; then
    V=unknown; E="the only recorded connection ($first from $remote) is a marker from an earlier container; none observed since this one started — make one cockpit call"
    return
  fi
  if [ -n "$kid" ] && [ -n "${KEY_ID:-}" ] && [ "$kid" != "$KEY_ID" ]; then
    V=unknown; E="a client connected at $first from $remote, but with key $kid, not the emitted key $KEY_ID"
    jq -e 'has("by_key_id")' "$f" >/dev/null 2>&1 || E="$E (this activity-api records only its first outside request, so a later one with the emitted key is not visible until it restarts)"
    return
  fi
  V=pass; E="first external authenticated request at $first from $remote${kid:+ (key $kid)}"
}
VESSEL_ROWS=""
scan_revisions() {
  VESSEL_ROWS=""
  local marks=/usr/local/share/substrate/vessel-src.sha256 revs=/usr/local/share/substrate/vessel-revisions
  local d v img_hash now_hash img_rev run_rev state tree=0
  if [ -f /usr/local/share/substrate/vessel-tree.sha256 ] && command -v vessel-tree-hash >/dev/null 2>&1; then marks=/usr/local/share/substrate/vessel-tree.sha256; tree=1; fi
  for d in /vessels/*/; do
    v="$(basename "$d")"
    case "$v" in *-mitosis-*|packages) continue ;; esac
    [ -d "$d/src" ] || continue
    img_hash="$(awk -v V="$v" '$2 == V {print $1}' "$marks" 2>/dev/null | head -n1)"
    img_rev="$(awk -F= -v V="$v" '$1 == V {print $2}' "$revs" 2>/dev/null | head -n1)"
    run_rev="$(git -C "/workspace/git/vessels/$v" rev-parse --short=12 HEAD 2>/dev/null || true)"
    if [ ! -f "$marks" ]; then
      state="nomarker"
    elif [ -z "$img_hash" ]; then
      state="unmarked"
    else
      if [ "$tree" = 1 ]; then now_hash="$(vessel-tree-hash "$d" 2>/dev/null || true)"
      else now_hash="$(cd "$d" && find src -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 sha256sum 2>/dev/null | sha256sum | cut -c1-16)"; fi
      if [ "$now_hash" = "$img_hash" ]; then state="image"; else state="moved"; fi
    fi
    VESSEL_ROWS="${VESSEL_ROWS}${v}|${state}|${img_rev:-}|${run_rev:-}
"
  done
}
TARGET="${REQ_LEVEL:-usable}"
EVAL_TO="${REQ_LEVEL:-connected}"
TIDX="$(level_index "$EVAL_TO")"
declare -A VAL EVID
FIRST_FAIL=""
evaluate() {
  load_endpoints
  local l i=0 gate=""
  KEY_ID=""; TERMINAL=""; FIRST_FAIL=""
  for l in $LEVELS; do
    if [ "$i" -gt "$TIDX" ]; then VAL[$l]="unknown"; EVID[$l]="not requested"
    elif [ -n "$gate" ]; then VAL[$l]="unknown"; EVID[$l]="not evaluated: $gate"
    else
      V=unknown; E=""
      [ "$l" = usable ] && echo "[status] checking usable: a real completion and a known-answer goal; this can take a few minutes" >&2
      "eval_$l"
      VAL[$l]="$V"; EVID[$l]="$E"
      [ "$V" = pass ] || { gate="$l is $V"; FIRST_FAIL="$l"; }
    fi
    i=$((i+1))
  done
}
[ "$WAIT" = 1 ] && WAIT_DEADLINE=$(( $(date +%s) + TIMEOUT ))
evaluate
if [ "$WAIT" = 1 ]; then
  deadline="$WAIT_DEADLINE"
  while [ "${VAL[$TARGET]}" != pass ] && [ "$(date +%s)" -lt "$deadline" ]; do
    if [ -n "$GOAL_NOT_ASKED" ]; then echo "[status] stopped waiting for $TARGET: $GOAL_NOT_ASKED" >&2; break; fi
    if [ -n "$TERMINAL" ] && [ "${VAL[$FIRST_FAIL]:-}" = fail ]; then echo "[status] stopped waiting for $TARGET: $FIRST_FAIL failed and will not recover by waiting ($TERMINAL)" >&2; break; fi
    echo "[status] waiting for $TARGET: $(for l in $LEVELS; do printf '%s=%s ' "$l" "${VAL[$l]}"; done)" >&2
    sleep 10
    evaluate
  done
fi
[ "$QUICK" = 1 ] || scan_revisions
UPDATE_CHANNEL="$(envval SUBSTRATE_UPDATE_CHANNEL)"; UPDATE_CHANNEL="${UPDATE_CHANNEL:-canary}"
CHANNEL_RECORD="$(cat /workspace/.pull-sync/channel.json 2>/dev/null || true)"
CHANNEL_ENFORCED=false; CHANNEL_REF=""; CHANNEL_SHA=""; CHANNEL_AT=""; CHANNEL_REF_MISSING=false; CHANNEL_STALE=false
if [ -n "$CHANNEL_RECORD" ] && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$CHANNEL_RECORD"; then
  CHANNEL_REF="$(jq -r '.ref // empty' <<<"$CHANNEL_RECORD")"
  CHANNEL_SHA="$(jq -r '.sha // empty' <<<"$CHANNEL_RECORD")"
  CHANNEL_AT="$(jq -r '.at // empty' <<<"$CHANNEL_RECORD")"
  [ "$(jq -r '.ref_missing // false' <<<"$CHANNEL_RECORD")" = true ] && CHANNEL_REF_MISSING=true
  [ "$(jq -r '.channel // empty' <<<"$CHANNEL_RECORD")" = "$UPDATE_CHANNEL" ] && [ "$CHANNEL_REF_MISSING" = false ] && CHANNEL_ENFORCED=true
  CHANNEL_AGE_S=""
  if [ -n "$CHANNEL_AT" ]; then _cat_s="$(date -d "$CHANNEL_AT" +%s 2>/dev/null || true)"; [ -n "$_cat_s" ] && CHANNEL_AGE_S=$(( $(date +%s) - _cat_s )); fi
  if [ "$CHANNEL_ENFORCED" = true ] && { [ -z "$CHANNEL_AGE_S" ] || [ "$CHANNEL_AGE_S" -gt "${CHANNEL_RECORD_MAX_AGE_S:-1800}" ]; }; then CHANNEL_ENFORCED=false; CHANNEL_STALE=true; fi
fi
IMAGE_FRESH_REF="${STATUS_IMAGE_REF:-ghcr.io/avigopal/substrate:dev}"
FRESH_DEV=""; FRESH_STATE=unknown; FRESH_BEHIND=""; FRESH_WHY=""; FRESH_AT=""
fresh_check() {
  local cache=/workspace/.substrate-status/image-freshness.json ttl="${STATUS_IMAGE_FRESH_TTL_S:-3600}"
  local repo tag tok m d cfg acc clone=/workspace/git/super-repo
  acc='application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json'
  if [ -f "$cache" ] && [ $(( $(date +%s) - $(stat -c %Y "$cache" 2>/dev/null || echo 0) )) -lt "$ttl" ] \
     && jq -e --arg r "$IMAGE_FRESH_REF" '.ref == $r and (.dev_revision | type) == "string"' "$cache" >/dev/null 2>&1; then
    FRESH_DEV="$(jq -r '.dev_revision' "$cache")"; FRESH_AT="$(jq -r '.checked_at // empty' "$cache")"
  else
    case "$IMAGE_FRESH_REF" in
      ghcr.io/*:*) ;;
      *) FRESH_WHY="$IMAGE_FRESH_REF is not a ghcr.io tag this check can read"; return ;;
    esac
    repo="${IMAGE_FRESH_REF#ghcr.io/}"; tag="${repo##*:}"; repo="${repo%:*}"
    tok="$(curl -s -m5 "https://ghcr.io/token?scope=repository:${repo}:pull" 2>/dev/null | jq -r '.token // empty' 2>/dev/null)"
    m="$(curl -s -m5 -H "Authorization: Bearer $tok" -H "Accept: $acc" "https://ghcr.io/v2/${repo}/manifests/${tag}" 2>/dev/null)"
    d="$(jq -r '[.manifests[]? | select(.platform.os == "linux" and .platform.architecture == "amd64") | .digest][0] // empty' <<<"$m" 2>/dev/null)"
    [ -n "$d" ] && m="$(curl -s -m5 -H "Authorization: Bearer $tok" -H "Accept: $acc" "https://ghcr.io/v2/${repo}/manifests/${d}" 2>/dev/null)"
    cfg="$(jq -r '.config.digest // empty' <<<"$m" 2>/dev/null)"
    [ -n "$cfg" ] && FRESH_DEV="$(curl -s -m5 -L -H "Authorization: Bearer $tok" "https://ghcr.io/v2/${repo}/blobs/${cfg}" 2>/dev/null \
      | jq -r '.config.Labels["org.opencontainers.image.revision"] // empty' 2>/dev/null)"
    if [ -z "$FRESH_DEV" ]; then FRESH_WHY="could not read the revision $IMAGE_FRESH_REF carries (registry unreachable, or the image has no revision label)"; return; fi
    FRESH_AT="$(date -u +%FT%TZ)"
    mkdir -p "$(dirname "$cache")" 2>/dev/null && jq -nc --arg r "$IMAGE_FRESH_REF" --arg d "$FRESH_DEV" --arg a "$FRESH_AT" '{ref: $r, dev_revision: $d, checked_at: $a}' >"$cache.tmp" 2>/dev/null \
      && mv -f "$cache.tmp" "$cache" 2>/dev/null
  fi
  case "$IMAGE_REVISION" in unknown|"") FRESH_WHY="this image carries no revision to compare"; return ;; esac
  if [ "$IMAGE_REVISION" = "$FRESH_DEV" ]; then FRESH_STATE=current; return; fi
  if git -C "$clone" cat-file -e "${IMAGE_REVISION}^{commit}" 2>/dev/null && git -C "$clone" cat-file -e "${FRESH_DEV}^{commit}" 2>/dev/null; then
    if git -C "$clone" merge-base --is-ancestor "$IMAGE_REVISION" "$FRESH_DEV" 2>/dev/null; then
      FRESH_STATE=behind; FRESH_BEHIND="$(git -C "$clone" rev-list --count "${IMAGE_REVISION}..${FRESH_DEV}" 2>/dev/null)"
    elif git -C "$clone" merge-base --is-ancestor "$FRESH_DEV" "$IMAGE_REVISION" 2>/dev/null; then
      FRESH_STATE=ahead
    else FRESH_STATE=diverged; fi
  else FRESH_STATE=differs; fi
}
[ "$QUICK" = 1 ] || fresh_check
pending_reports() {
  local spool="${SUBSTRATE_INSTALL_DIR:-/workspace/.install}/pending-reports" f
  for f in "$spool"/*.json; do
    [ -f "$f" ] || continue
    jq -r --arg f "$f" '"\(.type // "unknown") \(.gap.id // .note.id // "?") \($f)"' "$f" 2>/dev/null || echo "unreadable ? $f"
  done
}
PENDING_REPORTS="$(pending_reports)"
level_rows() {
  local l out="[]"
  for l in $LEVELS; do
    out="$(jq -c --arg l "$l" --arg v "${VAL[$l]}" --arg e "${EVID[$l]}" --arg a "${GOAL_LAST_ID:-}" \
      '. + [{level:$l, value:$v, evidence:$e} + (if $l == "usable" and $a != "" then {ask_id:$a} else {} end)]' <<<"$out")"
  done
  printf '%s' "$out"
}
verdict_json() {
  local levels_json vessels_json
  levels_json="$(level_rows)"
  vessels_json="$(printf '%s' "$VESSEL_ROWS" | jq -R -s -c 'split("\n") | map(select(length>0) | split("|")
      | {vessel:.[0], running:(if .[1]=="image" then "image" elif .[1]=="moved" then "moved" else "unknown" end),
         unknown_because:(if .[1]=="nomarker" then "image predates the build-time marker"
                          elif .[1]=="unmarked" then "no build-time marker line for this vessel" else null end),
         image_revision:(.[2] // "" | if .=="" then null else . end),
         clone_head:(.[3] // "" | if .=="" then null else . end)})')"
  jq -nc --argjson levels "$levels_json" --argjson vessels "$vessels_json" --arg target "$TARGET" --arg value "${VAL[$TARGET]}" --arg img "$IMAGE_REVISION" \
    --arg profile "$PROFILE" --arg engine "$ENGINE" --arg prefix "$PORT_PREFIX" \
    --arg thp "$TRACE_HOST_PORT" --arg dhp "$DISCOVERY_HOST_PORT" --argjson bym "$BY_MANIFEST" --arg aliases "$ALIASES_USED" --arg pending "$PENDING_REPORTS" \
    --arg channel "$UPDATE_CHANNEL" --argjson enforced "$CHANNEL_ENFORCED" \
    --arg cref "$CHANNEL_REF" --arg csha "$CHANNEL_SHA" --arg cat "$CHANNEL_AT" --argjson cmiss "$CHANNEL_REF_MISSING" --argjson cstale "$CHANNEL_STALE" \
    --arg fref "$IMAGE_FRESH_REF" --arg fdev "$FRESH_DEV" --arg fstate "$FRESH_STATE" --arg fbehind "$FRESH_BEHIND" --arg fat "$FRESH_AT" --arg fwhy "$FRESH_WHY" --argjson fquick "$([ "$QUICK" = 1 ] && echo true || echo false)" \
    '{requested_level:$target, value:$value, ok:($value=="pass"), image_revision:$img,
      profile:$profile, engine:$engine, port_prefix:$prefix,
      update_channel:{channel:$channel, enforced:$enforced,
        ref:(if $cref=="" then null else $cref end), sha:(if $csha=="" then null else $csha end),
        converged_at:(if $cat=="" then null else $cat end), ref_missing:$cmiss, record_stale:$cstale},
      image_freshness:(if $fquick then null else {ref:$fref, state:$fstate,
        published_revision:(if $fdev=="" then null else $fdev end),
        commits_behind:(if $fbehind=="" then null else ($fbehind|tonumber) end),
        checked_at:(if $fat=="" then null else $fat end), why:(if $fwhy=="" then null else $fwhy end)} end),
      trace_host_port:$thp, discovery_host_port:$dhp, launched_by_manifest:($bym == 1),
      deprecated_port_aliases:($aliases | split(" ") | map(select(length > 0))),
      pending_reports:($pending | split("\n") | map(select(length > 0) | split(" ") | {type:.[0], id:.[1], file:.[2]})),
      levels:$levels, vessels:$vessels}'
}
if [ "$JSON" = 1 ]; then
  verdict_json
else
  printf 'substrate-status  image %s  profile %s  engine %s  port prefix %s\n' "$IMAGE_REVISION" "$PROFILE" "$ENGINE" "$PORT_PREFIX"
  if [ "$CHANNEL_ENFORCED" = true ]; then printf '  update channel %s (running %s at %s, converged %s)\n' "$UPDATE_CHANNEL" "$CHANNEL_REF" "${CHANNEL_SHA:0:10}" "$CHANNEL_AT"
  elif [ "$CHANNEL_STALE" = true ]; then printf '  update channel %s: NOT CONFIRMED, pull-sync last recorded convergence at %s (stale)\n' "$UPDATE_CHANNEL" "$CHANNEL_AT"
  elif [ "$CHANNEL_REF_MISSING" = true ]; then printf '  update channel %s: NOT IN EFFECT, its ref %s does not exist (channel_ref_missing)\n' "$UPDATE_CHANNEL" "${CHANNEL_REF:-?}"
  else printf '  update channel %s (declared; not in effect: pull-sync has recorded no convergence to it, so every vessel still follows dev)\n' "$UPDATE_CHANNEL"; fi
  if [ "$QUICK" != 1 ]; then
    case "$FRESH_STATE" in
      current)  printf '  image is current with %s\n' "$IMAGE_FRESH_REF" ;;
      behind)   printf '  image BEHIND %s: it carries %s, this node runs %s (%s commit(s) older). pull-sync keeps code current, but the image (entrypoint, baked tools, boot-rendered units, container settings) changes only when the install command is re-run\n' "$IMAGE_FRESH_REF" "${FRESH_DEV:0:10}" "${IMAGE_REVISION:0:10}" "${FRESH_BEHIND:-?}" ;;
      ahead)    printf '  image is newer than %s (%s), e.g. a candidate not promoted yet\n' "$IMAGE_FRESH_REF" "${FRESH_DEV:0:10}" ;;
      diverged) printf '  image is on a different line than %s (%s); neither contains the other\n' "$IMAGE_FRESH_REF" "${FRESH_DEV:0:10}" ;;
      differs)  printf '  image differs from %s (%s); this node cannot tell which is newer (its clone lacks one revision)\n' "$IMAGE_FRESH_REF" "${FRESH_DEV:0:10}" ;;
      *)        printf '  image freshness unknown: %s\n' "${FRESH_WHY:-not checked}" ;;
    esac
  fi
  for l in $LEVELS; do printf '  %-10s %-8s %s\n' "$l" "${VAL[$l]}" "${EVID[$l]}"; done
  if [ -n "$PENDING_REPORTS" ]; then
    printf '  %s report(s) NOT DELIVERED, spooled in %s (the next --report re-posts them):\n' "$(printf '%s\n' "$PENDING_REPORTS" | grep -c .)" "${SUBSTRATE_INSTALL_DIR:-/workspace/.install}/pending-reports"
    printf '%s\n' "$PENDING_REPORTS" | awk '{printf "    %s %s\n", $1, $2}'
  fi
  if [ -n "$VESSEL_ROWS" ]; then
    moved="$(printf '%s' "$VESSEL_ROWS" | awk -F'|' '$2=="moved"{printf "    %-28s image %s -> clone head %s\n", $1, ($3==""?"(baked)":$3), ($4==""?"(no clone)":$4)}')"
    nomark="$(printf '%s' "$VESSEL_ROWS" | awk -F'|' '$2=="nomarker"{n++} END{print n+0}')"
    unmarked="$(printf '%s' "$VESSEL_ROWS" | awk -F'|' '$2=="unmarked"{printf " %s", $1}')"
    if [ -n "$moved" ]; then echo "  vessels whose running code differs from the image (pull-sync moved them; clone head = the revision their clone was converged to):"; echo "$moved"; fi
    [ "$nomark" -gt 0 ] && echo "  $nomark vessel(s) unchecked: this image predates the build-time revision marker"
    [ -n "$unmarked" ] && echo "  unchecked, no build-time marker line:$unmarked"
    [ -z "$moved" ] && [ "$nomark" = 0 ] && [ -z "$unmarked" ] && echo "  every vessel runs the code this image baked"
  fi
  printf '  requested %s: %s\n' "$TARGET" "${VAL[$TARGET]}"
fi
accepted() { [ -n "$1" ] && ! printf '%s' "$1" | jq -e '(.error // .body.error // null) != null or (.success == false) or (.shape == "structuredError") or (.body.action == "rejected")' >/dev/null 2>&1; }
post_resolve() {
  local base="$1" ptr="$2" r i
  for i in 1 2 3; do
    r="$(curl -s --max-time 15 -X POST "$base/resolve" -H 'Content-Type: application/json' -H "$(auth_hdr)" \
         -d "$(jq -nc --argjson p "$ptr" '{pointer:$p}')" 2>/dev/null || true)"
    accepted "$r" && return 0
    if [ -z "$HUB_DISCOVERY" ]; then
      r="$(curl -s --max-time 15 -X POST "http://127.0.0.1:8090/v2/impulses/resolve" -H 'Content-Type: application/json' -H "$(auth_hdr)" \
           -d "$(jq -nc --argjson p "$ptr" '{impulse:{pointer:$p}}')" 2>/dev/null || true)"
      accepted "$r" && return 0
    fi
    sleep $((i * 3))
  done
  REPORT_ERR="$(printf '%s' "${r:-no answer}" | tr -d '\n' | head -c 160)"
  return 1
}
if [ "$REPORT" = 1 ]; then
  ANCHOR="$DISCOVERY_EP"; [ -n "$HUB_DISCOVERY" ] && ANCHOR="$HUB_DISCOVERY"
  SPOOL="${SUBSTRATE_INSTALL_DIR:-/workspace/.install}/pending-reports"
  mkdir -p "$SPOOL" 2>/dev/null || true
  for f in "$SPOOL"/*.json; do
    [ -f "$f" ] || continue
    post_resolve "$ANCHOR" "$(cat "$f")" && rm -f "$f"
  done
  NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  VJSON="$(verdict_json | jq -c --arg now "$NOW" '. + {record_kind:"installAcceptance", source:"human_reported", reported_at:$now}')"
  FAILING=""
  for l in $LEVELS; do
    [ "$(level_index "$l")" -le "$(level_index "$TARGET")" ] || break
    [ "${VAL[$l]}" = pass ] || { FAILING="$l"; break; }
  done
  NOTE_ID="installAcceptance:${PROFILE}:${IMAGE_REVISION:0:12}:${NOW}"
  NOTE_PTR="$(jq -nc --arg id "$NOTE_ID" --arg title "installAcceptance ${VAL[$TARGET]} ${TARGET} ${PROFILE} ${ENGINE} ${IMAGE_REVISION:0:12}" \
      --arg body "$VJSON" \
      '{type:"memoryNote_write", note:{id:$id, note_type:"installAcceptance", title:$title, body:$body, provenance_trace_ids:[], confidence_weight:0.9}}')"
  if post_resolve "$ANCHOR" "$NOTE_PTR"; then
    echo "[status] posted memoryNote $NOTE_ID to $ANCHOR (find it by the installAcceptance: id prefix)" >&2
  else
    printf '%s' "$NOTE_PTR" > "$SPOOL/$(date +%s)-note.json" 2>/dev/null || true
    echo "[status] could not post the installAcceptance record to $ANCHOR ($REPORT_ERR); spooled for the next --report" >&2
  fi
  if [ -n "$FAILING" ]; then
    GAP_ID="install-acceptance-${FAILING}-${PROFILE}-${IMAGE_REVISION:0:12}"
    GAP_PTR="$(jq -nc --arg id "$GAP_ID" --arg now "$NOW" --arg lvl "$FAILING" --arg val "${VAL[$FAILING]}" \
        --arg ev "${EVID[$FAILING]}" --arg prof "$PROFILE" --arg eng "$ENGINE" --arg img "$IMAGE_REVISION" --arg note "$NOTE_ID" \
        '{type:"substrateGap_write", gap:{id:$id, category:"systematic_failure", source:"human_reported", status:"open",
          detected_at:$now,
          summary:("An install stopped at level \($lvl) (\($val)) on profile \($prof), engine \($eng), image \($img): \($ev)"),
          classification_metadata:{class:"install_acceptance", failing_level:$lvl, value:$val, profile:$prof,
            engine:$eng, image_revision:$img, installAcceptance_note:$note}}}')"
    if post_resolve "$ANCHOR" "$GAP_PTR"; then
      echo "[status] filed gap $GAP_ID at $ANCHOR" >&2
    else
      printf '%s' "$GAP_PTR" > "$SPOOL/$(date +%s)-gap.json" 2>/dev/null || true
      echo "[status] could not file gap $GAP_ID at $ANCHOR ($REPORT_ERR); spooled for the next --report" >&2
    fi
  fi
fi
case "${VAL[$TARGET]}" in pass) exit 0 ;; fail) exit 1 ;; *) exit 3 ;; esac
