#!/usr/bin/env bash
apikey_cfg() { [ -n "${1:-}" ] && printf 'header = "Authorization: ApiKey %s"\n' "$1"; return 0; }
set -uo pipefail
DEV="${DEV_VESSEL_ENDPOINT:-http://127.0.0.1:8090}"
OBS="${OBSIDIAN_PLUGIN_ENDPOINT:-http://127.0.0.1:27182}"
DISCOVERY="${DISCOVERY_ENDPOINT:-http://127.0.0.1:8100}"
_surface_present() {
  local body
  body=$(curl -s -m 8 -X POST "${DISCOVERY}/resolve" -H "Content-Type: application/json" \
    -K <(apikey_cfg "${METABOB_API_KEY:-}") -d '{"pointer":{"type":"vesselCapability","shape":"obsidian:note"}}' 2>/dev/null) || return 0
  [ -z "${body}" ] && return 0
  case "${body}" in
    *'"found":false'*) return 1 ;;
    *'"vessels":[]'*)  return 1 ;;
    *) return 0 ;;
  esac
}
if ! _surface_present; then echo "[$(basename "$0" .sh)] SKIPPED: no vessel advertises obsidian:note — the human surface is not connected."; exit 0; fi
FB_FILE="/vaults/substrate-vault/Substrate/Feedback.md"
GUIDANCE=""
if [ -f "${FB_FILE}" ]; then GUIDANCE=$(sed -n '/## My current guidance/,/^---/p' "${FB_FILE}" 2>/dev/null | grep -E '^- .' | sed 's/^- *//' | paste -sd '; ' -); fi
LAST=$(cat /workspace/last-human-activity 2>/dev/null || echo 0); LAST=${LAST:-0}
NOW=$(date -u +%s)
IDLE_H=$(( (NOW - LAST) / 3600 ))
UNENGAGED=$(find /vaults/substrate-vault/Substrate/Collaboration -name '*.md' -newermt "@${LAST}" 2>/dev/null | wc -l)
if [ "${IDLE_H}" -ge 3 ] && [ "${UNENGAGED}" -ge 2 ]; then printf 'collaboration backing off: human idle %sh, %s un-engaged notes since last activity (avoid noise)\n' "${IDLE_H}" "${UNENGAGED}"; exit 0; fi
FOCUS="You are COLLABORATING with the operator to help them reach THEIR OWN goals — the aim is for them to find this worth their while and want to keep collaborating. Do NOT give Obsidian-usage tips. Steps: (1) infer the operator's single most active/important goal from their vault contents (their notes, Goals, and recent Inbox requests — what are THEY trying to achieve?); (2) contribute ONE concrete, genuinely-useful thing that advances that goal — a real next step you can take, a synthesis, a draft, a decision framing, or a question that unblocks them. Lead with 'Toward your goal: <the goal>' then the contribution. Be substantive and at the depth the goal warrants. OPERATOR INTERACTION GUIDANCE (follow strictly): ${GUIDANCE:-be direct and genuinely useful; match the depth the goal warrants}."
TS=$(date -u +%Y%m%dT%H%M%SZ)
REQ=$(jq -nc --arg p "Substrate/Collaboration/toward-your-goal-${TS}.md" --arg f "${FOCUS}" '{impulse:{pointer:{type:"obsidian_deliver_assist",assistPath:$p,promptFocus:$f,maxTokens:1400}}}')
curl -s -m 120 -X POST "${DEV}/v2/impulses/resolve" -H "Content-Type: application/json" -K <(apikey_cfg "${METABOB_API_KEY}") -d "${REQ}" | head -c 300
echo " <- collaboration contribution delivered (Substrate/Collaboration/)"
