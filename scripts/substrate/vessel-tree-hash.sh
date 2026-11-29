#!/usr/bin/env bash
set -euo pipefail
d="${1:?usage: vessel-tree-hash <vessel-dir>}"
cd "$d"
{
  find src sql scripts -type f -not -path '*/node_modules/*' 2>/dev/null || true
  for f in package.json bun.lock; do [ -f "$f" ] && printf '%s\n' "$f"; done
  find . -path '*/node_modules' -prune -o -type f -path './*/dist/*' -print 2>/dev/null | sed 's|^\./||' | awk '!/^dist\//' || true
} | LC_ALL=C sort -u | tr '\n' '\0' | xargs -0 -r sha256sum | sha256sum | cut -c1-16
