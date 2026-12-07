#!/usr/bin/env bash
# Spike: can a Render Sandbox host a Coder workspace?
# Tests:
#   1. a background process (started like the Coder agent) survives after exec returns
#   2. no idle suspension with --idle-timeout 0 --timeout 0
#   3. outbound HTTPS works
#   4. suspend -> exec resumes: do files survive? does a process started before the
#      suspend still exist afterwards, or was it killed?
#   5. filesystem snapshot -> terminate -> restore keeps files
#   6. a suspended sandbox can be terminated (workspace delete after workspace stop)
#
# Needs Render CLI >= 2.41 (for `sandboxes suspend`), `render login`, and a workspace
# (`render workspace set` or RENDER_WORKSPACE). Creates up to two 1c-2g sandboxes and one
# snapshot; terminates the sandboxes on exit, even on failure.
#
# Usage: sandbox-spike.sh [wait_minutes] [suspend_seconds]
#   wait_minutes     default 20, longer than the 15-min default idle timeout
#   suspend_seconds  how long to leave it suspended, default 120
set -euo pipefail
WAIT_MIN="${1:-20}"
SUSPEND_SEC="${2:-120}"
log() { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
status_of() { render sandboxes list --all -o json | jq -r --arg id "$1" '.[] | select(.id == $id) | .status'; }

CREATED=()
cleanup() {
  for id in "${CREATED[@]}"; do
    if [[ "$(status_of "$id")" != "terminated" ]]; then
      log "Cleanup: terminating $id"
      render sandboxes stop "$id" --confirm -o json > /dev/null || echo "  failed; terminate $id by hand" >&2
    fi
  done
}
trap cleanup EXIT

render --version
render workspace current -o json > /dev/null

log "Creating sandbox (1c-2g, idle-timeout 0, timeout 0)"
out=$(render sandboxes create --name coder-spike --plan 1c-2g --idle-timeout 0 --timeout 0 --wait --confirm -o json)
echo "$out"
SBX=$(jq -r '.id' <<< "$out")
CREATED+=("$SBX")
log "Sandbox: $SBX"

log "Test 3: outbound HTTPS"
render sandboxes exec "$SBX" -- sh -c 'if command -v curl >/dev/null; then curl -fsS -o /dev/null -w "%{http_code}\n" https://coder.com; else wget -qO /dev/null https://coder.com && echo ok; fi'
render sandboxes exec "$SBX" -- sh -c 'cat /etc/os-release | head -2; id; for t in curl wget git setsid; do printf "%s: " $t; command -v $t || echo missing; done'

log "Test 1: start a background heartbeat the way the template starts the agent, then let exec return"
render sandboxes exec "$SBX" -- sh -c '
  mkdir -p /root/work && echo persisted > /root/work/marker
  if command -v setsid >/dev/null 2>&1; then d=setsid; else d=; fi
  $d nohup sh -c "while true; do date +%T >> /tmp/hb; sleep 30; done" >/dev/null 2>&1 < /dev/null &
  echo $! > /tmp/hb.pid; echo "started pid $(cat /tmp/hb.pid)"'

log "Waiting ${WAIT_MIN} minutes with no exec activity"
sleep $((WAIT_MIN * 60))

log "Test 1+2: status should be running; heartbeat should have ~$((WAIT_MIN * 2)) lines with no gap"
echo "status: $(status_of "$SBX")"
render sandboxes exec "$SBX" -- sh -c 'wc -l < /tmp/hb; head -2 /tmp/hb; tail -2 /tmp/hb'

log "Test 4: suspend for ${SUSPEND_SEC}s, then resume with exec"
render sandboxes suspend "$SBX" --wait --confirm -o json
echo "status after suspend: $(status_of "$SBX")"
sleep "$SUSPEND_SEC"
echo "status before exec: $(status_of "$SBX")"
t0=$(date +%s)
render sandboxes exec "$SBX" -- sh -c '
  echo "marker file: $(cat /root/work/marker 2>&1)"
  pid=$(cat /tmp/hb.pid 2>/dev/null || echo none)
  if [ "$pid" != none ] && kill -0 "$pid" 2>/dev/null; then echo "heartbeat pid $pid: ALIVE"; else echo "heartbeat pid $pid: GONE"; fi
  echo "uptime: $(cat /proc/uptime)"
  echo "last heartbeats (a gap of ~'"$SUSPEND_SEC"'s means the process was frozen and thawed):"; tail -4 /tmp/hb 2>&1'
log "Resume + exec took $(($(date +%s) - t0))s; status now: $(status_of "$SBX")"
sleep 35
render sandboxes exec "$SBX" -- sh -c 'echo "heartbeat still ticking after resume?"; tail -2 /tmp/hb'

log "Test 5: filesystem snapshot, terminate, restore"
t0=$(date +%s)
snap=$(render sandboxes snapshots create "$SBX" --kind filesystem --wait --confirm -o json)
echo "$snap"
SNP=$(jq -r '.id' <<< "$snap")
render sandboxes stop "$SBX" --confirm
out2=$(render sandboxes create --name coder-spike --plan 1c-2g --idle-timeout 0 --timeout 0 --snapshot-id "$SNP" --wait --confirm -o json)
SBX2=$(jq -r '.id' <<< "$out2")
CREATED+=("$SBX2")
render sandboxes exec "$SBX2" -- cat /root/work/marker
log "Snapshot + restore took $(($(date +%s) - t0))s"

log "Test 6: terminate a suspended sandbox"
render sandboxes suspend "$SBX2" --wait --confirm -o json > /dev/null
echo "status: $(status_of "$SBX2")"
render sandboxes stop "$SBX2" --confirm
sleep 5
echo "status after stop: $(status_of "$SBX2")"

log "Done. Snapshot $SNP left in place; delete it with: render sandboxes snapshots delete $SNP --confirm"
