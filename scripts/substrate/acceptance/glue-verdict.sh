glue_verdict() {
  local out="$1" rc="$2" mode="$3" failed skipped r=fail
  failed="$(sed -n 's/^FAIL  *[^ ]*  \([^ ]*\)  (exit.*/\1/p' "$out" | jq -R . | jq -sc .)"
  skipped="$(sed -n 's/^SKIP  *[^ ]*  \([^ ]*\)  (.*/\1/p' "$out" | jq -R . | jq -sc .)"
  [ "$rc" -eq 0 ] && r=pass
  [ "$mode" = gating ] && [ "$skipped" != "[]" ] && r=fail
  jq -nc --arg r "$r" --argjson rc "$rc" --argjson f "$failed" --argjson s "$skipped" '{result: $r, exit: $rc, failed: $f, skipped: $s}'
}
