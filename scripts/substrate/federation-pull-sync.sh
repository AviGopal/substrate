#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
BRANCH="${BRANCH:-dev}"
REMOTE="${REMOTE:-origin}"
CONTAINERS="${CONTAINERS:-substrate-live substrate-b}"
APPLY="${APPLY:-0}"
MARKER="${MARKER:-$HOME/.federation-pull-sync.sha}"
declare -A VESSEL_UNIT=(
  [boredom-vessel]=boredom-vessel
)
log() { echo "[fed-pull-sync $(date -Iseconds)] $*" >&2; }
act() { if [[ "$APPLY" == "1" ]]; then "$@"; else log "DRY-RUN would: $*"; fi; }
cd "$REPO_ROOT"
PREV="$(cat "$MARKER" 2>/dev/null || git rev-parse HEAD)"
git fetch --quiet "$REMOTE" "$BRANCH" || { log "fetch failed — network? skipping"; exit 0; }
CUR_BRANCH="$(git symbolic-ref --short HEAD 2>/dev/null || echo DETACHED)"
if [[ "$CUR_BRANCH" != "$BRANCH" ]]; then log "on '$CUR_BRANCH', not '$BRANCH' — refusing to switch; skipping"; exit 0; fi
if git merge-base --is-ancestor "$REMOTE/$BRANCH" HEAD 2>/dev/null; then
  log "local $BRANCH at/ahead of $REMOTE — no pull; syncing committed changes since marker"
elif git merge-base --is-ancestor HEAD "$REMOTE/$BRANCH" 2>/dev/null; then
  git pull --ff-only --no-rebase --quiet "$REMOTE" "$BRANCH" || { log "ff-only pull failed; triage"; exit 1; }
  git submodule update --init --quiet 2>/dev/null || log "WARN submodule update had issues (continuing)"
else log "local $BRANCH genuinely diverged from $REMOTE/$BRANCH — refusing; triage"; exit 1; fi
HEAD="$(git rev-parse HEAD)"
if [[ "$HEAD" == "$PREV" ]]; then log "already current at ${HEAD:0:10} — nothing to sync"; exit 0; fi
log "upstream $BRANCH ${PREV:0:10} -> ${HEAD:0:10}"
CHANGED_VESSELS="$(git diff --name-only "$PREV" "$HEAD" -- 'repos/' 2>/dev/null \
  | sed -nE 's#^repos/([^/]+)(/.*)?$#\1#p' | sort -u)"
if [[ -z "$CHANGED_VESSELS" ]]; then log "no vessel source changed; marker advanced"; [[ "$APPLY" == "1" ]] && echo "$HEAD" > "$MARKER"; exit 0; fi
log "changed vessels: $(echo "$CHANGED_VESSELS" | tr '\n' ' ')"
for v in $CHANGED_VESSELS; do
  src="$REPO_ROOT/repos/$v"
  [[ -d "$src/src" ]] || { log "WARN repos/$v has no src/ (submodule/package?) — flag for operator"; continue; }
  unit="${VESSEL_UNIT[$v]:-$v}"
  for c in $CONTAINERS; do
    if ! docker ps --format '{{.Names}}' | grep -qx "$c"; then
      log "container $c not running — skipping"; continue
    fi
    if ! docker exec "$c" test -d "/vessels/$v" 2>/dev/null; then log "$c has no /vessels/$v — skipping"; continue; fi
    log "$v -> $c: sync src/ (+sql/ if present) + restart $unit"
    act docker cp "$src/src/." "$c:/vessels/$v/src/"
    [[ -d "$src/sql" ]] && act docker cp "$src/sql/." "$c:/vessels/$v/sql/"
    [[ -f "$src/package.json" ]] && act docker cp "$src/package.json" "$c:/vessels/$v/package.json"
    act docker exec "$c" systemctl restart "$unit.service"
  done
done
[[ "$APPLY" == "1" ]] && echo "$HEAD" > "$MARKER" || log "DRY-RUN: marker NOT advanced (APPLY=1 to act + record)"
log "done"
