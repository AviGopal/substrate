#!/usr/bin/env bash
set -uo pipefail
ALL=0; [ "${1:-}" = --all ] && ALL=1
SC="${SECRET_SCOPE_SYSTEMCTL:-systemctl}"
names_in() {
  sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p' "$1" 2>/dev/null; }
secretish() { [ "$ALL" = 1 ] && cat || grep -E '(_API_KEY|_KEY|SECRET|TOKEN|PASS|_PAT$|BEARER)'; }
$SC list-unit-files --type=service --no-legend --plain 2>/dev/null | awk '{print $1}' | grep -v '@\.service$' | sort -u | while read -r u; do
  files="$($SC show "$u" -p EnvironmentFiles --value 2>/dev/null | sed -E 's/ \(ignore_errors=[a-z]+\)//g' | tr ' ' '\n' | grep '^/' || true)"
  inl="$($SC show "$u" -p Environment --value 2>/dev/null | tr ' ' '\n' | sed -nE 's/^"?([A-Za-z_][A-Za-z0-9_]*)=.*/\1/p')"
  pass="$($SC show "$u" -p PassEnvironment --value 2>/dev/null | tr ' ' '\n' | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' || true)"
  [ -n "$files$inl$pass" ] || continue
  n="$( { for f in $files; do names_in "$f"; done; printf '%s\n' "$inl" "$pass"; } | grep . | secretish | sort -u | paste -sd, -)"
  printf '%s\t%s\n' "$u" "${n:-}"
done
