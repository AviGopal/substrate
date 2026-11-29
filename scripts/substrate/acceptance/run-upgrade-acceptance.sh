#!/usr/bin/env bash
set -uo pipefail
_fence_manifest="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/docker-compose.yml"
[ -f "$_fence_manifest" ] || { echo "[acceptance] refusing: cannot read $_fence_manifest to fence the operator's credentials" >&2; exit 64; }
unset METABOB_API_KEY SUBSTRATE_API_KEY SUBSTRATE_GIT_PAT $(awk '/# ── Provider keys/{f=1;next} f&&/# ──/{exit} f' "$_fence_manifest" | grep -v '^[[:space:]]*#' | grep -oE '\$\{[A-Z][A-Z0-9_]*' | cut -c3- | sort -u)
ENGINE="${ENGINE:-}"; IMAGE="${IMAGE:-}"
PREVIOUS_IMAGE="${PREVIOUS_IMAGE:-ghcr.io/avigopal/substrate:dev}"
RESULT_DIR="${RESULT_DIR:-./upgrade-acceptance-result}"
case "$ENGINE" in docker|podman) ;; *) echo "run-upgrade-acceptance: ENGINE must be docker or podman" >&2; exit 64 ;; esac
[ -n "$IMAGE" ] || { echo "run-upgrade-acceptance: IMAGE is required" >&2; exit 64; }
for tool in jq; do command -v "$tool" >/dev/null 2>&1 || { echo "run-upgrade-acceptance: $tool is required" >&2; exit 64; }; done
mkdir -p "$RESULT_DIR/diag"; RESULT_DIR="$(cd "$RESULT_DIR" && pwd)"
root="$(mktemp -d "${RUNNER_TEMP:-/tmp}/upgrade-acceptance.XXXXXX")"
bin_dir="$root/bin"; fleet="$root/fleet"; mkdir -p "$bin_dir"
log() { printf '[upgrade %s %s] %s\n' "$ENGINE" "$(date -u +%H:%M:%S)" "$*" >&2; }
NAME=upg; PREFIX="${UPGRADE_PREFIX:-26}"; C="${NAME}-live"; TAG="localhost/substrate-upgrade-acceptance:current"
if [ "$ENGINE" = "podman" ]; then
  pc="${PODMAN_COMPOSE:-$(command -v podman-compose || true)}"; pm="$(command -v podman || true)"
  [ -n "$pm" ] && [ -n "$pc" ] || { echo "run-upgrade-acceptance: podman leg needs podman and podman-compose" >&2; exit 64; }
  cat > "$bin_dir/docker" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "compose" ]; then shift; exec "$pc" "\$@"; fi
exec "$pm" "\$@"
EOF
  chmod +x "$bin_dir/docker"
  export PODMAN_COMPOSE_PROVIDER="$pc"
fi
export PATH="$bin_dir:$PATH"
eng() { "$ENGINE" "$@"; }
checks='{}'
set_check() { checks="$(jq -c --arg k "$1" --arg r "$2" --argjson d "${3:-null}" '. + {($k): {result: $r, detail: $d}}' <<<"$checks")"; }
secrets=()
redact() { local t="$1" v; for v in "${secrets[@]}"; do [ -n "$v" ] && t="${t//"$v"/<redacted>}"; done; printf '%s' "$t"; }
image_id() { eng image inspect -f '{{.Id}}' "$1" 2>/dev/null | sed 's/^sha256://'; }
validates() {
  eng exec "$C" curl -s -m10 -X POST http://127.0.0.1:8101/v1/keys/validate -H 'Content-Type: application/json' -d "{\"api_key\":\"$1\"}" 2>/dev/null | jq -r '.data.valid // false'
}
fed_id() { eng exec "$C" sh -c 'sed -n "s/^FED_SUBSTRATE_ID=//p" /etc/substrate/env | tr -d "\""' 2>/dev/null | head -1; }
log "pulling the previous image ($PREVIOUS_IMAGE) and the candidate ($IMAGE)"
have_or_pull() { eng image inspect "$1" >/dev/null 2>&1 && case "$1" in localhost/*) return 0 ;; esac; eng pull -q "$1" >/dev/null; }
have_or_pull "$PREVIOUS_IMAGE" 2>"$RESULT_DIR/diag/pull-previous.err" || { echo "run-upgrade-acceptance: cannot pull $PREVIOUS_IMAGE" >&2; exit 64; }
have_or_pull "$IMAGE" 2>"$RESULT_DIR/diag/pull-candidate.err" || { echo "run-upgrade-acceptance: cannot pull $IMAGE" >&2; exit 64; }
prev_id="$(image_id "$PREVIOUS_IMAGE")"; cand_id="$(image_id "$IMAGE")"
same_image=false; [ "$prev_id" = "$cand_id" ] && same_image=true
[ "$same_image" = true ] && log "the previous image IS the candidate; this run judges a same-image re-install"
eng tag "$PREVIOUS_IMAGE" "$TAG"
log "installing the previous image as $TAG"
eng run --rm "$PREVIOUS_IMAGE" install 2>"$RESULT_DIR/diag/emit-previous.err" >"$root/install-previous.sh"
( SUBSTRATE_IMAGE="$TAG" SUBSTRATE_CONFIG_PATH="$root/client-config.json" METABOB_CONFIG_PATH="$root/client-config.json" SUBSTRATE_ACCEPTANCE=1 SUBSTRATE_UPDATE_CHANNEL=hold \
    sh "$root/install-previous.sh" --name "$NAME" --prefix "$PREFIX" --dir "$fleet" --engine "$ENGINE" --wait seeded ) >"$RESULT_DIR/diag/install-previous.log" 2>&1
before_rc=$?
if [ "$before_rc" = 0 ]; then set_check before_install pass null
else set_check before_install fail "$(jq -nc --argjson e "$before_rc" '{exit: $e}')"; fi
key=""; fed_before=""
if [ "$before_rc" = 0 ]; then
  key="$(eng exec "$C" substrate-key issue upgrade-acceptance 2>"$RESULT_DIR/diag/key-issue.err" | tail -1 | tr -d '[:space:]')"
  secrets+=("$key")
  fed_before="$(fed_id)"
  v="$( [ -n "$key" ] && validates "$key" )"
  if [ "$v" = true ]; then set_check key_valid_before pass null
  else set_check key_valid_before fail "$(jq -nc --arg v "${v:-}" --argjson k "$([ -n "$key" ] && echo true || echo false)" '{issued: $k, valid: $v}')"; fi
fi
after_rc=99
if [ -n "$key" ]; then
  eng tag "$IMAGE" "$TAG"
  log "upgrading: the tag now names the candidate; re-running its installer inside the fleet directory"
  eng run --rm "$IMAGE" install 2>"$RESULT_DIR/diag/emit-candidate.err" >"$root/install-candidate.sh"
  ( cd "$fleet" && SUBSTRATE_CONFIG_PATH="$root/client-config.json" METABOB_CONFIG_PATH="$root/client-config.json" sh "$root/install-candidate.sh" --engine "$ENGINE" --wait seeded ) \
    >"$RESULT_DIR/diag/install-candidate.log" 2>&1
  after_rc=$?
  if [ "$after_rc" = 0 ]; then set_check upgrade_install pass null
  else set_check upgrade_install fail "$(jq -nc --argjson e "$after_rc" '{exit: $e}')"; fi
  [ -e "$fleet/substrate" ] && set_check upgrade_install fail '{"note":"the re-run created ./substrate inside the fleet directory instead of updating it"}'
fi
if [ "$after_rc" = 0 ]; then
  running="$(eng container inspect -f '{{.Image}}' "$C" 2>/dev/null | sed 's/^sha256://')"
  if [ "$running" = "$cand_id" ]; then set_check image_moved pass "$(jq -nc --argjson s "$same_image" '{same_image: $s}')"
  else set_check image_moved fail "$(jq -nc --arg r "${running:0:12}" --arg c "${cand_id:0:12}" --arg p "${prev_id:0:12}" '{running: $r, candidate: $c, previous: $p}')"; fi
  v="$(validates "$key")"
  if [ "$v" = true ]; then set_check key_valid_after pass null
  else set_check key_valid_after fail "$(jq -nc --arg v "${v:-}" '{valid: $v, note: "a key issued before the upgrade no longer validates: the effective signing secret changed"}')"; fi
  if eng exec "$C" substrate-status --wait seeded --timeout 300 >"$RESULT_DIR/diag/status-seeded.txt" 2>&1; then set_check fleet_seeded pass null
  else set_check fleet_seeded fail null; fi
  ch_after="$(eng exec "$C" substrate-status --level live --json 2>/dev/null | jq -r '.update_channel.channel // empty')"
  if [ "$ch_after" = hold ]; then set_check channel_kept pass null
  else set_check channel_kept fail "$(jq -nc --arg c "${ch_after:-}" '{channel_after: $c, expected: "hold"}')"; fi
  fed_after="$(fed_id)"
  if [ -n "$fed_before" ] && [ "$fed_after" = "$fed_before" ]; then set_check identity_kept pass null
  else set_check identity_kept fail "$(jq -nc --arg b "$fed_before" --arg a "$fed_after" '{before: $b, after: $a}')"; fi
fi
eng exec "$C" substrate-status --quick >"$RESULT_DIR/diag/status.txt" 2>&1 || true
eng logs "$C" 2>&1 | grep -F '[gen-env]' | tail -60 >"$RESULT_DIR/diag/gen-env.log" || true
eng exec "$C" sh -c 'journalctl -u identity-vessel --no-pager -n 80' >"$RESULT_DIR/diag/identity.log" 2>&1 || true
for f in "$RESULT_DIR"/diag/*; do [ -f "$f" ] && { t="$(cat "$f")"; redact "$t" >"$f"; }; done
if [ "${UPGRADE_KEEP:-0}" != 1 ] && [ -f "$fleet/docker-compose.yml" ]; then ( cd "$fleet" && eng compose down -v -t 60 ) >/dev/null 2>&1 || true; eng image rm "$TAG" >/dev/null 2>&1 || true; fi
failed="$(jq -r '[to_entries[] | select(.value.result == "fail") | .key] | join(",")' <<<"$checks")"
verdict=pass; [ -n "$failed" ] && verdict=fail
[ "$before_rc" = 0 ] || verdict=fail
jq -n --arg v "$verdict" --arg e "$ENGINE" --arg i "$IMAGE" --arg p "$PREVIOUS_IMAGE" --arg f "$failed" --argjson c "$checks" \
  '{kind: "upgrade", verdict: $v, engine: $e, image: $i, previous_image: $p, failing: ($f | split(",") | map(select(. != ""))), checks: $c}' >"$RESULT_DIR/result.json"
log "verdict: $verdict${failed:+ (failing: $failed)}"
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && {
  echo "### Upgrade acceptance — $ENGINE: **$verdict**"
  echo "previous \`$PREVIOUS_IMAGE\` → candidate \`$IMAGE\`"
  jq -r 'to_entries[] | "- \(.key): \(.value.result)"' <<<"$checks"
} >>"$GITHUB_STEP_SUMMARY"
[ "$verdict" = pass ]
