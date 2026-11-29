#!/usr/bin/env bash
set -a
SECRETS_FILE="${SECRETS_FILE:-/workspace/.substrate-private/substrate-secrets}"
[[ -f "$SECRETS_FILE" ]] && source "$SECRETS_FILE" || true
ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-}"
OPENAI_API_KEY="${OPENAI_API_KEY:-}"
OPENAI_BASE_URL="${OPENAI_BASE_URL:-}"
LLM_DEFAULT_MODEL="${LLM_DEFAULT_MODEL:-}"
JWT_SECRET="${JWT_SECRET:-$(openssl rand -hex 32)}"
SURREAL_PASS="${SURREAL_PASS:-$(openssl rand -hex 16)}"
METABOB_API_KEY="${METABOB_API_KEY:-$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 32)}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
SUBSTRATE_GIT_PAT="${SUBSTRATE_GIT_PAT:-}"
FEDERATION_SIGNING_SECRET="${FEDERATION_SIGNING_SECRET:-$(openssl rand -hex 32)}"
FEDERATION_PEER_AUTH_MODE="${FEDERATION_PEER_AUTH_MODE:-hmac}"
set +a
if [[ "${SECRETS_PERSIST:-1}" == "1" ]]; then
  umask 077
  [ -d "$(dirname "$SECRETS_FILE")" ] || mkdir -p -m 0700 "$(dirname "$SECRETS_FILE")" 2>/dev/null || true
  _tmp="${SECRETS_FILE}.tmp.$$"
  {
    echo "# Substrate secrets — auto-generated on first run, reused on restart. DO NOT commit."
    echo "JWT_SECRET=${JWT_SECRET}"
    echo "SURREAL_PASS=${SURREAL_PASS}"
    echo "METABOB_API_KEY=${METABOB_API_KEY}"
    echo "SUBSTRATE_GIT_PAT=${SUBSTRATE_GIT_PAT}"
    echo "FEDERATION_SIGNING_SECRET=${FEDERATION_SIGNING_SECRET}"
    echo "FEDERATION_PEER_AUTH_MODE=${FEDERATION_PEER_AUTH_MODE}"
    if [[ -f "$SECRETS_FILE" ]]; then
      grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$SECRETS_FILE" 2>/dev/null | grep -vE '^(JWT_SECRET|SURREAL_PASS|METABOB_API_KEY|SUBSTRATE_API_KEY|SUBSTRATE_GIT_PAT|FEDERATION_SIGNING_SECRET|FEDERATION_PEER_AUTH_MODE)=' \
        | grep -vE \
        '^(HUB_DISCOVERY_URL|DISCOVERY_ENDPOINT|DISCOVERY_VESSEL_ENDPOINT|IDENTITY_VESSEL_URL|IDENTITY_ENDPOINT|ACTIVITY_API_ENDPOINT|ACTIVITY_API_URL|PRODUCER_DISCOVERY_ENDPOINT|METABOB_ENDPOINT|SUBSTRATE_ENDPOINT|RELAY_MULTIADDR)=' \
        || true
    fi
  } > "$_tmp"
  chmod 600 "$_tmp" 2>/dev/null || true
  mv -f "$_tmp" "$SECRETS_FILE"
  chmod 600 "$SECRETS_FILE" 2>/dev/null || true
fi
