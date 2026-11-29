#!/usr/bin/env bash
set -euo pipefail
TARGET="${1:?usage: deploy-remote.sh user@host   (deprecated — see deploy.sh --help)}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -n "${ANTHROPIC_API_KEY:-}" ] || { echo "[deploy-remote] ERROR: set ANTHROPIC_API_KEY (as this script always required; ~/.metabob is no longer read)" >&2; exit 1; }
ENVF="$(mktemp)"; trap 'rm -f "$ENVF"' EXIT; chmod 600 "$ENVF"
add() { if [ -n "${2:-}" ]; then printf '%s=%s\n' "$1" "$2" >> "$ENVF"; fi; }
for k in ANTHROPIC_API_KEY OPENAI_API_KEY OPENAI_BASE_URL LLM_DEFAULT_MODEL GOOGLE_API_KEY GROQ_API_KEY MISTRAL_API_KEY CHUTES_API_KEY OPENROUTER_API_KEY API_KEY_SECRET ALLOW_INSECURE_API_KEY_SECRET; do
  add "$k" "${!k:-}"
done
add SUBSTRATE_IMAGE "${IMAGE:-}"
for v in IDENTITY HUMAN_SURFACE; do add "${v}_PUBLISH_IP" 127.0.0.1; done
if [ "${RUN_RELAY:-0}" = 1 ]; then
  [ -n "${PUBLIC_IP:-}" ] || { echo "[deploy-remote] ERROR: RUN_RELAY=1 needs PUBLIC_IP=<vm public ipv4>" >&2; exit 1; }
  add ENABLED_ROLES full,hub
  add PUBLIC_IP "$PUBLIC_IP"
  add RELAY_PORT 30333
else add RELAY_PUBLISH_IP 127.0.0.1; fi
if [ -n "${PEER_DISCOVERY:-}" ]; then
  add PEER_DISCOVERY_ENDPOINTS "http://${PEER_DISCOVERY}"
  add MAX_PEER_DEPTH 1
  add FEDERATION_PEER_AUTH_MODE hmac
  add FEDERATION_SIGNING_SECRET "${FEDERATION_SIGNING_SECRET:-}"
fi
ARGS=(--env-file "$ENVF" --ship-image)
[ "${ADOPT:-0}" = 1 ] && ARGS+=(--adopt)
[ "${ACCEPT_PORTS:-0}" = 1 ] && ARGS+=(--accept-ports)
echo "[deploy-remote] DEPRECATED — running deploy.sh ${ARGS[*]} $TARGET" >&2
"$HERE/deploy.sh" "${ARGS[@]}" "$TARGET"
