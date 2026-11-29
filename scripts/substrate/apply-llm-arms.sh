#!/usr/bin/env bash
set -uo pipefail
set -a; . /etc/substrate/env 2>/dev/null || true; set +a
RENDER=""
for c in /usr/local/bin/render-llm-arms /usr/local/share/substrate/super-repo/scripts/substrate/render-llm-arms.sh "$(dirname "$0")/render-llm-arms.sh"; do
  if [ -x "$c" ]; then RENDER="$c"; break; fi
done
if [ -z "$RENDER" ]; then echo "[arms] no renderer found — nothing to do" >&2; exit 0; fi
echo "[arms] rendering LLM arm units ($RENDER)"
if ! "$RENDER"; then echo "[arms] render-llm-arms failed — leaving the current arm set untouched" >&2; exit 1; fi
_models_wanted=1
if [ -n "${ENABLED_ROLES:-}" ] && [ -x /usr/local/bin/apply-inventory ]; then
  _expansion="$(DRY_RUN=1 ENABLED_ROLES="$ENABLED_ROLES" /usr/local/bin/apply-inventory 2>&1 || true)"
  case "$_expansion" in
    *"expands to:"*) printf '%s' "$_expansion" | grep -Eq 'expands to:.*(^| )models( |$)' || _models_wanted=0 ;;
    *) : ;;
  esac
fi
_pr=""
if [ -n "${PROFILE:-}" ] && [ -x /usr/local/bin/apply-inventory ]; then _pr="$(/usr/local/bin/apply-inventory --profile-roles 2>/dev/null || true)"; fi
if [ -n "$_pr" ]; then
  _expansion="$(DRY_RUN=1 PROFILE= ENABLED_VESSELS= ENABLED_ROLES="$_pr" /usr/local/bin/apply-inventory 2>&1 || true)"
  case "$_expansion" in
    *"expands to:"*)
      _models_wanted=1
      printf '%s' "$_expansion" | grep -Eq 'expands to:.*(^| )models( |$)' || _models_wanted=0 ;;
    *) : ;;
  esac
elif [ -n "${PROFILE:-}" ] || [ -n "${ENABLED_VESSELS:-}" ]; then
  _models_wanted=0
  case ",${ENABLED_VESSELS:-}," in *,llm-*) _models_wanted=1 ;; esac
fi
for _r in /etc/systemd/system/llm-*.service; do
  [ -f "$_r" ] || continue
  _id="$(basename "$_r" .service)"; _id="${_id#llm-}"
  _static="llm-resolver-${_id}.service"
  if [ -f "/lib/systemd/system/$_static" ] || [ -f "/etc/systemd/system/$_static" ]; then
    echo "[arms] WARNING: $_static exists and duplicates rendered llm-${_id}.service on the same port." >&2
    echo "[arms] WARNING: these units were deleted; a stale image or a hand-placed file has reintroduced one." >&2
    echo "[arms] WARNING: expect an EADDRINUSE restart loop reporting 'activating', never 'failed'." >&2
    rm -f "/etc/systemd/system/multi-user.target.wants/$_static"
    [ "${RELOAD:-0}" = 1 ] && systemctl stop "$_static" >/dev/null 2>&1
  fi
done
mkdir -p /etc/systemd/system/multi-user.target.wants
_want=""; _drop=""
for u in /etc/systemd/system/llm-*.service; do
  [ -f "$u" ] || continue
  _b="$(basename "$u")"
  case ",${DISABLED_VESSELS:-}," in
    *",$_b,"*)
      rm -f "/etc/systemd/system/multi-user.target.wants/$_b"; _drop="$_drop $_b"
      echo "[arms] $_b left DISABLED (DISABLED_VESSELS)"; continue ;;
  esac
  if [ "$_models_wanted" = 0 ]; then rm -f "/etc/systemd/system/multi-user.target.wants/$_b"; _drop="$_drop $_b"; echo "[arms] $_b NOT enabled — role 'models' is not in this selection"; continue; fi
  if [ -L "/etc/systemd/system/multi-user.target.wants/$_b" ]; then _was_linked=1; else _was_linked=0; fi
  ln -sf "../$_b" "/etc/systemd/system/multi-user.target.wants/$_b"; _want="$_want $_b"
  [ "$_was_linked" = 1 ] || echo "[arms] enabled $_b"
done
if [ "${RELOAD:-0}" = 1 ]; then
  systemctl daemon-reload >/dev/null 2>&1
  for b in $_drop; do systemctl stop "$b" >/dev/null 2>&1 && echo "[arms] stopped $b"; done
  for b in $_want; do
    _pre=$(systemctl show "$b" -p ActiveState --value 2>/dev/null)
    systemctl start "$b" >/dev/null 2>&1 || true
    _post=$(systemctl show "$b" -p ActiveState --value 2>/dev/null)
    _cond=$(systemctl show "$b" -p ConditionResult --value 2>/dev/null)
    if [ "$_pre" = "$_post" ]; then
      :
    elif [ "$_post" = active ] || [ "$_post" = activating ]; then
      echo "[arms] started $b"
    elif [ "$_cond" = no ]; then
      echo "[arms] $b not started (ExecCondition skip — normal for a keyless arm)"
    else echo "[arms] $b FAILED to start (state=$_post)"; fi
  done
fi
