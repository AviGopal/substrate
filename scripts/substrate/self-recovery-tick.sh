#!/usr/bin/env bash
set -uo pipefail
CONTAINER="${CONTAINER:-substrate-live}"
DEV_VESSEL="${DEV_VESSEL_ENDPOINT:-http://127.0.0.1:8090}"
SURREAL_URL="${SURREALDB_URL:-http://127.0.0.1:8000}"
DB_PROBE_TIMEOUT="${DB_PROBE_TIMEOUT:-5}"
DB_PROBE_GAP="${DB_PROBE_GAP:-3}"
DB_PROBE_SLOW_S="${DB_PROBE_SLOW_S:-2}"
SURREAL_RESTART_THRESHOLD="${SURREAL_RESTART_THRESHOLD:-2}"
PRESSURE_STREAK_FILE="${PRESSURE_STREAK_FILE:-/workspace/.surreal-pressure-streak}"
srv_auth() { if [ -n "${METABOB_API_KEY:-}" ]; then printf 'header = "Authorization: ApiKey %s"\n' "$METABOB_API_KEY"; fi; }
CW_HELD="$(srv_auth | curl -K - -s --max-time 5 -X POST "$DEV_VESSEL/v2/impulses/resolve" \
  -H 'Content-Type: application/json' \
  -d '{"impulse":{"type":"maintenanceLease","name":"change_window"}}' 2>/dev/null \
  | grep -o '"held":true' || true)"
if [ -n "$CW_HELD" ]; then echo "[self-recovery $(date -Iseconds)] change_window lease held — deferring recovery pass"; exit 0; fi
if command -v docker >/dev/null 2>&1 && docker inspect "$CONTAINER" >/dev/null 2>&1; then
  IN_CONTAINER=0
else IN_CONTAINER=1; fi
csh()  { if [ "$IN_CONTAINER" = 1 ]; then sh -c "$1"; else docker exec "$CONTAINER" sh -c "$1"; fi; }
cshi() { if [ "$IN_CONTAINER" = 1 ]; then sh -c "$1"; else docker exec -i "$CONTAINER" sh -c "$1"; fi; }
csys() { if [ "$IN_CONTAINER" = 1 ]; then systemctl "$@"; else docker exec "$CONTAINER" systemctl "$@"; fi; }
masked() { [ "$(csh "readlink /etc/systemd/system/$1 2>/dev/null" 2>/dev/null)" = "/dev/null" ]; }
manifest_vessel() {
  csh "for f in /workspace/substrate/fleet/vessels.manifest.json /usr/local/share/substrate/vessels.manifest.json; do
         [ -f \"\$f\" ] || continue
         jq -e --arg n '$1' 'any(.vessels[]; .name == \$n)' \"\$f\" >/dev/null 2>&1 && echo yes
         break
       done" 2>/dev/null | grep -q yes
}
not_installed() {
  csh "[ -f /etc/systemd/system/$1.service ]" 2>/dev/null && return 1
  csys is-enabled --quiet "$1" 2>/dev/null || return 0
  local wd; wd="$(csys show -p WorkingDirectory --value "$1" 2>/dev/null)"
  [ -n "$wd" ] || wd="/vessels/$1"
  csh "[ -d '$wd' ]" 2>/dev/null && return 1
  return 0
}
starting() {
  [ "$(csys show "$1" -p ActiveState --value 2>/dev/null)" = "activating" ] || return 1
  [ "$(csys show "$1" -p SubState --value 2>/dev/null)" = "auto-restart" ] && return 1
  return 0
}
crevert() {
  local name="$1"
  csh "CLONE=/workspace/git/vessels/$name; [ -d \"\$CLONE/.git\" ] || exit 1; \
PIN=\$(cat /workspace/.last-good/$name 2>/dev/null || true); \
if [ -n \"\$PIN\" ]; then git -C \"\$CLONE\" checkout -q \"\$PIN\" -- . 2>/dev/null || true; fi; \
rm -rf /vessels/$name/src && cp -r \"\$CLONE/src\" /vessels/$name/src; rc=\$?; \
if [ -n \"\$PIN\" ]; then git -C \"\$CLONE\" reset --hard -q HEAD 2>/dev/null || true; fi; \
exit \$rc"
}
crevert_in_tree() {
  local name="$1"
  csh "SR=/workspace/git/super-repo; \
[ -d \"/workspace/git/vessels/$name/.git\" ] && exit 1; \
[ -d \"\$SR/.git\" ] || exit 1; \
git -C \"\$SR\" cat-file -e HEAD:repos/$name/src 2>/dev/null || exit 1; \
TMP=\$(mktemp -d) || exit 1; \
if ! git -C \"\$SR\" archive HEAD \"repos/$name/src\" 2>/dev/null | tar -x -C \"\$TMP\" 2>/dev/null; then rm -rf \"\$TMP\"; exit 1; fi; \
[ -d \"\$TMP/repos/$name/src\" ] || { rm -rf \"\$TMP\"; exit 1; }; \
rm -rf /vessels/$name/src && cp -r \"\$TMP/repos/$name/src\" /vessels/$name/src; rc=\$?; \
rm -rf \"\$TMP\"; \
exit \$rc"
}
fleet_vessels() {
  csh 'for f in /workspace/substrate/fleet/vessels.inventory.json /usr/local/share/substrate/vessels.inventory.json; do
         [ -f "$f" ] || continue
         jq -r ".vessels[] | select(.repo != null and (.unit | endswith(\".service\")) and .health_port != null and ((.manifest // false) | not)) | (.unit | sub(\"\\\\.service$\"; \"\")) + \":\" + (.health_port | tostring)" "$f"
         break
       done
       for f in /workspace/substrate/fleet/vessels.manifest.json /usr/local/share/substrate/vessels.manifest.json; do
         [ -f "$f" ] || continue
         jq -r ".vessels[] | select((.self_recovery // false) and .health_port != null) | .name + \":\" + (.health_port | tostring)" "$f"
         break
       done' 2>/dev/null | sort -u
}
VESSELS=()
while IFS= read -r line; do [ -n "$line" ] && VESSELS+=("$line"); done < <(fleet_vessels)
if [ "${#VESSELS[@]}" -eq 0 ]; then
  VESSELS=(
    "activity-api:8080" "development-vessel:8090"
    "concept-db:8260" "relevance-sink-vessel:8255" "llm-resolver-vessel:8220"
    "federation-transport-vessel:8401"
  )
fi
log() { echo "[self-recovery $(date -Iseconds)] $*" >&2; }
streak_get() { csh "cat $PRESSURE_STREAK_FILE 2>/dev/null || echo 0" 2>/dev/null | tr -dc '0-9' | head -c 6; }
streak_set() { csh "printf '%s' '$1' > $PRESSURE_STREAK_FILE 2>/dev/null" 2>/dev/null || true; }
healthy() {
  local tries=3 i
  for i in $(seq 1 $tries); do
    if csh "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:$2/health 2>/dev/null" 2>/dev/null | grep -q 200; then return 0; fi
    [ "$i" -lt "$tries" ] && sleep 5
  done
  return 1
}
gap_id_of() { sed -n 's/.*"gap":{"id":"\([^"]*\)".*/\1/p' | head -n1 | tr -cd 'A-Za-z0-9._-'; }
gap_unfiled() {
  log "emit_gap FAILED http=${1:-000} — gap ${2:-unknown} NOT filed (the detector fired but nothing is queryable)"
  csh "mkdir -p /workspace/state && touch '/workspace/state/self-recovery-gap-unfiled.${2:-unknown}'" >/dev/null 2>&1 || log "could not write the unfiled-gap marker for ${2:-unknown}"
}
http_code_of() { tr -dc '0-9' | tail -c 3; }
emit_gap() {
  local code
  code="$(srv_auth | cshi "curl -K - -s -o /dev/null -w '%{http_code}' --max-time 8 -X POST $DEV_VESSEL/v2/impulses/resolve -H 'Content-Type: application/json' -d '$1'" 2>/dev/null | http_code_of)"
  case "$code" in 2??) return 0 ;; esac
  gap_unfiled "${code:-000}" "$(printf '%s' "$1" | gap_id_of)"
}
emit_gap_b64() {
  local code
  code="$(srv_auth | cshi "echo '$1' | base64 -d > /tmp/self-recovery-gap.json && curl -K - -s -o /dev/null -w '%{http_code}' --max-time 8 -X POST $DEV_VESSEL/v2/impulses/resolve -H 'Content-Type: application/json' -d @/tmp/self-recovery-gap.json" 2>/dev/null | http_code_of)"
  case "$code" in 2??) return 0 ;; esac
  gap_unfiled "${code:-000}" "$(printf '%s' "$1" | base64 -d 2>/dev/null | gap_id_of)"
}
diagnose() {
  local name="$1"
  local jrnl parses clone_state
  jrnl="$(csh "journalctl -u $name.service -n 40 --no-pager 2>/dev/null | grep -viE 'systemd\[1\]:' | grep -viE '^-- ' | tail -6" 2>/dev/null || true)"
  if csh "[ -d /vessels/$name/src ]" 2>/dev/null; then
    if csh "for f in \$(find /vessels/$name/src -name '*.ts' 2>/dev/null); do /root/.bun/bin/bun build --target=bun \"\$f\" >/dev/null 2>&1 || exit 1; done" 2>/dev/null; then
      parses="yes"
    else parses="NO — the live source does not parse, so this is broken code on disk, not a runtime fault"; fi
  else parses="unknown (no /vessels/$name/src)"; fi
  if csh "[ -d /workspace/git/vessels/$name/.git ]" 2>/dev/null; then
    clone_state="a clone exists at /workspace/git/vessels/$name, so the revert rung ran and did not fix it"
  elif csh "[ -d /workspace/git/super-repo/repos/$name/src ]" 2>/dev/null; then
    clone_state="MISSING PREREQUISITE: no clone at /workspace/git/vessels/$name, so crevert() exited 1 without reverting anything — the revert rung is VOID for this vessel, not merely unsuccessful. A committed copy DOES exist at /workspace/git/super-repo/repos/$name/src (an in-tree vessel), which no prescription forbids as a recovery source"
  else clone_state="MISSING PREREQUISITE: no clone at /workspace/git/vessels/$name and no in-tree copy under the super-repo either — this vessel has no committed source anywhere this tick can see"; fi
  printf '%s\n---\nlive source parses: %s\nrevert source: %s\n' "$jrnl" "$parses" "$clone_state"
}
db_under_pressure() {
  local i out
  for i in 1 2; do
    out=$(csh "P=\$(grep -m1 '^SURREALDB_PASSWORD=' /etc/substrate/env | cut -d= -f2- | tr -d '\"'); \
NS=\$(grep -m1 '^SURREALDB_NAMESPACE=' /etc/substrate/env | cut -d= -f2- | tr -d '\"'); \
DB=\$(grep -m1 '^SURREALDB_DATABASE=' /etc/substrate/env | cut -d= -f2- | tr -d '\"'); \
printf 'user = root:%s\\n' \"\$P\" | curl -s -K - -o /dev/null -w '%{http_code} %{time_total}' --max-time $DB_PROBE_TIMEOUT \
  -X POST $SURREAL_URL/sql -H 'Accept: application/json' \
  -H \"surreal-ns: \${NS:-activity-system}\" -H \"surreal-db: \${DB:-learning_loop}\" \
  -d 'SELECT VALUE execution_id FROM execution LIMIT 1;' 2>/dev/null" 2>/dev/null)
    code="${out%% *}"; secs="${out##* }"
    slow=$(awk -v t="$secs" -v lim="$DB_PROBE_SLOW_S" 'BEGIN{print (t+0 > lim+0) ? 1 : 0}' 2>/dev/null || echo 0)
    case "$code" in
      2*|4*)
        if [ "$slow" = 1 ]; then
          echo "[self-recovery $(date -Iseconds)] DB PRESSURE: liveness probe returned $code but took ${secs}s (> ${DB_PROBE_SLOW_S}s) — a trivial query queueing means the store is saturated, not that a vessel is broken"
        else return 1; fi
        ;;
    esac
    [ "$i" -lt 2 ] && sleep "$DB_PROBE_GAP"
  done
  return 0
}
DB_PRESSURE_CHECKED=0; DB_PRESSURE=0
db_is_bottleneck() {
  if [ "$DB_PRESSURE_CHECKED" = 0 ]; then
    if db_under_pressure; then DB_PRESSURE=1; else DB_PRESSURE=0; fi
    DB_PRESSURE_CHECKED=1
  fi
  [ "$DB_PRESSURE" = 1 ]
}
recovered=0; reverted=0; escalated=0; healthy_n=0; db_backoff=0; masked_skipped=0; starting_skipped=0; uninstalled_skipped=0; exhausted=0; exhausted_skipped=0
for entry in "${VESSELS[@]}"; do
  name="${entry%%:*}"; port="${entry##*:}"
  if masked "$name.service"; then masked_skipped=$((masked_skipped+1)); continue; fi
  if manifest_vessel "$name" && not_installed "$name"; then
    log "NOT INSTALLED: $name (:$port) — manifest vessel with no rendered unit; waiting for vessel-ctl install, not restarting the baked one"
    uninstalled_skipped=$((uninstalled_skipped+1)); continue
  fi
  if starting "$name.service"; then log "STARTING: $name (:$port) — still in its start phase; deferring to TimeoutStartSec (no restart this tick)"; starting_skipped=$((starting_skipped+1)); continue; fi
  if healthy "$name" "$port"; then csh "rm -f /workspace/.self-recovery-fails/$name" >/dev/null 2>&1 || true; healthy_n=$((healthy_n+1)); continue; fi
  if db_is_bottleneck; then
    log "UNHEALTHY: $name (:$port) — shared SurrealDB is the bottleneck; BACKING OFF (no restart/revert this tick)"
    db_backoff=$((db_backoff+1))
    continue
  fi
  _ex_bound="${SELF_RECOVERY_ESCALATION_BOUND:-5}"
  _ex_fails=$(csh "cat /workspace/.self-recovery-fails/$name 2>/dev/null || echo 0" 2>/dev/null | tr -dc '0-9')
  if [ "${_ex_fails:-0}" -ge "$_ex_bound" ] 2>/dev/null; then
    log "EXHAUSTED-SKIP: $name (:$port) unhealthy, but $_ex_fails consecutive recoveries have failed — not retrying an identical failure. Clear /workspace/.self-recovery-fails/$name to re-arm."
    exhausted_skipped=$((exhausted_skipped+1))
    continue
  fi
  log "UNHEALTHY: $name (:$port) — restarting"
  csys restart "$name.service" >/dev/null 2>&1 || true
  sleep 6
  if healthy "$name" "$port"; then csh "rm -f /workspace/.self-recovery-fails/$name" >/dev/null 2>&1 || true; log "recovered $name via restart"; recovered=$((recovered+1)); continue; fi
  if crevert "$name"; then
    log "still down — reverted $name /vessels/src from git clone (last-good pin if recorded)"
    csys restart "$name.service" >/dev/null 2>&1 || true
    sleep 6
    if healthy "$name" "$port"; then csh "rm -f /workspace/.self-recovery-fails/$name" >/dev/null 2>&1 || true; log "RECOVERED $name via revert-from-git"; reverted=$((reverted+1)); continue; fi
  elif crevert_in_tree "$name"; then
    log "still down — reverted $name /vessels/src from the super-repo COMMITTED tree (in-tree vessel, no clone)"
    csys restart "$name.service" >/dev/null 2>&1 || true
    sleep 6
    if healthy "$name" "$port"; then csh "rm -f /workspace/.self-recovery-fails/$name" >/dev/null 2>&1 || true; log "RECOVERED $name via revert-from-in-tree"; reverted=$((reverted+1)); continue; fi
  fi
  ESCALATION_BOUND="${SELF_RECOVERY_ESCALATION_BOUND:-5}"
  _fail_state_dir=/workspace/.self-recovery-fails
  csh "mkdir -p $_fail_state_dir" >/dev/null 2>&1 || true
  _fails=$(csh "cat $_fail_state_dir/$name 2>/dev/null || echo 0" 2>/dev/null | tr -dc '0-9')
  _fails=$(( ${_fails:-0} + 1 ))
  csh "printf '%s' '$_fails' > $_fail_state_dir/$name" >/dev/null 2>&1 || true
  if [ "$_fails" -ge "$ESCALATION_BOUND" ]; then
    log "EXHAUSTED: $name has failed recovery $_fails consecutive times — this ladder has no remaining route and is standing down for it (the gap stays open; retrying an identical failure a ${_fails}th time buys no information)"
    exhausted=$((exhausted+1))
  fi
  log "ESCALATE: $name still unhealthy after restart+revert (consecutive failures: $_fails)"
  escalated=$((escalated+1))
  diag="$(diagnose "$name" 2>/dev/null || true)"
  [ -n "$diag" ] && log "ESCALATE-DIAG $name: $(printf '%s' "$diag" | tr '\n' '|')"
  payload=""
  if [ -n "$diag" ] && command -v jq >/dev/null 2>&1; then
    case "$diag" in
      *"MISSING PREREQUISITE"*)
        payload="$(jq -nc --arg name "$name" --arg diag "$diag" '{impulse:{pointer:{
          type:"substrateGap_write",
          gap:{
            id:("self-recovery-failed-" + $name),
            category:"cascading",
            source:"substrate_detected",
            status:"open",
            summary:($name + " is unhealthy and the revert rung did not merely fail — it was STRUCTURALLY VOID, because the prerequisite it needs was absent at execution time. Restart did not recover it and crevert() could not run. Evidence held at the moment of escalation:\n" + $diag + "\nA green /health elsewhere in the fleet is not evidence about this vessel; if its module is already in memory it can serve 200 while its source on disk is broken, and it will fail to load on the next restart."),
            classification_metadata:{
              edit_site:"scripts/substrate/self-recovery-tick.sh",
              expected_literal:"CLONE=/workspace/git/vessels/$name",
              falsifier_note:"POLARITY: the literal must go ABSENT. While the only authoritative source is that one hardcoded path, a vessel without a clone there has no revert rung at all — and the same narrow reading is duplicated in runtime-drift-tick.ts and in gap-to-feature landedCommitVerdict, so the fix is a shared definition, not three patches.",
              missing_prerequisite:"git clone under /workspace/git/vessels",
              vessel:$name
            }
          }}}}')"
        ;;
      *)
        payload="$(jq -nc --arg name "$name" --arg diag "$diag" '{impulse:{pointer:{
          type:"substrateGap_write",
          gap:{
            id:("self-recovery-failed-" + $name),
            category:"service_failure",
            source:"substrate_detected",
            status:"open",
            summary:($name + " unhealthy and NOT recovered by restart+revert-from-git. The revert rung ran with a real source and the vessel is still down, so this is a genuine repair failure rather than a missing prerequisite. Evidence held at the moment of escalation:\n" + $diag),
            classification_metadata:{ vessel:$name }
          }}}}')"
        ;;
    esac
  fi
  if [ -n "$payload" ]; then
    emit_gap_b64 "$(printf '%s' "$payload" | base64 | tr -d '\n')"
  else
    emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"self-recovery-failed-$name\",\"category\":\"service_failure\",\"source\":\"substrate_detected\",\"summary\":\"$name unhealthy and NOT recovered by restart+revert-from-git — needs deeper repair (diagnosis unavailable: jq missing or journal unreadable)\",\"status\":\"open\"}}}}"
  fi
done
surreal_restarted=0
if [ "$db_backoff" -gt 0 ]; then
  streak="$(streak_get)"; [ -n "$streak" ] || streak=0; streak=$((streak + 1))
  if [ "$streak" -ge "$SURREAL_RESTART_THRESHOLD" ]; then
    log "SURREAL WEDGE: DB bottlenecked for $streak consecutive ticks (>= $SURREAL_RESTART_THRESHOLD) — restarting surrealdb.service (throttle-zone wedge never self-restarts)"
    csys restart surrealdb.service >/dev/null 2>&1 || true
    surreal_restarted=1
    streak_set 0
    emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"self-recovery-surreal-wedge-restart\",\"category\":\"db_contention\",\"source\":\"substrate_detected\",\"summary\":\"self-recovery RESTARTED surrealdb after $streak consecutive ticks of a cheap RETURN 1 liveness probe timing out — the shared datastore was wedged in the MemoryHigh throttle zone (unresponsive without an OOM-kill, so it never self-restarted). Durable fix needed: bound the activity_execution_traces working set (retention) so the RocksDB footprint stays under the block-cache cap.\",\"status\":\"open\"}}}}"
  else
    streak_set "$streak"
    log "shared-DB pressure: deferred restart/revert of $db_backoff vessel(s) this tick (consecutive pressured ticks: $streak/$SURREAL_RESTART_THRESHOLD) — emitting db_contention gap"
    emit_gap "{\"impulse\":{\"pointer\":{\"type\":\"substrateGap_write\",\"gap\":{\"id\":\"self-recovery-db-pressure-backoff\",\"category\":\"db_contention\",\"source\":\"substrate_detected\",\"summary\":\"self-recovery backed off restarting $db_backoff DB-backed vessel(s): shared SurrealDB was unresponsive to a cheap RETURN 1 liveness probe — the shared datastore is the bottleneck, not the vessels; restarting them would amplify load\",\"status\":\"open\"}}}}"
  fi
else streak_set 0; fi
echo "{\"healthy\":$healthy_n,\"recovered_by_restart\":$recovered,\"reverted_from_git\":$reverted,\"escalated\":$escalated,\"exhausted\":$exhausted,\"exhausted_skipped\":$exhausted_skipped,\"db_pressure_backoff\":$db_backoff,\"surreal_restarted\":$surreal_restarted,\"masked_skipped\":$masked_skipped,\"starting_skipped\":$starting_skipped,\"uninstalled_skipped\":$uninstalled_skipped}"
