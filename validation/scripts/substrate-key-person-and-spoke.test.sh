#!/usr/bin/env bash
# substrate-key `person`, `operator`, and spoke-vs-hub diagnostic tests.
#
# Verifies:
#   1. `person avi 30` issues a read,write key via /v1/keys/issue AND marks owner_kind="person"
#      via POST /v1/auth/resolve (apiKey_write) using Authorization: Bearer <jwt>.
#   2. `operator avi 30` issues a read,write key with owner_kind="operator" via /v1/keys/issue.
#   3. Running `person avi` on a spoke whose IDENTITY_VESSEL_URL is a remote hub prints clear
#      guidance pointing to the hub container when /v1/jwt/generate rejects the spoke's key.
#
# usage: validation/scripts/substrate-key-person-and-spoke.test.sh [path/to/substrate-key.sh]
set -uo pipefail
SRC="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="${1:-$SRC/scripts/substrate/substrate-key.sh}"
T="$(mktemp -d "${TMPDIR:-/tmp}/substrate-key-person.XXXXXX")"; trap 'rm -rf "$T"' EXIT
FAILS=0
ok()  { echo "ok   - $*"; }
bad() { echo "FAIL - $*"; FAILS=$((FAILS+1)); }
ORIG=FAKEKEY-ORIGINAL-operator
ISSUED=FAKEKEY-ISSUED-person

mkdir -p "$T/sk" "$T/stub"
sed -e "s#/usr/local/share/substrate#$T/share#g" -e "s#/etc/substrate#$T/etc#g" \
    -e "s#/workspace#$T/ws#g" "$SCRIPT" > "$T/sk/substrate-key.sh"
cp "$SRC/scripts/substrate/secrets-manifest.json" "$T/sk/"

cat > "$T/stub/curl" <<'EOF'
#!/usr/bin/env bash
url=""; data=""; auth=""
prev=""
for a in "$@"; do
  case "$prev" in
    -d|--data|--data-binary) data="$a" ;;
    -H) case "$a" in Authorization:*) auth="$a" ;; esac ;;
  esac
  case "$a" in http*) url="$a" ;; esac
  prev="$a"
done
printf '%s\t%s\t%s\n' "$url" "$auth" "$data" >> "$T_LOG"
case "$url" in
  */health) exit 0 ;;
  */v1/keys/validate) printf '{"data":{"org_id":"org-fx","user_id":"user-fx"}}' ;;
  */v1/jwt/generate)
    if [[ "${STUB_FAIL_JWT:-0}" == "1" ]]; then
      printf '{"success":false,"error":{"code":"INVALID_API_KEY","message":"Invalid API key signature"}}'
    else
      printf '{"data":{"token":"jwt-fx"}}'
    fi
    ;;
  */v1/keys/issue)
    printf '{"data":{"key":"%s","key_id":"kid-fx","expires_at":"2027-01-01T00:00:00Z"}}' "$STUB_ISSUED"
    ;;
  */v1/auth/resolve)
    printf '{"success":true,"data":{"key_id":"kid-fx","scopes":["read","write"],"added":[],"changed":true,"owner_kind":"person"}}'
    ;;
  *) exit 7 ;;
esac
EOF
chmod +x "$T/stub/curl"

setup() {
  local id_url="$1"
  rm -rf "$T/etc" "$T/ws" "$T/log"
  mkdir -p "$T/etc/private/env.d" "$T/ws/.substrate-private"
  : > "$T/log"
  printf 'METABOB_API_KEY="FAKEKEY-node-readwrite"\nIDENTITY_VESSEL_URL="%s"\n' "$id_url" > "$T/etc/env"
  printf 'SUBSTRATE_ADMIN_KEY="%s"\n' "$ORIG" > "$T/etc/private/admin.env"
}

run_sk() {
  local fail_jwt="$1"; shift
  env -i PATH="$T/stub:/usr/bin:/bin" HOME="$T" T_LOG="$T/log" STUB_ISSUED="$ISSUED" STUB_FAIL_JWT="$fail_jwt" \
    bash "$T/sk/substrate-key.sh" "$@" >"$T/out" 2>"$T/err"
  RC=$?
}

# 1. person subcommand: /v1/keys/issue + /v1/auth/resolve (apiKey_write owner_kind=person)
setup "http://127.0.0.1:8101"
run_sk 0 person avi 30
if [ "$RC" = 0 ] && [ "$(cat "$T/out")" = "$ISSUED" ] && [ "$(wc -l < "$T/out")" = 1 ]; then
  ok "person: exits 0 and prints only the issued key on stdout"
else
  bad "person: expected rc=0 and single key line on stdout (rc=$RC, out=$(cat "$T/out"), err=$(cat "$T/err"))"
fi
if grep -qF -e "$ISSUED" -e "$ORIG" "$T/err"; then
  bad "person: key leaked to stderr"
else
  ok "person: no key leaked to stderr"
fi
resolve_line="$(grep '/v1/auth/resolve' "$T/log" || true)"
if [ -n "$resolve_line" ] \
   && grep -q 'Authorization: Bearer jwt-fx' <<<"$resolve_line" \
   && grep -q '"type":"apiKey_write"' <<<"$resolve_line" \
   && grep -q '"key_id":"kid-fx"' <<<"$resolve_line" \
   && grep -q '"owner_kind":"person"' <<<"$resolve_line"; then
  ok "person: marks owner_kind=person via POST /v1/auth/resolve with Bearer JWT"
else
  bad "person: missing or malformed /v1/auth/resolve call ($resolve_line)"
fi

# 2. operator subcommand: /v1/keys/issue with owner_kind=operator
setup "http://127.0.0.1:8101"
run_sk 0 operator avi 30
issue_line="$(grep '/v1/keys/issue' "$T/log" || true)"
if [ "$RC" = 0 ] && [ "$(cat "$T/out")" = "$ISSUED" ] \
   && grep -q '"owner_kind":"operator"' <<<"$issue_line"; then
  ok "operator: issues key with owner_kind=operator"
else
  bad "operator: expected rc=0 and owner_kind=operator in /v1/keys/issue (rc=$RC)"
fi

# 3. spoke diagnostic: remote hub rejects admin JWT -> clear spoke guidance
setup "http://hub.example:18101"
run_sk 1 person avi
if [ "$RC" -ne 0 ] \
   && grep -q 'this container is a spoke using remote identity-vessel (http://hub.example:18101)' "$T/err" \
   && grep -q 'run substrate-key on the hub container instead' "$T/err"; then
  ok "spoke: emits clear hub-guidance diagnostic when remote identity rejects admin JWT"
else
  bad "spoke: expected non-zero rc and hub-guidance stderr (rc=$RC, err=$(cat "$T/err"))"
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS"; exit 0; fi
echo "FAILED ($FAILS)"; exit 1
