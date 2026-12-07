#!/bin/sh
# Start the Coder server. If CODER_ACCESS_URL is unset or empty, fall back to the
# service's onrender.com URL, which Render sets as RENDER_EXTERNAL_URL on web services.
set -eu
if [ -z "${CODER_ACCESS_URL:-}" ] && [ -n "${RENDER_EXTERNAL_URL:-}" ]; then
  export CODER_ACCESS_URL="$RENDER_EXTERNAL_URL"
fi
# An empty wildcard URL means "no wildcard"; don't hand Coder an empty string.
if [ -z "${CODER_WILDCARD_ACCESS_URL:-}" ]; then
  unset CODER_WILDCARD_ACCESS_URL
fi
echo "coder-on-render: CODER_ACCESS_URL=${CODER_ACCESS_URL:-<unset>} CODER_WILDCARD_ACCESS_URL=${CODER_WILDCARD_ACCESS_URL:-<unset>}" >&2
exec /opt/coder server "$@"
