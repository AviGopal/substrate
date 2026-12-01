#!/usr/bin/env bash
# vocabulary-zero.test.sh — Static Vocabulary-Zero Invariant across core substrate vessels.
set -euo pipefail

ROOT="${1:-/home/avi/documents/work/substrate}"
REPOS_DIR="${REPOS_DIR:-$ROOT/repos}"

PATTERN='\b(git_worktree|git_commit|git_diff|git_land|git_status|fs_read|fs_write|fs_edit|gap_recheck|walk_trees_reclaim|walkTreesReclaim|posterior_drift_check|posteriorDriftReport|walk_failure_detect|walkFailureReport|change_wanted|land_verdict|gitDiff|gitWorktree|gitCommitResult|gitLand|fileContent|fileEditResult|fileWriteResult|bounded_shell|boundedShellResult|old_string|new_string|on_branch|range_is_walks|check_files_untouched|operational_verified)\b'

TARGETS=(
  "$REPOS_DIR/records-vessel/src"
  "$REPOS_DIR/walk-vessel/src"
  "$REPOS_DIR/described-shape-vessel/src"
  "$REPOS_DIR/discovery-vessel/src"
  "$REPOS_DIR/local-tools-vessel/src/trace-compile.ts"
)

hits=0
for t in "${TARGETS[@]}"; do
  if [ ! -e "$t" ]; then
    echo "FAIL: missing target $t" >&2
    exit 1
  fi
  if [ -d "$t" ]; then
    out=$(grep -rn -E "$PATTERN" --include='*.ts' "$t" || true)
  else
    out=$(grep -n -E "$PATTERN" "$t" || true)
  fi
  if [ -n "$out" ]; then
    echo "FAIL: Vocabulary-Zero violation in $t:" >&2
    echo "$out" >&2
    hits=$((hits + 1))
  fi
done

if [ "$hits" -gt 0 ]; then
  exit 1
fi
echo "PASS: Vocabulary-Zero invariant verified (0 domain nouns across all core vessels + trace-compile.ts)"
