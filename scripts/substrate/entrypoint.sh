#!/bin/bash
set -euo pipefail
case "${1:-}" in
  manifest|status|connect|install)
    _cmd="$1"
    _tool="/usr/local/bin/substrate-$_cmd"
    shift
    if [ ! -x "$_tool" ]; then
      echo "[substrate] $(basename "$_tool") is not in this image revision; pull a newer image to use '$_cmd'." >&2
      exit 127
    fi
    exec "$_tool" "$@"
    ;;
esac
echo "[substrate] generating /etc/substrate/env"
/usr/local/bin/gen-env
FLEET_DIR=/workspace/substrate/fleet
mkdir -p "$FLEET_DIR"
mkdir -p -m 0700 /workspace/.gate
mkdir -p -m 0755 /workspace/.gate-public /workspace/active-scripts
mkdir -p -m 0700 /etc/substrate/private
/usr/local/bin/identity-keys-dir || echo "[substrate] identity key directory not made: identity cannot create an org root on this node"
for f in vessels.inventory.json vessels.manifest.json; do
  if [ ! -f "$FLEET_DIR/$f" ] && [ -f "/usr/local/share/substrate/$f" ]; then
    cp "/usr/local/share/substrate/$f" "$FLEET_DIR/$f"
    echo "[substrate] seeded $FLEET_DIR/$f from image default"
  fi
done
if [ -x /usr/local/bin/apply-inventory ]; then
  echo "[substrate] applying vessel inventory selection"
  set -a; . /etc/substrate/env 2>/dev/null || true; set +a
  if ! /usr/local/bin/apply-inventory; then
    if [ -n "${PROFILE:-}${ENABLED_ROLES:-}${ENABLED_VESSELS:-}${ENABLED_EXTRA_VESSELS:-}${DISABLED_VESSELS:-}" ]; then
      echo "[substrate] FATAL: apply-inventory failed while a vessel selection was requested." >&2
      echo "[substrate] FATAL: PROFILE='${PROFILE:-}' ENABLED_ROLES='${ENABLED_ROLES:-}' ENABLED_VESSELS='${ENABLED_VESSELS:-}' ENABLED_EXTRA_VESSELS='${ENABLED_EXTRA_VESSELS:-}' DISABLED_VESSELS='${DISABLED_VESSELS:-}'" >&2
      echo "[substrate] FATAL: refusing to boot the full baked fleet in place of the requested subset. Fix the selection (see the error above) and restart." >&2
      exit 1
    fi
    echo "[substrate] apply-inventory failed; no selection was requested, so keeping all units (default topology)"
  fi
fi
set -a; . /etc/substrate/env 2>/dev/null || true; set +a
# The replay itself is installed-replay.sh (restore, retire a vessel that became a baked unit, skip the rest). Called
if [ -x /usr/local/bin/installed-replay ]; then
  FLEET_DIR="$FLEET_DIR" DISABLED_VESSELS="${DISABLED_VESSELS:-}" /usr/local/bin/installed-replay \
    || echo "[substrate] installed.json: the replay failed — boot continues"
else
  echo "[substrate] installed.json: no installed-replay in this image — dynamic vessels not restored; boot continues"
fi
set -a; . /etc/substrate/env 2>/dev/null || true; set +a
_ftv_disabled=0
case ",$(echo "${DISABLED_VESSELS:-}" | tr -d '[:space:]')," in
  *,federation-transport-vessel.service,*|*,federation-transport-vessel,*) _ftv_disabled=1 ;;
esac
if [ "$_ftv_disabled" = 1 ]; then
  echo "[substrate] spoke federation: federation-transport-vessel is in DISABLED_VESSELS — auto-enable skipped"
elif { [ -n "${HUB_DISCOVERY_URL:-}" ] || [ -n "${PEER_MULTIADDR:-}" ] || [ -n "$(echo "${PEER_DISCOVERY_ENDPOINTS:-}" | tr -d '[:space:],"')" ]; } && [ -x /usr/local/bin/vessel-ctl ]; then
  echo "[substrate] spoke federation: enabling federation-transport-vessel (hub=${HUB_DISCOVERY_URL:-none} peer_multiaddr=${PEER_MULTIADDR:-none} peers=${PEER_DISCOVERY_ENDPOINTS:-none})"
  # DO NOT DISCARD THIS OUTPUT. It used to be `>/dev/null 2>&1 || true`, and that
  # redirect hid the single most useful line in the whole boot: the install failed
  # with "WORKDIR ABSENT (/workspace/git/super-repo/scripts/substrate/federation-relay)
  # — dependencies NOT installed", because the clone does not exist yet at this point.
  # The operator-visible symptom was a container that booted healthy, reported
  # substrate-ready, and federated with nobody — with the cause already computed and
  # thrown away. The unit now runs from the image path so the race is gone, but the
  # output stays: a swallowed install error is how this went unnoticed for an entire
  # development arc, and `|| true` keeps boot non-fatal without keeping it silent.
  /usr/local/bin/vessel-ctl install federation-transport-vessel || \
    echo "[substrate] spoke federation: vessel-ctl install returned $? — transport may not start; see the line above for the reason"
  # vessel-ctl's `systemctl enable --now` no-ops pre-systemd; make boot-start deterministic
  if [ -f /etc/systemd/system/federation-transport-vessel.service ]; then
    mkdir -p /etc/systemd/system/multi-user.target.wants
    ln -sf ../federation-transport-vessel.service \
      /etc/systemd/system/multi-user.target.wants/federation-transport-vessel.service
  fi
fi
_frl_disabled=0
case ",$(echo "${DISABLED_VESSELS:-}" | tr -d '[:space:]')," in
  *,federation-relay.service,*|*,federation-relay,*) _frl_disabled=1 ;;
esac
case ",$(echo "${ENABLED_ROLES:-}" | tr -d '[:space:]'),:${PROFILE:-}" in
  *,hub,*|*:hub|*:hub-minimal)
    if [ "$_frl_disabled" = 1 ]; then
      echo "[substrate] hub federation: federation-relay is in DISABLED_VESSELS — auto-enable skipped"
    elif [ -x /usr/local/bin/vessel-ctl ]; then
      echo "[substrate] hub federation: enabling federation-relay (the reachability anchor spokes dial)"
      /usr/local/bin/vessel-ctl install federation-relay || \
        echo "[substrate] hub federation: vessel-ctl install returned $? — relay may not start; see the line above for the reason"
      if [ -f /etc/systemd/system/federation-relay.service ]; then
        mkdir -p /etc/systemd/system/multi-user.target.wants
        ln -sf ../federation-relay.service \
          /etc/systemd/system/multi-user.target.wants/federation-relay.service
      fi
    fi
    ;;
esac
APPLY_ARMS=""
for c in /usr/local/bin/apply-llm-arms \
         /usr/local/share/substrate/super-repo/scripts/substrate/apply-llm-arms.sh \
         "$(dirname "$0")/apply-llm-arms.sh"; do
  if [ -x "$c" ]; then APPLY_ARMS="$c"; break; fi
done
if [ -n "$APPLY_ARMS" ]; then
  "$APPLY_ARMS" || echo "[substrate] apply-llm-arms failed (continuing boot)"
else
  echo "[substrate] apply-llm-arms not found — skipping LLM arm setup"
fi
echo "[substrate] handing off to systemd"
exec /lib/systemd/systemd
