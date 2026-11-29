#!/usr/bin/env bash
set -uo pipefail
[ -f /etc/substrate/env ] && . /etc/substrate/env 2>/dev/null || true
[ -f /workspace/.substrate-private/substrate-secrets ] && . /workspace/.substrate-private/substrate-secrets 2>/dev/null || true
export SUBSTRATE_GIT_PAT="${SUBSTRATE_GIT_PAT:-}"
export GIT_TERMINAL_PROMPT=0
AUTHOR_NAME="${SUBSTRATE_GIT_AUTHOR_NAME:-Substrate Autonomous}"
AUTHOR_EMAIL="${SUBSTRATE_GIT_AUTHOR_EMAIL:-substrate-autonomous@substrate.local}"
CLONE_DIR="${MITOSIS_PUSH_CLONE_DIR:-/workspace/git/vessels}"
vessels_from_gitmodules() {
  [ -r "$1" ] || return 1
  git config -f "$1" --get-regexp '^submodule\..*\.path$' 2>/dev/null | awk '$2 ~ /^repos\/[A-Za-z0-9._-]+$/ { sub(/^repos\//, "", $2); print $2 }' | sort -u | tr '\n' ' '
}
git config --system user.name  "$AUTHOR_NAME"
git config --system user.email "$AUTHOR_EMAIL"
echo "[setup-git-push] system git identity configured"
LEDGER_HOOKS="${SUBSTRATE_LEDGER_HOOKS_DIR:-/usr/local/share/substrate/git-hooks-ledger}"
if [ -x "$LEDGER_HOOKS/post-commit" ]; then
  git config --system core.hooksPath "$LEDGER_HOOKS"
  echo "[setup-git-push] attempt-ledger git hooks installed ($LEDGER_HOOKS)"
else echo "[setup-git-push] WARN attempt-ledger hooks missing at $LEDGER_HOOKS — commits will not be spooled"; fi
PAT_PROBE_REPO="${SUBSTRATE_PAT_PROBE_REPO:-development-vessel}"
REPO_OWNER="${SUBSTRATE_REPO_OWNER:-AviGopal}"
if [ -n "$SUBSTRATE_GIT_PAT" ]; then
  git config --system credential.helper '!f() { [ -r /etc/substrate/env ] && . /etc/substrate/env 2>/dev/null; echo username=x-access-token; echo "password=${SUBSTRATE_GIT_PAT:-$GITHUB_TOKEN}"; }; f'
  echo "[setup-git-push] in-container HTTPS credential helper configured (self-sourcing; reads PAT from /etc/substrate/env or process env at push time)"
  PAT_OK=0
  for attempt in 1 2 3; do
    if git -c credential.helper="!f() { echo username=x-access-token; echo \"password=$SUBSTRATE_GIT_PAT\"; }; f" ls-remote --heads "https://github.com/${REPO_OWNER}/${PAT_PROBE_REPO}.git" dev >/dev/null 2>&1; then
      PAT_OK=1; break
    fi
    sleep 2
  done
  if [ "$PAT_OK" = "1" ]; then
    echo "[setup-git-push] PAT auth confirmed against ${REPO_OWNER}/${PAT_PROBE_REPO}"
  else
    echo "[setup-git-push] NOTE: PAT auth probe did not confirm after 3 tries (${REPO_OWNER}/${PAT_PROBE_REPO}). This is often transient (GitHub fine-grained-PAT rate-limiting); the helper stays configured. If in-container pushes keep failing, self-authored commits stay local and the push_health_observer will emit a substrateGap. OPERATOR: if sustained, refresh SUBSTRATE_GIT_PAT (Contents: Read+Write)."
  fi
else
  git config --system --unset-all credential.helper 2>/dev/null || true
  echo "[setup-git-push] no SUBSTRATE_GIT_PAT — in-container HTTPS push disabled; self-authored commits are committed locally but cannot land until a credential is supplied. Clones refreshed read-only if reachable."
fi
SUPER_REPO="${SUBSTRATE_SUPER_REPO:-substrate}"
SUPER_REPO_DIR="${SUBSTRATE_SUPER_REPO_DIR:-$(dirname "$CLONE_DIR")/super-repo}"
super_url="https://github.com/${REPO_OWNER}/${SUPER_REPO}.git"
mkdir -p "$(dirname "$SUPER_REPO_DIR")"
if [ -d "$SUPER_REPO_DIR" ] && [ ! -d "$SUPER_REPO_DIR/.git" ] && [ -n "$(ls -A "$SUPER_REPO_DIR" 2>/dev/null)" ]; then
  if git -C "$SUPER_REPO_DIR" init -q 2>/dev/null && git -C "$SUPER_REPO_DIR" remote add origin "$super_url" 2>/dev/null; then
    SUPER_CLONED_THIS_BOOT=1
    echo "[setup-git-push] upgrading baked super-repo seed to a live clone"
  fi
fi
if [ -d "$SUPER_REPO_DIR/.git" ]; then
  git -C "$SUPER_REPO_DIR" remote set-url origin "$super_url"
  if git -C "$SUPER_REPO_DIR" fetch --no-recurse-submodules origin dev -q 2>/dev/null; then
    git -C "$SUPER_REPO_DIR" checkout -q dev 2>/dev/null || git -C "$SUPER_REPO_DIR" checkout -q -f -B dev origin/dev 2>/dev/null || true
    git -C "$SUPER_REPO_DIR" reset --hard origin/dev -q 2>/dev/null && echo "[setup-git-push] refreshed super-repo (${SUPER_REPO}) → $(git -C "$SUPER_REPO_DIR" rev-parse --short HEAD)" \
      || echo "[setup-git-push] WARN refresh failed for super-repo"
  else echo "[setup-git-push] WARN fetch failed for super-repo (offline?); keeping existing clone or seed"; fi
else
  if git clone -q --no-recurse-submodules --branch dev "$super_url" "$SUPER_REPO_DIR"; then
    SUPER_CLONED_THIS_BOOT=1
    echo "[setup-git-push] cloned super-repo (${SUPER_REPO})"
  elif [ -d /usr/local/share/substrate/super-repo ]; then
    mkdir -p "$SUPER_REPO_DIR"
    cp -a /usr/local/share/substrate/super-repo/. "$SUPER_REPO_DIR/"
    echo "[setup-git-push] clone unavailable — seeded super-repo working tree from baked image copy"
  else echo "[setup-git-push] WARN clone failed for super-repo"; fi
fi
VESSELS="${SUBSTRATE_PUSH_VESSELS:-}"
if [ -z "$VESSELS" ]; then
  VESSELS="$(vessels_from_gitmodules "$SUPER_REPO_DIR/.gitmodules" || vessels_from_gitmodules /usr/local/share/substrate/super-repo/.gitmodules || true)"
  if [ -n "$VESSELS" ]; then
    echo "[setup-git-push] vessel inventory from .gitmodules: $(echo $VESSELS | wc -w) vessel(s)"
  else
    echo "[setup-git-push] WARN no readable .gitmodules (super-repo clone or baked copy) and no SUBSTRATE_PUSH_VESSELS — no vessel push clones prepared; the substrate cannot author any vessel on this node"
  fi
fi
mkdir -p "$CLONE_DIR"
for v in $VESSELS; do
  d="$CLONE_DIR/$v"
  url="https://github.com/${REPO_OWNER}/$v.git"
  if [ -d "$d/.git" ]; then
    git -C "$d" remote set-url origin "$url"
    if git -C "$d" fetch origin dev -q 2>/dev/null; then
      git -C "$d" checkout -q dev 2>/dev/null || true
      git -C "$d" reset --hard origin/dev -q 2>/dev/null && echo "[setup-git-push] refreshed $v → $(git -C "$d" rev-parse --short HEAD)" || echo "[setup-git-push] WARN refresh failed for $v"
    else echo "[setup-git-push] WARN fetch failed for $v (offline?); keeping existing clone"; fi
  else git clone -q --branch dev "$url" "$d" && echo "[setup-git-push] cloned $v" || echo "[setup-git-push] WARN clone failed for $v"; fi
done
if [ -d "$SUPER_REPO_DIR/.git" ]; then
  for v in $VESSELS; do
    git -C "$SUPER_REPO_DIR" submodule update --init -q "repos/$v" 2>/dev/null || echo "[setup-git-push] WARN super-repo checkout of repos/$v not initialised"
    pj="$CLONE_DIR/$v/package.json"
    [ -f "$pj" ] || continue
    deps=$(grep -oE '"file:\.\./[A-Za-z0-9._-]+"' "$pj" | sed -E 's#"file:\.\./([^"]+)"#\1#')
    [ -n "$deps" ] || continue
    for dep in $deps; do
      dd="$CLONE_DIR/$dep"
      [ -d "$dd/.git" ] || git clone -q --branch dev "https://github.com/${REPO_OWNER}/$dep.git" "$dd" || { echo "[setup-git-push] WARN clone failed for $dep (file: dependency of $v)"; continue; }
      if [ ! -d "$dd/dist" ]; then
        (cd "$dd" && bun install >/dev/null 2>&1 && bun run build >/dev/null 2>&1) && echo "[setup-git-push] built $dep (file: dependency of $v)" \
          || echo "[setup-git-push] WARN build failed for $dep (file: dependency of $v)"
      fi
    done
    (cd "$CLONE_DIR/$v" && bun install >/dev/null 2>&1) || echo "[setup-git-push] WARN install failed in the $v clone"
  done
fi
PLACEMENT_HOOK_MARKER="substrate-placement-gate"
if [ -d "$SUPER_REPO_DIR/.git" ]; then
  _ph="$SUPER_REPO_DIR/.git/hooks/pre-commit"
  _ph_ours=0
  [ -f "$_ph" ] && grep -q "$PLACEMENT_HOOK_MARKER" "$_ph" 2>/dev/null && _ph_ours=1
  if [ "$_ph_ours" = 1 ] || [ ! -e "$_ph" ]; then
    mkdir -p "$SUPER_REPO_DIR/.git/hooks"
    cat > "$_ph" <<'HOOK'
#!/usr/bin/env bash
# substrate-placement-gate: written by setup-git-push. Runs the super-repo's
# committed placement hook and files a gap when it refuses a commit.
set -u
rel=scripts/git-hooks/pre-commit
# No commit yet: there is no committed gate to run.
git rev-parse -q --verify HEAD >/dev/null 2>&1 || exit 0
d="$(mktemp -d 2>/dev/null)" || { echo "[placement-gate] WARN no temp dir; this commit is not gated" >&2; exit 0; }
trap 'rm -rf "$d"' EXIT
# The committed hook, never the working-tree copy: a commit that deletes or empties
# the hook is still judged by the gate as it stood before that commit.
if ! git show "HEAD:$rel" >"$d/pre-commit" 2>/dev/null || [ ! -s "$d/pre-commit" ]; then
  echo "[placement-gate] WARN HEAD carries no $rel; this commit is not gated" >&2
  exit 0
fi
git show "HEAD:scripts/git-hooks/.gitleaks.toml" >"$d/.gitleaks.toml" 2>/dev/null || rm -f "$d/.gitleaks.toml"
bash "$d/pre-commit" "$@" >"$d/out" 2>&1
rc=$?
cat "$d/out" >&2
[ "$rc" -eq 0 ] && exit 0
# A refusal is information: file it so refused landings are measured, not silent.
# Filing never changes the verdict and never blocks on the network.
# THE CAUSE IS READ FROM THE HOOK'S OWN BANNERS (its "━━━ … ━━━" lines), never assumed: a glue run the
# gap store refused (401, a stale node key) is an environment fault, filed under its own id with a
# summary that says so; any other refusal leads with the banners the hook printed.
# A FILING THAT IS REFUSED IS SPOOLED. The filing uses the same key, so a stale key refuses it too.
# The gap pointer then goes to ${SUBSTRATE_INSTALL_DIR:-/workspace/.install}/pending-reports (the
# volume, not git): substrate-status lists that spool and --report re-posts it.
(
  command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || exit 0
  if [ -z "${METABOB_API_KEY:-}" ] && [ -r /etc/substrate/env ]; then . /etc/substrate/env 2>/dev/null; fi
  report="$(sed 's/\x1b\[[0-9;]*m//g' "$d/out" | head -c 3000)"
  banners="$(printf '%s\n' "$report" | sed -n 's/^[[:space:]]*━━━ \(.*\) ━━━[[:space:]]*$/\1/p' | sort -u | paste -sd';' -)"
  staged="$(git diff --cached --name-only --diff-filter=ACMR | head -50 | jq -R . | jq -sc .)"
  top="$(git rev-parse --show-toplevel 2>/dev/null)"
  if printf '%s\n' "$report" | grep -qF 'credential refused (401)'; then
    cause=environment_credential_refused
    id="super-repo-commit-refused-credential-401"
    lead="A commit to the super-repo clone was refused by an environment fault — credential refused (401) — key stale? The pre-commit glue tests could not read the gap store with this node's key, so whether a red check-first test is tracked is unknown; no test failed. Refresh METABOB_API_KEY (or the client config's gap-store address). The landing did not happen."
  else
    cause=hook_refusal
    id="super-repo-commit-refused-$(printf '%s\n' "$report" | grep -E '✗|━━━' | sort -u | sha1sum | cut -c1-12)"
    lead="A commit to the super-repo clone was refused by scripts/git-hooks/pre-commit: ${banners:-no banner printed (exit $rc)}. The landing did not happen."
  fi
  ptr="$(jq -nc --arg id "$id" --arg lead "$lead" --arg r "$report" --arg top "$top" --arg cause "$cause" --arg banners "$banners" \
      --argjson staged "$staged" --argjson rc "$rc" \
    '{type:"substrateGap_write",gap:{id:$id,category:"systematic_failure",
      source:"substrate_detected",status:"open",
      summary:($lead + " Hook output:\n" + $r),
      classification_metadata:{repo:$top, hook:"scripts/git-hooks/pre-commit", exit_status:$rc, cause:$cause,
        banners:($banners | split(";") | map(select(length > 0))), staged:$staged}}}')" || exit 0
  body="$(jq -nc --argjson p "$ptr" '{impulse:{pointer:$p}}')" || exit 0
  # The key reaches curl as a config line on stdin, never on argv (a process listing shows argv).
  code="$({ [ -n "${METABOB_API_KEY:-}" ] && printf 'header = "Authorization: ApiKey %s"\n' "$METABOB_API_KEY"; true; } \
    | curl -K - -s --max-time 8 -o /dev/null -w '%{http_code}' -X POST "${DEV_VESSEL_ENDPOINT:-http://127.0.0.1:8090}/v2/impulses/resolve" \
    -H 'Content-Type: application/json' -d "$body" 2>/dev/null)"
  case "$code" in
    2??) exit 0 ;;
  esac
  spool="${SUBSTRATE_INSTALL_DIR:-/workspace/.install}/pending-reports"
  why="http ${code:-000}"; [ "$code" = 401 ] && why="credential refused (401) — key stale?"
  if mkdir -p "$spool" 2>/dev/null && printf '%s' "$ptr" > "$spool/$(date +%s)-$id.json" 2>/dev/null; then
    echo "[placement-gate] WARN the refusal could not be filed ($why); gap $id spooled in $spool — substrate-status lists it and --report re-posts it" >&2
  else
    echo "[placement-gate] WARN the refusal could not be filed ($why) and could not be spooled in $spool; gap $id is lost" >&2
  fi
)
exit "$rc"
HOOK
    chmod +x "$_ph"
    echo "[setup-git-push] super-repo placement gate installed (.git/hooks/pre-commit runs the committed scripts/git-hooks/pre-commit)"
  elif [ -e "$_ph" ]; then
    echo "[setup-git-push] super-repo has its own pre-commit hook; placement gate not installed"
  fi
  _hp="$(git -C "$SUPER_REPO_DIR" config --get core.hooksPath 2>/dev/null || true)"
  if [ -n "$_hp" ] && [ -f "$_ph" ] && grep -q "$PLACEMENT_HOOK_MARKER" "$_ph" 2>/dev/null && [ ! -x "$_hp/pre-commit" ]; then
    echo "[setup-git-push] WARN placement gate INERT: core.hooksPath=$_hp has no pre-commit chaining to .git/hooks/pre-commit, so git never runs the gate"
  fi
fi
echo "[setup-git-push] done"
