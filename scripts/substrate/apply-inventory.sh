#!/bin/bash
set -euo pipefail
INV="${VESSELS_INVENTORY:-/workspace/substrate/fleet/vessels.inventory.json}"
[ -f "$INV" ] || INV=/usr/local/share/substrate/vessels.inventory.json
DRY_RUN="${DRY_RUN:-0}"
log() { echo "[apply-inventory] $*" >&2; }
if [ ! -f "$INV" ]; then log "no inventory at $INV — keeping all units (no-op)"; exit 0; fi
if ! command -v jq >/dev/null 2>&1; then log "jq missing — keeping all units (no-op)"; exit 0; fi
IMAGE_INV="${IMAGE_VESSELS_INVENTORY:-/usr/local/share/substrate/vessels.inventory.json}"
if [ -f "$IMAGE_INV" ] && [ "$(readlink -f "$INV")" != "$(readlink -f "$IMAGE_INV")" ]; then
  _taken="$(jq -r --slurpfile img "$IMAGE_INV" '
    ([.vessels[] | {key: .unit, value: .}] | from_entries) as $mine
    | ([.roles // {} | .[] | .[]?] | unique) as $known
    | [$img[0].vessels[] | select((.manifest // false) | not)
       | select((($mine[.unit] // {}).manifest // false) or ($mine[.unit] == null and (.role as $r | $known | index($r) | not)))
       | .unit] | join(" ")' "$INV" 2>/dev/null || true)"
  if [ -n "$_taken" ]; then
    _merged="$(mktemp "${TMPDIR:-/tmp}/apply-inventory.XXXXXX")"; trap 'rm -f "$_merged"' EXIT
    if jq --slurpfile img "$IMAGE_INV" --arg taken "$_taken" '
        ($taken | split(" ")) as $t
        | ([$img[0].vessels[] | select(.unit as $u | $t | index($u))]) as $baked
        | .vessels = ([.vessels[] | select(.unit as $u | $t | index($u) | not)] + $baked)
        | ([.roles // {} | .[] | .[]?] | unique) as $known
        | ([$baked[].role] | unique | map(select(. as $r | $known | index($r) | not))) as $new
        | .roles = ((.roles // {}) as $r | reduce ($img[0].roles // {} | to_entries[]) as $g ($r;
            .[$g.key] = ((.[$g.key] // []) + [$g.value[]? | select(. as $x | $new | index($x))])))
      ' "$INV" > "$_merged" 2>/dev/null; then
      log "image-baked unit(s) placed by the image's inventory, not $INV: $_taken"
      INV="$_merged"
    else rm -f "$_merged"; log "could not merge the image's baked units into $INV — selecting from it as it is"; fi
  fi
fi
_orphans="$(jq -r '([.roles // {} | .[] | .[]?] | unique) as $known
  | [.vessels[] | select((.manifest // false) | not) | select(.role as $r | $known | index($r) | not) | "\(.unit) (role \(.role))"]
  | join(", ")' "$INV" 2>/dev/null || true)"
[ -n "$_orphans" ] && log "unit(s) under a role no role group names, never selected by a role-composed profile: $_orphans"
QUERY="${1:-}"
case "$QUERY" in
  ""|--profile-roles) ;;
  *) log "FATAL: unknown argument '$QUERY' (the only one accepted is --profile-roles)"; exit 2 ;;
esac
if [ -z "$QUERY" ] && [ -z "${PROFILE:-}" ] && [ -z "${ENABLED_VESSELS:-}" ] && [ -z "${ENABLED_ROLES:-}" ] && [ -z "${DISABLED_VESSELS:-}" ]; then
  log "no ENABLED_ROLES/ENABLED_VESSELS/DISABLED_VESSELS set — all units enabled (default)"
fi
csv() { echo "$1" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' || true; }
expand_roles() {
  local out="" known_roles src="${1-${ENABLED_ROLES:-}}"
  known_roles="$(jq -r '[.vessels[].role] | unique | .[]' "$INV" 2>/dev/null)"
  for tok in $(csv "$src"); do
    local grp
    grp="$(jq -r --arg t "$tok" '.roles[$t] // empty | .[]?' "$INV" 2>/dev/null || true)"
    if [ -n "$grp" ]; then
      out="$out $grp"
    elif echo "$known_roles" | grep -qx "$tok"; then
      out="$out $tok"
    else
      echo "__INVALID_ROLE__:$tok"
      return 0
    fi
  done
  echo "$out" | tr ' ' '\n' | grep -v '^$' | sort -u
}
manageable_units() { jq -r '.vessels[] | select((.manifest // false) | not) | .unit' "$INV"; }
role_of() { jq -r --arg u "$1" '.vessels[] | select(.unit==$u) | .role' "$INV"; }
all_units() { jq -r '.vessels[].unit' "$INV"; }
resolve_token() {
  local t="$1"
  if all_units | grep -qx "$t"; then echo "$t"; return 0; fi
  if all_units | grep -qx "$t.service"; then echo "$t.service"; return 0; fi
  if all_units | grep -qx "$t.timer"; then echo "$t.timer"; return 0; fi
  return 1
}
resolve_list() {
  local out="" tok r
  for tok in $(csv "$1"); do
    if r="$(resolve_token "$tok")"; then out="$out $r"; else out="$out __UNRESOLVED__:$tok"; fi
  done
  echo "$out" | tr ' ' '\n' | grep -v '^$' || true
}
fatal_if_unresolved() {
  local what="$1" list="$2" bad
  bad="$(echo "$list" | sed -n 's/^__UNRESOLVED__://p' | tr '\n' ' ')"
  [ -n "$bad" ] || return 0
  log "FATAL: $what names no unit in the inventory: $bad"
  log "  known vessels: $(all_units | sed 's/\.\(service\|timer\)$//' | sort -u | tr '\n' ' ')"
  exit 1
}
profile_canonical() {
  local a
  a="$(jq -r --arg p "$1" '.profile_aliases[$p] // empty' "$INV" 2>/dev/null || true)"
  if [ -n "$a" ]; then echo "$a"; else echo "$1"; fi
}
profile_kind() {
  jq -r --arg p "$1" '(.profiles // {})[$p] as $l | (.composed_profiles // {})[$p] as $c
    | if $l != null and $c != null then "ambiguous"
      elif ($l | type) == "array" then "list"
      elif ($c | type) == "object" then "composed"
      else "none" end' "$INV" 2>/dev/null || echo none
}
profile_field_csv() {
  jq -r --arg p "$1" --arg f "$2" '.composed_profiles[$p][$f] // [] | join(",")' "$INV" 2>/dev/null || true
}
unknown_profile() {
  log "FATAL: PROFILE='$1' names no entry in .profiles or .composed_profiles — known: $(jq -r '[(.profiles // {} | keys[]), (.composed_profiles // {} | keys[]), (.profile_aliases // {} | keys[])] | unique | join(", ")' "$INV" 2>/dev/null)"
  exit 1
}
ambiguous_profile() {
  log "FATAL: PROFILE='$1' is defined in both .profiles and .composed_profiles; one name must mean one composition"
  exit 1
}
if [ "$QUERY" = "--profile-roles" ]; then
  [ -n "${PROFILE:-}" ] || exit 0
  _qp="$(profile_canonical "$PROFILE")"
  case "$(profile_kind "$_qp")" in
    composed) profile_field_csv "$_qp" roles ;;
    list) : ;;
    ambiguous) ambiguous_profile "$_qp" ;;
    *) unknown_profile "$PROFILE" ;;
  esac
  exit 0
fi
DESIRED=""
if [ -n "${PROFILE:-}" ]; then
  _profile="$(profile_canonical "$PROFILE")"
  if [ "$_profile" != "$PROFILE" ]; then log "PROFILE '$PROFILE' is a deprecated name; using its replacement '$_profile'"; fi
  case "$(profile_kind "$_profile")" in
    list)
      DESIRED="$(jq -r --arg p "$_profile" '.profiles[$p][]?' "$INV" 2>/dev/null || true)"
      [ -n "$DESIRED" ] || unknown_profile "$PROFILE"
      log "explicit PROFILE '$_profile': $(echo $DESIRED | tr '\n' ' ')"
      ;;
    composed)
      _p_roles="$(profile_field_csv "$_profile" roles)"
      _p_units="$(profile_field_csv "$_profile" vessels)"
      if [ -z "$_p_roles$_p_units" ]; then unknown_profile "$PROFILE"; fi
      ROLES="$(expand_roles "$_p_roles")"
      if echo "$ROLES" | grep -q '^__INVALID_ROLE__:'; then log "FATAL: PROFILE '$_profile' names unknown role token(s): $(echo "$ROLES" | sed -n 's/^__INVALID_ROLE__://p' | tr '\n' ' ')"; exit 1; fi
      for u in $(manageable_units); do
        r="$(role_of "$u")"
        if echo "$ROLES" | grep -qx "$r"; then DESIRED="$DESIRED
$u"; fi
      done
      if [ -n "$_p_units" ]; then
        _p_named="$(resolve_list "$_p_units")"
        fatal_if_unresolved "PROFILE '$_profile' vessels" "$_p_named"
        DESIRED="$DESIRED
$_p_named"
      fi
      log "PROFILE '$_profile' expands to roles: $(echo $ROLES | tr '\n' ' ')${_p_units:+ plus units: $(echo "$_p_units" | tr ',' ' ')}"
      ;;
    ambiguous) ambiguous_profile "$_profile" ;;
    *) unknown_profile "$PROFILE" ;;
  esac
elif [ -n "${ENABLED_VESSELS:-}" ]; then
  DESIRED="$(resolve_list "${ENABLED_VESSELS}")"
  fatal_if_unresolved "ENABLED_VESSELS" "$DESIRED"
  log "explicit ENABLED_VESSELS: $(echo $DESIRED | tr '\n' ' ')"
elif [ -n "${ENABLED_ROLES:-}" ]; then
  ROLES="$(expand_roles)"
  if echo "$ROLES" | grep -q '^__INVALID_ROLE__:'; then
    _bad="$(echo "$ROLES" | sed -n 's/^__INVALID_ROLE__://p' | tr '\n' ' ')"
    log "FATAL: ENABLED_ROLES contains unknown token(s): $_bad"
    log "  role groups: $(jq -r '.roles // {} | keys | join(", ")' "$INV" 2>/dev/null)"
    log "  bare roles:  $(jq -r '[.vessels[].role] | unique | join(", ")' "$INV" 2>/dev/null)"
    exit 1
  fi
  log "ENABLED_ROLES expands to: $(echo $ROLES | tr '\n' ' ')"
  for u in $(manageable_units); do
    r="$(role_of "$u")"
    if echo "$ROLES" | grep -qx "$r"; then DESIRED="$DESIRED
$u"; fi
  done
else DESIRED="$(manageable_units)"; fi
if [ -n "${ENABLED_EXTRA_VESSELS:-}" ]; then
  EXTRA="$(resolve_list "${ENABLED_EXTRA_VESSELS}")"
  fatal_if_unresolved "ENABLED_EXTRA_VESSELS" "$EXTRA"
  log "ENABLED_EXTRA_VESSELS (additive): $(echo $EXTRA | tr '\n' ' ')"
  DESIRED="$DESIRED
$EXTRA"
fi
_paired=""
for _t in $DESIRED; do
  case "$_t" in
    *.timer) ;;
    *) continue ;;
  esac
  _svc="${_t%.timer}.service"
  if echo "$DESIRED" | grep -qx "$_svc"; then continue; fi
  if manageable_units | grep -qx "$_svc"; then
    _paired="$_paired $_svc"
    DESIRED="$DESIRED
$_svc"
  fi
done
[ -n "$_paired" ] && log "paired with a desired .timer (would have been masked):$_paired"
_paired_t=""
for _s in $DESIRED; do
  case "$_s" in
    *.service) ;;
    *) continue ;;
  esac
  _tmr="${_s%.service}.timer"
  if echo "$DESIRED" | grep -qx "$_tmr"; then continue; fi
  if manageable_units | grep -qx "$_tmr"; then
    _paired_t="$_paired_t $_tmr"
    DESIRED="$DESIRED
$_tmr"
  fi
done
[ -n "$_paired_t" ] && log "paired with a desired .service (its schedule):$_paired_t"
DISABLED_EXPLICIT="$(resolve_list "${DISABLED_VESSELS:-}")"
fatal_if_unresolved "DISABLED_VESSELS" "$DISABLED_EXPLICIT"
RETIRED="$(jq -r '.vessels[] | select(.retired == true) | .unit' "$INV" 2>/dev/null || true)"
for _r in $RETIRED; do echo "$DESIRED" | grep -qx "$_r" && log "retired (masked whatever the selection): $_r"; done
is_desired() { echo "$DESIRED" | grep -qx "$1" && ! echo "$DISABLED_EXPLICIT" | grep -qx "$1" && ! echo "$RETIRED" | grep -qx "$1"; }
disabled_count=0
for u in $(manageable_units); do
  if is_desired "$u"; then
    if [ -L "/etc/systemd/system/$u" ] && [ "$(readlink "/etc/systemd/system/$u")" = "/dev/null" ]; then
      if [ "$DRY_RUN" = "1" ]; then
        log "DRY-RUN would unmask: $u"
      else rm -f "/etc/systemd/system/$u" && log "unmasked: $u"; fi
    fi
    if [ "$DRY_RUN" != "1" ] && [ "$(systemctl is-enabled "$u" 2>/dev/null)" = "disabled" ]; then
      _timer="${u%.service}.timer"
      if [ "$u" != "${u%.service}" ] && echo "$DESIRED" | grep -qx "$_timer"; then
        :
      else systemctl enable "$u" >/dev/null 2>&1 && log "enabled: $u (was never enabled — new unit)"; fi
    fi
    continue
  fi
  if [ "$DRY_RUN" = "1" ]; then
    log "DRY-RUN would disable: $u"
  else
    systemctl disable "$u" >/dev/null 2>&1 || log "warn: could not disable $u"
    if [ -f "/etc/systemd/system/$u" ] && [ ! -L "/etc/systemd/system/$u" ]; then
      log "warn: $u has a real unit file in /etc — cannot mask (dynamic vessel?)"
    else ln -sf /dev/null "/etc/systemd/system/$u" 2>/dev/null || log "warn: could not mask $u"; fi
    log "disabled+masked: $u"
  fi
  disabled_count=$((disabled_count + 1))
done
for u in $DISABLED_EXPLICIT; do
  case "$u" in __UNRESOLVED__:*) continue ;; esac
  manageable_units | grep -qx "$u" && continue   # handled by the loop above
  all_units | grep -qx "$u" || continue          # not inventory-named at all
  if [ "$DRY_RUN" = "1" ]; then log "DRY-RUN would disable (manifest): $u"; continue; fi
  systemctl disable "$u" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/multi-user.target.wants/$u" 2>/dev/null || true
  if [ -f "/etc/systemd/system/$u" ] && [ ! -L "/etc/systemd/system/$u" ]; then
    log "disabled (manifest, wants-symlink removed): $u"
  else
    ln -sf /dev/null "/etc/systemd/system/$u" 2>/dev/null || log "warn: could not mask $u"
    log "disabled+masked (manifest): $u"
  fi
done
log "done — $disabled_count unit(s) $( [ "$DRY_RUN" = "1" ] && echo 'would be' || echo '' ) disabled; the rest stay enabled"
all_inventory_units() { jq -r '.vessels[].unit' "$INV"; jq -r '.vessels[].unit' "$INV" | sed -n 's/\.timer$/.service/p'; }
unmanaged="$(comm -13 \
  <(all_inventory_units | sort -u) \
  <(cd /usr/lib/systemd/system 2>/dev/null \
      && grep -lE '/vessels/|/usr/local/share/substrate|/opt/substrate|SUBSTRATE_ROOT|/workspace/git/super-repo' -- *.service *.timer 2>/dev/null \
      | grep -v -- '-mitosis-' | sort -u) 2>/dev/null || true)"
if [ -n "$unmanaged" ]; then
  log "warn: $(echo "$unmanaged" | wc -l) shipped unit(s) absent from the inventory — ungoverned by ENABLED_ROLES, they run in every role:"
  for u in $unmanaged; do log "warn:   unmanaged: $u"; done
else log "inventory conformance: every shipped vessel unit is governed by role selection"; fi
