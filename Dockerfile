# Coder server with the Render CLI, so the built-in Terraform provisioners can
# create and manage workspaces as Render Sandboxes.
ARG CODER_VERSION=v2.39.5
ARG RENDER_CLI_VERSION=2.41.1

FROM alpine:3.22 AS render-cli
ARG RENDER_CLI_VERSION
RUN apk add --no-cache curl unzip \
 && cd /tmp \
 && curl -fsSLO "https://github.com/render-oss/cli/releases/download/v${RENDER_CLI_VERSION}/cli_${RENDER_CLI_VERSION}_linux_amd64.zip" \
 && curl -fsSLO "https://github.com/render-oss/cli/releases/download/v${RENDER_CLI_VERSION}/cli_${RENDER_CLI_VERSION}_SHA256SUMS" \
 && grep "cli_${RENDER_CLI_VERSION}_linux_amd64.zip" "cli_${RENDER_CLI_VERSION}_SHA256SUMS" | sha256sum -c - \
 && unzip -q "cli_${RENDER_CLI_VERSION}_linux_amd64.zip" -d cli \
 && install -m 0755 "cli/cli_v${RENDER_CLI_VERSION}" /usr/local/bin/render \
 && /usr/local/bin/render --version

FROM ghcr.io/coder/coder:${CODER_VERSION}
USER root
# bash and jq are used by templates/render-sandbox/render-sandbox.sh
RUN apk add --no-cache bash jq
COPY --from=render-cli /usr/local/bin/render /usr/local/bin/render
COPY entrypoint.sh /usr/local/bin/coder-on-render-entrypoint
USER 1000:1000
# Defaults CODER_ACCESS_URL to Render's onrender.com URL, then runs `coder server`.
ENTRYPOINT ["/usr/local/bin/coder-on-render-entrypoint"]
ENV RENDER_CLI_DISABLE_UPDATE_NOTIFIER=1 \
    RENDER_CLI_DISABLE_ANALYTICS=1 \
    RENDER_OUTPUT=json
