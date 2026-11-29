#!/bin/bash
probe_url() {
  local _url="${1%/}"
  local _desc="$2"
  if ! curl -f -s --max-time 4 "${_url}/health" >/dev/null 2>&1; then
    echo "[gen-env] ERROR: derived $_desc ($_url) is unreachable (no /health response)." >&2
    echo "[gen-env]   This configuration silently emits an unreachable IDENTITY_VESSEL_URL, which is not a reachable state." >&2
    echo "[gen-env]   Verify your DISCOVERY_ENDPOINT, or override IDENTITY_VESSEL_URL explicitly." >&2
    exit 1
  fi
}
set -euo pipefail
SECRETS_STORE="/workspace/.substrate-private/substrate-secrets"
LEGACY_SECRETS_STORE="/workspace/.substrate-secrets"   # legacy-path
_fresh_volume=1
for _fv in "$SECRETS_STORE" "$LEGACY_SECRETS_STORE" /workspace/git/super-repo /workspace/git/vessels /var/lib/surrealdb/data.db; do
  if [ -e "$_fv" ]; then _fresh_volume=0; break; fi
done
_refuse() {
  echo "[gen-env] ERROR: $1" >&2
  shift
  for _rl in "$@"; do echo "[gen-env]   $_rl" >&2; done
  echo "[gen-env]   Refused before writing anything; the volumes are unchanged." >&2
  exit 1
}
_is_loopback_host() {
  local _h
  _h="$(printf '%s' "${1:-}" | sed -E 's#^[a-z]+://##; s#[:/].*##')"
  case "$_h" in
    ""|127.0.0.1|localhost|0.0.0.0|::1|"$(hostname 2>/dev/null)") return 0 ;;
  esac
  return 1
}
_name_in="${SUBSTRATE_NAME:-}"
_live_name="${LIVE_NAME:-}"
[ "$_live_name" = "substrate-live" ] && _live_name=""
if [ -n "$_live_name" ]; then
  if [ -n "$_name_in" ] && [ "$_name_in" != "$_live_name" ]; then
    _refuse "LIVE_NAME='$_live_name' conflicts with SUBSTRATE_NAME='$_name_in'." "LIVE_NAME is deprecated; SUBSTRATE_NAME replaces it. Set only SUBSTRATE_NAME."
  fi
  echo "[gen-env] WARNING: LIVE_NAME is deprecated; SUBSTRATE_NAME replaces it" >&2
  _name_in="${_name_in:-$_live_name}"
fi
_name_eff="${_name_in:-substrate}"
case "$_name_eff" in
  [!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*)
    _refuse "SUBSTRATE_NAME='$_name_eff' is not usable as a container and volume name prefix." "Use letters, digits, '.', '_' or '-', starting with a letter or digit." ;;
esac
_alias_ctr="${SUBSTRATE_CONTAINER:-}"
_alias_ws="${WORKSPACE_VOLUME:-}"
_alias_sr="${SURREAL_VOLUME:-}"
_alias_bad=""
if [ -n "$_alias_ctr" ] && [ "$_alias_ctr" != "$_name_eff-live" ] && [ "$_alias_ctr" != "$_name_eff" ]; then _alias_bad="$_alias_bad SUBSTRATE_CONTAINER=$_alias_ctr"; fi
if [ -n "$_alias_ws" ] && [ "$_alias_ws" != "$_name_eff-workspace" ]; then _alias_bad="$_alias_bad WORKSPACE_VOLUME=$_alias_ws"; fi
if [ -n "$_alias_sr" ] && [ "$_alias_sr" != "$_name_eff-surreal" ]; then _alias_bad="$_alias_bad SURREAL_VOLUME=$_alias_sr"; fi
if [ -n "$_alias_bad" ]; then
  if [ -n "$_name_in" ]; then
    _refuse "deprecated name alias(es) conflict with SUBSTRATE_NAME='$_name_in':$_alias_bad" "SUBSTRATE_NAME=$_name_in names container $_name_in-live and volumes $_name_in-workspace and $_name_in-surreal." \
      "Set only SUBSTRATE_NAME, or drop it and name all three resources with the exact-name aliases."
  elif [ -z "$_alias_ctr" ] || [ -z "$_alias_ws" ] || [ -z "$_alias_sr" ]; then
    if [ "$_fresh_volume" = 1 ]; then
      _refuse "partial deprecated name alias:$_alias_bad" "The names left unset default to the '$_name_eff' fleet's resources, so this container would attach to another fleet's volumes." \
        "Set SUBSTRATE_NAME=<name> instead (container <name>-live, volumes <name>-workspace and <name>-surreal)," \
        "or, to adopt an existing fleet by its exact names, set all three: SUBSTRATE_CONTAINER, WORKSPACE_VOLUME, SURREAL_VOLUME."
    fi
    echo "[gen-env] WARNING: partial deprecated name alias:$_alias_bad — the names left unset default to the '$_name_eff' fleet's resources." >&2
    echo "[gen-env]   This existing volume keeps booting as before, but a fresh launch with these inputs is refused." >&2
    echo "[gen-env]   Set SUBSTRATE_NAME=<name>, or name all three: SUBSTRATE_CONTAINER, WORKSPACE_VOLUME, SURREAL_VOLUME." >&2
  fi
fi
for _an in SUBSTRATE_CONTAINER WORKSPACE_VOLUME SURREAL_VOLUME; do
  if [ -n "${!_an:-}" ]; then echo "[gen-env] WARNING: $_an is deprecated; SUBSTRATE_NAME replaces it" >&2; fi
done
SUBSTRATE_CONTAINER_NAME="${_alias_ctr:-$_name_eff-live}"
if [ -n "$_live_name" ] && [ -z "$_alias_ctr" ]; then SUBSTRATE_CONTAINER_NAME="$_live_name"; fi
if [ -n "${SUBSTRATE_PORT_PREFIX:-}" ]; then
  case "$SUBSTRATE_PORT_PREFIX" in
    *[!0-9]*) _refuse "SUBSTRATE_PORT_PREFIX='$SUBSTRATE_PORT_PREFIX' is not a number." "It is the leading digits of every published port (18 -> 18080, 18100, 18333)." ;;
  esac
  if [ "$SUBSTRATE_PORT_PREFIX" -lt 1 ] || [ "$SUBSTRATE_PORT_PREFIX" -gt 65 ]; then
    _refuse "SUBSTRATE_PORT_PREFIX='$SUBSTRATE_PORT_PREFIX' is out of range (1-65)." "Prefixes 19-32 avoid the ephemeral port range."
  fi
  if [ "$SUBSTRATE_PORT_PREFIX" -ge 33 ]; then echo "[gen-env] WARNING: SUBSTRATE_PORT_PREFIX=$SUBSTRATE_PORT_PREFIX puts published ports in the ephemeral range; 19-32 avoid it" >&2; fi
fi
for _pn in RELAY_PORT RELAY_ANNOUNCE_PORT; do
  _pv="${!_pn:-}"
  [ -n "$_pv" ] || continue
  case "$_pv" in
    *[!0-9]*) _refuse "$_pn='$_pv' is not a port number." ;;
  esac
  if [ "$_pv" -lt 1 ] || [ "$_pv" -gt 65535 ]; then _refuse "$_pn='$_pv' is out of range (1-65535)."; fi
done
for _pp in ACTIVITY_API_PORT:8080 DEV_VESSEL_PORT:8090 DISCOVERY_PORT:8100 IDENTITY_PORT:8101 CONCEPT_DB_PORT:8260 STATEFUL_UI_PORT:8270 HUMAN_SURFACE_PORT:8310; do
  _pn="${_pp%%:*}"; _pc="${_pp##*:}"
  _pv="${!_pn:-}"
  [ -n "$_pv" ] || continue
  if [ -n "${SUBSTRATE_PORT_PREFIX:-}" ] && [ "${_pv##*:}" != "${SUBSTRATE_PORT_PREFIX}${_pc: -3}" ]; then
    _refuse "$_pn='$_pv' conflicts with SUBSTRATE_PORT_PREFIX='$SUBSTRATE_PORT_PREFIX', which derives host port ${SUBSTRATE_PORT_PREFIX}${_pc: -3} for container port $_pc." \
      "$_pn is deprecated; SUBSTRATE_PORT_PREFIX replaces it. Set only SUBSTRATE_PORT_PREFIX."
  fi
  echo "[gen-env] WARNING: $_pn is deprecated; SUBSTRATE_PORT_PREFIX replaces it (host port = prefix followed by the last three digits of $_pc)" >&2
done
_join_hint=""
if ! _is_loopback_host "${HUB_DISCOVERY_URL:-}"; then _join_hint="HUB_DISCOVERY_URL"; fi
if [ -n "${PEER_MULTIADDR:-}" ]; then _join_hint="${_join_hint:+$_join_hint and }PEER_MULTIADDR"; fi
if [ -n "$_join_hint" ] && [ -z "${DISCOVERY_ENDPOINT:-}" ]; then
  if [ "$_fresh_volume" = 1 ]; then
    _refuse "$_join_hint is set but DISCOVERY_ENDPOINT is not." "DISCOVERY_ENDPOINT is the join input: set it to the hub's discovery URL (http://<hub-host>:<prefix>100)" \
      "together with METABOB_API_KEY, and the role, hub endpoints and relay anchor are derived from it." "The system does not guess a role from $_join_hint alone."
  fi
  echo "[gen-env] WARNING: $_join_hint is set without DISCOVERY_ENDPOINT; this existing volume keeps booting as before," >&2
  echo "[gen-env]   but a fresh launch with these inputs is refused. Set DISCOVERY_ENDPOINT to the hub's discovery URL." >&2
fi
case "${SUBSTRATE_UPDATE_CHANNEL:-}" in
  ""|canary|fleet|hold) ;;
  *) _refuse "SUBSTRATE_UPDATE_CHANNEL=${SUBSTRATE_UPDATE_CHANNEL} is not an update channel." "Use canary (the default: run dev), fleet (run what canaries verified) or hold (keep what runs)." ;;
esac
case "${SUBSTRATE_ACCEPTANCE:-}" in
  ""|1) ;;
  *) _refuse "SUBSTRATE_ACCEPTANCE=${SUBSTRATE_ACCEPTANCE} is not a declaration." "Set SUBSTRATE_ACCEPTANCE=1 on a throwaway acceptance install, or leave it unset." ;;
esac
case "${PROFILE:-}" in
  hub|hub-minimal)
    if ! _is_loopback_host "${DISCOVERY_ENDPOINT:-}" || ! _is_loopback_host "${HUB_DISCOVERY_URL:-}"; then
      _refuse "PROFILE=${PROFILE} conflicts with a remote anchor (DISCOVERY_ENDPOINT='${DISCOVERY_ENDPOINT:-}' HUB_DISCOVERY_URL='${HUB_DISCOVERY_URL:-}')." \
        "A hub is the network's home and joins no one. Remove the anchor, or choose PROFILE=spoke to join that hub."
    fi ;;
esac
_persisted_has() {
  local _s; for _s in "$SECRETS_STORE" "$LEGACY_SECRETS_STORE"; do
    [ -f "$_s" ] && { grep -qE "^$1=(\"[^\"]|[^\"])" "$_s" 2>/dev/null; return; }
  done
  return 1
}
if [ -n "${SUBSTRATE_GIT_PAT:-}" ] && [ -z "${SUBSTRATE_REPO_OWNER:-}" ] && ! _persisted_has SUBSTRATE_REPO_OWNER && ! _persisted_has SUBSTRATE_GIT_PAT; then
  _refuse "SUBSTRATE_GIT_PAT is set but SUBSTRATE_REPO_OWNER is not." "The token grants push capability; SUBSTRATE_REPO_OWNER scopes it to the owner whose repositories" \
    "this substrate lands on (normally your own fork). Set SUBSTRATE_REPO_OWNER=<github owner>." "No default owner is assumed for a substrate gaining push capability."
fi
_rss=""
for _c in "$(dirname "$0")/render-secret-scope.sh" /usr/local/bin/render-secret-scope; do [ -x "$_c" ] && { _rss="$_c"; break; }; done
if [ -z "$_rss" ]; then echo "[gen-env] ERROR: render-secret-scope is not installed; it owns the secrets store's directory and the trust-root files." >&2; exit 1; fi
"$_rss" --migrate-store-only || { echo "[gen-env] ERROR: could not establish the secrets store directory; refusing to boot." >&2; exit 1; }
_llmkey_disc_host="$(printf '%s' "${DISCOVERY_ENDPOINT:-}" | sed -E 's#^[a-z]+://##; s#[:/].*##')"
_llmkey_hub_host="$(printf '%s' "${HUB_DISCOVERY_URL:-}" | sed -E 's#^[a-z]+://##; s#[:/].*##')"
case "$_llmkey_disc_host" in
  ""|127.0.0.1|localhost|0.0.0.0|::1|"$(hostname 2>/dev/null)") _is_spoke=0 ;;
  *) _is_spoke=1 ;;
esac
case "$_llmkey_hub_host" in
  ""|127.0.0.1|localhost|0.0.0.0|::1|"$(hostname 2>/dev/null)") : ;;
  *) _is_spoke=1 ;;
esac
case "${PEER_MULTIADDR:-}" in
  "") : ;;
  *) _is_spoke=1 ;;
esac
_llm_guard_needed="$_is_spoke"
SUBSTRATE_ROOT="${SUBSTRATE_ROOT:-/workspace/git/super-repo}"
SECRETS_FILE="$SECRETS_STORE"
PROVENANCE_FILE="/etc/substrate/env.provenance"
PROV_TMP="${TMPDIR:-/tmp}/.gen-env-provenance.$$"
: > "$PROV_TMP"
prov() {
  printf '%s=%s\n' "$1" "$2" >> "$PROV_TMP"
}
# ★ THE SURFACE'S PUBLIC ADDRESS
if [ -n "${HUMAN_SURFACE_PUBLIC_URL:-}" ]; then
  case "$HUMAN_SURFACE_PUBLIC_URL" in
    https://*) _hspu_rest="${HUMAN_SURFACE_PUBLIC_URL#*://}" ;;
    *) _hspu_rest="" ;;
  esac
  _hspu_bad=""
  case "$_hspu_rest" in
    ""|:*|\[*|*/*|*\?*|*\#*|*@*|*[[:space:]]*) _hspu_bad=1 ;;
    *:*) case "${_hspu_rest#*:}" in ""|*[!0-9]*) _hspu_bad=1 ;; esac ;;
  esac
  if [ -n "$_hspu_bad" ]; then
    _refuse "HUMAN_SURFACE_PUBLIC_URL='$HUMAN_SURFACE_PUBLIC_URL' is not a bare https origin." "Give the https address people open the surface at, as https://host[:port] with nothing after it (no path; a numeric port)."
  fi
fi
# ★ END THE SURFACE'S PUBLIC ADDRESS
_ENV_SUPPLIED=""
for _n in ANTHROPIC_API_KEY OPENAI_API_KEY OPENAI_BASE_URL GOOGLE_API_KEY GROQ_API_KEY MISTRAL_API_KEY CHUTES_API_KEY OPENROUTER_API_KEY RUNPOD_API_KEY \
          VLLM_BASE_URL VLLM_MODELS VLLM_API_KEY VLLM_ENDPOINTS METABOB_API_KEY SUBSTRATE_API_KEY SUBSTRATE_ENDPOINT API_KEY_SECRET SURREAL_PASS JWT_SECRET SUBSTRATE_GIT_PAT \
          DISCOVERY_ENDPOINT HUB_DISCOVERY_URL ACTIVITY_API_ENDPOINT IDENTITY_VESSEL_URL FED_SUBSTRATE_ID RELAY_MULTIADDR PEER_MULTIADDR PEER_DISCOVERY_ENDPOINTS PEER_CREDENTIALS PUBLIC_IP \
          FED_EXTRA_SHAPE ENABLED_ROLES ENABLED_VESSELS DISABLED_VESSELS ENABLED_EXTRA_VESSELS PROFILE \
          LLM_ARMS LLM_DEFAULT_MODEL MITOSIS_DIRECT_PUSH SUBSTRATE_UPDATE_CHANNEL ROUTE_EDIT_INTENT_TO_COMPOSE API_KEY_SECRET_PREVIOUS \
          SUBSTRATE_REPO_OWNER GITHUB_TOKEN SUBSTRATE_BIND_HOST SUBSTRATE_NAME SUBSTRATE_PORT_PREFIX RELAY_PORT RELAY_ANNOUNCE_PORT HUMAN_SURFACE_PUBLIC_URL \
          SUBSTRATE_CONTAINER WORKSPACE_VOLUME SURREAL_VOLUME LIVE_NAME RUNPOD_ENDPOINT_ID RUNPOD_MODELS LOCAL_TOOLS_VESSEL_API_KEY RIBOSOME_VESSEL_API_KEY CONCEPT_DB_API_KEY; do
  if [[ -n "${!_n:-}" ]]; then _ENV_SUPPLIED="${_ENV_SUPPLIED} ${_n}"; fi
done
_sel_explicit=0
if [[ -n "${PROFILE:-}${ENABLED_ROLES:-}${ENABLED_VESSELS:-}" ]]; then _sel_explicit=1; fi
persisted_secret() {
  local _v=""
  [[ -f "$SECRETS_FILE" ]] && _v="$(grep -m1 "^$1=" "$SECRETS_FILE" | cut -d= -f2- || true)"
  if [[ ${#_v} -ge 2 && "$_v" == '"'*'"' ]]; then
    _v="${_v:1:${#_v}-2}"
    echo "[gen-env] NOTE: $1 is stored in double quotes; images before the quote fix read it as the value with a trailing \"\" pair, so its effective value changed on upgrade" >&2
  fi
  if [[ -n "$_v" ]]; then prov "$1" persisted; fi
  printf '%s' "$_v"
}
JWT_SECRET="${JWT_SECRET:-$(persisted_secret JWT_SECRET)}"
ENABLED_EXTRA_VESSELS="${ENABLED_EXTRA_VESSELS:-$(persisted_secret ENABLED_EXTRA_VESSELS)}"
if [[ -z "${JWT_SECRET:-}" ]]; then JWT_SECRET="$(openssl rand -hex 32)"; prov JWT_SECRET generated; fi
FED_SUBSTRATE_ID="${FED_SUBSTRATE_ID:-$(persisted_secret FED_SUBSTRATE_ID)}"
if [[ -z "${FED_SUBSTRATE_ID:-}" ]]; then FED_SUBSTRATE_ID="spoke-$(openssl rand -hex 4)"; prov FED_SUBSTRATE_ID generated; fi
FED_VESSEL_ID="${FED_VESSEL_ID:-federation-transport-vessel@${FED_SUBSTRATE_ID}}"
SURREAL_PASS_SOURCE="provided"
if [[ -z "${SURREAL_PASS:-}" ]]; then
  SURREAL_PASS="$(persisted_secret SURREAL_PASS)"
  if [[ -z "$SURREAL_PASS" ]]; then
    SURREAL_PASS="$(openssl rand -hex 16)"
    SURREAL_PASS_SOURCE="generated"
    prov SURREAL_PASS generated
  fi
fi
if [[ "$SURREAL_PASS_SOURCE" == "generated" ]] && [[ -e /var/lib/surrealdb/data.db ]]; then
  echo "[gen-env] WARNING: generated a fresh SURREAL_PASS but /var/lib/surrealdb/data.db already exists." >&2
  echo "[gen-env] WARNING: SurrealDB ignores --pass once a root user exists — DB auth WILL fail." >&2
  echo "[gen-env] WARNING: restore the original SURREAL_PASS (env or /workspace/.substrate-private/substrate-secrets) or reset the datastore root user." >&2
fi
_AKS_FROM_ENV="${API_KEY_SECRET:+1}"
API_KEY_SECRET="${API_KEY_SECRET:-$(persisted_secret API_KEY_SECRET)}"
if [[ -z "$API_KEY_SECRET" ]]; then
  if [[ -e /var/lib/surrealdb/data.db ]]; then
    if [[ "${ALLOW_INSECURE_API_KEY_SECRET:-}" == "1" ]]; then
      API_KEY_SECRET="dev-secret-change-in-production"
      prov API_KEY_SECRET hardcoded
      echo "[gen-env] WARNING: no persisted API_KEY_SECRET on an existing datastore — using the INSECURE legacy default (ALLOW_INSECURE_API_KEY_SECRET=1)." >&2
      echo "[gen-env] WARNING: keys are forgeable until you set a strong API_KEY_SECRET and re-issue them." >&2
    else
      echo "[gen-env] ERROR: no persisted API_KEY_SECRET on an existing datastore." >&2
      echo "[gen-env] ERROR: falling back to the legacy public default ('dev-secret-change-in-production') would make every issued key forgeable, and two substrates that both fall back would share one trust space (the shared-API_KEY_SECRET federation hazard)." >&2
      echo "[gen-env] ERROR: refusing to boot insecure. Fix: set a strong API_KEY_SECRET (e.g. 'openssl rand -hex 32'), persist it to /workspace/.substrate-private/substrate-secrets, and re-issue keys." >&2
      echo "[gen-env] ERROR: to keep the legacy insecure behavior for an existing deployment, set ALLOW_INSECURE_API_KEY_SECRET=1." >&2
      exit 1
    fi
  else API_KEY_SECRET="$(openssl rand -hex 32)"; prov API_KEY_SECRET generated; fi
fi
API_KEY_SECRET_PREVIOUS="${API_KEY_SECRET_PREVIOUS:-$(persisted_secret API_KEY_SECRET_PREVIOUS)}"
if [[ -z "$_AKS_FROM_ENV" && -f "$SECRETS_FILE" ]] \
  && grep -m1 '^API_KEY_SECRET=' "$SECRETS_FILE" | cut -d= -f2- | grep -q '^".*"$'; then
  _aks_legacy="${API_KEY_SECRET}\"\""
  case ",${API_KEY_SECRET_PREVIOUS}," in
    *",${_aks_legacy},"*) ;;
    *) API_KEY_SECRET_PREVIOUS="${API_KEY_SECRET_PREVIOUS:+${API_KEY_SECRET_PREVIOUS},}${_aks_legacy}"
       echo "[gen-env] API_KEY_SECRET: added its pre-quote-fix reading to API_KEY_SECRET_PREVIOUS, so keys issued before this upgrade keep validating" >&2 ;;
  esac
fi
_aks_fp_recorded="$(persisted_secret API_KEY_SECRET_SHA256)"
API_KEY_SECRET_SHA256="$(printf '%s' "$API_KEY_SECRET" | sha256sum | cut -d' ' -f1)"
if [[ -n "$_aks_fp_recorded" && "$_aks_fp_recorded" != "$API_KEY_SECRET_SHA256" ]]; then
  if [[ -n "$_AKS_FROM_ENV" ]]; then
    echo "[gen-env] WARNING: API_KEY_SECRET was set to a new value. Keys issued under the old one validate only while API_KEY_SECRET_PREVIOUS carries it." >&2
  else
    echo "[gen-env] ERROR: the effective API_KEY_SECRET changed with no new value supplied: the store was read differently than on the last boot. Every key issued before now will fail validation. Restore the old value, or put it in API_KEY_SECRET_PREVIOUS." >&2
  fi
fi
resolve_retiring_alias() {
  local nn="$1" on="$2" nv ov
  nv="${!nn:-}"; ov="${!on:-}"
  if [[ -n "$nv" && -n "$ov" && "$nv" != "$ov" ]]; then echo "[gen-env] both $nn and $on are set and differ; using $nn ($on is retiring)" >&2; fi
  [[ -n "$nv" ]] && printf -v "$on" '%s' "$nv"
  return 0
}
resolve_retiring_alias SUBSTRATE_API_KEY METABOB_API_KEY
_MB_KEY_FROM_ENV="${METABOB_API_KEY:-}"
METABOB_API_KEY="${METABOB_API_KEY:-$(persisted_secret METABOB_API_KEY)}"
if [[ "$_is_spoke" = "1" && -z "${METABOB_API_KEY:-}" ]]; then
  echo "[gen-env] ERROR: this container is configured as a SPOKE (a remote hub is set) but no hub-issued credential was supplied." >&2
  echo "[gen-env]   Set SUBSTRATE_API_KEY (or the retiring METABOB_API_KEY) to the key the HUB issued for this spoke." >&2
  echo "[gen-env]   Mint one on the hub with: docker exec <hub-container> substrate-key issue <this-spoke>" >&2
  echo "[gen-env]   Refusing to generate one locally: a self-minted key is not a member of the hub's identity group," >&2
  echo "[gen-env]   so the spoke would boot healthy and then fail every federated call with 401." >&2
  exit 1
fi
# THE BOOTSTRAP KEY IS ALSO THE SEED ACCOUNT'S PASSWORD. seed-identity signs the substrate org up with it, and
bootstrap_key_ok() { [[ ${#1} -ge 8 && "$1" =~ [A-Z] && "$1" =~ [a-z] && "$1" =~ [0-9] ]]; }
draw_bootstrap_key() {
  local k=""
  until bootstrap_key_ok "$k" && [[ ${#k} -eq 32 ]]; do
    k="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 32)"
  done
  printf '%s' "$k"
}
if [[ -n "${METABOB_API_KEY:-}" && "$METABOB_API_KEY" != mb-* ]] && ! bootstrap_key_ok "$METABOB_API_KEY"; then
  if [[ -n "${_MB_KEY_FROM_ENV:-}" ]]; then
    echo "[gen-env] WARNING: the supplied SUBSTRATE_API_KEY is not an issued (mb-) key and fails identity's password policy" >&2
    echo "[gen-env]   (8+ characters with an upper-case letter, a lower-case letter and a digit), so seeding will be refused." >&2
  else
    echo "[gen-env] replacing the persisted bootstrap key: it fails identity's password policy, so seeding could never succeed with it" >&2
    METABOB_API_KEY=""
  fi
fi
if [[ -z "${METABOB_API_KEY:-}" ]]; then
  METABOB_API_KEY="$(draw_bootstrap_key)"
  prov METABOB_API_KEY generated
fi
SUBSTRATE_API_KEY="$METABOB_API_KEY"
# Optional per-vessel keys (D4): explicit env > the persisted store > METABOB_API_KEY.
for _pvk in LOCAL_TOOLS_VESSEL_API_KEY RIBOSOME_VESSEL_API_KEY CONCEPT_DB_API_KEY; do
  if [[ -z "${!_pvk:-}" ]]; then printf -v "$_pvk" '%s' "$(persisted_secret "$_pvk")"; fi
  if [[ -z "${!_pvk:-}" ]]; then printf -v "$_pvk" '%s' "$METABOB_API_KEY"; prov "$_pvk" derived; fi
done

SUBSTRATE_ADMIN_KEY="${SUBSTRATE_ADMIN_KEY:-$(persisted_secret SUBSTRATE_ADMIN_KEY)}"
SUBSTRATE_GIT_PAT="${SUBSTRATE_GIT_PAT:-$(persisted_secret SUBSTRATE_GIT_PAT)}"
SUBSTRATE_GIT_PAT="${SUBSTRATE_GIT_PAT:-}"
case "${SUBSTRATE_UPDATE_CHANNEL:-}" in
  "") SUBSTRATE_UPDATE_CHANNEL=canary ;;
  fleet|hold)
    case "${MITOSIS_DIRECT_PUSH:-}" in
      "") MITOSIS_DIRECT_PUSH=0
          echo "[gen-env] update channel ${SUBSTRATE_UPDATE_CHANNEL}: this node consumes verified code, so landing is off (MITOSIS_DIRECT_PUSH=0)" >&2 ;;
      0) ;;
      *) _refuse "SUBSTRATE_UPDATE_CHANNEL=${SUBSTRATE_UPDATE_CHANNEL} with MITOSIS_DIRECT_PUSH=${MITOSIS_DIRECT_PUSH}: a node that lands code must run dev." "Drafting reads the running tree and landings go onto dev." \
           "Use SUBSTRATE_UPDATE_CHANNEL=canary, or stop this node landing: MITOSIS_DIRECT_PUSH=0." ;;
    esac
    _dv_selected=1
    if [ -x /usr/local/bin/apply-inventory ]; then
      _inv_plan="$(DRY_RUN=1 /usr/local/bin/apply-inventory 2>&1 || true)"
      case "$_inv_plan" in *"would disable: development-vessel.service"*) _dv_selected=0 ;; esac
    fi
    if [ -z "${GAP_STORE_ENDPOINT:-}" ] && [ "$_dv_selected" = 1 ] && [ "$SUBSTRATE_UPDATE_CHANNEL" = hold ] && [ "${SUBSTRATE_ACCEPTANCE:-}" = 1 ]; then
      echo "[gen-env] update channel hold on the gap-store holder: allowed because this is a declared acceptance install (SUBSTRATE_ACCEPTANCE=1), whose gap store has no outside writers" >&2
    elif [ -z "${GAP_STORE_ENDPOINT:-}" ] && [ "$_dv_selected" = 1 ]; then
      _refuse "SUBSTRATE_UPDATE_CHANNEL=${SUBSTRATE_UPDATE_CHANNEL} on the node that holds its gap store." "The gap-store holder judges landings on dev against its own clones, so it must run dev." \
        "Use SUBSTRATE_UPDATE_CHANNEL=canary, or point GAP_STORE_ENDPOINT at an authoring node's resolve URL so this node no longer holds a gap store."
    fi ;;
esac
SUBSTRATE_REPO_OWNER="${SUBSTRATE_REPO_OWNER:-$(persisted_secret SUBSTRATE_REPO_OWNER)}"
_owner_persist="$SUBSTRATE_REPO_OWNER"
if [[ -z "$SUBSTRATE_REPO_OWNER" ]]; then
  SUBSTRATE_REPO_OWNER="AviGopal"
  prov SUBSTRATE_REPO_OWNER hardcoded
  if [[ -n "$SUBSTRATE_GIT_PAT" ]]; then
    echo "[gen-env] WARNING: push capability is scoped to the default owner AviGopal because SUBSTRATE_REPO_OWNER is unset." >&2
    echo "[gen-env]   This volume already held a token, so it keeps that owner; a first token with no owner is refused." >&2
    echo "[gen-env]   Set SUBSTRATE_REPO_OWNER explicitly to make the scope a decision rather than a default." >&2
  fi
fi
SUBSTRATE_GIT_AUTHOR_NAME="${SUBSTRATE_GIT_AUTHOR_NAME:-Substrate Autonomous}"
SUBSTRATE_GIT_AUTHOR_EMAIL="${SUBSTRATE_GIT_AUTHOR_EMAIL:-substrate-autonomous@substrate.local}"
ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-$(persisted_secret ANTHROPIC_API_KEY)}"
OPENAI_API_KEY="${OPENAI_API_KEY:-$(persisted_secret OPENAI_API_KEY)}"
OPENAI_BASE_URL="${OPENAI_BASE_URL:-$(persisted_secret OPENAI_BASE_URL)}"
CHUTES_API_KEY="${CHUTES_API_KEY:-$(persisted_secret CHUTES_API_KEY)}"
OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-$(persisted_secret OPENROUTER_API_KEY)}"
GOOGLE_API_KEY="${GOOGLE_API_KEY:-$(persisted_secret GOOGLE_API_KEY)}"
GROQ_API_KEY="${GROQ_API_KEY:-$(persisted_secret GROQ_API_KEY)}"
MISTRAL_API_KEY="${MISTRAL_API_KEY:-$(persisted_secret MISTRAL_API_KEY)}"
VLLM_BASE_URL="${VLLM_BASE_URL:-$(persisted_secret VLLM_BASE_URL)}"
VLLM_MODELS="${VLLM_MODELS:-$(persisted_secret VLLM_MODELS)}"
VLLM_API_KEY="${VLLM_API_KEY:-$(persisted_secret VLLM_API_KEY)}"
VLLM_ENDPOINTS="${VLLM_ENDPOINTS:-$(persisted_secret VLLM_ENDPOINTS)}"
if [[ "$_llm_guard_needed" = "0" && -z "${ANTHROPIC_API_KEY:-}" && -z "${OPENAI_API_KEY:-}" ]]; then
  echo "[gen-env] WARNING: no LLM provider key found; booting without local LLM arms." >&2
  echo "[gen-env]   Checked: the run environment AND persisted values in /workspace/.substrate-private/substrate-secrets." >&2
  echo "[gen-env]   Consequence: no llmCompletion producer registers. Shapes needing one will not" >&2
  echo "[gen-env]   resolve locally — query the registry for llmCompletion to see this directly." >&2
  echo "[gen-env]   Set ANTHROPIC_API_KEY (or OPENAI_API_KEY + OPENAI_BASE_URL) to add local arms," >&2
  echo "[gen-env]   or join a network that already has them: DISCOVERY_ENDPOINT or PEER_MULTIADDR." >&2
fi
RUNPOD_API_KEY="${RUNPOD_API_KEY:-$(persisted_secret RUNPOD_API_KEY)}"
RUNPOD_ENDPOINT_ID="${RUNPOD_ENDPOINT_ID:-$(persisted_secret RUNPOD_ENDPOINT_ID)}"
RUNPOD_MODELS="${RUNPOD_MODELS:-$(persisted_secret RUNPOD_MODELS)}"
RUNPOD_COST_PER_MTOK="${RUNPOD_COST_PER_MTOK:-$(persisted_secret RUNPOD_COST_PER_MTOK)}"
DISCOVERY_ENDPOINT="${DISCOVERY_ENDPOINT:-http://127.0.0.1:8100}"
_disc_host="$(printf '%s' "$DISCOVERY_ENDPOINT" | sed -E 's#^[a-z]+://##; s#[:/].*##')"
_self_host="$(hostname 2>/dev/null || true)"
case "$_disc_host" in
  ""|127.0.0.1|localhost|0.0.0.0|::1|"$_self_host")
    : ;;
  *)
    _disc_port="$(printf '%s' "$DISCOVERY_ENDPOINT" | sed -E 's#^[a-z]+://##; s#^[^:/]*##; s#^:##; s#/.*##')"
    case "$_disc_port" in
      ''|*[!0-9]*) _disc_port=18100 ;;
    esac
    _disc_scheme="$(printf '%s' "$DISCOVERY_ENDPOINT" | sed -nE 's#^([a-z]+)://.*#\1#p')"
    [ -n "$_disc_scheme" ] || _disc_scheme=http
    _probe_port() {
      curl -sf --max-time 2 -o /dev/null "${_disc_scheme}://$1:$2/health" 2>/dev/null
    }
    # ★ ASK THE ANCHOR FIRST
    _bs="$(curl -sf --max-time 5 "${DISCOVERY_ENDPOINT%/}/bootstrap" 2>/dev/null || true)"
    _bs_field() { printf '%s' "$_bs" | jq -r --arg f "$1" '.[$f] // empty' 2>/dev/null || true; }
    _bs_usable() {
      local u a; u="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"; a="$(printf '%s' "$DISCOVERY_ENDPOINT" | tr 'A-Z' 'a-z')"
      case "$u" in ''|*://127.*|*://localhost*|*://\[::1\]*|*://0.0.0.0*) _bs_why="it is loopback"; return 1 ;; esac
      case "$a" in https://*) case "$u" in http://*)
        _bs_why="it would downgrade the anchor's TLS (${DISCOVERY_ENDPOINT})"; return 1 ;; esac ;; esac
      curl -sf --max-time 4 -o /dev/null "${1%/}/health" 2>/dev/null || { _bs_why="it does not answer /health from here"; return 1; }
    }
    _bs_id="$(_bs_field identity_endpoint)"; _bs_act="$(_bs_field activity_endpoint)"; _bs_why=""
    if [ -z "${IDENTITY_VESSEL_URL:-}" ] && [ -n "$_bs_id" ]; then
      if _bs_usable "$_bs_id"; then
        IDENTITY_VESSEL_URL="${_bs_id%/}"; echo "[gen-env] identity from the anchor's /bootstrap: ${IDENTITY_VESSEL_URL}" >&2
      else echo "[gen-env] not using the anchor's advertised identity ${_bs_id}: ${_bs_why}; deriving instead" >&2; fi
    fi
    if [ -z "${ACTIVITY_API_ENDPOINT:-}" ] && [ -n "$_bs_act" ]; then
      if _bs_usable "$_bs_act"; then
        ACTIVITY_API_ENDPOINT="${_bs_act%/}"; echo "[gen-env] trace store from the anchor's /bootstrap: ${ACTIVITY_API_ENDPOINT}" >&2
      else echo "[gen-env] not using the anchor's advertised trace store ${_bs_act}: ${_bs_why}; deriving instead" >&2; fi
    fi
    _norm_url() { printf '%s' "$1" | tr 'A-Z' 'a-z' | sed -E 's#/+$##'; }
    _conv_is_ours() {
      local cb adv
      if [ "$_disc_port" -ge 18100 ] && [ "$_disc_port" -le 47534 ]; then
        _conv_why="discovery port ${_disc_port} is in the offset block, so 18101 belongs to another fleet"; return 1; fi
      [ -n "$_bs" ] || { _conv_why="the anchor did not answer /bootstrap, so no block can be shown to be its own"; return 1; }
      cb="$(curl -sf --max-time 4 "${_disc_scheme}://${_disc_host}:18100/bootstrap" 2>/dev/null || true)"
      adv="$(printf '%s' "$cb" | jq -r '.discovery_endpoint // empty' 2>/dev/null || true)"
      [ -n "$adv" ] || { _conv_why="its discovery (${_disc_host}:18100) advertises no discovery_endpoint"; return 1; }
      if [ "$(_norm_url "$adv")" = "$(_norm_url "$DISCOVERY_ENDPOINT")" ] || { [ -n "$(_bs_field discovery_endpoint)" ] && [ "$(_norm_url "$adv")" = "$(_norm_url "$(_bs_field discovery_endpoint)")" ]; }; then
        return 0; fi
      _conv_why="its discovery advertises ${adv}, not this anchor (${DISCOVERY_ENDPOINT})"; return 1
    }
    _off_relative=$(( _disc_port - 18100 ))
    _port_off=""; _conv_why=""; _anchor_down=0
    if [ -n "${IDENTITY_VESSEL_URL:-}" ] && [ -n "${ACTIVITY_API_ENDPOINT:-}" ]; then
      _port_off=$_off_relative
      echo "[gen-env] sibling endpoints known (explicit or from the anchor's /bootstrap); skipping derivation probe" >&2
    else
      if _probe_port "$_disc_host" "$(( 18101 + _off_relative ))"; then
        _port_off=$_off_relative
        echo "[gen-env] sibling derivation: port-relative offset ${_off_relative} (identity answered on $(( 18101 + _off_relative )))" >&2
      elif [ "$_off_relative" != 0 ] && _conv_is_ours && _probe_port "$_disc_host" 18101; then
        _port_off=0
        echo "[gen-env] sibling derivation: conventional 18xxx block (its discovery names this anchor; identity answered on 18101)" >&2
      elif [ -n "$_conv_why" ]; then
        echo "[gen-env] sibling derivation: not using the conventional 18xxx block: ${_conv_why}" >&2
      fi
    fi
    if [ -z "$_port_off" ]; then
      if _probe_port "$_disc_host" "$_disc_port"; then
        echo "[gen-env] FATAL: hub discovery at ${_disc_host}:${_disc_port} is reachable, but its identity-vessel is not," >&2
        echo "[gen-env]        on its port-relative $(( 18101 + _off_relative ))${_conv_why:+ (conventional block not used: ${_conv_why})}." >&2
        echo "[gen-env]        A spoke masks its local identity-vessel, so it would boot healthy and then 401 on every" >&2
        echo "[gen-env]        registration with nothing naming the cause. Refusing instead." >&2
        echo "[gen-env]        Fix: pass IDENTITY_VESSEL_URL and ACTIVITY_API_ENDPOINT explicitly for this hub." >&2
        exit 1
      fi
      _port_off=$_off_relative; _anchor_down=1
      echo "[gen-env] WARN: hub discovery at ${_disc_host}:${_disc_port} did not answer; assuming port-relative offset ${_off_relative}." >&2
      echo "[gen-env] WARN: if this spoke 401s on registration, the hub was not merely slow to start — re-check the endpoint." >&2
      echo "[gen-env] WARN: these endpoints are fixed until the next boot; the boot is NOT refused for an anchor that is down." >&2
    fi
    HUB_DISCOVERY_URL="${HUB_DISCOVERY_URL:-${_disc_scheme}://${_disc_host}:${_disc_port}}"
    ACTIVITY_API_ENDPOINT="${ACTIVITY_API_ENDPOINT:-${_disc_scheme}://${_disc_host}:$(( 18080 + _port_off ))}"
    IDENTITY_VESSEL_URL="${IDENTITY_VESSEL_URL:-${_disc_scheme}://${_disc_host}:$(( 18101 + _port_off ))}"
    if [ "$_anchor_down" = 1 ]; then
      echo "[gen-env] WARN: IDENTITY_VESSEL_URL ${IDENTITY_VESSEL_URL} not verified: the anchor is down" >&2
    else probe_url "$IDENTITY_VESSEL_URL" "IDENTITY_VESSEL_URL"; fi
    IDENTITY_ENDPOINT="${IDENTITY_ENDPOINT:-$IDENTITY_VESSEL_URL}"
    ENABLED_ROLES="${ENABLED_ROLES:-spoke}"
    DISCOVERY_ENDPOINT="http://127.0.0.1:8100"
    ;;
esac
if [[ -n "${PROFILE:-}" ]]; then
  PROFILE_EFFECTIVE="$PROFILE"; _profile_why="PROFILE"
elif [[ "$_sel_explicit" = 1 ]]; then
  PROFILE_EFFECTIVE="custom"; _profile_why="explicit ENABLED_* selection"
elif [[ "${ENABLED_ROLES:-}" = "spoke" ]]; then
  PROFILE_EFFECTIVE="spoke"; _profile_why="derived: remote anchor"
  prov PROFILE_EFFECTIVE derived
elif [[ "$_is_spoke" = 1 ]]; then
  PROFILE_EFFECTIVE="spoke"
  _profile_why="derived: remote anchor; unit selection unchanged, so every unit this image enables still runs"
  prov PROFILE_EFFECTIVE derived
else
  PROFILE_EFFECTIVE="standalone"; _profile_why="derived: no remote anchor"
  prov PROFILE_EFFECTIVE derived
fi
echo "[gen-env] profile: ${PROFILE_EFFECTIVE} (${_profile_why})" >&2
DISCOVERY_VESSEL_ENDPOINT="${DISCOVERY_VESSEL_ENDPOINT:-$DISCOVERY_ENDPOINT}"
ACTIVITY_API_ENDPOINT="${ACTIVITY_API_ENDPOINT:-http://127.0.0.1:8080}"
ACTIVITY_API_URL="${ACTIVITY_API_URL:-$ACTIVITY_API_ENDPOINT}"
PRODUCER_DISCOVERY_ENDPOINT="${PRODUCER_DISCOVERY_ENDPOINT:-$ACTIVITY_API_ENDPOINT}"
resolve_retiring_alias SUBSTRATE_ENDPOINT METABOB_ENDPOINT
METABOB_ENDPOINT="${METABOB_ENDPOINT:-$ACTIVITY_API_ENDPOINT}"
SUBSTRATE_ENDPOINT="$METABOB_ENDPOINT"
if [ -n "${PEER_MULTIADDR:-}" ] && [ -z "${IDENTITY_VESSEL_URL:-}" ] && [ -z "${HUB_DISCOVERY_URL:-}" ]; then IDENTITY_VESSEL_URL="http://127.0.0.1:8401/identity"; fi
IDENTITY_VESSEL_URL="${IDENTITY_VESSEL_URL:-http://127.0.0.1:8101}"
IDENTITY_ENDPOINT="${IDENTITY_ENDPOINT:-$IDENTITY_VESSEL_URL}"
if [[ -z "${HUB_DISCOVERY_URL:-}" && "$_is_spoke" != "1" ]]; then
  case ",$(printf '%s' "${ENABLED_ROLES:-}" | tr -d '[:space:]'),:${PROFILE:-}" in
    *,hub,*|*:hub|*:hub-minimal)
             HUB_DISCOVERY_URL="http://localhost:8100"
             prov HUB_DISCOVERY_URL derived ;;
  esac
fi
HUB_DISCOVERY_URL="${HUB_DISCOVERY_URL:-}"
FED_SUBSTRATE_ID="${FED_SUBSTRATE_ID:-}"
RELAY_MULTIADDR="${RELAY_MULTIADDR:-}"
PEER_DISCOVERY_ENDPOINTS_EXPLICIT="${PEER_DISCOVERY_ENDPOINTS:-$(persisted_secret PEER_DISCOVERY_ENDPOINTS)}"
PEER_DISCOVERY_ENDPOINTS="${PEER_DISCOVERY_ENDPOINTS_EXPLICIT:-${HUB_DISCOVERY_URL}}"
PEER_CREDENTIALS="${PEER_CREDENTIALS:-$(persisted_secret PEER_CREDENTIALS)}"
PEER_CREDENTIALS_FILE="${PEER_CREDENTIALS_FILE:-/workspace/.peer-credentials}"
_peer_file_val() {
  local _v=""
  [[ -f "$PEER_CREDENTIALS_FILE" ]] && _v="$(grep -m1 "^$1=" "$PEER_CREDENTIALS_FILE" | cut -d= -f2- || true)"
  _v="${_v#\"}"; _v="${_v%\"}"
  printf '%s' "$_v"
}
[[ -n "$PEER_CREDENTIALS" ]] || PEER_CREDENTIALS="$(_peer_file_val PEER_CREDENTIALS)"
PEER_KEY_NAMES=""
for _pair in ${PEER_CREDENTIALS//,/ }; do
  _pn="${_pair#*=}"
  if [[ ! "$_pn" =~ ^[A-Z][A-Z0-9_]*_API_KEY$ ]] || [[ "$_pn" == METABOB_API_KEY || "$_pn" == SUBSTRATE_API_KEY || "$_pn" == HUB_API_KEY ]]; then
    echo "[gen-env] WARNING: PEER_CREDENTIALS maps ${_pair%%=*} to '${_pn}', which is not a peer key name (<NAME>_API_KEY); ignored" >&2
    continue
  fi
  _pv="${!_pn:-}"
  [[ -n "$_pv" ]] || _pv="$(persisted_secret "$_pn")"
  [[ -n "$_pv" ]] || _pv="$(_peer_file_val "$_pn")"
  if [[ -z "$_pv" ]]; then
    echo "[gen-env] WARNING: PEER_CREDENTIALS maps ${_pair%%=*} to ${_pn}, but no value for ${_pn} is set (environment, secrets or ${PEER_CREDENTIALS_FILE}); that peer gets the default credential" >&2
    continue
  fi
  printf -v "$_pn" '%s' "$_pv"
  PEER_KEY_NAMES="${PEER_KEY_NAMES} ${_pn}"
done
PEER_FANOUT_MODE="${PEER_FANOUT_MODE:-union}"
MAX_PEER_DEPTH="${MAX_PEER_DEPTH:-$(persisted_secret MAX_PEER_DEPTH)}"
FEDERATION_PEER_AUTH_MODE="${FEDERATION_PEER_AUTH_MODE:-$(persisted_secret FEDERATION_PEER_AUTH_MODE)}"
FEDERATION_SIGNING_SECRET="${FEDERATION_SIGNING_SECRET:-$(persisted_secret FEDERATION_SIGNING_SECRET)}"
for _pinned in RATE_LIMIT_ALLOWLIST_IPS SURREALDB_NAMESPACE SURREALDB_DATABASE SURREALDB_USERNAME \
  EMBEDDING_MODEL_DIR EMBEDDING_PRIOR_ENABLED EMBEDDING_PRIOR_OBSERVER_ENABLED TRACE_RETENTION_ENABLED TRACE_RETENTION_DRY_RUN TRACE_RETENTION_DEFAULT_SUCCESS_CAP \
  TRACE_RETENTION_DEFAULT_FAILURE_CAP TRACE_STORE_CAP TRACE_RETENTION_GLOBAL_CEILING_ENABLED TRACE_STORE_HOT_WINDOW_DAYS TRACE_STORE_RESERVOIR_PER_ACTIVITY OBSIDIAN_PLUGIN_ENDPOINT; do
  eval "_pv=\${$_pinned:-}"
  [ -n "$_pv" ] || continue
  echo "[gen-env] NOTE: $_pinned is pinned by gen-env; the supplied value is IGNORED." >&2
  echo "[gen-env]       To change it, edit gen-env.sh — it is not settable through -e/compose." >&2
done
case "${MITOSIS_DIRECT_PUSH:-}" in
  ""|1) : ;;
  0) echo "[gen-env] landing kill switch ENGAGED (MITOSIS_DIRECT_PUSH=0): no autonomous landing is committed, pushed or handed to host sync" >&2 ;;
  *) echo "[gen-env] WARNING: MITOSIS_DIRECT_PUSH='${MITOSIS_DIRECT_PUSH}' is neither 0 nor 1: direct push is off, but the kill switch is NOT engaged (host-sync intents are still recorded)." >&2
     echo "[gen-env]   Set 0 to stop every landing, or 1 (or unset) to let landings proceed." >&2 ;;
esac
_manifest_launch=0
[[ -n "${SUBSTRATE_PORT_PREFIX+present}" ]] && _manifest_launch=1
_hub_selected=0
case ",$(printf '%s' "${ENABLED_ROLES:-}" | tr -d '[:space:]'),:${PROFILE:-}" in
  *,hub,*|*:hub|*:hub-minimal) _hub_selected=1 ;;
esac
if [[ -n "${RELAY_ANNOUNCE_PORT:-}" ]]; then
  :
elif [[ -n "${RELAY_PORT:-}" ]]; then
  RELAY_ANNOUNCE_PORT="$RELAY_PORT"; prov RELAY_ANNOUNCE_PORT derived
elif [[ -n "${SUBSTRATE_PORT_PREFIX:-}" ]]; then
  RELAY_ANNOUNCE_PORT="${SUBSTRATE_PORT_PREFIX}333"; prov RELAY_ANNOUNCE_PORT derived
elif [[ "$_manifest_launch" = 1 && "$_hub_selected" = 1 ]]; then
  RELAY_ANNOUNCE_PORT="18333"; prov RELAY_ANNOUNCE_PORT derived
else
  case "${PROFILE:-}" in
    hub|hub-minimal) RELAY_ANNOUNCE_PORT="18333"; prov RELAY_ANNOUNCE_PORT derived ;;
    *)               RELAY_ANNOUNCE_PORT="" ;;
  esac
fi
if [[ "$_hub_selected" = 1 ]]; then
  if [[ -z "${RELAY_ANNOUNCE_PORT:-}" ]]; then
    echo "[gen-env] WARNING: this hub's relay announces its container port 30333 (no RELAY_PORT, SUBSTRATE_PORT_PREFIX or manifest launch to derive the published port from)." >&2
    echo "[gen-env]   Spokes on other hosts reach it only if 30333 is published 1:1; otherwise set RELAY_PORT to the published host port." >&2
  elif [[ -z "${PUBLIC_IP:-}${FED_PUBLIC_IP:-}" ]]; then
    echo "[gen-env] WARNING: this hub has no PUBLIC_IP, so its relay announces its container interface address on 30333 and ignores RELAY_ANNOUNCE_PORT=${RELAY_ANNOUNCE_PORT}." >&2
    echo "[gen-env]   /bootstrap hands that address to spokes; only spokes on the same container network can dial it." >&2
    echo "[gen-env]   Set PUBLIC_IP to the address spokes on other hosts reach, and the published port is announced." >&2
  fi
fi
mkdir -p /workspace
if [[ "$_fresh_volume" = 1 && ! -e /workspace/push-policy.json ]]; then
  _pp_tmp="/workspace/push-policy.json.$$.tmp"
  jq -n --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{
      promotion: {granted: false},
      shared_targets: [],
      set_by: "bootstrap",
      set_at: $at,
      reason: "initial policy of a new install: landings are scoped to SUBSTRATE_REPO_OWNER until a promotion is earned"
    }' > "$_pp_tmp" && mv "$_pp_tmp" /workspace/push-policy.json \
    && echo "[gen-env] new install: wrote the initial pushPolicy (landings scoped to the repo owner; no promotion)" >&2 \
    || { rm -f "$_pp_tmp"; echo "[gen-env] WARNING: could not write /workspace/push-policy.json; this volume stays grandfathered until a pushPolicy is recorded" >&2; }
fi
_env_escape() { printf '%s' "${1-}" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
VLLM_ENDPOINTS="$(_env_escape "${VLLM_ENDPOINTS:-}")"
LLM_ARMS="$(_env_escape "${LLM_ARMS:-}")"
cat > /etc/substrate/env <<EOF
JWT_SECRET="${JWT_SECRET}"
SURREAL_PASS="${SURREAL_PASS}"
METABOB_API_KEY="${METABOB_API_KEY}"
SUBSTRATE_API_KEY="${SUBSTRATE_API_KEY}"
ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-}"
OPENAI_API_KEY="${OPENAI_API_KEY:-}"
OPENAI_BASE_URL="${OPENAI_BASE_URL:-}"
CHUTES_API_KEY="${CHUTES_API_KEY:-}"
OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-}"
GOOGLE_API_KEY="${GOOGLE_API_KEY:-}"
GROQ_API_KEY="${GROQ_API_KEY:-}"
MISTRAL_API_KEY="${MISTRAL_API_KEY:-}"
RUNPOD_API_KEY="${RUNPOD_API_KEY:-}"
RUNPOD_ENDPOINT_ID="${RUNPOD_ENDPOINT_ID:-}"
RUNPOD_MODELS="${RUNPOD_MODELS:-}"
RUNPOD_COST_PER_MTOK="${RUNPOD_COST_PER_MTOK:-}"
VLLM_BASE_URL="${VLLM_BASE_URL:-}"
VLLM_MODELS="${VLLM_MODELS:-}"
VLLM_API_KEY="${VLLM_API_KEY:-}"
VLLM_ENDPOINTS="${VLLM_ENDPOINTS:-}"
ROUTE_EDIT_INTENT_TO_COMPOSE="${ROUTE_EDIT_INTENT_TO_COMPOSE:-}"
LLM_DEFAULT_MODEL="${LLM_DEFAULT_MODEL:-$(persisted_secret LLM_DEFAULT_MODEL)}"
SUBSTRATE_ROOT="${SUBSTRATE_ROOT:-/workspace/git/super-repo}"
WORKSPACE_ROOT="${WORKSPACE_ROOT:-${SUBSTRATE_ROOT}}"
SUBSTRATE_RUN_DIR="${SUBSTRATE_RUN_DIR:-/workspace/active-scripts}"
GITHUB_TOKEN="${GITHUB_TOKEN:-$(persisted_secret GITHUB_TOKEN)}"
SUBSTRATE_GIT_PAT="${SUBSTRATE_GIT_PAT}"
SUBSTRATE_GIT_AUTHOR_NAME="${SUBSTRATE_GIT_AUTHOR_NAME}"
SUBSTRATE_GIT_AUTHOR_EMAIL="${SUBSTRATE_GIT_AUTHOR_EMAIL}"
MITOSIS_DIRECT_PUSH="${MITOSIS_DIRECT_PUSH:-1}"
SUBSTRATE_UPDATE_CHANNEL="${SUBSTRATE_UPDATE_CHANNEL:-canary}"
SUBSTRATE_ACCEPTANCE="${SUBSTRATE_ACCEPTANCE:-}"
MITOSIS_RUNTIME_DIR=${MITOSIS_RUNTIME_DIR:-/vessels}
MITOSIS_PUSH_CLONE_DIR=${MITOSIS_PUSH_CLONE_DIR:-/workspace/git/vessels}
LOCAL_TOOLS_VESSEL_API_KEY=${LOCAL_TOOLS_VESSEL_API_KEY}
RIBOSOME_VESSEL_API_KEY=${RIBOSOME_VESSEL_API_KEY}
CONCEPT_DB_API_KEY=${CONCEPT_DB_API_KEY}
RATE_LIMIT_ALLOWLIST_IPS=127.0.0.1,unknown
SURREALDB_URL="${SURREALDB_URL:-http://127.0.0.1:8000}"
SURREALDB_NAMESPACE=activity-system
SURREALDB_DATABASE=learning_loop
SURREALDB_USERNAME=root
SURREALDB_PASSWORD=${SURREAL_PASS}
REDIS_URL="${REDIS_URL:-redis://127.0.0.1:6379}"
DISCOVERY_ENDPOINT="${DISCOVERY_ENDPOINT}"
DISCOVERY_VESSEL_ENDPOINT="${DISCOVERY_VESSEL_ENDPOINT}"
ACTIVITY_API_ENDPOINT="${ACTIVITY_API_ENDPOINT}"
ACTIVITY_API_URL="${ACTIVITY_API_URL}"
PRODUCER_DISCOVERY_ENDPOINT="${PRODUCER_DISCOVERY_ENDPOINT}"
METABOB_ENDPOINT="${METABOB_ENDPOINT}"
SUBSTRATE_ENDPOINT="${SUBSTRATE_ENDPOINT}"
IDENTITY_VESSEL_URL="${IDENTITY_VESSEL_URL}"
IDENTITY_ENDPOINT="${IDENTITY_ENDPOINT}"
HUB_DISCOVERY_URL="${HUB_DISCOVERY_URL}"
FED_SUBSTRATE_ID="${FED_SUBSTRATE_ID}"
FED_VESSEL_ID="${FED_VESSEL_ID}"
RELAY_MULTIADDR="${RELAY_MULTIADDR}"
PEER_MULTIADDR="${PEER_MULTIADDR:-}"
FED_EXTRA_SHAPE="${FED_EXTRA_SHAPE:-}"
PEER_DISCOVERY_ENDPOINTS="${PEER_DISCOVERY_ENDPOINTS}"
PEER_CREDENTIALS="${PEER_CREDENTIALS}"
PEER_FANOUT_MODE="${PEER_FANOUT_MODE}"
EMBEDDING_MODEL_DIR=/vessels/activity-api/src/assets/models/all-MiniLM-L6-v2
EMBEDDING_PRIOR_ENABLED=true
EMBEDDING_PRIOR_OBSERVER_ENABLED=false
TRACE_RETENTION_ENABLED=true
TRACE_RETENTION_DRY_RUN=false
TRACE_RETENTION_DEFAULT_SUCCESS_CAP=600
TRACE_RETENTION_DEFAULT_FAILURE_CAP=2000
TRACE_STORE_CAP=150000
TRACE_RETENTION_GLOBAL_CEILING_ENABLED=true
TRACE_STORE_HOT_WINDOW_DAYS=3
TRACE_STORE_RESERVOIR_PER_ACTIVITY=25
OBSIDIAN_PLUGIN_ENDPOINT=http://127.0.0.1:27182
EOF
chmod 600 /etc/substrate/env
echo "[gen-env] wrote /etc/substrate/env"
printf 'LLM_DEFAULT_MODEL=%s\n' "${LLM_OPUS_MODEL:-claude-opus-4-8}"          > /etc/substrate/llm-opus.env
printf 'LLM_DEFAULT_MODEL=%s\n' "${LLM_HAIKU_MODEL:-claude-haiku-4-5-20251001}" > /etc/substrate/llm-haiku.env
printf 'LLM_DEFAULT_MODEL=%s\n' "${LLM_GOOGLE_MODEL:-gemini-2.5-flash}"          > /etc/substrate/llm-google.env
chmod 600 /etc/substrate/llm-opus.env /etc/substrate/llm-haiku.env /etc/substrate/llm-google.env
echo "[gen-env] wrote per-model llm-resolver env files (opus, haiku, google)"
{
  echo "SUBSTRATE_REPO_OWNER=\"$(_env_escape "${SUBSTRATE_REPO_OWNER:-AviGopal}")\""
  [ -n "${ENABLED_ROLES:-}" ]       && echo "ENABLED_ROLES=\"$(_env_escape "${ENABLED_ROLES}")\""
  [ -n "${ENABLED_EXTRA_VESSELS:-}" ] && echo "ENABLED_EXTRA_VESSELS=\"$(_env_escape "${ENABLED_EXTRA_VESSELS}")\""
  [ -n "${PROFILE:-}" ]             && echo "PROFILE=\"$(_env_escape "${PROFILE}")\""
  [ -n "${ENABLED_VESSELS:-}" ]     && echo "ENABLED_VESSELS=\"$(_env_escape "${ENABLED_VESSELS}")\""
  [ -n "${DISABLED_VESSELS:-}" ]    && echo "DISABLED_VESSELS=\"$(_env_escape "${DISABLED_VESSELS}")\""
  [ -n "${SUBSTRATE_BIND_HOST:-}" ] && echo "SUBSTRATE_BIND_HOST=\"$(_env_escape "${SUBSTRATE_BIND_HOST}")\""
  [ -n "${SUBSTRATE_PUSH_VESSELS:-}" ] && echo "SUBSTRATE_PUSH_VESSELS=\"$(_env_escape "${SUBSTRATE_PUSH_VESSELS}")\""
  [ -n "${GAP_STORE_ENDPOINT:-}" ] && echo "GAP_STORE_ENDPOINT=\"$(_env_escape "${GAP_STORE_ENDPOINT}")\""
  [ -n "${MAX_PEER_DEPTH:-}" ]             && echo "MAX_PEER_DEPTH=\"$(_env_escape "${MAX_PEER_DEPTH}")\""
  [ -n "${FEDERATION_PEER_AUTH_MODE:-}" ]  && echo "FEDERATION_PEER_AUTH_MODE=\"$(_env_escape "${FEDERATION_PEER_AUTH_MODE}")\""
  echo "PROFILE_EFFECTIVE=\"$(_env_escape "${PROFILE_EFFECTIVE}")\""
  _name_out="$_name_in"
  if [ -z "$_name_out" ] && [ -n "${SUBSTRATE_NAME:-}" ] && [ -z "$_alias_ctr$_alias_ws$_alias_sr" ]; then _name_out="$SUBSTRATE_NAME"; fi
  [ -n "$_name_out" ] && echo "SUBSTRATE_NAME=\"$(_env_escape "${_name_out}")\""
  if [ -n "${SUBSTRATE_NAME:-}${LIVE_NAME:-}${SUBSTRATE_CONTAINER:-}${WORKSPACE_VOLUME:-}${SURREAL_VOLUME:-}" ]; then echo "SUBSTRATE_CONTAINER_NAME=\"$(_env_escape "${SUBSTRATE_CONTAINER_NAME}")\""; fi
  [ -n "${SUBSTRATE_PORT_PREFIX:-}" ] && echo "SUBSTRATE_PORT_PREFIX=\"${SUBSTRATE_PORT_PREFIX}\""
  [ -n "${RELAY_PORT:-}" ]            && echo "RELAY_PORT=\"${RELAY_PORT}\""
  [ -n "${RELAY_ANNOUNCE_PORT:-}" ]   && echo "RELAY_ANNOUNCE_PORT=\"${RELAY_ANNOUNCE_PORT}\""
  [ -n "${HUMAN_SURFACE_PUBLIC_URL:-}" ] && echo "HUMAN_SURFACE_PUBLIC_URL=\"$(_env_escape "${HUMAN_SURFACE_PUBLIC_URL}")\""
  PUB="${PUBLIC_IP:-${FED_PUBLIC_IP:-}}"
  _pub_prefix="${SUBSTRATE_PORT_PREFIX:-18}"
  if [ -n "$PUB" ]; then
    echo "PUBLIC_IP=\"$(_env_escape "${PUB}")\""
    echo "DISCOVERY_PUBLIC_URL=${DISCOVERY_PUBLIC_URL:-http://${PUB}:${DISCOVERY_PUBLIC_PORT:-${_pub_prefix}100}}"
    echo "IDENTITY_PUBLIC_URL=${IDENTITY_PUBLIC_URL:-http://${PUB}:${IDENTITY_PUBLIC_PORT:-${_pub_prefix}101}}"
    echo "ACTIVITY_PUBLIC_URL=${ACTIVITY_PUBLIC_URL:-http://${PUB}:${ACTIVITY_PUBLIC_PORT:-${_pub_prefix}080}}"
  fi
} >> /etc/substrate/env
_rt_fail=0
if ! env -i sh -c 'set -a; . /etc/substrate/env' >/dev/null 2>&1; then
  echo "[gen-env] WARNING: /etc/substrate/env is NOT PARSEABLE by sh." >&2
  echo "[gen-env]   systemd EnvironmentFile= and every consumer stop reading at the bad line," >&2
  echo "[gen-env]   so variables AFTER it silently vanish. Offending line:" >&2
  env -i sh -c 'set -a; . /etc/substrate/env' 2>&1 | sed 's/^/[gen-env]     /' >&2
  _rt_fail=$((_rt_fail+1))
fi
for _rt_n in VLLM_ENDPOINTS LLM_ARMS; do
  _rt_got="$(env -i sh -c 'set -a; . /etc/substrate/env 2>/dev/null; eval "printf %s \"\${'"$_rt_n"':-}\""' 2>/dev/null || true)"
  [ -n "$_rt_got" ] || continue
  if ! printf '%s' "$_rt_got" | jq -e . >/dev/null 2>&1; then
    echo "[gen-env] WARNING: $_rt_n does not survive /etc/substrate/env as valid JSON." >&2
    echo "[gen-env]   its consumer parses this and falls back to NO arms, warning only in the journal." >&2
    _rt_fail=$((_rt_fail+1))
  fi
done
[ "$_rt_fail" -eq 0 ] || echo "[gen-env] $_rt_fail value(s) failed the round-trip check" >&2
# carried through untouched.
_SECRETS_TMP="$(mktemp "$SECRETS_STORE.tmp.XXXXXX")"
cat > "$_SECRETS_TMP" <<SECRETS
# Substrate internal secrets — auto-generated on first run, reused on restart.
# DO NOT commit this file. Add workspace/.substrate-secrets to .gitignore.
JWT_SECRET=${JWT_SECRET}
SURREAL_PASS=${SURREAL_PASS}
API_KEY_SECRET=${API_KEY_SECRET}
FED_SUBSTRATE_ID=${FED_SUBSTRATE_ID}
METABOB_API_KEY=${METABOB_API_KEY}
SUBSTRATE_ADMIN_KEY=${SUBSTRATE_ADMIN_KEY:-}
SUBSTRATE_GIT_PAT=${SUBSTRATE_GIT_PAT}
# The PREVIOUS signing secret is the key-rotation window: keys issued under it
# stay valid until they are re-issued. It was READ here at boot
# (persisted_secret API_KEY_SECRET_PREVIOUS) and never written, so the window
# vanished on the first recreate without -e and every key minted under the old
# secret began failing validation with no warning and no log line.
API_KEY_SECRET_PREVIOUS=${API_KEY_SECRET_PREVIOUS:-}
API_KEY_SECRET_SHA256=${API_KEY_SECRET_SHA256}
# GITHUB_TOKEN sat beside SUBSTRATE_GIT_PAT in every launch recipe but was in
# neither this list nor RECREATE_CARRY, so a recreate kept the PAT and silently
# dropped the token. LLM_DEFAULT_MODEL had the same asymmetry against the
# provider keys it accompanies: the key survived, the model pin did not.
GITHUB_TOKEN=${GITHUB_TOKEN:-}
LLM_DEFAULT_MODEL=${LLM_DEFAULT_MODEL:-}
# Additive vessel selection. gen-env has always READ this via persisted_secret,
# and its own comment claimed it was "persisted in the secrets store so it
# survives a bare restart/recreate" — nothing ever wrote it. Combined with no
# make lane passing it, the knob had no working delivery path at all.
ENABLED_EXTRA_VESSELS=${ENABLED_EXTRA_VESSELS:-}
# (3) provider-secret spot — round-trip provider keys so a container recreate
# without -e keeps them. NB: this heredoc OVERWRITES the file, so every durable
# secret MUST be listed here or it is lost on the next gen-env run.
ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY:-}
OPENAI_API_KEY=${OPENAI_API_KEY:-}
OPENAI_BASE_URL=${OPENAI_BASE_URL:-}
CHUTES_API_KEY=${CHUTES_API_KEY:-}
OPENROUTER_API_KEY=${OPENROUTER_API_KEY:-}
GOOGLE_API_KEY=${GOOGLE_API_KEY:-}
GROQ_API_KEY=${GROQ_API_KEY:-}
MISTRAL_API_KEY=${MISTRAL_API_KEY:-}
RUNPOD_API_KEY=${RUNPOD_API_KEY:-}
RUNPOD_ENDPOINT_ID=${RUNPOD_ENDPOINT_ID:-}
RUNPOD_MODELS=${RUNPOD_MODELS:-}
RUNPOD_COST_PER_MTOK=${RUNPOD_COST_PER_MTOK:-}
VLLM_BASE_URL=${VLLM_BASE_URL:-}
VLLM_MODELS=${VLLM_MODELS:-}
VLLM_API_KEY=${VLLM_API_KEY:-}
VLLM_ENDPOINTS=${VLLM_ENDPOINTS:-}
# Operator-explicit discovery peer list (hub-side resolve fan-out). Only the
# explicit value round-trips; a hub-derived spoke default is re-derived each run.
PEER_DISCOVERY_ENDPOINTS=${PEER_DISCOVERY_ENDPOINTS_EXPLICIT:-}
# Per-peer credential map (names only, operator-explicit).
PEER_CREDENTIALS=${PEER_CREDENTIALS:-}
# Peer-federation settings applied post-boot by deploy-remote.sh. Persisted so
# they survive the truncating rewrite of /etc/substrate/env on the next boot.
# Note the 2026-08-08 incident recorded above: these two names were in an OLDER
# revision of this list, and dropping them was half of what took the hub down.
MAX_PEER_DEPTH=${MAX_PEER_DEPTH:-}
FEDERATION_PEER_AUTH_MODE=${FEDERATION_PEER_AUTH_MODE:-}
FEDERATION_SIGNING_SECRET=${FEDERATION_SIGNING_SECRET:-}
SECRETS
if [[ -n "${_owner_persist:-}" ]]; then printf 'SUBSTRATE_REPO_OWNER=%s\n' "$_owner_persist" >> "$_SECRETS_TMP"; fi
if [[ -f "$SECRETS_STORE" ]]; then
  _known="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "$_SECRETS_TMP" | tr -d '=' || true)"
  _carried=0
  _dropped=0
  while IFS= read -r _line; do
    case "$_line" in ''|'#'*) continue ;; esac
    _k="${_line%%=*}"
    [[ "$_k" == "$_line" ]] && continue
    [[ ! "$_k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && continue
    case "$_k" in
      HUB_DISCOVERY_URL|DISCOVERY_ENDPOINT|DISCOVERY_VESSEL_ENDPOINT|\
      IDENTITY_VESSEL_URL|IDENTITY_ENDPOINT|\
      ACTIVITY_API_ENDPOINT|ACTIVITY_API_URL|PRODUCER_DISCOVERY_ENDPOINT|\
      METABOB_ENDPOINT|SUBSTRATE_ENDPOINT|RELAY_MULTIADDR)
        _dropped=$((_dropped + 1))
        echo "[gen-env] dropped stale routing anchor from persisted secrets: $_k (anchors are re-derived each boot, never persisted)" >&2
        continue
        ;;
    esac
    if ! printf '%s\n' "$_known" | grep -qx "$_k"; then
      printf '%s\n' "$_line" >> "$_SECRETS_TMP"
      _carried=$((_carried + 1))
      echo "[gen-env] carried over unrecognised persisted secret: $_k" >&2
    fi
  done < "$SECRETS_STORE"
  cp -p "$SECRETS_STORE" "$SECRETS_STORE.prev" 2>/dev/null || true
  chmod 600 "$SECRETS_STORE.prev" 2>/dev/null || true
  [[ "$_carried" -gt 0 ]] && echo "[gen-env] merged $_carried secret(s) this revision does not emit" >&2
  [[ "$_dropped" -gt 0 ]] && echo "[gen-env] dropped $_dropped persisted routing anchor(s); the copy kept in .substrate-secrets.prev is the only record" >&2
fi
chmod 600 "$_SECRETS_TMP"
mv -f "$_SECRETS_TMP" "$SECRETS_STORE"
chmod 600 "$SECRETS_STORE"
echo "[gen-env] persisted secrets to $SECRETS_STORE"
_rss=""
for _c in "$(dirname "$0")/render-secret-scope.sh" /usr/local/bin/render-secret-scope; do [ -x "$_c" ] && { _rss="$_c"; break; }; done
if [ -z "$_rss" ]; then
  echo "[gen-env] ERROR: render-secret-scope is not installed. The trust-root secrets are no longer written to /etc/substrate/env; without the renderer identity-vessel cannot start." >&2
  exit 1
fi
for _pk in $PEER_KEY_NAMES; do export "$_pk"; done
if ! API_KEY_SECRET="$API_KEY_SECRET" API_KEY_SECRET_PREVIOUS="${API_KEY_SECRET_PREVIOUS:-}" SUBSTRATE_ADMIN_KEY="${SUBSTRATE_ADMIN_KEY:-}" FEDERATION_SIGNING_SECRET="${FEDERATION_SIGNING_SECRET:-}" \
     PEER_CREDENTIALS="${PEER_CREDENTIALS:-}" "$_rss" --mode values --retire-legacy --env-dir /etc/substrate; then
  echo "[gen-env] ERROR: rendering the scoped secret files failed; refusing to boot with consumers that cannot load them." >&2
  exit 1
fi
{
  echo "# Provenance of /etc/substrate/env, written by gen-env.sh at boot."
  echo "# source: env=operator-supplied | persisted=/workspace/.substrate-private/substrate-secrets"
  echo "#         generated=minted this boot | derived=computed from another value"
  echo "# Absent from this file = UNATTRIBUTED: either a hardcoded literal, or a"
  echo "# mint site gen-env.sh does not yet instrument. Absence is not evidence of"
  echo "# a literal — readers must report it as unrecorded, never as hardcoded."
  {
    sort -u "$PROV_TMP" 2>/dev/null || true
    for _n in $_ENV_SUPPLIED; do printf '%s=env\n' "$_n"; done
  } | awk -F= '
      { src[$1] = ($2 == "env" ? "env" : (src[$1] == "env" ? "env" : $2)) }
      END { for (k in src) print k "=" src[k] }
    ' | sort
} > "$PROVENANCE_FILE" 2>/dev/null || true
chmod 644 "$PROVENANCE_FILE" 2>/dev/null || true
rm -f "$PROV_TMP" 2>/dev/null || true
echo "[gen-env] wrote provenance to $PROVENANCE_FILE"
