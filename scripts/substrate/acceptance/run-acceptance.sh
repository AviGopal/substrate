#!/usr/bin/env bash
apikey_cfg() { [ -n "${1:-}" ] && printf 'header = "Authorization: ApiKey %s"\n' "$1"; return 0; }
status_without_key() {
  curl -sS -m 30 -o /dev/null -w '%{http_code}' -X POST "$1/resolve" -H 'Content-Type: application/json' -d "$2" 2>/dev/null || true
}
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$here/../../.." && pwd)"
ENGINE="${ENGINE:-}"
IMAGE="${IMAGE:-}"
INSTALL_DOC="${INSTALL_DOC:-$repo_root/README.md}"
ACCEPTANCE_CASE="${ACCEPTANCE_CASE:-standalone}"
ACCEPTANCE_PROFILE="${ACCEPTANCE_PROFILE:-$ACCEPTANCE_CASE}"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/provider-of-key.sh"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/glue-verdict.sh"
ACCEPTANCE_PROVIDER_VAR="$(resolve_provider_var "${ACCEPTANCE_PROVIDER_KEY:-}" "${ACCEPTANCE_PROVIDER_VAR:-}")"
INSTALL_IMAGE_REF="${INSTALL_IMAGE_REF:-ghcr.io/avigopal/substrate:dev}"
ACCEPTANCE_CONTAINER="${ACCEPTANCE_CONTAINER:-substrate-live}"
FENCE_TIMEOUT="${FENCE_TIMEOUT:-3600}"
RESULT_DIR="${RESULT_DIR:-$PWD/acceptance-result}"
ACCEPTANCE_RUN_URL="${ACCEPTANCE_RUN_URL:-}"
case "$ENGINE" in
  docker|podman) ;;
  *) echo "run-acceptance: ENGINE must be docker or podman (got '${ENGINE}')" >&2; exit 64 ;;
esac
[ -n "$IMAGE" ] || { echo "run-acceptance: IMAGE is required" >&2; exit 64; }
[ -r "$INSTALL_DOC" ] || { echo "run-acceptance: install page not readable: $INSTALL_DOC" >&2; exit 64; }
case "$ACCEPTANCE_PROVIDER_VAR" in
  *[!A-Za-z0-9_]*|"") echo "run-acceptance: ACCEPTANCE_PROVIDER_VAR is not a variable name" >&2; exit 64 ;;
esac
for tool in jq curl awk timeout; do command -v "$tool" >/dev/null 2>&1 || { echo "run-acceptance: $tool is required on the runner" >&2; exit 64; }; done
mode="report-only"
[ -n "${ACCEPTANCE_PROVIDER_KEY:-}" ] && mode="gating"
mkdir -p "$RESULT_DIR"
RESULT_DIR="$(cd "$RESULT_DIR" && pwd)"
started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
root="$(mktemp -d "${RUNNER_TEMP:-/tmp}/install-acceptance.XXXXXX")"
home_dir="$root/home"; work_dir="$root/work"; bin_dir="$root/bin"; state_dir="$root/state"
mkdir -p "$home_dir" "$work_dir" "$bin_dir" "$state_dir" "$RESULT_DIR/diag"
log() { printf '[acceptance %s %s] %s\n' "$ENGINE" "$(date -u +%H:%M:%S)" "$*" >&2; }
if [ "$ENGINE" = "podman" ]; then
  pc="${PODMAN_COMPOSE:-$(command -v podman-compose || true)}"
  pm="$(command -v podman || true)"
  if [ -z "$pm" ] || [ -z "$pc" ]; then echo "run-acceptance: the podman leg needs podman and podman-compose on PATH" >&2; exit 64; fi
  cat > "$bin_dir/docker" <<EOF
#!/usr/bin/env bash
# Acceptance shim: the install page's \`docker\` is Podman on this leg.
if [ "\${1:-}" = "compose" ]; then shift; exec "$pc" "\$@"; fi
exec "$pm" "\$@"
EOF
  chmod +x "$bin_dir/docker"
fi
fence_env=(
  "HOME=$home_dir"
  "PATH=$bin_dir:$PATH"
  "USER=${USER:-$(id -un)}"
  "LOGNAME=${LOGNAME:-$(id -un)}"
  "LANG=C.UTF-8"
  "TERM=dumb"
  "SUBSTRATE_IMAGE=$IMAGE"
  "SUBSTRATE_ACCEPTANCE=1"
  "SUBSTRATE_UPDATE_CHANNEL=hold"
)
[ -n "${XDG_RUNTIME_DIR:-}" ] && fence_env+=("XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR")
[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && fence_env+=("DBUS_SESSION_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS")
[ -n "${ACCEPTANCE_PROVIDER_KEY:-}" ] && fence_env+=("$ACCEPTANCE_PROVIDER_VAR=$ACCEPTANCE_PROVIDER_KEY") && log "provider key exported as $ACCEPTANCE_PROVIDER_VAR"
case "$ACCEPTANCE_CASE" in
  hub) [ -n "${ACCEPTANCE_PUBLIC_IP:-}" ] || { echo "run-acceptance: the hub case needs ACCEPTANCE_PUBLIC_IP" >&2; exit 64; } ;;
  spoke)
    if [ -z "${ACCEPTANCE_DISCOVERY_ENDPOINT:-}" ] || [ -z "${ACCEPTANCE_METABOB_API_KEY:-}" ]; then
      echo "run-acceptance: the spoke case needs ACCEPTANCE_DISCOVERY_ENDPOINT and ACCEPTANCE_METABOB_API_KEY" >&2; exit 64
    fi ;;
esac
[ -n "${ACCEPTANCE_PUBLIC_IP:-}" ] && fence_env+=("PUBLIC_IP=$ACCEPTANCE_PUBLIC_IP")
[ -n "${ACCEPTANCE_DISCOVERY_ENDPOINT:-}" ] && fence_env+=("DISCOVERY_ENDPOINT=$ACCEPTANCE_DISCOVERY_ENDPOINT")
[ -n "${ACCEPTANCE_METABOB_API_KEY:-}" ] && fence_env+=("METABOB_API_KEY=$ACCEPTANCE_METABOB_API_KEY")
eng() { env -i "${fence_env[@]}" "$ENGINE" "$@"; }
checks='{}'
set_check() {
  local detail="${3:-}"
  [ -n "$detail" ] || detail='{}'
  checks="$(jq -c --arg n "$1" --arg r "$2" --argjson d "$detail" '.[$n] = ({result: $r} + $d)' <<<"$checks")"
}
glue_rc=0
GLUE_TESTS_BUN="${COCKPIT_BUN_DIR:+$COCKPIT_BUN_DIR/bun}" bash "$repo_root/validation/scripts/run-glue-tests.sh" --log-dir "$RESULT_DIR/diag/glue-tests" >"$RESULT_DIR/diag/glue-tests.txt" 2>&1 || glue_rc=$?
glue_v="$(glue_verdict "$RESULT_DIR/diag/glue-tests.txt" "$glue_rc" "$mode")"
glue_r="$(jq -r .result <<<"$glue_v")"
set_check glue_tests "$glue_r" "$(jq -c 'del(.result) + {log: "diag/glue-tests.txt"}' <<<"$glue_v")"
log "glue tests: $glue_r ($(tail -n 1 "$RESULT_DIR/diag/glue-tests.txt" 2>/dev/null))"
warm=()
eng version >"$RESULT_DIR/diag/engine-version.txt" 2>&1 || warm+=("engine does not answer '$ENGINE version' in the fence environment")
eng compose version >"$RESULT_DIR/diag/compose-version.txt" 2>&1 || env -i "${fence_env[@]}" docker compose version >"$RESULT_DIR/diag/compose-version.txt" 2>&1 \
  || warm+=("no compose implementation answers 'docker compose version'")
[ -e "$home_dir/.metabob" ] && warm+=("client config exists before install")
for ref in "$IMAGE" "$INSTALL_IMAGE_REF"; do eng image inspect "$ref" >/dev/null 2>&1 && warm+=("image already present locally: $ref"); done
eng container inspect "$ACCEPTANCE_CONTAINER" >/dev/null 2>&1 && warm+=("container already exists: $ACCEPTANCE_CONTAINER")
for v in "${ACCEPTANCE_CONTAINER%-live}-workspace" "${ACCEPTANCE_CONTAINER%-live}-surreal"; do eng volume inspect "$v" >/dev/null 2>&1 && warm+=("volume already exists: $v"); done
for port in ${ACCEPTANCE_PORTS:-18080 18090 18100 18101 18260 18270 18310 18333}; do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && warm+=("port $port already answers on this host"); done
env -i "${fence_env[@]}" bash --noprofile --norc -c 'command -v bun' >/dev/null 2>&1 && warm+=("a build toolchain is on the fence PATH: bun")
for cred in "$home_dir/.docker/config.json" "$home_dir/.config/containers/auth.json" "${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/containers/auth.json}" /root/.docker/config.json; do
  [ -n "$cred" ] && [ -r "$cred" ] && [ -s "$cred" ] && warm+=("a registry credential cache is visible to the fences: $cred")
done
if [ "${#warm[@]}" -gt 0 ]; then
  set_check cold fail "$(printf '%s\n' "${warm[@]}" | jq -R . | jq -sc '{problems: .}')"
else set_check cold pass; fi
fence_dir="$RESULT_DIR/fences"
extract_rc=0
"$here/extract-install-fences.sh" --case "$ACCEPTANCE_CASE" --out "$fence_dir" "$INSTALL_DOC" >"$RESULT_DIR/fences.index" 2>"$RESULT_DIR/diag/extract.err" || extract_rc=$?
fence_total=0
[ -s "$fence_dir/index.tsv" ] && fence_total="$(wc -l <"$fence_dir/index.tsv" | tr -d ' ')"
substitutions=0; placeholder_substitutions=0
US=$'\x1f'
sub_from=""; sub_to=""
add_sub() { sub_from="${sub_from}${1}${US}"; sub_to="${sub_to}${2}${US}"; }
if [ -n "${ACCEPTANCE_PROVIDER_KEY:-}" ]; then
  add_sub 'ANTHROPIC_API_KEY=sk-ant-…' "${ACCEPTANCE_PROVIDER_VAR}=${ACCEPTANCE_PROVIDER_KEY}"
else add_sub 'ANTHROPIC_API_KEY=sk-ant-… ' ''; fi
[ -n "${ACCEPTANCE_DISCOVERY_ENDPOINT:-}" ] && add_sub 'http://<hub-host>:18100' "$ACCEPTANCE_DISCOVERY_ENDPOINT"
[ -n "${ACCEPTANCE_METABOB_API_KEY:-}" ] && add_sub '<key issued by the hub>' "$ACCEPTANCE_METABOB_API_KEY"
join_token=""
if [ -n "${ACCEPTANCE_DISCOVERY_ENDPOINT:-}" ] && [ -n "${ACCEPTANCE_METABOB_API_KEY:-}" ]; then
  join_token="sj1.$(printf '%s\n%s' "$ACCEPTANCE_DISCOVERY_ENDPOINT" "$ACCEPTANCE_METABOB_API_KEY" | base64 -w0 | tr '+/' '-_' | tr -d '=')"
  add_sub '<join token from the hub>' "$join_token"
fi
[ -n "${ACCEPTANCE_PUBLIC_IP:-}" ] && add_sub '<address spokes reach>' "$ACCEPTANCE_PUBLIC_IP"
redact() {
  local t="$1" v
  for v in "${ACCEPTANCE_PROVIDER_KEY:-}" "${ACCEPTANCE_METABOB_API_KEY:-}" "${join_token:-}"; do [ -n "$v" ] && t="${t//"$v"/<redacted>}"; done
  printf '%s' "$t"
}
mask_key_shapes() { sed -E 's/\bmb[-_][A-Za-z0-9_-]{32,}/<redacted>/g; s/\bsk-ant-[A-Za-z0-9_-]{20,}/<redacted>/g; s/sessions:[0-9a-fA-F-]{36}:/<redacted>/g; s/c2Vzc2lvbnM[6][A-Za-z0-9+\/=_-]*/<redacted>/g'; }
fence_rc=0; fence_failed_index=""; fence_failed_line=""; fence_failed_cmd=""; fences_ran=0
if [ "$extract_rc" -ne 0 ]; then
  set_check extraction fail "$(jq -nc --arg e "$(cat "$RESULT_DIR/diag/extract.err")" --argjson rc "$extract_rc" '{exit: $rc, detail: $e}')"
elif [ "${#warm[@]}" -gt 0 ]; then
  set_check extraction pass "$(jq -nc --argjson n "$fence_total" '{blocks: $n}')"
  log "host is not cold; the install blocks are not run (a warm host masks the failures this run exists to find)"
else
  set_check extraction pass "$(jq -nc --argjson n "$fence_total" '{blocks: $n}')"
  run_dir="$root/run"; mkdir -p "$run_dir"
  driver="$run_dir/driver.sh"
  {
    echo 'set -eE -o pipefail'
    echo "trap '[ -e \"$state_dir/err\" ] || printf \"%s\\t%s\\t%s\\n\" \"\$__acceptance_block\" \"\$LINENO\" \"\$BASH_COMMAND\" >\"$state_dir/err\"' ERR"
  } >"$driver"
  while IFS=$'\t' read -r n line _cases path; do
    run_copy="$run_dir/$(basename "$path")"
    SUB_FROM="${INSTALL_IMAGE_REF}${US}${sub_from}" SUB_TO="${IMAGE}${US}${sub_to}" awk '
      BEGIN { n = split(ENVIRON["SUB_FROM"], F, "\037"); split(ENVIRON["SUB_TO"], T, "\037") }
      { line = $0
        for (k = 1; k <= n; k++) {
          if (F[k] == "") continue
          out = ""; s = line
          while ((i = index(s, F[k])) > 0) { out = out substr(s, 1, i - 1) T[k]; s = substr(s, i + length(F[k])); hits[k == 1 ? 1 : 2]++ }
          line = out s
        }
        print line }
      END { printf "%d %d\n", hits[1] + 0, hits[2] + 0 > "/dev/stderr" }' "$path" >"$run_copy" 2>"$run_dir/hits"
    read -r h_img h_ph <"$run_dir/hits"
    substitutions=$((substitutions + h_img)); placeholder_substitutions=$((placeholder_substitutions + h_ph))
    {
      echo "__acceptance_block=$n"
      echo "printf '%s\\t%s\\n' $n $line >\"$state_dir/current\""
      echo "echo \"::group::install block $n (${INSTALL_DOC##*/}:$line)\" >&2"
      echo "source \"$run_copy\""
      echo "echo '::endgroup::' >&2"
      echo "printf '%s\\n' $n >>\"$state_dir/completed\""
    } >>"$driver"
  done <"$fence_dir/index.tsv"
  log "running $fence_total install block(s) from ${INSTALL_DOC##*/} (case $ACCEPTANCE_CASE, $substitutions image reference(s) pinned to the digest, $placeholder_substitutions placeholder(s) filled)"
  (
    cd "$work_dir" &&
    env -i "${fence_env[@]}" timeout --kill-after=60 "$FENCE_TIMEOUT" bash --noprofile --norc "$driver" </dev/null
  ) 2>&1 | while IFS= read -r l; do redact "$l"; printf '\n'; done | tee "$RESULT_DIR/fences.log"
  fence_rc="${PIPESTATUS[0]}"
  [ -s "$state_dir/completed" ] && fences_ran="$(wc -l <"$state_dir/completed" | tr -d ' ')"
  if [ "$fence_rc" -ne 0 ]; then
    if [ -s "$state_dir/err" ]; then
      IFS=$'\t' read -r fence_failed_index fence_failed_line fence_failed_cmd <"$state_dir/err"
    elif [ -s "$state_dir/current" ]; then
      IFS=$'\t' read -r fence_failed_index _ <"$state_dir/current"
    fi
    [ "$fence_rc" -eq 124 ] && fence_failed_cmd="timed out after ${FENCE_TIMEOUT}s: ${fence_failed_cmd}"
    fence_failed_cmd="$(redact "$fence_failed_cmd")"
  fi
fi
fence_json='null'
if [ -n "$fence_failed_index" ]; then
  f_path="$(awk -F'\t' -v n="$fence_failed_index" '$1 == n {print $4}' "$fence_dir/index.tsv")"
  f_doc_line="$(awk -F'\t' -v n="$fence_failed_index" '$1 == n {print $2}' "$fence_dir/index.tsv")"
  fence_json="$(jq -nc \
    --argjson i "$fence_failed_index" \
    --arg doc_line "$f_doc_line" \
    --arg block_line "$fence_failed_line" \
    --arg cmd "$fence_failed_cmd" \
    --rawfile text "$f_path" \
    --argjson rc "$fence_rc" \
    '{index: $i, doc_line: ($doc_line | tonumber? // null), block_line: ($block_line | tonumber? // null), command: $cmd, exit: $rc, text: $text}')"
fi
cov_rc=0; cov_dir="$RESULT_DIR/coverage-clone"
if ! eng image inspect "$IMAGE" >/dev/null 2>&1; then
  cov_rc=2; echo "FAIL - the image under test is not present after the install blocks ($IMAGE)" >"$RESULT_DIR/diag/coverage-map.txt"
elif ! { rm -rf "$cov_dir" && git clone -q "$repo_root" "$cov_dir" && git -C "$cov_dir" checkout -q --detach "$(git -C "$repo_root" rev-parse HEAD)"; } >"$RESULT_DIR/diag/coverage-map.txt" 2>&1; then
  cov_rc=2; echo "FAIL - could not clone this commit for the replay" >>"$RESULT_DIR/diag/coverage-map.txt"
else
  eng run --rm --network none --entrypoint bash -v "$cov_dir:$cov_dir" -w "$cov_dir" -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e 'GIT_CONFIG_VALUE_0=*' "$IMAGE" \
    -c 'o=$(stat -c %u:%g .); bash validation/scripts/image-coverage-map.check.sh; rc=$?; chown -R "$o" .; exit $rc' >"$RESULT_DIR/diag/coverage-map.txt" 2>&1 || cov_rc=$?
fi
rm -rf "$cov_dir" 2>/dev/null || true
cov_r=fail; [ "$cov_rc" -eq 0 ] && cov_r=pass
set_check coverage_map "$cov_r" "$(jq -nc --argjson rc "$cov_rc" \
  --argjson f "$(sed -n 's/^FAIL - //p' "$RESULT_DIR/diag/coverage-map.txt" | jq -R . | jq -sc .)" \
  '{exit: $rc, failed: $f, log: "diag/coverage-map.txt"}')"
log "coverage map: $cov_r ($(tail -n 1 "$RESULT_DIR/diag/coverage-map.txt" 2>/dev/null))"
have_container=0
eng container inspect -f '{"status":"{{.State.Status}}","image":"{{.Image}}","restarts":{{.RestartCount}}}' "$ACCEPTANCE_CONTAINER" >"$RESULT_DIR/diag/container-inspect.json" 2>/dev/null && have_container=1
registry_manifest() {
  local ref="$1" accept="$2" name reg repo tag host url hdr body auth realm service scope token
  name="${ref%%@*}"; tag="latest"
  [ "$name" != "$ref" ] && tag="${ref#*@}"
  if [[ "${name##*/}" == *:* ]]; then [ "$name" = "$ref" ] && tag="${name##*:}"; name="${name%:*}"; fi
  reg="${name%%/*}"; repo="${name#*/}"
  if [ "$reg" = "$name" ] || { [[ "$reg" != *.* ]] && [[ "$reg" != *:* ]] && [ "$reg" != localhost ]; }; then reg="docker.io"; repo="$name"; [[ "$repo" == */* ]] || repo="library/$repo"; fi
  host="$reg"; [ "$reg" = "docker.io" ] && host="registry-1.docker.io"
  url="https://$host/v2/$repo/manifests/$tag"
  hdr="$root/manifest.hdr"; body="$root/manifest.$RANDOM.json"
  curl -sS -m 30 -D "$hdr" -o "$body" -H "Accept: $accept" "$url" || return 1
  if grep -qiE '^HTTP/[0-9.]+ 401' "$hdr"; then
    auth="$(grep -i '^www-authenticate:' "$hdr" | tail -1 | tr -d '\r')"
    realm="$(sed -n 's/.*realm="\([^"]*\)".*/\1/p' <<<"$auth")"
    service="$(sed -n 's/.*service="\([^"]*\)".*/\1/p' <<<"$auth")"
    scope="$(sed -n 's/.*scope="\([^"]*\)".*/\1/p' <<<"$auth")"
    [ -n "$scope" ] || scope="repository:$repo:pull"
    token="$(curl -sS -m 30 -G "$realm" --data-urlencode "service=$service" --data-urlencode "scope=$scope" | jq -r '.token // .access_token // empty')"
    [ -n "$token" ] || return 1
    curl -sS -m 30 -D "$hdr" -o "$body" -H "Accept: $accept" -H "Authorization: Bearer $token" "$url" || return 1
    printf '%s' "$token" >"$root/manifest.token"
  fi
  grep -qiE '^HTTP/[0-9.]+ 200' "$hdr" || return 1
  printf '%s\t%s\n' "$(grep -i '^content-type:' "$hdr" | tail -1 | cut -d: -f2- | tr -d ' \r')" "$body"
}
accept_all='application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json'
docker_list='application/vnd.docker.distribution.manifest.list.v2+json'
docker_manifest='application/vnd.docker.distribution.manifest.v2+json'
if top="$(registry_manifest "$IMAGE" "$accept_all")"; then
  top_type="${top%%$'\t'*}"; top_body="${top#*$'\t'}"
  child_type="$(jq -r '[.manifests[]? | select(.platform.os == "linux" and .platform.architecture == "amd64")][0].mediaType // empty' "$top_body")"
  attest="$(jq -r '[.manifests[]? | select(.annotations["vnd.docker.reference.type"] == "attestation-manifest")] | length' "$top_body")"
  fmt=fail
  if [ "$top_type" = "$docker_manifest" ]; then fmt=pass
  elif [ "$top_type" = "$docker_list" ] && [ "$child_type" = "$docker_manifest" ]; then fmt=pass
  fi
  set_check image_format "$fmt" "$(jq -nc --arg t "$top_type" --arg c "$child_type" --argjson a "${attest:-0}" \
    '{media_type: $t, platform_media_type: (if $c == "" then null else $c end), attestation_manifests: $a,
      why: "Podman drops HEALTHCHECK from OCI-format images; Docker-format manifests keep it"}')"
else
  set_check image_format unknown '{"detail":"the registry manifest could not be read anonymously"}'
fi
# 5b. Healthcheck on the launched container (the effective one, per engine).
if [ "$have_container" -eq 1 ]; then
  hc="$(eng container inspect --format '{{json .Config.Healthcheck}}' "$ACCEPTANCE_CONTAINER" 2>/dev/null || echo null)"
  if jq -e 'type == "object" and ((.Test // []) | length > 0) and ((.Test // [])[0] != "NONE")' <<<"$hc" >/dev/null 2>&1; then
    set_check healthcheck pass "$(jq -c '{test: .Test}' <<<"$hc")"
  else
    set_check healthcheck fail "$(jq -nc --arg h "$hc" '{detail: ("container has no healthcheck: " + $h)}')"
  fi
else
  set_check healthcheck unknown '{"detail":"no container to inspect"}'
fi
# 5c. Revision label and file.
labels="$(eng image inspect --format '{{json .Config.Labels}}' "$IMAGE" 2>/dev/null || echo null)"
label_rev="$(jq -r '(. // {})["org.opencontainers.image.revision"] // empty' <<<"$labels" 2>/dev/null)"
# The Dockerfile's default when no revision was passed is a placeholder, not a revision.
[ "$label_rev" = "unknown" ] && label_rev=""
file_rev=""
[ "$have_container" -eq 1 ] && file_rev="$(eng exec "$ACCEPTANCE_CONTAINER" cat /etc/substrate/image-revision 2>/dev/null | tr -d '[:space:]')"
if [ -n "$label_rev" ] && [ "$label_rev" = "$file_rev" ]; then
  set_check revision pass "$(jq -nc --arg r "$label_rev" '{revision: $r}')"
elif [ -n "$label_rev" ] || [ -n "$file_rev" ] || [ "$labels" != "null" ]; then
  set_check revision fail "$(jq -nc --arg l "$label_rev" --arg f "$file_rev" '{label: $l, file: $f, detail: "org.opencontainers.image.revision and /etc/substrate/image-revision must both be present and agree"}')"
else set_check revision unknown '{"detail":"image not present to inspect"}'; fi
contained_runner_judged=0
CR_MODULE=/vessels/development-vessel/src/resolvers/falsify-authored-test.ts
if [ "$have_container" -eq 1 ]; then
  if eng exec "$ACCEPTANCE_CONTAINER" test -f "$CR_MODULE" 2>/dev/null; then
    contained_runner_judged=1
    cr_rc=0
    timeout 600 env -i "${fence_env[@]}" "$ENGINE" exec "$ACCEPTANCE_CONTAINER" sh -c 'PATH=/root/.bun/bin:/usr/local/bin:/usr/bin:/bin; cd /vessels/development-vessel && exec bun -e "$1"' sh \
      "const m = await import(\"$CR_MODULE\"); const r = await m.containmentSelfCheck(); console.log(JSON.stringify(r)); process.exit(r.ok ? 0 : (r.skipped ? 2 : 1));" \
      >"$RESULT_DIR/diag/contained-runner.txt" 2>&1 || cr_rc=$?
    cr_json="$(grep -a '^{"ok":' "$RESULT_DIR/diag/contained-runner.txt" | tail -n 1)"
    jq -e . >/dev/null 2>&1 <<<"$cr_json" || cr_json='null'
    cr_r=fail; [ "$cr_rc" -eq 0 ] && [ "$(jq -r '.ok // false' <<<"$cr_json")" = true ] && cr_r=pass
    set_check contained_runner "$cr_r" "$(jq -nc --argjson rc "$cr_rc" --argjson r "$cr_json" \
      '{exit: $rc, skipped: ($r.skipped // null), checks: (($r.checks // []) | map({name, ok})), log: "diag/contained-runner.txt"}')"
  else set_check contained_runner unknown "$(jq -nc --arg m "$CR_MODULE" '{detail: ("not judged: the image has no " + $m)}')"; fi
else set_check contained_runner unknown '{"detail":"no container to inspect"}'; fi
secret_mask_judged=0
if [ "$have_container" -eq 1 ]; then
  if eng exec "$ACCEPTANCE_CONTAINER" test -x /usr/local/bin/secret-mask-probe 2>/dev/null; then
    secret_mask_judged=1
    sm_st=0; sm_ck=0
    timeout 300 env -i "${fence_env[@]}" "$ENGINE" exec "$ACCEPTANCE_CONTAINER" secret-mask-probe selftest --renderer /usr/local/bin/render-secret-scope >"$RESULT_DIR/diag/secret-mask-selftest.txt" 2>&1 || sm_st=$?
    timeout 300 env -i "${fence_env[@]}" "$ENGINE" exec "$ACCEPTANCE_CONTAINER" secret-mask-probe check >"$RESULT_DIR/diag/secret-mask-check.txt" 2>&1 || sm_ck=$?
    sm_r=fail; [ "$sm_st" -eq 0 ] && { [ "$sm_ck" -eq 0 ] || [ "$sm_ck" -eq 3 ]; } && sm_r=pass
    set_check secret_mask "$sm_r" "$(jq -nc --argjson s "$sm_st" --argjson c "$sm_ck" \
      --arg f "$(grep -hE '^(VISIBLE |UNMASKED|FAIL|BLIND)' "$RESULT_DIR/diag/secret-mask-selftest.txt" "$RESULT_DIR/diag/secret-mask-check.txt" | head -n 20)" \
      '{selftest_exit: $s, check_exit: $c, findings: ($f | split("\n") | map(select(length > 0))), log: ["diag/secret-mask-selftest.txt", "diag/secret-mask-check.txt"]}')"
    sm_o=pass; [ "$sm_ck" -eq 3 ] && sm_o=fail; { [ "$sm_ck" -eq 1 ] || [ "$sm_ck" -eq 2 ]; } && sm_o=unknown
    set_check secret_mask_other "$sm_o" "$(jq -nc --arg f "$(grep -hE '^VISIBLE-OTHER' "$RESULT_DIR/diag/secret-mask-check.txt" | head -n 20)" \
      '{judged: false, findings: ($f | split("\n") | map(select(length > 0))), log: "diag/secret-mask-check.txt"}')"
  else set_check secret_mask unknown '{"detail":"not judged: the image has no /usr/local/bin/secret-mask-probe"}'; fi
else set_check secret_mask unknown '{"detail":"no container to inspect"}'; fi
to_seconds() {
  awk '{
    if ($0 ~ /infinity/) { print "inf"; exit }
    t = 0; s = $0
    while (match(s, /[0-9.]+[a-z]*/)) {
      tok = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
      num = tok; sub(/[a-z]+$/, "", num); unit = tok; sub(/^[0-9.]+/, "", unit)
      if (unit == "" || unit == "s" || unit == "sec") t += num
      else if (unit == "ms" || unit == "msec") t += num / 1000
      else if (unit == "us" || unit == "usec") t += num / 1000000
      else if (unit == "min" || unit == "m") t += num * 60
      else if (unit == "h" || unit == "hr") t += num * 3600
      else if (unit == "d") t += num * 86400
    }
    printf "%d\n", (t == int(t)) ? t : int(t) + 1
  }' <<<"$1"
}
fleet_dir="$work_dir"
if [ ! -f "$fleet_dir/docker-compose.yml" ]; then m="$(find "$work_dir" -maxdepth 2 -name docker-compose.yml -print 2>/dev/null | head -1)"; [ -n "$m" ] && fleet_dir="$(dirname "$m")"; fi
if [ "$have_container" -eq 1 ]; then
  stop_raw="$(eng container inspect --format '{{.Config.StopTimeout}}' "$ACCEPTANCE_CONTAINER" 2>/dev/null || true)"
  case "$stop_raw" in ''|'<nil>'|'<no value>') stop_s=10 ;; *) stop_s="$stop_raw" ;; esac
  stop_via="container"
  if [ "$ENGINE" = "podman" ]; then
    grace_raw="$(cd "$fleet_dir" && env -i "${fence_env[@]}" docker compose config 2>/dev/null \
      | awk '/^[[:space:]]*stop_grace_period:/ { v = $2; gsub(/["\047]/, "", v); print v; exit }')"
    if [ -n "$grace_raw" ]; then
      grace_s="$(to_seconds "$grace_raw")"
      if [[ "$grace_s" =~ ^[0-9]+$ ]] && { ! [[ "$stop_s" =~ ^[0-9]+$ ]] || [ "$grace_s" -gt "$stop_s" ]; }; then
        stop_s="$grace_s"; stop_via="compose_stop"
      fi
    fi
  fi
  units_env="$(eng exec "$ACCEPTANCE_CONTAINER" bash -c \
    'systemctl show --property=Id --property=Environment $(systemctl list-units --type=service --all --no-legend --plain | awk "{print \$1}")' 2>/dev/null || true)"
  drain_ms="$(grep -oE '[A-Z0-9_]*DRAIN_MS=[0-9]+' <<<"$units_env" | cut -d= -f2 | sort -n | tail -1)"
  flush_raw="$(eng exec "$ACCEPTANCE_CONTAINER" systemctl show --property=TimeoutStopUSec --value surrealdb.service 2>/dev/null || true)"
  flush_s=""; [ -n "$flush_raw" ] && flush_s="$(to_seconds "$flush_raw")"
  if [ -n "$drain_ms" ] && [ -n "$flush_s" ] && [ "$flush_s" != "inf" ] && [[ "$stop_s" =~ ^[0-9]+$ ]]; then
    budget_s=$(( (drain_ms + 999) / 1000 + flush_s ))
    r=fail; [ "$stop_s" -ge "$budget_s" ] && r=pass
    set_check stop_timeout "$r" "$(jq -nc --argjson s "$stop_s" --argjson b "$budget_s" --argjson d "$(( (drain_ms + 999) / 1000 ))" --argjson f "$flush_s" \
      --arg via "$stop_via" --arg c "$stop_raw" \
      '{stop_timeout_s: $s, budget_s: $b, longest_drain_s: $d, datastore_flush_s: $f, via: $via, container_stop_timeout: $c}')"
  else
    set_check stop_timeout unknown "$(jq -nc --arg s "$stop_raw" --arg d "$drain_ms" --arg f "$flush_raw" \
      '{stop_timeout: $s, longest_drain_ms: $d, datastore_timeout: $f, detail: "drain budget not computable from the running units"}')"
  fi
else
  set_check stop_timeout unknown '{"detail":"no container to inspect"}'
fi
# 4. The connection the page handed the client.
cfg="$home_dir/.metabob/config.json"
endpoint=""; api_key=""
if [ -s "$cfg" ]; then
  endpoint="$(jq -r '.metabob.endpoint // empty' "$cfg" 2>/dev/null)"
  api_key="$(jq -r '.metabob.apiKey // empty' "$cfg" 2>/dev/null)"
fi
local_endpoint=0
[[ "$endpoint" =~ ^https?://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?(/.*)?$ ]] && local_endpoint=1
if [ -z "$endpoint" ] || [ -z "$api_key" ]; then
  set_check client_config fail "$(jq -nc --arg p 'HOME/.metabob/config.json' --argjson e "$([ -s "$cfg" ] && echo true || echo false)" \
    '{path: $p, exists: $e, detail: "the install page left no client config with metabob.endpoint and metabob.apiKey"}')"
elif [ "$local_endpoint" -ne 1 ]; then
  set_check client_config fail "$(jq -nc --arg e "$endpoint" '{endpoint: $e, detail: "the client config does not point at this host; the cockpit would talk to another substrate"}')"
else
  set_check client_config pass "$(jq -nc --arg e "$endpoint" '{endpoint: $e}')"
fi
if [ "$(jq -r '.client_config.result' <<<"$checks")" = "pass" ]; then
  # An authenticated read with the key the page handed out, at the endpoint it handed out: the fleet's
  disc="${endpoint%/}"
  read_body='{"pointer":{"type":"vesselRegistry"}}'
  code="$(curl -sS -m 30 -K <(apikey_cfg "$api_key") -X POST "$disc/resolve" -H 'Content-Type: application/json' -d "$read_body" \
    -o "$RESULT_DIR/diag/discovery-read.body" -w '%{http_code}' 2>"$RESULT_DIR/diag/discovery-read.err" || true)"
  bare="$(status_without_key "$disc" "$read_body")"
  r=fail; [[ "$code" =~ ^2 ]] && [ "$bare" = 401 ] && r=pass
  set_check auth_request "$r" "$(jq -nc --arg d "$disc" --arg c "$code" --arg b "$bare" \
    '{url: ($d + "/resolve"), read: "vesselRegistry", http_status: $c, http_status_without_key: $b}')"
  if command -v npx >/dev/null 2>&1; then
    cdir="$root/cockpit"; mkdir -p "$cdir/cwd"; mkfifo "$cdir/in"
    cockpit_path="$bin_dir:$PATH"; [ -n "${COCKPIT_BUN_DIR:-}" ] && cockpit_path="$COCKPIT_BUN_DIR:$cockpit_path"
    ( cd "$cdir/cwd" && env -i "${fence_env[@]}" "PATH=$cockpit_path" METABOB_TOOLS=all timeout 300 npx -y --package=metabob-mcp-server@npm:@metabob/mcp@0.4.1 metabob-mcp <"$cdir/in" >"$cdir/out" 2>"$RESULT_DIR/diag/cockpit.err" ) &
    cpid=$!
    exec 7>"$cdir/in"
    wait_for_id() {
      local i
      for ((i = 0; i < $2; i++)); do
        jq -e --argjson id "$1" 'select(.id == $id)' "$cdir/out" >/dev/null 2>&1 && return 0
        kill -0 "$cpid" 2>/dev/null || return 1
        sleep 1
      done
      return 1
    }
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"install-acceptance","version":"1"}}}' >&7
    answer=""
    if wait_for_id 1 240; then
      printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}' >&7
      printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"registry_query","arguments":{"mode":"shapes"}}}' >&7
      wait_for_id 2 120 && answer="$(jq -r 'select(.id == 2) | [.result.content[]?.text // empty] | join("\n")' "$cdir/out" 2>/dev/null)"
    fi
    exec 7>&-
    kill "$cpid" 2>/dev/null; wait "$cpid" 2>/dev/null
    cp "$cdir/out" "$RESULT_DIR/diag/cockpit.out" 2>/dev/null
    shapes="$(sed -n 's/^Advertised shapes (\([0-9][0-9]*\)).*/\1/p' <<<"$answer" | head -1)"
    r=fail; [ -n "$shapes" ] && [ "$shapes" -gt 0 ] && r=pass
    set_check cockpit_query "$r" "$(jq -nc --arg a "$(head -c 400 <<<"$answer")" --arg n "${shapes:-0}" \
      '{tool: "registry_query", shapes: ($n | tonumber), answer: $a}')"
  else set_check cockpit_query fail '{"detail":"npx is not on PATH; the install page requires node/npx for the cockpit"}'; fi
else
  set_check auth_request unknown '{"detail":"no usable client config"}'
  set_check cockpit_query unknown '{"detail":"no usable client config"}'
fi
levels='{"live":"unknown","seeded":"unknown","served":"unknown","usable":"unknown","connected":"unknown"}'
status_note=""
image_revision_reported=""
if [ "$have_container" -eq 1 ]; then
  sleep 5
  st="$(eng exec "$ACCEPTANCE_CONTAINER" substrate-status --json 2>"$RESULT_DIR/diag/status.err")"
  st_json_rc=$?
  if jq -e 'type == "object"' <<<"$st" >/dev/null 2>&1; then
    printf '%s\n' "$st_json_rc" >"$RESULT_DIR/diag/status.exit"
    printf '%s\n' "$st" >"$RESULT_DIR/diag/status.json"
    levels="$(jq -c --argjson base "$levels" '
      (.levels // .) as $l
      | if ($l | type) == "array" then ($l | map({key: (.level // .name), value: (.value // .result // .status)}) | from_entries)
        else ($l | with_entries(.value = (if (.value | type) == "object" then (.value.value // .value.result // .value.status) else .value end)))
        end
      | $base + with_entries(select(.key | IN("live","seeded","served","usable","connected")))
      | with_entries(.value = (if (.value | IN("pass","fail","unknown")) then .value else "unknown" end))' <<<"$st")"
    image_revision_reported="$(jq -r '.image_revision // .image.revision // empty' <<<"$st")"
  else
    eng exec "$ACCEPTANCE_CONTAINER" substrate-status >"$RESULT_DIR/diag/status.txt" 2>&1
    st_rc=$?
    if [ "$st_rc" -eq 126 ] || [ "$st_rc" -eq 127 ] || grep -qiE 'executable file not found|not found in \$PATH|no such file' "$RESULT_DIR/diag/status.txt"; then
      status_note="substrate-status is not in the image"
    else
      for lv in live seeded served usable connected; do
        v="$(grep -oiE "(^|[^a-z])${lv}[^a-z]+(pass|fail|unknown)" "$RESULT_DIR/diag/status.txt" | head -1 | grep -oiE '(pass|fail|unknown)$' | tr '[:upper:]' '[:lower:]')"
        [ -n "$v" ] && levels="$(jq -c --arg k "$lv" --arg v "$v" '.[$k] = $v' <<<"$levels")"
      done
    fi
  fi
  eng exec "$ACCEPTANCE_CONTAINER" substrate-ready --quick >"$RESULT_DIR/diag/substrate-ready.txt" 2>&1
  eng exec "$ACCEPTANCE_CONTAINER" substrate-key whoami >"$RESULT_DIR/diag/whoami.txt" 2>&1
  eng exec "$ACCEPTANCE_CONTAINER" systemctl --failed --no-legend --plain >"$RESULT_DIR/diag/failed-units.txt" 2>&1
  for _u in $(awk '{print $1}' "$RESULT_DIR/diag/failed-units.txt" 2>/dev/null | grep -E '\.(service|timer)$'); do
    eng exec "$ACCEPTANCE_CONTAINER" journalctl -u "$_u" -n 80 --no-pager >"$RESULT_DIR/diag/unit-${_u%.*}.log" 2>&1 || true
  done
  eng logs --tail 300 "$ACCEPTANCE_CONTAINER" >"$RESULT_DIR/diag/container.log" 2>&1
  if [ "$(jq -r '.served // empty' <<<"$levels" 2>/dev/null)" = fail ]; then
    eng exec "$ACCEPTANCE_CONTAINER" systemctl list-jobs --no-pager >"$RESULT_DIR/diag/jobs.txt" 2>&1 || true
    for _u in $({ jq -r '.levels | if type == "array" then .[] else to_entries[] | .value + {level: .key} end
        | select((.level // .name) == "served") | .evidence // empty' "$RESULT_DIR/diag/status.json" 2>/dev/null
        cat "$RESULT_DIR/diag/status.txt" 2>/dev/null; } | grep -oE 'not serving:.*' | head -1 | grep -oE '[A-Za-z0-9@_.-]+\.service'); do
      eng exec "$ACCEPTANCE_CONTAINER" systemctl show -p ActiveState,SubState,Result,NRestarts,ActiveEnterTimestamp,InactiveExitTimestamp "$_u" >"$RESULT_DIR/diag/state-${_u%.*}.txt" 2>&1 || true
      eng exec "$ACCEPTANCE_CONTAINER" journalctl -u "$_u" --no-pager -n 400 2>&1 | while IFS= read -r l; do redact "$l"; printf '\n'; done >"$RESULT_DIR/diag/unit-${_u%.*}.log"
    done
  fi
  if [ "$(jq -r '.usable // empty' <<<"$levels" 2>/dev/null)" = fail ]; then
    for _u in walk-vessel described-shape-vessel; do
      eng exec "$ACCEPTANCE_CONTAINER" journalctl -u "$_u" --no-pager -n 2000 2>&1 | while IFS= read -r l; do redact "$l"; printf '\n'; done >"$RESULT_DIR/diag/$_u.log"
    done
    ask_id="$(jq -r -f "$here/usable-ask-id.jq" "$RESULT_DIR/diag/status.json" 2>/dev/null)"
    if [ -n "$ask_id" ]; then
      eng exec "$ACCEPTANCE_CONTAINER" substrate-status --ask-rows "$ask_id" 2>"$RESULT_DIR/diag/usable-rows.err" \
        | while IFS= read -r l; do redact "$l"; printf '\n'; done | mask_key_shapes >"$RESULT_DIR/diag/usable-rows.jsonl"
      redact "$(cat "$RESULT_DIR/diag/usable-rows.err" 2>/dev/null)" | mask_key_shapes >"$RESULT_DIR/diag/usable-rows.err.m"
      mv "$RESULT_DIR/diag/usable-rows.err.m" "$RESULT_DIR/diag/usable-rows.err"
    else echo "the usable verdict names no graded ask" >"$RESULT_DIR/diag/usable-rows.jsonl"; fi
  fi
  if eng exec "$ACCEPTANCE_CONTAINER" systemctl cat substrate-pull-sync.service >/dev/null 2>&1; then
    if ! eng exec "$ACCEPTANCE_CONTAINER" journalctl -u substrate-pull-sync -n 1 --no-pager -q 2>/dev/null | grep -q .; then
      log "no pull-sync tick has run yet; starting one for diagnostics (bounded to ${PULL_SYNC_DIAG_TIMEOUT:-600}s)"
      timeout "${PULL_SYNC_DIAG_TIMEOUT:-600}" env -i "${fence_env[@]}" "$ENGINE" exec "$ACCEPTANCE_CONTAINER" \
        systemctl start substrate-pull-sync.service >"$RESULT_DIR/diag/pull-sync-start.txt" 2>&1 || echo "exit $?" >>"$RESULT_DIR/diag/pull-sync-start.txt"
    fi
    eng exec "$ACCEPTANCE_CONTAINER" journalctl -u substrate-pull-sync --no-pager -n 400 >"$RESULT_DIR/diag/pull-sync.log" 2>&1 || true
    grep -E 'testgate|test gate|pull-sync-testgate-' "$RESULT_DIR/diag/pull-sync.log" >"$RESULT_DIR/diag/pull-sync-testgate.txt" 2>/dev/null || true
  fi
  eng exec "$ACCEPTANCE_CONTAINER" substrate-status --level live --json >"$RESULT_DIR/diag/status-end.json" 2>/dev/null || true
  if jq -e '.vessels | type == "array"' "$RESULT_DIR/diag/status-end.json" >/dev/null 2>&1; then
    ic="$(jq -c '{moved: [.vessels[] | select(.running == "moved") | .vessel],
                  unchecked: [.vessels[] | select(.running == "unknown") | .vessel],
                  channel: .update_channel.channel, enforced: .update_channel.enforced}' "$RESULT_DIR/diag/status-end.json")"
    if [ "$(jq '.moved | length' <<<"$ic")" = 0 ] && [ "$(jq '.unchecked | length' <<<"$ic")" = 0 ]; then
      set_check image_code pass "$ic"
    else set_check image_code fail "$ic"; fi
  else set_check image_code fail '{"why":"substrate-status gave no vessel rows at the end of the run"}'; fi
  ss_rc=0
  timeout 600 bash "$here/secret-leak-scan.sh" node "$ACCEPTANCE_CONTAINER" -- env -i "${fence_env[@]}" "$ENGINE" >"$RESULT_DIR/diag/secret-leak-scan.json" 2>"$RESULT_DIR/diag/secret-leak-scan.err" || ss_rc=$?
  ss_json="$(jq -c . "$RESULT_DIR/diag/secret-leak-scan.json" 2>/dev/null || echo null)"
  ss_r=fail; [ "$ss_rc" -eq 0 ] && ss_r=pass
  set_check secret_scan_clean "$ss_r" "$(jq -nc --argjson rc "$ss_rc" --argjson s "$ss_json" '{exit: $rc, scan: $s, log: "diag/secret-leak-scan.json"}')"
else
  status_note="the install page launched no container named $ACCEPTANCE_CONTAINER"
  set_check secret_scan_clean unknown '{"detail":"no container to inspect"}'
fi
digest="$(eng image inspect --format '{{json .RepoDigests}}' "$IMAGE" 2>/dev/null | jq -r '.[0] // empty' 2>/dev/null)"
[ -n "$digest" ] || { [[ "$IMAGE" == *@sha256:* ]] && digest="$IMAGE"; }
judged_levels=(live seeded served)
judged_checks=(cold extraction image_format healthcheck revision stop_timeout image_code glue_tests coverage_map secret_scan_clean)
[ "$contained_runner_judged" = 1 ] && judged_checks+=(contained_runner)
[ "$secret_mask_judged" = 1 ] && judged_checks+=(secret_mask)
if [ "$mode" = "gating" ]; then judged_levels+=(usable connected); judged_checks+=(client_config auth_request cockpit_query); fi
failing='null'
reasons=()
for c in cold extraction; do
  r="$(jq -r --arg c "$c" '.[$c].result // "unknown"' <<<"$checks")"
  if [ "$r" != "pass" ]; then
    reasons+=("check:$c")
    [ "$failing" = 'null' ] && failing="$(jq -nc --arg c "$c" --argjson d "$(jq -c --arg c "$c" '.[$c]' <<<"$checks")" '{kind: "check", name: $c, detail: $d}')"
  fi
done
wait_level=""
wait_re='substrate-status([[:space:]].*)?[[:space:]]--(wait|level)(=|[[:space:]]+)([a-z]+)'
[[ "$fence_failed_cmd" =~ $wait_re ]] && wait_level="${BASH_REMATCH[4]}"
if [ -z "$wait_level" ] && [ "$fence_rc" -eq 20 ] && [ -n "${f_path:-}" ] && grep -qE '[[:space:]]install([[:space:]][^|]*)?\|' "$f_path"; then
  inst_re='--wait[[:space:]]+([a-z]+)'
  if [[ "$fence_failed_cmd" =~ $inst_re ]]; then wait_level="${BASH_REMATCH[1]}"; else wait_level=served; fi
fi
level_block_json='null'
if [ "$fence_rc" -ne 0 ]; then
  block_judged=1
  if [ -n "$wait_level" ] && [ -n "$fence_failed_index" ]; then
    if ! printf '%s\n' "${judged_levels[@]}" | grep -qxF "$wait_level"; then
      block_judged=0
      log "block $fence_failed_index stops at a wait for '$wait_level', which $mode mode does not judge; excused"
    elif [ "$(jq -r --arg k "$wait_level" '.[$k] // "unknown"' <<<"$levels")" != "pass" ]; then
      block_judged=0
      level_block_json="$(jq -c '{index, doc_line, block_line, command, exit}' <<<"$fence_json")"
    fi
  fi
  if [ "$block_judged" -eq 1 ]; then
    if [ -n "$fence_failed_index" ]; then
      reasons+=("block:$fence_failed_index")
      [ "$failing" = 'null' ] && failing="$(jq -nc --argjson f "$fence_json" '{kind: "block"} + $f')"
    else
      reasons+=("block:none")
      [ "$failing" = 'null' ] && failing="$(jq -nc --arg cmd "$fence_failed_cmd" --argjson rc "$fence_rc" \
        '{kind: "block", index: null, doc_line: null, block_line: null, command: (if $cmd == "" then null else $cmd end), exit: $rc, text: ""}')"
    fi
  fi
fi
for lv in "${judged_levels[@]}"; do
  v="$(jq -r --arg k "$lv" '.[$k]' <<<"$levels")"
  if [ "$v" != "pass" ]; then
    reasons+=("level:$lv=$v")
    blk='null'; [ "$lv" = "$wait_level" ] && blk="$level_block_json"
    [ "$failing" = 'null' ] && failing="$(jq -nc --arg l "$lv" --arg v "$v" --arg n "$status_note" --argjson b "$blk" \
      '{kind: "level", name: $l, value: $v} + (if $n == "" then {} else {detail: $n} end) + (if $b == null then {} else {block: $b} end)')"
  fi
done
for c in "${judged_checks[@]}"; do
  case "$c" in cold|extraction) continue ;; esac
  r="$(jq -r --arg c "$c" '.[$c].result // "unknown"' <<<"$checks")"
  if [ "$r" != "pass" ]; then
    reasons+=("check:$c=$r")
    [ "$failing" = 'null' ] && failing="$(jq -nc --arg c "$c" --argjson d "$(jq -c --arg c "$c" '.[$c]' <<<"$checks")" '{kind: "check", name: $c, detail: $d}')"
  fi
done
if [ "${#reasons[@]}" -gt 0 ]; then verdict=fail
elif [ "$mode" = "gating" ]; then verdict=pass
else verdict=report-only
fi
finished_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
jq -n --arg verdict "$verdict" --arg mode "$mode" --arg engine "$ENGINE" \
  --arg case "$ACCEPTANCE_CASE" --arg profile "$ACCEPTANCE_PROFILE" --arg image "$IMAGE" --arg digest "$digest" --arg install_ref "$INSTALL_IMAGE_REF" \
  --arg doc "${INSTALL_DOC#"$repo_root"/}" --arg container "$ACCEPTANCE_CONTAINER" --arg rev "${image_revision_reported:-$label_rev}" \
  --arg run_url "$ACCEPTANCE_RUN_URL" --arg started "$started_at" --arg finished "$finished_at" --argjson levels "$levels" --argjson checks "$checks" --argjson failing "$failing" \
  --argjson fence_total "$fence_total" --argjson fences_ran "$fences_ran" --argjson fence_rc "$fence_rc" \
  --argjson fence_failed "$fence_json" --argjson subs "$substitutions" --argjson phsubs "$placeholder_substitutions" --arg status_note "$status_note" \
  --argjson reasons "$(printf '%s\n' "${reasons[@]+"${reasons[@]}"}" | jq -R 'select(. != "")' | jq -sc .)" \
  '{
     kind: "installAcceptance",
     source: "ci_acceptance",
     verdict: $verdict, mode: $mode,
     engine: $engine, case: $case, profile: $profile,
     image: $image, digest: (if $digest == "" then null else $digest end),
     image_revision: (if $rev == "" then null else $rev end),
     install_doc: $doc, install_image_ref: $install_ref, image_ref_substitutions: $subs, placeholder_substitutions: $phsubs,
     container: $container,
     levels: $levels,
     status_note: (if $status_note == "" then null else $status_note end),
     blocks: {total: $fence_total, completed: $fences_ran, exit: $fence_rc, failed: $fence_failed},
     checks: $checks,
     failing_step: $failing,
     reasons: $reasons,
     run_url: (if $run_url == "" then null else $run_url end),
     started_at: $started, finished_at: $finished
   }' >"$RESULT_DIR/result.json"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Install acceptance — $ENGINE / $ACCEPTANCE_CASE: **$verdict** ($mode)"
    echo ""
    echo "Image: \`${digest:-$IMAGE}\`"
    echo ""
    echo "| level | value |"; echo "|---|---|"
    jq -r 'to_entries[] | "| \(.key) | \(.value) |"' <<<"$levels"
    echo ""
    echo "| check | result |"; echo "|---|---|"
    jq -r 'to_entries[] | "| \(.key) | \(.value.result) |"' <<<"$checks"
    echo ""
    echo "Blocks: $fences_ran of $fence_total completed."
    if [ "$failing" != 'null' ]; then
      echo ""
      echo "**Failing step:**"
      echo '```json'
      jq . <<<"$failing"
      echo '```'
    fi
    if [ "$mode" = "report-only" ]; then echo ""; echo "_Report-only: no provider key secret, so usable and connected are recorded, not judged._"; fi
  } >>"$GITHUB_STEP_SUMMARY"
fi
log "verdict: $verdict ($mode)${reasons[*]:+ — ${reasons[*]}}"
[ "$verdict" = "fail" ] && exit 1
exit 0
