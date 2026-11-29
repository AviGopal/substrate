#!/usr/bin/env bash
set -uo pipefail
umask 077
JQ="${CONNECT_MERGE_JQ:-jq}"
say() { echo "[connect-merge] $*" >&2; }
REPLACE_KEY=0; [ "${1:-}" = --replace-key ] && { REPLACE_KEY=1; shift; }
[ $# -ge 2 ] || { say "usage: connect-merge.sh [--replace-key] <config-file> <command that prints the values...>"; exit 64; }
CFG="$1"; shift
command -v "$JQ" >/dev/null 2>&1 || { say "refusing: jq not found on this host; $CFG left as it is"; exit 1; }
OLD_CFG="${HOME:-/nonexistent}/.metabob/config.json"; NEW_CFG="${HOME:-/nonexistent}/.substrate/config.json"
LAYOUT=0
if [ -n "${HOME:-}" ] && { [ "$CFG" = "$OLD_CFG" ] || [ "$CFG" = "$NEW_CFG" ]; }; then
  LAYOUT=1; CFG="$NEW_CFG"
  if [ -L "$OLD_CFG" ]; then
    [ "$(readlink "$OLD_CFG")" = "$NEW_CFG" ] || { say "refusing: $OLD_CFG is a symlink to $(readlink "$OLD_CFG"), not to $NEW_CFG; both left as they are"; exit 1; }
  elif [ -e "$OLD_CFG" ] && [ -e "$NEW_CFG" ] && ! cmp -s "$OLD_CFG" "$NEW_CFG"; then
    say "refusing: $OLD_CFG and $NEW_CFG are both regular files and differ; keep the one you want at $NEW_CFG, remove $OLD_CFG, and run this again (both left as they are)"; exit 1
  fi
elif [ -L "$CFG" ]; then
  _t="$(readlink -f -- "$CFG" 2>/dev/null)" || _t=""
  [ -n "$_t" ] && [ -d "$(dirname "$_t")" ] || { say "refusing: $CFG is a symlink that does not resolve to a writable place; left as it is"; exit 1; }
  CFG="$_t"
fi
DIR="$(dirname "$CFG")"
mkdir -p "$DIR" || { say "refusing: cannot create $DIR"; exit 1; }
VALS="$(mktemp "$DIR/.connect-values.XXXXXX")" || { say "refusing: cannot create a temp file in $DIR"; exit 1; }
NEW="$(mktemp "$DIR/.connect-merge.XXXXXX")" || { rm -f "$VALS"; say "refusing: cannot create a temp file in $DIR"; exit 1; }
trap 'rm -f "$VALS" "$NEW" "$NEW.err"' EXIT
if ! "$@" > "$VALS"; then say "refusing: the values command failed ($1 … exited non-zero); $CFG left as it is"; exit 1; fi
"$JQ" -e 'type == "object" and (.endpoint | type) == "string" and (.endpoint | length) > 0
          and (.apiKey | type) == "string" and (.apiKey | length) > 0
          and ((.gapStoreEndpoint // "") | type) == "string" and ((.discoveryEndpoint // "") | type) == "string"' "$VALS" >/dev/null 2>&1 \
  || { say "refusing: the values command did not print {endpoint, apiKey[, gapStoreEndpoint]} (content not shown: it holds a key); $CFG left as it is"; exit 1; }
if [ "$LAYOUT" = 1 ]; then
  if [ -f "$OLD_CFG" ] && [ ! -L "$OLD_CFG" ]; then
    if [ -e "$NEW_CFG" ]; then rm -f "$OLD_CFG" || { say "refusing: could not remove $OLD_CFG (identical to $NEW_CFG)"; exit 1; }
    else mv "$OLD_CFG" "$NEW_CFG" || { say "refusing: could not move $OLD_CFG to $NEW_CFG; left as it is"; exit 1; }; fi
    ln -s "$NEW_CFG" "$OLD_CFG" || { mv "$NEW_CFG" "$OLD_CFG" 2>/dev/null; say "refusing: could not link $OLD_CFG to $NEW_CFG; moved it back"; exit 1; }
    say "moved the client config to $NEW_CFG; $OLD_CFG now links to it (the cockpit reads the old path)"
  fi
fi
link_old_path() {
  [ "$LAYOUT" = 1 ] && [ ! -L "$OLD_CFG" ] && [ -f "$NEW_CFG" ] || return 0
  mkdir -p "$(dirname "$OLD_CFG")" && ln -s "$NEW_CFG" "$OLD_CFG" || { say "merged into $NEW_CFG, but could not link $OLD_CFG to it; the cockpit reads the old path"; exit 1; }
  say "$OLD_CFG now links to $NEW_CFG (the cockpit reads the old path)"
}
EXISTING="$CFG"
if [ ! -e "$CFG" ] || [ -z "$(tr -d '[:space:]' < "$CFG" 2>/dev/null)" ]; then EXISTING=/dev/null; fi
LOSSY=false; [ "$(echo 100000000000000000001 | "$JQ" . 2>/dev/null)" = 100000000000000000001 ] || LOSSY=true
if ! "$JQ" -s --slurpfile v "$VALS" --argjson lossy "$LOSSY" --arg jqv "$("$JQ" --version 2>/dev/null)" '
    (if length == 0 then {} elif length == 1 then .[0] else error("the existing config is not one JSON value") end)
    | if type != "object" then error("the existing config is not a JSON object") else . end
    | if has("metabob") and (.metabob | type) != "object" then error("metabob is not an object") else . end
    | if has("substrate") and (.substrate | type) != "object" then error("substrate is not an object") else . end
    | if $lossy and ([.. | numbers | select(. > 9007199254740991 or . < -9007199254740991)] | length) > 0
      then error("the existing config holds a number beyond 2^53 and this jq (\($jqv)) would rewrite it") else . end
    | $v[0] as $v
    | .metabob = ((.metabob // {}) + {endpoint: $v.endpoint, apiKey: $v.apiKey})
    | if ($v.discoveryEndpoint // "") != "" then .metabob = (.metabob + {discoveryEndpoint: $v.discoveryEndpoint}) else . end
    | if ($v.gapStoreEndpoint // "") != "" then .substrate = ((.substrate // {}) + {gapStoreEndpoint: $v.gapStoreEndpoint}) else . end' \
    "$EXISTING" > "$NEW" 2> "$NEW.err"; then
  why="$(sed -n -e 's/^jq: error (at [^)]*): //p' "$NEW.err" | head -1 | cut -c1-200)"
  say "refusing to merge: ${why:-the existing config does not parse as JSON} — $CFG left as it is"
  rm -f "$NEW.err"; exit 1
fi
rm -f "$NEW.err"
if [ "$EXISTING" != /dev/null ] && [ "$REPLACE_KEY" = 0 ]; then
  kv="$("$JQ" -r --slurpfile v "$VALS" '((.metabob.apiKey // "") | tostring) as $k | if $k == "" or $k == $v[0].apiKey then "same" else "differs" end' "$CFG" 2>/dev/null)"
  if [ "$kv" != same ]; then
    say "refusing: $CFG holds a different API key from this fleet's (an operator's own key, or a rotation); replacing it would change whose identity the cockpit dispatches under. Re-run with --replace-key to replace it on purpose. $CFG left as it is (neither key shown)"
    exit 1
  fi
fi
if [ "$EXISTING" != /dev/null ] && [ "$("$JQ" -S -c . "$CFG" 2>/dev/null)" = "$("$JQ" -S -c . "$NEW")" ]; then
  say "$CFG already carries this fleet's values; left as it is"
  link_old_path
  exit 0
fi
chmod 600 "$NEW" && mv -f "$NEW" "$CFG" || { say "refusing: could not move the merged config over $CFG; it is left as it is"; exit 1; }
say "merged this fleet's endpoint, apiKey$("$JQ" -e '(.gapStoreEndpoint // "") != ""' "$VALS" >/dev/null 2>&1 && echo ' and gapStoreEndpoint') into $CFG (its other keys kept)"
link_old_path
exit 0
