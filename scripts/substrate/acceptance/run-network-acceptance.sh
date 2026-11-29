#!/usr/bin/env bash
apikey_cfg() { [ -n "${1:-}" ] && printf 'header = "Authorization: ApiKey %s"\n' "$1"; return 0; }
set -uo pipefail
_fence_manifest="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/docker-compose.yml"
[ -f "$_fence_manifest" ] || { echo "[acceptance] refusing: cannot read $_fence_manifest to fence the operator's credentials" >&2; exit 64; }
unset METABOB_API_KEY SUBSTRATE_API_KEY SUBSTRATE_GIT_PAT $(awk '/# ── Provider keys/{f=1;next} f&&/# ──/{exit} f' "$_fence_manifest" | grep -v '^[[:space:]]*#' | grep -oE '\$\{[A-Z][A-Z0-9_]*' | cut -c3- | sort -u)
ENGINE="${ENGINE:-}"; IMAGE="${IMAGE:-}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DOC="${INSTALL_DOC:-$here/../../../README.md}"
INSTALL_IMAGE_REF="${INSTALL_IMAGE_REF:-ghcr.io/avigopal/substrate:dev}"
RESULT_DIR="${RESULT_DIR:-./network-acceptance-result}"
. "$here/provider-of-key.sh"
ACCEPTANCE_PROVIDER_VAR="$(resolve_provider_var "${ACCEPTANCE_PROVIDER_KEY:-}" "${ACCEPTANCE_PROVIDER_VAR:-}")"
case "$ENGINE" in docker|podman) ;; *) echo "run-network-acceptance: ENGINE must be docker or podman" >&2; exit 64 ;; esac
[ -n "$IMAGE" ] || { echo "run-network-acceptance: IMAGE is required" >&2; exit 64; }
for tool in jq curl awk; do command -v "$tool" >/dev/null 2>&1 || { echo "run-network-acceptance: $tool is required" >&2; exit 64; }; done
mkdir -p "$RESULT_DIR/diag"; RESULT_DIR="$(cd "$RESULT_DIR" && pwd)"
root="$(mktemp -d "${RUNNER_TEMP:-/tmp}/network-acceptance.XXXXXX")"
bin_dir="$root/bin"; mkdir -p "$bin_dir" "$root/hub" "$root/spoke" "$root/spoke2"
log() { printf '[network %s %s] %s\n' "$ENGINE" "$(date -u +%H:%M:%S)" "$*" >&2; }
HUB_NAME=nethub; HUB_PREFIX="${NET_HUB_PREFIX:-25}"; SPOKE_NAME=netspoke; SPOKE_PREFIX="${NET_SPOKE_PREFIX:-27}"
SPOKE2_NAME=netspoke2; SPOKE2_PREFIX="${NET_SPOKE2_PREFIX:-29}"
HUB_C="${HUB_NAME}-live"; SPOKE_C="${SPOKE_NAME}-live"; SPOKE2_C="${SPOKE2_NAME}-live"
if [ "$ENGINE" = "podman" ]; then
  pc="${PODMAN_COMPOSE:-$(command -v podman-compose || true)}"; pm="$(command -v podman || true)"
  [ -n "$pm" ] && [ -n "$pc" ] || { echo "run-network-acceptance: podman leg needs podman and podman-compose" >&2; exit 64; }
  cat > "$bin_dir/docker" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "compose" ]; then shift; exec "$pc" "\$@"; fi
exec "$pm" "\$@"
EOF
  chmod +x "$bin_dir/docker"
fi
export PATH="$bin_dir:$PATH"
eng() { "$ENGINE" "$@"; }
host_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") print $(i + 1)}')"
[ -n "$host_ip" ] || host_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
[ -n "$host_ip" ] || { echo "run-network-acceptance: cannot determine the host address" >&2; exit 64; }
if [ "$ENGINE" = "podman" ]; then join_host=host.containers.internal; else join_host="$host_ip"; fi
join_url="http://${join_host}:${HUB_PREFIX}100"
checks='{}'
set_check() { checks="$(jq -c --arg k "$1" --arg r "$2" --argjson d "${3:-null}" '. + {($k): {result: $r, detail: $d}}' <<<"$checks")"; }
secrets=("${ACCEPTANCE_PROVIDER_KEY:-}")
redact() { local t="$1" v; for v in "${secrets[@]}"; do [ -n "$v" ] && t="${t//"$v"/<redacted>}"; done; printf '%s' "$t"; }
run_case() {
  local case="$1" dir="$2"; shift 2
  local fdir="$root/fences-$case" rc=0 from="" to="" US=$'\x1f'
  "$here/extract-install-fences.sh" --case "$case" --out "$fdir" "$INSTALL_DOC" >/dev/null 2>"$RESULT_DIR/diag/extract-$case.err" || return 90
  from="${INSTALL_IMAGE_REF}${US}"; to="${IMAGE}${US}"
  while [ $# -ge 2 ]; do from="${from}${1}${US}"; to="${to}${2}${US}"; shift 2; done
  : >"$dir/blocks.sh"
  while IFS=$'\t' read -r _n _line _cases path; do
    SUB_FROM="$from" SUB_TO="$to" awk '
      BEGIN { n = split(ENVIRON["SUB_FROM"], F, "\037"); split(ENVIRON["SUB_TO"], T, "\037") }
      { line = $0
        for (k = 1; k <= n; k++) { if (F[k] == "") continue
          out = ""; s = line
          while ((i = index(s, F[k])) > 0) { out = out substr(s, 1, i - 1) T[k]; s = substr(s, i + length(F[k])) }
          line = out s }
        print line }' "$path" >>"$dir/blocks.sh"
  done <"$fdir/index.tsv"
  ( cd "$dir" && bash --noprofile --norc -eo pipefail "$dir/blocks.sh" ) 2>&1 | while IFS= read -r l; do redact "$l"; printf '\n'; done >"$RESULT_DIR/diag/fences-$case.log"
  rc="${PIPESTATUS[0]}"
  return "$rc"
}
[ -n "${ACCEPTANCE_PROVIDER_KEY:-}" ] && log "provider key exported as $ACCEPTANCE_PROVIDER_VAR"
key_sub_from='ANTHROPIC_API_KEY=sk-ant-…'; key_sub_to="${ACCEPTANCE_PROVIDER_VAR}=${ACCEPTANCE_PROVIDER_KEY:-}"
[ -n "${ACCEPTANCE_PROVIDER_KEY:-}" ] || { key_sub_from='ANTHROPIC_API_KEY=sk-ant-… '; key_sub_to=''; }
log "installing the hub from the page's install:hub blocks (public address $host_ip)"
SUBSTRATE_NAME="$HUB_NAME" SUBSTRATE_PORT_PREFIX="$HUB_PREFIX" SUBSTRATE_IMAGE="$IMAGE" SUBSTRATE_ACCEPTANCE=1 SUBSTRATE_UPDATE_CHANNEL=hold \
SUBSTRATE_CONFIG_PATH="$root/hub-config.json" METABOB_CONFIG_PATH="$root/hub-config.json" run_case hub "$root/hub" "$key_sub_from" "$key_sub_to" '<address spokes reach>' "$host_ip"
hub_rc=$?
case "$hub_rc" in
  0) set_check hub_install pass '{"exit":0}' ;;
  20) set_check hub_install pass '{"exit":20,"note":"hub installed; its usable wait fell short (no model), which joining does not need"}' ;;
  *) set_check hub_install fail "$(jq -nc --argjson e "$hub_rc" '{exit: $e}')" ;;
esac
join_token=""; spoke_key=""
if [ "$hub_rc" = 0 ] || [ "$hub_rc" = 20 ]; then
  if [ "$ENGINE" = "podman" ]; then
    spoke_key="$(eng exec "$HUB_C" substrate-key issue network-acceptance-spoke 2>/dev/null | tail -1 | tr -d '[:space:]')"
    [ -n "$spoke_key" ] && join_token="sj1.$(printf '%s\n%s' "$join_url" "$spoke_key" | base64 -w0 | tr '+/' '-_' | tr -d '=')"
  else join_token="$(eng exec "$HUB_C" substrate-key join network-acceptance-spoke 2>"$RESULT_DIR/diag/key-join.err" | tail -1 | tr -d '[:space:]')"; fi
fi
secrets+=("$spoke_key" "$join_token")
case "$join_token" in sj1.?*) set_check join_token pass null ;; *) set_check join_token fail "$(jq -nc --arg e "$(head -c 300 "$RESULT_DIR/diag/key-join.err" 2>/dev/null)" '{stderr: $e}')" ;; esac
spoke_rc=99
if [ -n "$join_token" ]; then
  log "installing the spoke from the page's install:spoke blocks, with the hub's join token"
  SUBSTRATE_NAME="$SPOKE_NAME" SUBSTRATE_PORT_PREFIX="$SPOKE_PREFIX" SUBSTRATE_IMAGE="$IMAGE" SUBSTRATE_ACCEPTANCE=1 SUBSTRATE_UPDATE_CHANNEL=hold \
  SUBSTRATE_CONFIG_PATH="$root/spoke-config.json" METABOB_CONFIG_PATH="$root/spoke-config.json" run_case spoke "$root/spoke" '<join token from the hub>' "$join_token"
  spoke_rc=$?
fi
case "$spoke_rc" in
  0|20) set_check spoke_install pass "$(jq -nc --argjson e "$spoke_rc" '{exit: $e}')" ;;
  *) set_check spoke_install fail "$(jq -nc --argjson e "$spoke_rc" '{exit: $e}')" ;;
esac
poll() {
  local deadline=$(( $(date +%s) + $1 )); shift
  while :; do "$@" && return 0; [ "$(date +%s)" -ge "$deadline" ] && return 1; sleep 10; done
}
if [ "$spoke_rc" = 0 ] || [ "$spoke_rc" = 20 ]; then
  if eng exec "$SPOKE_C" substrate-status --wait seeded --timeout 300 >"$RESULT_DIR/diag/spoke-seeded.txt" 2>&1; then
    set_check spoke_seeded pass "$(jq -nc --arg e "$(sed -n 's/^ *seeded *pass *//p' "$RESULT_DIR/diag/spoke-seeded.txt" | head -1)" '{evidence: $e}')"
  else set_check spoke_seeded fail null; fi
  reservations() { r="$(eng exec "$SPOKE_C" curl -s -m5 http://127.0.0.1:8401/health 2>/dev/null | jq -r '.transport.reservationsHeld // 0')"; [ "${r:-0}" -ge 1 ] 2>/dev/null; }
  if poll 180 reservations; then set_check relay_reservation pass "$(jq -nc --argjson n "$r" '{reservationsHeld: $n}')"
  else set_check relay_reservation fail "$(jq -nc --arg n "${r:-0}" '{reservationsHeld: $n}')"; fi
  spoke_id="$(eng exec "$SPOKE_C" sh -c 'sed -n "s/^FED_SUBSTRATE_ID=//p" /etc/substrate/env | tr -d "\""' 2>/dev/null | head -1)"
  hub_key="$(jq -r '.metabob.apiKey // empty' "$root/hub-config.json" 2>/dev/null)"; secrets+=("$hub_key")
  target=""
  registered() {
    target="$(apikey_cfg "$hub_key" | eng exec -i "$HUB_C" curl -K - -s -m10 -H 'Content-Type: application/json' \
      -X POST http://127.0.0.1:8100/resolve -d '{"pointer":{"type":"vesselCapability","shape":"fileContent"}}' 2>/dev/null \
      | jq -r --arg s "@${spoke_id}" '[.content.vessels[]? | select(((.id // .vesselId) | endswith($s)) and .protocol == "libp2p" and ((.libp2p_multiaddr // []) | length) > 0) | (.id // .vesselId)][0] // empty')"
    [ -n "$target" ]
  }
  if [ -n "$spoke_id" ] && [ -n "$hub_key" ] && poll 300 registered; then
    set_check hub_registration pass "$(jq -nc --arg t "$target" '{row: $t, protocol: "libp2p", shape: "fileContent"}')"
  else set_check hub_registration fail "$(jq -nc --arg s "@${spoke_id}" '{wanted: ("a fileContent producer ending " + $s)}')"; fi
  marker="spoke-only-$(date +%s)-$RANDOM"
  marker_path=/workspace/validation/network-acceptance-marker.txt
  eng exec "$SPOKE_C" sh -c "mkdir -p /workspace/validation && printf '%s\n' '$marker' > $marker_path" >/dev/null 2>&1
  eng exec "$HUB_C" sh -c "mkdir -p /workspace/validation && printf '%s\n' 'hub-copy-must-not-be-read' > $marker_path" >/dev/null 2>&1
  read_via_spoke() {
    answer="$(eng exec "$HUB_C" curl -s -m40 -H 'Content-Type: application/json' -X POST \
      "http://127.0.0.1:8401/egress/resolve?vessel=${target}" \
      -d "{\"pointer\":{\"type\":\"fileContent\",\"path\":\"$marker_path\"}}" 2>/dev/null)"
    grep -qF "$marker" <<<"$answer"
  }
  if [ -n "$target" ] && poll 120 read_via_spoke; then
    set_check hub_to_spoke pass "$(jq -nc --arg t "$target" --arg p "$(printf '%s' "$answer" | jq -r '.content.produced_by // empty')" '{vessel: $t, produced_by: $p}')"
  else set_check hub_to_spoke fail "$(jq -nc --arg t "$target" --arg a "$(printf '%s' "${answer:-}" | head -c 300)" '{vessel: $t, answer: $a}')"; fi
  set_check spoke_goal unknown '{"note":"retired: goal-host and activity-api no longer run, and a fresh spoke has no install-time way to root a walk"}'
fi
if [ -n "${target:-}" ] && [ -n "${hub_key:-}" ]; then
  spoke2_key=""; spoke2_token=""
  if [ "$ENGINE" = "podman" ]; then
    spoke2_key="$(eng exec "$HUB_C" substrate-key issue network-acceptance-spoke2 2>/dev/null | tail -1 | tr -d '[:space:]')"
    [ -n "$spoke2_key" ] && spoke2_token="sj1.$(printf '%s\n%s' "$join_url" "$spoke2_key" | base64 -w0 | tr '+/' '-_' | tr -d '=')"
  else spoke2_token="$(eng exec "$HUB_C" substrate-key join network-acceptance-spoke2 2>/dev/null | tail -1 | tr -d '[:space:]')"; fi
  secrets+=("$spoke2_key" "$spoke2_token")
  first_target="$target"; first_id="$spoke_id"; second_target=""; spoke_dir=""
  spoke2_rc=99
  if [ -n "$spoke2_token" ]; then
    log "installing a second spoke, so a departure has another producer of the same shape"
    SUBSTRATE_NAME="$SPOKE2_NAME" SUBSTRATE_PORT_PREFIX="$SPOKE2_PREFIX" SUBSTRATE_IMAGE="$IMAGE" SUBSTRATE_ACCEPTANCE=1 SUBSTRATE_UPDATE_CHANNEL=hold \
    SUBSTRATE_CONFIG_PATH="$root/spoke2-config.json" METABOB_CONFIG_PATH="$root/spoke2-config.json" run_case spoke "$root/spoke2" '<join token from the hub>' "$spoke2_token"
    spoke2_rc=$?
  fi
  spoke2_id="$(eng exec "$SPOKE2_C" sh -c 'sed -n "s/^FED_SUBSTRATE_ID=//p" /etc/substrate/env | tr -d "\""' 2>/dev/null | head -1)"
  marker2="second-spoke-$(date +%s)-$RANDOM"
  eng exec "$SPOKE2_C" sh -c "mkdir -p /workspace/validation && printf '%s\n' '$marker2' > $marker_path" >/dev/null 2>&1
  spoke_id="$spoke2_id"
  if [ "$spoke2_rc" != 0 ] && [ "$spoke2_rc" != 20 ] || [ -z "$spoke2_id" ] || ! poll 300 registered; then
    for c in leave_no_foreign_answer leave_deadvertised rejoin; do
      set_check "$c" unknown "$(jq -nc --argjson e "$spoke2_rc" '{note: "the second spoke did not join, so a departure has nothing to be judged against", spoke2_install_exit: $e}')"
    done
  else
    second_target="$target"
    target="$second_target"; marker_saved="$marker"; marker="$marker2"
    poll 120 read_via_spoke >/dev/null 2>&1 || log "warn: the second spoke's own marker was not readable before the departure"
    marker="$marker_saved"; target="$first_target"
    spoke_dir="$(eng container inspect -f '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$SPOKE_C" 2>/dev/null)"
    log "stopping the first spoke the way an operator does (compose stop in its fleet directory ${spoke_dir:-?})"
    fleet_compose() { if [ "$ENGINE" = podman ]; then "$pc" "$@"; else eng compose "$@"; fi; }
    ( cd "${spoke_dir:-/nonexistent}" && fleet_compose stop ) >"$RESULT_DIR/diag/spoke-stop.txt" 2>&1
    spoke_id="$first_id"; target="$first_target"
  fi
  if [ -n "${second_target:-}" ] && [ "$(eng container inspect -f '{{.State.Running}}' "$SPOKE_C" 2>/dev/null)" = true ]; then
    for c in leave_no_foreign_answer leave_deadvertised rejoin; do
      set_check "$c" fail "$(jq -nc --arg d "${spoke_dir:-}" '{note: "the first spoke was still running after compose stop, so the departure was never exercised", fleet_dir: $d, log: "diag/spoke-stop.txt"}')"
    done
  elif [ -n "${second_target:-}" ]; then
    gone() { ! registered; }
    if poll 60 gone; then set_check leave_deadvertised pass null
    else set_check leave_deadvertised fail "$(jq -nc --arg t "$first_target" '{still_offered: $t, within_s: 60}')"; fi
    target="$first_target"
    leave_answer="$(eng exec "$HUB_C" curl -s -m40 -H 'Content-Type: application/json' -X POST \
      "http://127.0.0.1:8401/egress/resolve?vessel=${first_target}" \
      -d "{\"pointer\":{\"type\":\"fileContent\",\"path\":\"$marker_path\"}}" 2>/dev/null)"
    leave_by="$(printf '%s' "$leave_answer" | jq -r '.content.produced_by // empty' 2>/dev/null)"
    case "$leave_answer" in
      *"$marker2"*) set_check leave_no_foreign_answer fail "$(jq -nc --arg t "$first_target" --arg b "$leave_by" '{addressed: $t, answered_by: $b, served: "the second spoke'"'"'s file"}')" ;;
      *hub-copy-must-not-be-read*) set_check leave_no_foreign_answer fail "$(jq -nc --arg t "$first_target" --arg b "$leave_by" '{addressed: $t, answered_by: $b, served: "the hub'"'"'s decoy"}')" ;;
      *) set_check leave_no_foreign_answer pass "$(jq -nc --arg t "$first_target" --arg a "$(printf '%s' "$leave_answer" | head -c 200)" '{addressed: $t, answer: $a}')" ;;
    esac
    log "starting the first spoke again"
    ( cd "${spoke_dir:-/nonexistent}" && fleet_compose start ) >>"$RESULT_DIR/diag/spoke-stop.txt" 2>&1
    spoke_id="$first_id"
    if poll 240 registered && poll 120 read_via_spoke; then set_check rejoin pass "$(jq -nc --arg t "$target" '{vessel: $t}')"
    else set_check rejoin fail "$(jq -nc --arg t "${target:-}" --arg a "$(printf '%s' "${answer:-}" | head -c 200)" '{vessel: $t, answer: $a}')"; fi
  fi
fi
lf_n=48; lf_c=8; lf_bytes=1048576; lf_bound=30
if [ "$(jq -r '.rejoin.result // empty' <<<"$checks")" = pass ] && [ -n "${second_target:-}" ] && [ -n "${spoke2_id:-}" ]; then
  lf_path=/workspace/validation/network-acceptance-large.txt
  for c in "$SPOKE_C" "$SPOKE2_C"; do eng exec "$c" sh -c "mkdir -p /workspace/validation && head -c $lf_bytes /dev/zero | tr '\\0' x > $lf_path" >/dev/null 2>&1; done
  log "turning on libp2p error logging for the large-frame check (restarts the relay and transports)"
  for c in "$HUB_C" "$SPOKE_C" "$SPOKE2_C"; do
    eng exec "$c" sh -c 'for u in federation-relay federation-transport-vessel; do systemctl is-active -q $u || continue; mkdir -p /etc/systemd/system/$u.service.d; printf "[Service]\nEnvironment=DEBUG=libp2p:*:error\n" >/etc/systemd/system/$u.service.d/zz-acceptance-errors.conf; systemctl daemon-reload; systemctl restart $u; done' >/dev/null 2>&1
  done
  lf_ready() {
    spoke_id="$first_id"; registered || return 1; target="$first_target"; marker_saved="$marker"
    read_via_spoke || return 1
    spoke_id="$spoke2_id"; registered || return 1; target="$second_target"; marker="$marker2"
    read_via_spoke; local r=$?; marker="$marker_saved"; target="$first_target"; spoke_id="$first_id"; return $r
  }
  if ! poll 240 lf_ready; then
    set_check large_frame_concurrency fail "$(jq -nc '{note: "after the logging restart the two spokes were not both offered and readable within 240 s, so no large read ran"}')"
  else
    lf_since="$(date +%s)"; lf_t0="$(date +%s)"
    log "reading ${lf_bytes}-byte bodies from both spokes: $lf_n reads, $lf_c at a time, ${lf_bound} s bound each"
    for i in $(seq 1 $((lf_n / 2))); do printf '%s\n%s\n' "$first_target" "$second_target"; done \
      | eng exec -i "$HUB_C" sh -c "xargs -P $lf_c -I{} curl -s -m $lf_bound -o /dev/null -w '{} %{http_code} %{size_download} %{time_total}\n' -H 'Content-Type: application/json' -X POST 'http://127.0.0.1:8401/egress/resolve?vessel={}' -d '{\"pointer\":{\"type\":\"fileContent\",\"path\":\"$lf_path\"}}'" \
      >"$RESULT_DIR/diag/large-frame-reads.txt" 2>/dev/null
    lf_wall=$(( $(date +%s) - lf_t0 ))
    lf_stats="$(awk -v b="$lf_bytes" '{ n++; if ($2 == 200 && $3 >= b) ok++; else bad[$1]++; if ($4 > m) m = $4 }
      END { printf "{\"n_ok\":%d,\"n_seen\":%d,\"max_s\":%.1f,\"failed_by_target\":{", ok, n, m; s = ""; for (t in bad) { printf "%s\"%s\":%d", s, t, bad[t]; s = "," } printf "}}" }' \
      "$RESULT_DIR/diag/large-frame-reads.txt")"
    lf_errs='{}'
    for c in "$HUB_C" "$SPOKE_C" "$SPOKE2_C"; do
      for u in federation-relay federation-transport-vessel; do
        eng exec "$c" systemctl is-active -q "$u" 2>/dev/null || continue
        eng exec "$c" sh -c "journalctl -u $u --since @$lf_since --no-pager -o cat" >"$RESULT_DIR/diag/large-frame-$u-$c.log" 2>/dev/null || true
        ce="$(grep -ac 'Unknown cipher' "$RESULT_DIR/diag/large-frame-$u-$c.log")"
        cr="$(grep -a 'StreamResetError' "$RESULT_DIR/diag/large-frame-$u-$c.log" | grep -avc -i dcutr)"
        lf_errs="$(jq -c --arg k "$c/$u" --argjson e "${ce:-0}" --argjson r "${cr:-0}" '. + {($k): {cipher_errors: $e, circuit_resets: $r}}' <<<"$lf_errs")"
      done
    done
    lf_detail="$(jq -nc --argjson s "$lf_stats" --argjson e "$lf_errs" --argjson n "$lf_n" --argjson c "$lf_c" --argjson b "$lf_bytes" --argjson m "$lf_bound" --argjson w "$lf_wall" \
      '{n_ok: $s.n_ok, n_total: $n, concurrency: $c, body_bytes: $b, bound_s: $m, wall_s: $w, max_s: $s.max_s,
        failed_by_target: $s.failed_by_target,
        cipher_errors: ([$e[].cipher_errors] | add // 0), circuit_resets: ([$e[].circuit_resets] | add // 0),
        by_unit: $e, reads: "diag/large-frame-reads.txt"}')"
    if jq -e '.n_ok == .n_total and .cipher_errors == 0' <<<"$lf_detail" >/dev/null; then
      set_check large_frame_concurrency pass "$lf_detail"
    else set_check large_frame_concurrency fail "$lf_detail"; fi
  fi
else
  set_check large_frame_concurrency unknown "$(jq -nc --arg r "$(jq -r '.rejoin.result // "not run"' <<<"$checks")" '{note: "needs both spokes joined and the first back after its rejoin", rejoin: $r}')"
fi
for c in "$HUB_C" "$SPOKE_C" "$SPOKE2_C"; do
  eng container inspect "$c" >/dev/null 2>&1 || continue
  eng exec "$c" substrate-status --quick >"$RESULT_DIR/diag/status-$c.txt" 2>&1 || true
  eng exec "$c" sh -c 'journalctl -b -u federation-transport-vessel --no-pager -n 1500' >"$RESULT_DIR/diag/transport-$c.log" 2>&1 || true
  eng exec "$c" sh -c 'journalctl -b -u federation-relay --no-pager -n 1500' >"$RESULT_DIR/diag/relay-$c.log" 2>&1 || true
  eng exec "$c" sh -c 'curl -s -m5 http://127.0.0.1:8401/health' >"$RESULT_DIR/diag/transport-health-$c.json" 2>&1 || true
done
ic='{}'
for c in "$HUB_C" "$SPOKE_C" "$SPOKE2_C"; do
  [ "$c" = "$SPOKE2_C" ] && ! eng container inspect "$c" >/dev/null 2>&1 && continue
  eng exec "$c" substrate-status --level live --json >"$RESULT_DIR/diag/status-end-$c.json" 2>/dev/null || true
  ic="$(jq -c --arg c "$c" --slurpfile s "$RESULT_DIR/diag/status-end-$c.json" '. + {($c): (
          if ($s | length) > 0 and ($s[0].vessels | type) == "array" then
            {moved: [$s[0].vessels[] | select(.running == "moved") | .vessel],
             unchecked: [$s[0].vessels[] | select(.running == "unknown") | .vessel],
             channel: $s[0].update_channel.channel, enforced: $s[0].update_channel.enforced}
          else {why: "substrate-status gave no vessel rows"} end)}' <<<"$ic" 2>/dev/null || echo "$ic")"
done
if jq -e 'to_entries | length >= 2 and all(.value.moved != null and (.value.moved | length) == 0 and (.value.unchecked | length) == 0)' <<<"$ic" >/dev/null 2>&1; then
  set_check image_code pass "$ic"
else set_check image_code fail "$ic"; fi
ss='{}'; ss_fail=0
for c in "$HUB_C" "$SPOKE_C" "$SPOKE2_C"; do
  eng container inspect "$c" >/dev/null 2>&1 || continue
  rc=0
  timeout 600 bash "$here/secret-leak-scan.sh" node "$c" -- "$ENGINE" >"$RESULT_DIR/diag/secret-leak-scan-$c.json" 2>/dev/null || rc=$?
  [ "$rc" -eq 0 ] || ss_fail=1
  ss="$(jq -c --arg c "$c" --argjson rc "$rc" --argjson s "$(jq -c . "$RESULT_DIR/diag/secret-leak-scan-$c.json" 2>/dev/null || echo null)" \
    '. + {($c): {exit: $rc, scan: $s}}' <<<"$ss")"
done
if [ "$ss_fail" -eq 0 ] && [ "$(jq 'length' <<<"$ss")" -ge 2 ]; then set_check secret_scan_clean pass "$ss"
else set_check secret_scan_clean fail "$ss"; fi
for f in "$RESULT_DIR"/diag/*; do [ -f "$f" ] && { t="$(cat "$f")"; redact "$t" >"$f"; }; done
failed="$(jq -r '[to_entries[] | select(.value.result == "fail" or (.value.result == "unknown" and .key != "spoke_goal")) | .key] | join(",")' <<<"$checks")"
verdict=pass; [ -n "$failed" ] && verdict=fail
jq -n --arg v "$verdict" --arg e "$ENGINE" --arg i "$IMAGE" --arg f "$failed" --argjson c "$checks" \
  '{kind: "network", verdict: $v, engine: $e, image: $i, failing: ($f | split(",") | map(select(. != ""))), checks: $c}' >"$RESULT_DIR/result.json"
log "verdict: $verdict${failed:+ (failing: $failed)}"
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && {
  echo "### Network acceptance — $ENGINE: **$verdict**"
  jq -r 'to_entries[] | "- \(.key): \(.value.result)"' <<<"$checks"
} >>"$GITHUB_STEP_SUMMARY"
[ "$verdict" = pass ]
