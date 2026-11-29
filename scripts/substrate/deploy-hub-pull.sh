#!/usr/bin/env bash
set -euo pipefail
TARGET="${1:?usage: deploy-hub-pull.sh user@host <public-ip>   (deprecated — see deploy.sh --help)}"
PUBLIC_IP="${2:?usage: deploy-hub-pull.sh user@host <public-ip>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -n "${ANTHROPIC_API_KEY:-}" ] || { echo "[deploy-hub-pull] ERROR: set ANTHROPIC_API_KEY (as this script always required; ~/.metabob is no longer read)" >&2; exit 1; }
SSH=(ssh -o StrictHostKeyChecking=accept-new); [ -n "${SSH_KEY:-}" ] && SSH+=(-i "$SSH_KEY")
if [ -z "${RELAY_MULTIADDR:-}" ]; then
  RELAY_MULTIADDR="$("${SSH[@]}" "$TARGET" \
    '{ journalctl -u federation-relay.service --no-pager 2>/dev/null; cat "$HOME/relay.log" 2>/dev/null; } \
       | grep -oE "/ip4/[^ \"]*p2p/[A-Za-z0-9]+" | tail -1' </dev/null 2>/dev/null || true)"
fi
ENVF="$(mktemp)"; trap 'rm -f "$ENVF"' EXIT; chmod 600 "$ENVF"
add() { if [ -n "${2:-}" ]; then printf '%s=%s\n' "$1" "$2" >> "$ENVF"; fi; }
for k in ANTHROPIC_API_KEY OPENAI_API_KEY OPENAI_BASE_URL LLM_DEFAULT_MODEL GOOGLE_API_KEY GROQ_API_KEY MISTRAL_API_KEY CHUTES_API_KEY OPENROUTER_API_KEY API_KEY_SECRET ALLOW_INSECURE_API_KEY_SECRET \
         RELAY_MULTIADDR FED_SUBSTRATE_ID ENABLED_EXTRA_VESSELS; do
  add "$k" "${!k:-}"
done
add SUBSTRATE_IMAGE "${IMAGE:-ghcr.io/${GHCR_OWNER:-avigopal}/substrate:dev}"
add ENABLED_ROLES hub
add SUBSTRATE_BIND_HOST 0.0.0.0
add SUBSTRATE_ROOT "${SUBSTRATE_ROOT:-/workspace/git/super-repo}"
add PUBLIC_IP "$PUBLIC_IP"
add FED_PUBLIC_IP "$PUBLIC_IP"
add HUB_DISCOVERY_URL "http://localhost:8100"
for v in DEV_VESSEL ANALYSIS CONCEPT_DB STATEFUL_UI HUMAN_SURFACE; do add "${v}_PUBLISH_IP" 127.0.0.1; done
if [ -n "${RELAY_MULTIADDR:-}" ]; then
  add DISABLED_VESSELS federation-relay.service
  add RELAY_PUBLISH_IP 127.0.0.1
else
  add RELAY_PORT 30333
  echo "[deploy-hub-pull] no host relay found — the relay runs in the container on host port 30333" >&2
fi
ARGS=(--env-file "$ENVF"
      --import-host-env GOOGLE_API_KEY,GROQ_API_KEY,MISTRAL_API_KEY,CHUTES_API_KEY,OPENROUTER_API_KEY,SUBSTRATE_GIT_PAT,SUBSTRATE_REPO_OWNER,RUNPOD_API_KEY,RUNPOD_ENDPOINT_ID,RUNPOD_MODELS,RUNPOD_COST_PER_MTOK)
[ "${ADOPT:-0}" = 1 ] && ARGS+=(--adopt)
[ "${ACCEPT_PORTS:-0}" = 1 ] && ARGS+=(--accept-ports)
echo "[deploy-hub-pull] DEPRECATED — running deploy.sh ${ARGS[*]} $TARGET" >&2
"$HERE/deploy.sh" "${ARGS[@]}" "$TARGET"
