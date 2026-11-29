#!/usr/bin/env bash
set -uo pipefail
DISPLAY_NUM="${OBSIDIAN_DISPLAY:-:0}"
GEOMETRY="${OBSIDIAN_GEOMETRY:-1600x900x24}"
cleanup() { pkill -P $$ 2>/dev/null || true; }
trap cleanup EXIT
Xvfb "${DISPLAY_NUM}" -screen 0 "${GEOMETRY}" -nolisten tcp &
XVFB_PID=$!
for _ in $(seq 1 30); do
  [ -S "/tmp/.X11-unix/X${DISPLAY_NUM#:}" ] && break
  sleep 0.5
done
export DISPLAY="${DISPLAY_NUM}"
mkdir -p "${HOME:-/root}/.fluxbox"
cat > "${HOME:-/root}/.fluxbox/apps" <<'APPS'
[app] (name=.*)
  [Maximized]	{yes}
[end]
APPS
fluxbox >/dev/null 2>&1 &
x11vnc -display "${DISPLAY_NUM}" -nopw -forever -shared -rfbport 5900 -bg -quiet -threads
wait "${XVFB_PID}"
