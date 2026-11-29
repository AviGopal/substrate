#!/usr/bin/env bash
set -uo pipefail
ENV_FILE=/etc/substrate/env
INV="${VESSELS_INVENTORY:-/workspace/substrate/fleet/vessels.inventory.json}"
[ -f "$INV" ] || INV=/usr/local/share/substrate/vessels.inventory.json
PRE_KEY="${METABOB_API_KEY:-}"
log() { echo "[identity-seeder] $*"; }
SEED_OK=0
for attempt in $(seq 1 10); do
  /root/.bun/bin/bun /vessels/seed-identity.ts; rc=$?
  if [ "$rc" = 0 ]; then SEED_OK=1; break; fi
  if [ "$rc" = 3 ]; then
    log "seed-identity REFUSED by identity-vessel (not transient) — stopping retries; the fleet key stays the unseeded bootstrap value"
    log "  restarting the container repairs a GENERATED bootstrap key (gen-env replaces one that fails identity's password policy);"
    log "  a supplied SUBSTRATE_API_KEY is kept as given, so the operator must replace it"
    exit 1
  fi
  log "seed-identity attempt $attempt failed — retrying in 6s (identity-vessel DB likely still warming)"
  if [ "$attempt" = 5 ]; then
    log "restarting identity-vessel (known no-reconnect defect) before further retries"
    systemctl restart identity-vessel 2>/dev/null || true
    sleep 8
  fi
  sleep 6
done
if [ "$SEED_OK" != 1 ]; then
  log "seed-identity failed after 10 attempts — leaving fleet as-is"
  exit 1
fi
POST_KEY="$(grep -m1 '^METABOB_API_KEY=' "$ENV_FILE" | cut -d= -f2- | tr -d '"')"
if [ -z "$POST_KEY" ] || [ "$POST_KEY" = "$PRE_KEY" ]; then
  log "key unchanged — no restarts needed"
  exit 0
fi

log "METABOB_API_KEY changed (seed minted a new key) — restarting key consumers"
# Every vessel service sources the key via EnvironmentFile; restart the ones the
# inventory maps to a repo (i.e. actual vessels, not store/infra), staggered to
# avoid a thundering herd.
if command -v jq >/dev/null 2>&1 && [ -f "$INV" ]; then
  UNITS="$(jq -r '.vessels[] | select(.repo != null and (.unit | endswith(".service")) and ((.manifest // false) | not)) | .unit' "$INV")"
  # THE RENDERED LLM ARMS ARE NOT IN THE INVENTORY, BY DESIGN — so an
  # inventory-driven target list silently excluded exactly the units that most
  # need the new key. Measured on a live hub: llm-haiku held a 31-char pre-seed
  # placeholder for the life of the container while llm-resolver-vessel held the
  # real 160-char key; discovery answered 20 of 40 arm heartbeats with 401, and
  # the arms still reported `active enabled restarts=0` with substrate-doctor
  # PASSing "no failed units". A key consumer invisible to the key-rotation
  # sweep is a permanent one. Add them by glob, which is how they exist.
  for _a in /etc/systemd/system/llm-*.service; do
    [ -f "$_a" ] || continue
    UNITS="$UNITS
$(basename "$_a")"
  done
else
  UNITS="discovery-vessel.service identity-vessel.service activity-api.service development-vessel.service local-tools-vessel.service llm-resolver-vessel.service concept-db.service stateful-ui-vessel.service"
fi
# A key consumer is a unit that loaded this file, whatever the inventory says about it.
# The inventory's `manifest` flag means "apply-inventory never selects this unit", not
for u in $(systemctl list-units --type=service --state=active --no-legend --plain 2>/dev/null | awk '{print $1}'); do
  case "$u" in surrealdb.service|identity-vessel.service|identity-seeder.service) continue ;; esac
  _have=0; for _k in $UNITS; do [ "$_k" = "$u" ] && _have=1; done
  [ "$_have" = 1 ] && continue
  [ "$(systemctl show -p Type --value "$u" 2>/dev/null)" = oneshot ] && continue
  if [ -f "$INV" ] && command -v jq >/dev/null 2>&1 \
    && [ "$(jq -r --arg u "$u" '[.vessels[] | select(.unit == $u and .role == "seed")] | length' "$INV")" != 0 ]; then
    continue
  fi
  systemctl show -p EnvironmentFiles --value "$u" 2>/dev/null | grep -q '/etc/substrate/env' || continue
  UNITS="$UNITS
$u"
done
for u in $UNITS; do
  systemctl is-enabled "$u" >/dev/null 2>&1 || systemctl is-active "$u" >/dev/null 2>&1 || continue
  [ "$u" = "identity-vessel.service" ] && continue
  systemctl restart "$u" 2>/dev/null && log "restarted $u" || log "warn: restart failed for $u"
  sleep 2
done
if command -v jq >/dev/null 2>&1 && [ -f "$INV" ]; then
  for u in $(jq -r '.vessels[] | select(.role == "seed") | .unit' "$INV"); do
    [ "$u" = "identity-seeder.service" ] && continue
    if [ "$(systemctl is-failed "$u" 2>/dev/null)" = "failed" ]; then
      systemctl restart "$u" 2>/dev/null && log "re-ran failed seeder $u" || true
    fi
  done
fi
log "reseed restart complete"
