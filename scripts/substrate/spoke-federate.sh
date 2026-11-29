#!/usr/bin/env bash
apikey_cfg() { [ -n "${1:-}" ] && printf 'header = "Authorization: ApiKey %s"\n' "$1"; return 0; }
set -euo pipefail
C="${1:?usage: spoke-federate.sh <container> <fed-substrate-id> [relay-multiaddr]}"
SID="${2:?FED_SUBSTRATE_ID required (unique per substrate in the hub namespace)}"
RELAY="${3:-}"
if command -v docker >/dev/null 2>&1 && docker inspect "$C" >/dev/null 2>&1; then
  cexec() { docker exec "$C" bash -c "$1"; }
  VESSEL_CTL="$(dirname "$0")/vessel-ctl.sh"
else
  cexec() { bash -c "$1"; }
  VESSEL_CTL="/usr/local/bin/vessel-ctl"
fi
HUB=$(cexec 'source /etc/substrate/env 2>/dev/null || true; echo "${HUB_DISCOVERY_URL:-}"')
[ -n "$HUB" ] || {
  echo "[spoke-federate] ERROR: container has no HUB_DISCOVERY_URL — boot it as a federated spoke first:"
  echo "  make up API_KEY=<hub-issued-key> DISCOVERY_ENDPOINT=http://<hub>:18100"
  exit 1
}
KEY=$(cexec 'source /etc/substrate/env 2>/dev/null || true; source /workspace/.substrate-private/substrate-secrets 2>/dev/null || true; echo "${METABOB_API_KEY:-}"')
hub_resolve() {
  curl -sm 10 -X POST "$HUB/resolve" -H 'Content-Type: application/json' -K <(apikey_cfg "$KEY") -d "$1"
}
if [ -z "$RELAY" ]; then
  RELAY=$(hub_resolve '{"pointer":{"type":"vesselCapability","shape":"federation_probe"}}' | jq -r '.content.vessels[]?.libp2p_multiaddr[]? // empty' | head -1 | sed 's#/p2p-circuit.*##')
  if [ -z "$RELAY" ]; then
    RELAY=$(curl -sm 10 "$HUB/bootstrap" | jq -r '.relay_multiaddrs[0] // empty' | sed 's#/p2p-circuit.*##')
    [ -n "$RELAY" ] && echo "[spoke-federate] derived relay from $HUB/bootstrap: $RELAY"
  else echo "[spoke-federate] derived relay from hub ingress: $RELAY"; fi
  if [ -z "$RELAY" ]; then
    echo "[spoke-federate] ERROR: no relay found for $HUB — neither a federation ingress row nor /bootstrap advertised one."
    echo "[spoke-federate]   check what the hub is publishing: curl -s $HUB/bootstrap | jq .relay_multiaddrs"
    echo "[spoke-federate]   an empty array means the hub runs no relay (deploy-hub.sh), not that this call failed."
    echo "[spoke-federate]   to pin one by hand: RELAY_MULTIADDR=<addr> (it goes stale when the relay restarts)"
    exit 1
  fi
fi
taken=$(hub_resolve '{"pointer":{"type":"vesselRegistry"}}' | jq -r '.content.vessels[]?.vesselId // empty' | grep -c "@${SID}\$" || true)
[ "${taken:-0}" -eq 0 ] || { echo "[spoke-federate] ERROR: FED_SUBSTRATE_ID '$SID' already present in hub registry — pick a unique id"; exit 1; }
cexec "
  upsert() { grep -q \"^\$1=\" /etc/substrate/env 2>/dev/null \
    && sed -i \"s|^\$1=.*|\$1=\\\"\$2\\\"|\" /etc/substrate/env \
    || echo \"\$1=\\\"\$2\\\"\" >> /etc/substrate/env; }
  upsert FED_SUBSTRATE_ID '$SID'
  # FED_VESSEL_ID seeds the libp2p keypair — it MUST be substrate-unique or
  # every spoke derives the identical peer id and fights over the reservation.
  upsert FED_VESSEL_ID 'federation-transport-vessel@$SID'
  upsert RELAY_MULTIADDR '$RELAY'
  upsert HUB_DISCOVERY_URL '$HUB'
"
"$VESSEL_CTL" install federation-transport-vessel --container "$C"
cexec 'systemctl restart federation-transport-vessel.service' || true
h=""; res=0
for _ in $(seq 1 30); do
  h=$(cexec 'curl -sm 2 http://127.0.0.1:8401/health 2>/dev/null' || true)
  if [ -n "$h" ]; then res=$(echo "$h" | jq -r '.transport.activeReservations // 0' 2>/dev/null || echo 0); [ "${res:-0}" -ge 1 ] 2>/dev/null && break; fi
  sleep 2
done
if [ -n "$h" ] && [ "${res:-0}" -ge 1 ] 2>/dev/null; then
  echo "[spoke-federate] transport joined (activeReservations=$res): $(echo "$h" | head -c 300)"
  echo "[spoke-federate] this substrate now mirrors its local registry into $HUB as <vessel>@$SID"
elif [ -n "$h" ]; then
  echo "[spoke-federate] WARNING: transport answers /health but holds NO relay reservation (activeReservations=$res) — it is NOT remotely visible. Check the relay multiaddr and: docker exec $C journalctl -u federation-transport-vessel -n 50"
  exit 1
else
  echo "[spoke-federate] WARNING: transport health not answering yet — check: docker exec $C journalctl -u federation-transport-vessel -n 50"
  exit 1
fi
