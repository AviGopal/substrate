#!/usr/bin/env bash
set -uo pipefail
DIR="${1:-/workspace/.substrate-identity-keys}"
case "$DIR" in /*) ;; *) echo "identity-keys-dir: refused: $DIR is not absolute" >&2; exit 1 ;; esac
p=""
IFS=/ read -ra parts <<< "${DIR#/}"
for part in "${parts[@]}"; do
  [ -n "$part" ] || continue
  p="$p/$part"
  if [ -L "$p" ]; then echo "identity-keys-dir: refused: $p is a symlink" >&2; exit 1; fi
done
parent="$(dirname "$DIR")"
[ -d "$parent" ] || { echo "identity-keys-dir: refused: $parent does not exist" >&2; exit 1; }
if [ -e "$DIR" ]; then
  [ -d "$DIR" ] || { echo "identity-keys-dir: refused: $DIR exists and is not a directory" >&2; exit 1; }
  chmod 0700 "$DIR" || exit 1
else mkdir -m 0700 "$DIR" || exit 1; fi
echo "identity-keys-dir: ready"
