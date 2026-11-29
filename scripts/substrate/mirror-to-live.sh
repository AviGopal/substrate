#!/usr/bin/env bash
set -uo pipefail
VESSEL="${1:?usage: mirror-to-live.sh <vessel> [clone-dir] [expect-sha] [ref]}"
CLONE_DIR="${2:-${MITOSIS_PUSH_CLONE_DIR:-/workspace/git/vessels}}"
RUNTIME_DIR="${MITOSIS_RUNTIME_DIR:-/vessels}"
SRC="$CLONE_DIR/$VESSEL"
DST="$RUNTIME_DIR/$VESSEL"
log() { echo "[mirror-to-live] $*"; }
[ -d "$SRC/.git" ] || { log "no clone at $SRC — nothing to mirror"; exit 1; }
CLONE="$SRC"
REF="${4:-${MIRROR_REF:-}}"
REF_SHA=""; REF_WT=""
if [ -n "$REF" ]; then
  REF_SHA="$(git -C "$CLONE" rev-parse -q --verify "$REF^{commit}" 2>/dev/null || true)"
  [ -n "$REF_SHA" ] || { log "ERROR $VESSEL: ref $REF is not a commit in $CLONE — REFUSING to mirror; the live tree is untouched"; exit 1; }
fi
target_sha() { if [ -n "$REF_SHA" ]; then git -C "$SRC" rev-parse HEAD 2>/dev/null; else git -C "$CLONE" rev-parse HEAD 2>/dev/null; fi; }
EXPECT_SHA="${3:-${MIRROR_EXPECT_SHA:-}}"
if [ -n "$EXPECT_SHA" ]; then
  ACTUAL_SHA="${REF_SHA:-$(git -C "$CLONE" rev-parse HEAD 2>/dev/null || echo "")}"
  if [ -z "$ACTUAL_SHA" ]; then log "ERROR cannot read HEAD of $SRC — refusing to mirror against an expected SHA"; exit 1; fi
  case "$ACTUAL_SHA" in
    "$EXPECT_SHA"*) : ;;
    *)
      log "ERROR $VESSEL ${REF_SHA:+ref $REF resolves to}${REF_SHA:-clone is at} ${ACTUAL_SHA%"${ACTUAL_SHA#???????}"}… but the deploy asked for $EXPECT_SHA"
      log "      REFUSING to mirror — the live tree is untouched"
      log "      likely: the clone never fetched the commit, or is on another branch"
      exit 1
      ;;
  esac
fi
[ -d "$DST" ] || { log "no live runtime at $DST — vessel not baked/installed here; skipping"; exit 0; }
git -C "$CLONE" reset --hard HEAD 2>/dev/null || log "WARN could not restore $CLONE working tree to HEAD"
if [ -n "$REF_SHA" ]; then
  REF_WT="$(mktemp -d "${TMPDIR:-/tmp}/mirror-$VESSEL-ref.XXXXXX")" || { log "ERROR cannot create a worktree dir for $REF"; exit 1; }
  rmdir "$REF_WT"
  trap 'git -C "$CLONE" worktree remove --force "$REF_WT" >/dev/null 2>&1; rm -rf "$REF_WT"; git -C "$CLONE" worktree prune >/dev/null 2>&1' EXIT
  git -C "$CLONE" worktree prune >/dev/null 2>&1 || true
  if ! git -C "$CLONE" worktree add -q --detach "$REF_WT" "$REF_SHA" >/dev/null 2>&1; then log "ERROR $VESSEL: cannot check out $REF into a worktree — REFUSING to mirror; the live tree is untouched"; exit 1; fi
  SRC="$REF_WT"
  log "$VESSEL: mirroring ref $REF (${REF_SHA%"${REF_SHA#???????}"}) — clone stays at $(git -C "$CLONE" rev-parse --short HEAD 2>/dev/null)"
fi
NEWPKG=""
DEPS_CHANGED=0
if [ -f "$SRC/package.json" ]; then
  NEWPKG="$(sed "s|file:\.\./\.\./packages/|file:${RUNTIME_DIR}/packages/|g; s|file:\.\./|file:${RUNTIME_DIR}/|g" "$SRC/package.json")"
  if [ "$NEWPKG" != "$(cat "$DST/package.json" 2>/dev/null)" ]; then DEPS_CHANGED=1; fi
fi
if [ -d "$SRC/src" ]; then rm -rf "$DST/src"; cp -r "$SRC/src" "$DST/src"; fi
if [ -d "$SRC/sql" ]; then rm -rf "$DST/sql"; cp -r "$SRC/sql" "$DST/sql"; fi
if [ -d "$SRC/scripts" ]; then rm -rf "$DST/scripts"; cp -r "$SRC/scripts" "$DST/scripts"; fi
tracked_output_dirs() {
  git -C "$1" ls-files 2>/dev/null \
    | awk '/^(src|sql|scripts|dist)\// || /(^|\/)node_modules\// {next}
           { n = index($0, "/dist/"); if (n > 0) print substr($0, 1, n + 4) }' \
    | LC_ALL=C sort -u
}
while IFS= read -r _od; do
  [ -n "$_od" ] || continue
  _parent="$DST/$(dirname "$_od")"; _live="$DST/$_od"
  _stage="$_parent/.dist.stage"; _prev="$_parent/.dist.prev"
  mkdir -p "$_parent" && rm -rf "$_stage" && mkdir -p "$_stage" || { log "ERROR cannot stage $_od"; exit 1; }
  if ! (cd "$SRC/$_od" && git -C "$SRC" ls-files -z -- "$_od" | sed -z "s|^$_od/||" | tar --null -T - -cf -) | (cd "$_stage" && tar -xf -); then
    rm -rf "$_stage"; log "ERROR staging tracked $_od failed — live $_od untouched"; exit 1
  fi
  rm -rf "$_prev"
  [ -e "$_live" ] && mv "$_live" "$_prev"
  mv "$_stage" "$_live" || { [ -e "$_prev" ] && mv "$_prev" "$_live"; log "ERROR swapping $_od failed"; exit 1; }
  rm -rf "$_prev"
done <<EOF
$(tracked_output_dirs "$SRC")
EOF
for f in tsconfig.json index.ts; do [ -f "$SRC/$f" ] && cp "$SRC/$f" "$DST/$f"; done
[ -n "$NEWPKG" ] && printf '%s\n' "$NEWPKG" > "$DST/package.json"
if [ "$DEPS_CHANGED" = 1 ]; then
  log "$VESSEL: package.json changed — clean bun install"
  rm -rf "$DST/node_modules" "$DST/bun.lock" "$DST/bun.lockb"
  (cd "$DST" && /root/.bun/bin/bun install --silent 2>&1 | tail -2) || log "WARN bun install failed for $VESSEL"
fi
FINAL_SHA="$(target_sha || echo '?')"
if [ -n "$EXPECT_SHA" ]; then
  case "$FINAL_SHA" in
    "$EXPECT_SHA"*) : ;;
    *)
      log "ERROR $VESSEL ${REF_SHA:+ref worktree}${REF_SHA:-clone} moved to $FINAL_SHA during the mirror (expected $EXPECT_SHA)"
      log "      the live tree may now hold code from neither commit — re-run this deploy"
      exit 1
      ;;
  esac
fi
if [ -d "$SRC/src" ] && [ ! -d "$DST/src" ]; then log "ERROR $DST/src is missing after the mirror — the copy did not land"; exit 1; fi
while IFS= read -r _od; do
  [ -z "$_od" ] || [ -d "$DST/$_od" ] || { log "ERROR $DST/$_od is missing after the mirror — the swap did not land"; exit 1; }
done <<EOF
$(tracked_output_dirs "$SRC")
EOF
log "$VESSEL mirrored (${FINAL_SHA%"${FINAL_SHA#???????}"}${REF_SHA:+ from ref $REF}${EXPECT_SHA:+ verified}) -> $DST"
