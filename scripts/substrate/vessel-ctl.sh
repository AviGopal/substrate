#!/usr/bin/env bash
set -uo pipefail
if [ $# -eq 0 ]; then echo "usage: vessel-ctl <list|status|restart|start|stop|logs|install|uninstall|sync|deregister|apply|drift> [vessel] [--container NAME] [-n LINES]" >&2; exit 1; fi
ACTION="$1"
VESSEL="${2:-}"
shift || true; shift || true
CONTAINER="substrate-live"
LINES=50
while [[ $# -gt 0 ]]; do
  case "$1" in
    --container) CONTAINER="$2"; shift 2;;
    --security-incident) SECURITY_INCIDENT=1; shift;;
    --probe-window-unverified) PW_UNVERIFIED=1; shift;;
    -n|--lines)  LINES="$2";     shift 2;;
    *) shift;;
  esac
done
unit_of() { case "$1" in *.service|*.timer|*.socket) printf '%s' "$1";; *) printf '%s.service' "$1";; esac; }
if command -v docker >/dev/null 2>&1 && [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "true" ]; then
  IN_CONTAINER=0
elif command -v docker >/dev/null 2>&1 && docker inspect "$CONTAINER" >/dev/null 2>&1; then
  echo "{\"ok\":false,\"error\":\"container '$CONTAINER' exists but is NOT running — start it before installing vessels\"}"
  exit 1
else IN_CONTAINER=1; fi
csh() { if [ "$IN_CONTAINER" = 1 ]; then bash -c "$1"; else docker exec "$CONTAINER" bash -c "$1"; fi; }
PW_STATE_SCRIPT='
env_v() { grep -a -m1 "^$1=" /etc/substrate/env 2>/dev/null | cut -d= -f2- | tr -d "\""; }
K=$(env_v METABOB_API_KEY); ME=$(env_v FED_SUBSTRATE_ID); H=$(hostname); NOW=$(date -u +%s)
hdr() { [ -n "$K" ] && printf "header = \"Authorization: ApiKey %s\"\n" "$K"; }
cap=""; o=$(hdr | curl -K - -s --max-time 5 -w "\n%{http_code}" "${ACTIVITY_API_ENDPOINT:-http://127.0.0.1:8080}/v2/tuning-params/pull_sync.probe_window_max_seconds" 2>/dev/null)
case "${o##*$'"'"'\n'"'"'}" in 2[0-9][0-9]) cap=$(printf "%s" "${o%$'"'"'\n'"'"'*}" | jq -r ".value // empty | floor? // empty" 2>/dev/null) ;; esac
case "$cap" in ""|*[!0-9]*) cap=7200; logger -t vessel-ctl "tuning_param_fallback name=pull_sync.probe_window_max_seconds default=7200" 2>/dev/null ;; esac
q() { hdr | curl -K - -s -m10 -X POST http://127.0.0.1:8090/v2/impulses/resolve -H "Content-Type: application/json" -d "{\"impulse\":{\"type\":\"poolImpulse\",\"shape\":\"$1\",\"status\":\"open\"}}" 2>/dev/null; }
pick() { jq -r --arg sh "$1" --arg me "${ME:-$H}" --arg h "$H" --argjson now "$NOW" --argjson cap "$cap" "[.. | objects | select(has(\"body\") and has(\"id\")) | select((.shape // \$sh) == \$sh) | select(.body.node == \$me or .body.node == \$h) | ((.body.from // null) | if . == null then null else (sub(\"\\\\.[0-9]+Z$\"; \"Z\") | fromdateiso8601? // null) end) as \$f | ((.body.until // null) | if . == null then null else (sub(\"\\\\.[0-9]+Z$\"; \"Z\") | fromdateiso8601? // null) end) as \$u | select(\$f == null or \$f <= \$now) | select(\$u == null or \$u > \$now) | select(\$f != null and (\$f + \$cap) > \$now)] | if length > 0 then (.[0].id | tostring) + \" until=\" + ((.[0].body.until // \"open-ended\") | tostring) + \" tag=\" + ((.[0].body.tag // \"\") | tostring) else \"\" end" 2>/dev/null; }
w=$(q probeWindow); printf "%s" "$w" | jq -e ". != null" >/dev/null 2>&1 || { echo UNREADABLE; exit 0; }
win=$(printf "%s" "$w" | pick probeWindow); [ -n "$win" ] || { echo NONE; exit 0; }
ov=$(q probeWindowOverride | pick probeWindowOverride)
if [ -n "$ov" ]; then echo "OVERRIDDEN $win by $ov"; else echo "OPEN $win"; fi
'
probe_window_state() { csh "$PW_STATE_SCRIPT"; }
probe_window_guard() {
  local st; st="$(probe_window_state 2>/dev/null | head -1)"
  case "$st" in
    NONE) return 0 ;;
    OVERRIDDEN*) csh "logger -t vessel-ctl 'PROBE WINDOW OVERRIDDEN (probeWindowOverride record): $1 $VESSEL; ${st#OVERRIDDEN }'" 2>/dev/null || true; return 0 ;;
    OPEN*)
      if [ "${SECURITY_INCIDENT:-0}" = 1 ]; then
        csh "logger -t vessel-ctl 'PROBE WINDOW OVERRIDDEN (--security-incident): $1 $VESSEL during ${st#OPEN }'" 2>/dev/null || true; return 0; fi
      echo "{\"ok\":false,\"action\":\"$1\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\",\"error\":\"probe window open on this node (${st#OPEN }); restarts are held until it ends. A live security incident: pass --security-incident (logged).\"}"; return 1 ;;
    *)
      if [ "${PW_UNVERIFIED:-0}" = 1 ] || [ "${SECURITY_INCIDENT:-0}" = 1 ]; then
        csh "logger -t vessel-ctl 'PROBE WINDOW UNVERIFIED (store unreadable): $1 $VESSEL allowed by override'" 2>/dev/null || true; return 0; fi
      echo "{\"ok\":false,\"action\":\"$1\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\",\"error\":\"cannot read probeWindow records (development-vessel unreachable?); refusing (fail closed). Pass --probe-window-unverified to proceed (logged).\"}"; return 1 ;;
  esac
}
selection_override() {
  _sel_out=""
  for _sel_v in PROFILE ENABLED_VESSELS ENABLED_ROLES ENABLED_EXTRA_VESSELS DISABLED_VESSELS; do
    eval "_sel_val=\${$_sel_v:-}"
    [ -n "$_sel_val" ] || continue
    _sel_esc=$(printf '%s' "$_sel_val" | sed "s/'/'\\\\''/g")
    _sel_out="$_sel_out $_sel_v='$_sel_esc'"
  done
  printf '%s' "$_sel_out"
}
if [ "$IN_CONTAINER" = 1 ]; then CONTAINER="$(cat /etc/hostname 2>/dev/null || hostname 2>/dev/null || echo self)"; fi
MANIFEST_PATHS='/workspace/substrate/fleet/vessels.manifest.json /usr/local/share/substrate/vessels.manifest.json'
manifest_json() { csh "for m in $MANIFEST_PATHS; do [ -f \"\$m\" ] && { cat \"\$m\"; exit 0; }; done; echo '{\"vessels\":[]}'"; }
entry() { manifest_json | jq -e --arg n "$VESSEL" '.vessels[] | select(.name==$n)'; }
CLONE_DIR=/workspace/git/vessels
RUNTIME_DIR=/vessels
INSTALLED_JSON=/workspace/substrate/fleet/installed.json
record_installed() {
  csh "mkdir -p /workspace/substrate/fleet; f='$INSTALLED_JSON'; [ -f \"\$f\" ] || echo '{\"installed\":[]}' > \"\$f\"; \
       jq --arg n '$VESSEL' '.installed = ((.installed // []) + [\$n] | unique)' \"\$f\" > \"\$f.tmp\" && mv \"\$f.tmp\" \"\$f\"" || true
}
unrecord_installed() {
  csh "f='$INSTALLED_JSON'; [ -f \"\$f\" ] && jq --arg n '$VESSEL' '.installed = ((.installed // []) - [\$n])' \"\$f\" > \"\$f.tmp\" && mv \"\$f.tmp\" \"\$f\"" || true
}
ensure_clone() {
  local v="$1" repo="${2:-$1}"
  csh "set -e
    [ -d '$CLONE_DIR/$v/.git' ] && exit 0
    set -a; . /etc/substrate/env 2>/dev/null || true; set +a
    OWNER=\"\${SUBSTRATE_REPO_OWNER:-AviGopal}\"
    export GIT_TERMINAL_PROMPT=0
    mkdir -p '$CLONE_DIR'
    git clone -q --branch dev \"https://github.com/\$OWNER/$repo.git\" '$CLONE_DIR/$v'"
}
case "$ACTION" in
  list)
    manifest_json | jq -r '.vessels[].name' | while read -r n; do
      active=$(csh "systemctl is-active '$n.service' 2>/dev/null || true" 2>/dev/null | head -n1)
      active=${active:-unknown}
      printf '{"name":"%s","active":"%s"}\n' "$n" "$active"
    done | jq -s '{vessels: .}'
    ;;
  install)
    e=$(entry) || { echo "{\"ok\":false,\"error\":\"vessel '$VESSEL' not in manifest\"}"; exit 1; }
    port=$(echo "$e" | jq -r '.health_port // empty')
    if [ -n "$port" ]; then
      clash=$(csh "for f in /workspace/substrate/fleet/vessels.inventory.json /workspace/substrate/fleet/vessels.manifest.json; do [ -f \"\$f\" ] && jq -r --arg v '$VESSEL' '.vessels[] | select((.name // .unit) != \$v and ((.name // .unit) | sub(\"\\\\.service\$|\\\\.timer\$\"; \"\")) != \$v) | .health_port // empty' \"\$f\"; done" | grep -cx "$port" || true)
      if [ "${clash:-0}" -gt 0 ]; then echo "{\"ok\":false,\"error\":\"health_port $port already claimed by another fleet entry\"}"; exit 1; fi
    fi
    repo=$(echo "$e" | jq -r '.repo // .name')
    workdir_raw=$(echo "$e" | jq -r '.workdir')
    case "$workdir_raw" in
      *'$VESSEL_CLONE'*|*'$RUNTIME'*)
        ensure_clone "$VESSEL" "$repo" || { echo "{\"ok\":false,\"error\":\"clone failed for $repo (PAT/network?)\"}"; exit 1; }
        ;;
      *'$REPO_ROOT'*) : ;;
    esac
    if [[ "$workdir_raw" == *'$RUNTIME'* ]]; then csh "mkdir -p '$RUNTIME_DIR/$VESSEL'"; csh "/usr/local/bin/mirror-to-live '$VESSEL' '$CLONE_DIR'" || true; fi
    wd=$(csh "MITOSIS_PUSH_CLONE_DIR=$CLONE_DIR /usr/local/bin/render-unit '$VESSEL' 2>/dev/null | sed -n 's/^WorkingDirectory=//p'")
    install_note=""
    if [ -z "$wd" ]; then
      install_note="render-unit produced no WorkingDirectory"
    elif ! csh "[ -d '$wd' ]"; then
      echo "{\"ok\":false,\"action\":\"install\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\",\"error\":\"WORKDIR ABSENT ($wd) — refusing to install a unit that cannot chdir; if a baked vendor unit exists it keeps serving. Create the workdir (clone the super-repo) or point the manifest workdir at a baked path.\"}"
      exit 1
    elif ! csh "[ -f '$wd/package.json' ]"; then
      install_note="no package.json in $wd (nothing to install)"
    elif csh "cd '$wd' && /root/.bun/bin/bun install --silent >/dev/null 2>&1"; then
      install_note="dependencies installed"
    else
      install_note="BUN INSTALL FAILED in $wd"
      echo "{\"warn\":\"$VESSEL: $install_note\"}" >&2
    fi
    secs=$(echo "$e" | jq -r '.secrets[]?' | tr '\n' ' ')
    if [[ -n "$secs" ]]; then
      csh "set -a; [ -f /usr/local/share/substrate/secrets.env.sh ] && source /usr/local/share/substrate/secrets.env.sh >/dev/null 2>&1 || true; set +a; \
           sm=/usr/local/share/substrate/secrets-manifest.json; \
           for k in $secs; do v=\"\${!k:-}\"; [ -n \"\$v\" ] || continue; f=/etc/substrate/env; \
             if [ -f \"\$sm\" ] && jq -e --arg k \"\$k\" '.secrets[\$k] != null' \"\$sm\" >/dev/null 2>&1; then \
               if ! jq -e --arg k \"\$k\" --arg u '$VESSEL' '.secrets[\$k].units | index(\$u) != null' \"\$sm\" >/dev/null 2>&1; then echo \"[vessel-ctl] not writing scoped secret \$k: $VESSEL is not its declared consumer\" >&2; continue; fi; \
               f=/etc/substrate/\$(jq -r '.unit_file' \"\$sm\" | sed 's/{unit}/$VESSEL/'); [ -d /etc/substrate/private ] || mkdir -p -m 700 /etc/substrate/private; mkdir -p -m 700 \"\$(dirname \"\$f\")\"; [ -f \"\$f\" ] || { : > \"\$f\"; chmod 600 \"\$f\"; }; v=\"\\\"\$v\\\"\"; \
               { grep -v \"^\$k=\" /etc/substrate/env || true; } > /etc/substrate/env.tmp && chmod 600 /etc/substrate/env.tmp && mv /etc/substrate/env.tmp /etc/substrate/env; fi; \
             { grep -v \"^\$k=\" \"\$f\" || true; echo \"\$k=\$v\"; } > \"\$f.tmp\" && chmod 600 \"\$f.tmp\" && mv \"\$f.tmp\" \"\$f\"; done"
    fi
    csh "/usr/local/bin/render-unit '$VESSEL' > /etc/systemd/system/$VESSEL.service"
    csh "systemctl daemon-reload && systemctl enable --now $VESSEL.service" >/dev/null 2>&1 || true
    post=$(echo "$e" | jq -r '.post_install // empty')
    post_status="none"
    if [[ -n "$post" ]]; then
      if csh "$post" >/dev/null 2>&1; then post_status="ok"; else post_status="failed"; fi
    fi
    record_installed
    active=$(csh "systemctl is-active '$VESSEL.service' 2>/dev/null || true" 2>/dev/null | head -n1)
    active=${active:-unknown}
    self_rec=$(echo "$e" | jq -r '.self_recovery // false')
    echo "{\"ok\":true,\"action\":\"installed\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\",\"active\":\"$active\",\"self_recovery\":$self_rec,\"deps\":\"$install_note\",\"post_install\":\"$post_status\"}"
    ;;
  sync)
    if ! entry >/dev/null 2>&1; then
      if ! csh "systemctl cat '$VESSEL.service' >/dev/null 2>&1"; then
        echo "{\"ok\":false,\"action\":\"sync\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\",\"error\":\"no manifest entry and no unit '$VESSEL.service' in this fleet — try: vessel-ctl status\"}"; exit 1
      fi
    fi
    csh "cd '$CLONE_DIR/$VESSEL' 2>/dev/null && GIT_TERMINAL_PROMPT=0 git pull --ff-only --no-rebase -q origin dev" || true
    csh "/usr/local/bin/mirror-to-live '$VESSEL' '$CLONE_DIR'" || { echo "{\"ok\":false,\"error\":\"mirror failed\"}"; exit 1; }
    csh "systemctl restart $VESSEL.service" >/dev/null 2>&1 || true
    active=$(csh "systemctl is-active '$VESSEL.service' 2>/dev/null || true" 2>/dev/null | head -n1)
    active=${active:-unknown}
    echo "{\"ok\":true,\"action\":\"synced\",\"vessel\":\"$VESSEL\",\"active\":\"$active\"}"
    ;;
  deregister)
    [ -n "$VESSEL" ] || { echo "{\"ok\":false,\"error\":\"usage: vessel-ctl deregister <vessel>\"}"; exit 1; }
    if ! csh "systemctl cat '$(unit_of "$VESSEL")' >/dev/null 2>&1" 2>/dev/null; then echo "{\"ok\":false,\"error\":\"no such unit '$(unit_of "$VESSEL")' in this fleet — try: vessel-ctl status\"}"; exit 1; fi
    csh "/usr/local/bin/discovery-deregister '$VESSEL'"; _dr=$?
    case "$_dr" in
      0) echo "{\"ok\":true,\"action\":\"deregistered\",\"vessel\":\"$VESSEL\"}" ;;
      2) echo "{\"ok\":true,\"action\":\"noop\",\"vessel\":\"$VESSEL\",\"note\":\"no registry entry matched — nothing to remove\"}" ;;
      *) echo "{\"ok\":false,\"action\":\"deregister\",\"vessel\":\"$VESSEL\",\"error\":\"discovery-deregister failed\"}"; exit 1 ;;
    esac
    ;;
  uninstall)
    [ -n "$VESSEL" ] || { echo "{\"ok\":false,\"error\":\"usage: vessel-ctl uninstall <vessel>\"}"; exit 1; }
    if ! entry >/dev/null 2>&1; then
      if ! csh "test -f /etc/systemd/system/$VESSEL.service"; then
        echo "{\"ok\":false,\"action\":\"uninstall\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\",\"error\":\"no manifest entry and no installed unit '$VESSEL.service' — nothing to uninstall\"}"; exit 1
      fi
      echo "{\"warn\":\"'$VESSEL' not in manifest; removing its installed unit anyway\"}" >&2
    fi
    csh "systemctl disable --now $VESSEL.service 2>/dev/null || true; rm -f /etc/systemd/system/$VESSEL.service; systemctl daemon-reload" >/dev/null 2>&1 || true
    csh "/usr/local/bin/discovery-deregister '$VESSEL'" || true
    unrecord_installed
    echo "{\"ok\":true,\"action\":\"uninstalled\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\"}"
    ;;
  restart)
    [ -n "$VESSEL" ] || { echo '{"ok":false,"error":"usage: vessel-ctl restart <vessel>"}'; exit 1; }
    probe_window_guard restart || exit 1
    U="$(unit_of "$VESSEL")"
    if ! csh "systemctl cat '$U' >/dev/null 2>&1"; then
      echo "{\"ok\":false,\"action\":\"restart\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\",\"error\":\"no such unit '$U' in this fleet — try: vessel-ctl status\"}"; exit 1
    fi
    if [ "$(csh "systemctl is-enabled '$U' 2>&1" | head -1)" = masked ]; then
      echo "{\"ok\":false,\"action\":\"restart\",\"vessel\":\"$VESSEL\",\"unit\":\"$U\",\"container\":\"$CONTAINER\",\"error\":\"unit is MASKED — the current vessel selection excludes it, so systemd will refuse. Change the selection and run 'vessel-ctl apply', or unmask it deliberately.\"}"; exit 1
    fi
    PID0="$(csh "systemctl show '$U' -p MainPID --value 2>/dev/null" | head -1)"
    RERR="$(csh "systemctl restart '$U' 2>&1" | head -3)"
    ST="$(csh "systemctl is-active '$U' 2>&1" | head -1)"
    NR="$(csh "systemctl show '$U' -p NRestarts --value 2>/dev/null" | head -1)"
    PID1="$(csh "systemctl show '$U' -p MainPID --value 2>/dev/null" | head -1)"
    OK=false; [ "$ST" = active ] && [ "$PID1" != "$PID0" ] && OK=true
    if [ "$OK" = true ]; then
      echo "{\"ok\":true,\"action\":\"restart\",\"vessel\":\"$VESSEL\",\"unit\":\"$U\",\"container\":\"$CONTAINER\",\"active\":\"$ST\",\"mainpid\":\"$PID1\",\"nrestarts\":\"${NR:-0}\"}"
    else
      echo "{\"ok\":false,\"action\":\"restart\",\"vessel\":\"$VESSEL\",\"unit\":\"$U\",\"container\":\"$CONTAINER\",\"active\":\"$ST\",\"mainpid_before\":\"$PID0\",\"mainpid_after\":\"$PID1\",\"nrestarts\":\"${NR:-0}\",\"error\":\"$(printf '%s' "${RERR:-restart did not take: MainPID unchanged}" | tr -d '\"' | tr '\n' ' ')\"}"
      exit 1
    fi
    ;;
  start|stop)
    [ "$ACTION" = stop ] && { probe_window_guard stop || exit 1; }
    [ -n "$VESSEL" ] || { echo "{\"ok\":false,\"error\":\"usage: vessel-ctl $ACTION <vessel>\"}"; exit 1; }
    U="$(unit_of "$VESSEL")"
    if ! csh "systemctl cat '$U' >/dev/null 2>&1"; then
      echo "{\"ok\":false,\"action\":\"$ACTION\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\",\"error\":\"no such unit '$U' in this fleet — try: vessel-ctl status\"}"; exit 1
    fi
    ERR="$(csh "systemctl $ACTION '$U' 2>&1" | head -3)"
    ST="$(csh "systemctl is-active '$U' 2>&1" | head -1)"
    case "$ACTION:$ST" in
      start:active|stop:inactive|stop:failed) OK=true ;;
      *) OK=false ;;
    esac
    echo "{\"ok\":$OK,\"action\":\"$ACTION\",\"vessel\":\"$VESSEL\",\"unit\":\"$U\",\"container\":\"$CONTAINER\",\"active\":\"$ST\"$( [ "$OK" = false ] && printf ',"error":"%s"' "$(printf '%s' "${ERR:-did not reach the expected state}" | tr -d '"' | tr '\n' ' ')" )}"
    [ "$OK" = true ] || exit 1
    ;;
  logs)
    [ -n "$VESSEL" ] || { echo '{"ok":false,"error":"usage: vessel-ctl logs <vessel> [-n LINES]"}'; exit 1; }
    U="$(unit_of "$VESSEL")"
    if ! csh "systemctl cat '$U' >/dev/null 2>&1"; then echo "no such unit '$U' in this fleet — try: vessel-ctl status" >&2; exit 1; fi
    csh "journalctl -u '$U' -n '$LINES' --no-pager"
    ;;
  status)
    if [ -n "$VESSEL" ]; then
      U="$(unit_of "$VESSEL")"
      if ! csh "systemctl cat '$U' >/dev/null 2>&1" 2>/dev/null; then
        echo "{\"ok\":false,\"action\":\"status\",\"vessel\":\"$VESSEL\",\"container\":\"$CONTAINER\",\"error\":\"no such unit '$U' in this fleet — try: vessel-ctl status\"}"; exit 1
      fi
      csh "printf '%-38s %-12s %-10s restarts=%s\n' '$U' \"\$(systemctl is-active '$U' 2>&1)\" \"\$(systemctl is-enabled '$U' 2>&1)\" \"\$(systemctl show '$U' -p NRestarts --value)\""
    else
      csh "_inv=\$(jq -r '.vessels[].unit' /workspace/substrate/fleet/vessels.inventory.json 2>/dev/null \
                   || jq -r '.vessels[].unit' /usr/local/share/substrate/vessels.inventory.json 2>/dev/null || true)
           # SERVICES **AND** TIMERS. This listed --type=service only, so the
           # timer half of the fleet had no row anywhere in the tool an operator
           # is told to confirm with. Measured: after a mask/unmask cycle 15
           # timers sat ActiveState=failed ('Unit to trigger vanished'),
           # enabled, with no next elapse — and \`status\` showed a clean fleet
           # because it could not see them at all. A timer that will never fire
           # is exactly as dead as a service that will never start.
           { systemctl list-units --type=service --all --no-legend --no-pager 2>/dev/null
             systemctl list-units --type=timer   --all --no-legend --no-pager 2>/dev/null; } \
           | sed 's/^[^a-zA-Z]*//' | awk '{print \$1}' \
           | grep -vE '^(systemd|dbus|getty|console-|user@|user-|modprobe|e2scrub|autovt|container-getty)' \
           | grep -v '@' | sort -u | while read -r u; do
               e=\$(systemctl is-enabled \"\$u\" 2>&1)
               # not-found units (systemd lists a referenced-but-absent unit like
               # auditd/syslog/connman) answer with an error sentence, not a state.
               case \"\$e\" in *'No such file'*|*Failed*) continue;; esac
               case \"\$e\" in generated|transient|indirect) continue;; esac
               # static is Debian's default for units with no [Install]; keep it
               # only when the inventory names the unit as ours.
               if [ \"\$e\" = static ] && ! echo \"\$_inv\" | grep -qx \"\$u\"; then continue; fi
               a=\$(systemctl is-active \"\$u\" 2>&1)
               case \"\$u\" in
                 *.timer)
                   # Timers are scoped to the inventory (its own .timer entry or
                   # the timer of an inventory service): the host image ships
                   # Debian's fstrim/apt-daily/e2scrub timers, which are not the
                   # fleet's and would pad the fleet view with rows an operator
                   # can do nothing about.
                   if ! echo \"\$_inv\" | grep -qx \"\$u\" && ! echo \"\$_inv\" | grep -qx \"\${u%.timer}.service\"; then continue; fi
                   # NRestarts is meaningless for a timer — it is never restarted,
                   # it elapses. The failure that matters is a timer that is
                   # enabled but will never fire again ('Unit to trigger
                   # vanished'), and the tell for that is an EMPTY next elapse.
                   # BOTH properties, not one. A CALENDAR timer (OnCalendar)
                   # populates NextElapseUSecRealtime and leaves Monotonic at 0;
                   # a MONOTONIC timer (OnUnitActiveSec — which is what the
                   # fleet's rhythm timers use) does the reverse. Reading only
                   # Realtime reported every fleet timer as dead, including ones
                   # \`list-timers\` showed with 18 minutes left. A timer is dead
                   # only when NEITHER is set.
                   nr=\$(systemctl show \"\$u\" -p NextElapseUSecRealtime --value 2>/dev/null)
                   nm=\$(systemctl show \"\$u\" -p NextElapseUSecMonotonic --value 2>/dev/null)
                   # 'infinity' is systemd's third way of saying never, and it is
                   # the one a real dead timer actually reports: masking the
                   # service a timer triggers leaves the timer enabled with
                   # NextElapseUSecMonotonic=infinity. Empty and 0 alone do not
                   # catch it — measured.
                   n=''
                   case \"\$nr\" in ''|0|*infinity*) ;; *) n=\"\$nr\" ;; esac
                   if [ -z \"\$n\" ]; then case \"\$nm\" in ''|0|*infinity*) ;; *) n=\"+\$nm\" ;; esac; fi
                   if [ -z \"\$n\" ]; then
                     # NO NEXT ELAPSE IS NOT THE SAME AS DEAD. An OnUnitActiveSec
                     # timer measures from its service's activation, so while that
                     # service is RUNNING the next elapse is legitimately
                     # 'infinity' — the timer is waiting for the run to finish,
                     # exactly as designed. Flagging that reported healthy
                     # short-cadence timers as permanently dead on every poll,
                     # which teaches an operator to ignore the one alarm this
                     # column exists to raise.
                     #
                     # The discriminator is the TARGET SERVICE's state, not the
                     # timer's: dead means no next elapse AND nothing running to
                     # produce one.
                     _svc_st=\$(systemctl show \"\${u%.timer}.service\" -p ActiveState --value 2>/dev/null)
                     if [ \"\$_svc_st\" = active ] || [ \"\$_svc_st\" = activating ]; then
                       n='waiting (its service is running; re-arms when it finishes)'
                     else
                       n='NEVER — enabled but will not fire'
                     fi
                   fi
                   printf '%-38s %-12s %-10s next=%s\n' \"\$u\" \"\$a\" \"\$e\" \"\$n\"
                   ;;
                 *)
                   printf '%-38s %-12s %-10s restarts=%s\n' \"\$u\" \"\$a\" \"\$e\" \"\$(systemctl show \"\$u\" -p NRestarts --value 2>/dev/null)\"
                   ;;
               esac
             done | sort -b -k2,2 -k1,1"
    fi
    ;;
  apply)
    echo "[apply] re-running vessel selection in $CONTAINER"
    _sel="$(selection_override)"
    [ -n "$_sel" ] && echo "[apply] injected selection overrides the env file:$_sel"
    csh "set -a; . /etc/substrate/env 2>/dev/null || true; set +a
         ${_sel:+export$_sel}
         /usr/local/bin/apply-inventory" 2>&1 || {
      echo "{\"ok\":false,\"action\":\"apply\",\"container\":\"$CONTAINER\",\"error\":\"apply-inventory failed — selection unchanged\"}"; exit 1; }
    csh "RELOAD=1 /usr/local/bin/apply-llm-arms" 2>&1 || echo "[apply] arm pass reported a problem (see above)"
    csh "systemctl daemon-reload" >/dev/null 2>&1
    echo "[apply] converging running state"
    csh "
      # Units whose healthy resting state is inactive because they have already
      # RUN. Type=oneshot catches most; the two seeders below are deliberately
      # Type=simple (development-vessel-seed's unit file records that oneshot
      # reintroduced a measured boot blocker), so type alone misses them. Take
      # the same rule substrate-ready.sh uses and read the inventory ROLE.
      _inv_seed=\$(jq -r '.vessels[] | select(.role==\"seed\") | .unit' \
        /workspace/substrate/fleet/vessels.inventory.json 2>/dev/null \
        || jq -r '.vessels[] | select(.role==\"seed\") | .unit' \
             /usr/local/share/substrate/vessels.inventory.json 2>/dev/null)
      systemctl list-units --type=service --all --no-legend --no-pager 2>/dev/null \
      | sed 's/^[^a-zA-Z]*//' | awk '{print \$1}' \
      | grep -vE '^(systemd|dbus|getty|console-|user@|user-|modprobe|e2scrub|autovt|container-getty)' \
      | grep -v '@' | sort -u | while read -r u; do
          e=\$(systemctl is-enabled \"\$u\" 2>&1); a=\$(systemctl is-active \"\$u\" 2>&1)
          case \"\$e\" in
            masked)
              [ \"\$a\" = active ] || [ \"\$a\" = activating ] && \
                systemctl stop \"\$u\" >/dev/null 2>&1 && echo \"[apply] stopped \$u (masked by this selection)\" ;;
            enabled)
              # Only start plain services. A timer-triggered unit must fire on
              # its schedule, and starting it here turns every periodic tick
              # into a startup job.
              #
              # INACTIVE IS NOT THE SAME AS SHOULD-BE-RUNNING. Three kinds of
              # unit rest inactive as their HEALTHY state, and starting them is
              # not convergence, it is churn:
              #   - a completed oneshot (the seeders) — it ran, it exited 0
              #   - a unit whose ExecCondition said 'not here' (an LLM arm with
              #     no provider key, the desktop units on a base image)
              #   - anything systemd already refused for the same reason
              # Starting them printed a 'started' line, they went back to
              # inactive seconds later, and the NEXT apply printed it again.
              # Measured on a converged default fleet: SEVEN such lines on every
              # single run — bootstrap-seeder, concept-db-seeder,
              # development-vessel-seed, llm-google, novnc, obsidian-desktop,
              # obsidian-xorg.
              #
              # That is not cosmetic. The documented contract, which the note
              # below this loop depends on, is that 'an apply that prints no
              # action lines is a genuine no-op' — so on the default topology
              # the converged signal could never be observed, and a real action
              # line was indistinguishable from the standing seven. Ask systemd
              # what it decided, exactly as substrate-ready.sh does.
              _cond=\$(systemctl show \"\$u\" -p ConditionResult --value 2>/dev/null)
              _type=\$(systemctl show \"\$u\" -p Type --value 2>/dev/null)
              _seed=no; echo \"\$_inv_seed\" | grep -qx \"\$u\" && _seed=yes
              if [ \"\$a\" = inactive ] && [ \"\$_cond\" != no ] && [ \"\$_type\" != oneshot ] \
                 && [ \"\$_seed\" != yes ] \
                 && [ ! -f \"/etc/systemd/system/\${u%.service}.timer\" ] \
                 && [ ! -f \"/lib/systemd/system/\${u%.service}.timer\" ]; then
                systemctl start \"\$u\" >/dev/null 2>&1 && echo \"[apply] started \$u (enabled by this selection)\"
              fi ;;
          esac
        done" 2>&1
    echo "{\"ok\":true,\"action\":\"apply\",\"container\":\"$CONTAINER\",\"note\":\"selection re-applied and running state converged; run 'vessel-ctl status' to confirm\"}"
    ;;
  drift)
    echo "=== inventory: volume (authoritative) vs image (build default) ==="
    csh "if diff -q /workspace/substrate/fleet/vessels.inventory.json \
                    /usr/local/share/substrate/vessels.inventory.json >/dev/null 2>&1; then
           echo 'identical'
         else
           echo 'DIFFERENT — the volume copy is what this fleet obeys:'
           diff /usr/local/share/substrate/vessels.inventory.json \
                /workspace/substrate/fleet/vessels.inventory.json | head -40
         fi"
    echo
    echo "=== selection in force ==="
    csh "grep -E '^(PROFILE|ENABLED_ROLES|ENABLED_VESSELS|ENABLED_EXTRA_VESSELS|DISABLED_VESSELS)=' /etc/substrate/env || echo '(none set — default topology, every baked unit enabled)'"
    if [ -n "$(selection_override)" ]; then echo "OVERRIDDEN for this run by the injected selection:$(selection_override)"; fi
    echo
    echo "=== would applying that selection now change anything? ==="
    _sel="$(selection_override)"
    csh "set -a; . /etc/substrate/env 2>/dev/null || true; set +a
         ${_sel:+export$_sel}
         DRY_RUN=1 /usr/local/bin/apply-inventory 2>&1"
    ;;
  *) echo "{\"ok\":false,\"error\":\"unknown action '$ACTION' (list|status|restart|start|stop|logs|install|uninstall|sync|deregister|apply|drift)\"}"; exit 1;;
esac
