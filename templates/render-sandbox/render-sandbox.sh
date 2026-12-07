#!/usr/bin/env bash
# Lifecycle of one Coder workspace as one Render Sandbox, driven by the Render CLI.
# Runs inside the Coder server container (Terraform local-exec).
# Needs RENDER_API_KEY and RENDER_WORKSPACE in the environment.
#
#   render-sandbox.sh start   <name>   # create if missing (or resume), then (re)start the agent
#                                      #   env: SANDBOX_PLAN, SANDBOX_IMAGE (optional),
#                                      #        CODER_AGENT_TOKEN, CODER_INIT_SCRIPT
#   render-sandbox.sh suspend <name>   # workspace stop: keep the filesystem, stop billing compute
#   render-sandbox.sh delete  <name>   # workspace delete: terminate every sandbox with this name
set -euo pipefail

action="${1:?action}"
name="${2:?sandbox name}"
log() { echo "[render-sandbox] $*" >&2; }

# Sandbox names aren't unique; we treat the newest live one as the workspace.
live_ids() {
  render sandboxes list --name "$name" -o json \
    | jq -r 'sort_by(.createdAt) | reverse | .[] | select(.status != "terminated" and .status != "errored") | .id'
}
status_of() { render sandboxes list --name "$name" -o json | jq -r --arg id "$1" '.[] | select(.id == $id) | .status'; }

# Wait until the sandbox leaves a transitional state (creating, suspending, resuming).
# Prints the settled status.
settle() {
  local id="$1" s deadline=$((SECONDS + 180))
  while :; do
    s="$(status_of "$id")"
    case "$s" in
      creating | suspending | resuming) ;;
      *) echo "$s"; return 0 ;;
    esac
    if ((SECONDS > deadline)); then
      log "$id still $s after 180s"
      echo "$s"
      return 1
    fi
    sleep 3
  done
}

case "$action" in
  start)
    : "${CODER_AGENT_TOKEN:?}" "${CODER_INIT_SCRIPT:?}"
    id="$(live_ids | head -n1)"
    if [[ -z "$id" ]]; then
      args=(--name "$name" --plan "${SANDBOX_PLAN:-2c-4g}" --idle-timeout 0 --timeout 0 --wait --confirm -o json)
      [[ -n "${SANDBOX_IMAGE:-}" ]] && args+=(--image "$SANDBOX_IMAGE")
      id="$(render sandboxes create "${args[@]}" | jq -r '.id')"
      log "created $id"
    fi
    status="$(settle "$id")"
    log "using $id ($status); exec resumes it if suspended"

    # `render sandboxes exec` has no stdin, so the init script (with the agent token)
    # travels base64-encoded in the command's arguments. It is never written to
    # Terraform output or Coder build logs; inside the sandbox it lands in a 0600 file.
    payload="$(printf 'export CODER_AGENT_TOKEN=%q\n%s\n' "$CODER_AGENT_TOKEN" "$CODER_INIT_SCRIPT" | base64 | tr -d '\n')"
    render sandboxes exec "$id" --confirm -- sh -c "
      set -e
      if [ -f /tmp/coder-agent.pid ]; then kill \$(cat /tmp/coder-agent.pid) 2>/dev/null || true; fi
      umask 077
      echo '$payload' | base64 -d > /tmp/coder-init.sh
      # Detach from the exec session so the agent outlives it.
      if command -v setsid >/dev/null 2>&1; then detach=setsid; else detach=; fi
      \$detach nohup sh /tmp/coder-init.sh > /tmp/coder-agent.log 2>&1 < /dev/null &
      echo \$! > /tmp/coder-agent.pid
      echo agent started
    "
    ;;

  suspend)
    for id in $(live_ids); do
      if [[ "$(settle "$id" || true)" == "running" ]]; then
        render sandboxes suspend "$id" --wait --confirm -o json > /dev/null
        log "suspended $id"
      fi
    done
    ;;

  delete)
    for id in $(live_ids); do
      render sandboxes stop "$id" --confirm -o json > /dev/null
      log "terminated $id"
    done
    ;;

  *)
    echo "unknown action: $action" >&2
    exit 2
    ;;
esac
