# Coder on Render

Self-hosted [Coder](https://coder.com) running entirely on [Render](https://render.com):
the Coder server and its database are Render services, and every Coder workspace is a
[Render Sandbox](https://render.com/docs/sandboxes).

> Status: scaffold. The Blueprint validates and the template passes `terraform validate`,
> but nothing has been deployed yet. Run the [spike](#spike) first.

## Architecture

```
            browser / coder CLI / IDE
                      │ HTTPS + WebSockets
                      ▼
 ┌──────────────── Render (oregon) ─────────────────┐
 │  coder  (web service, Docker)                    │
 │   ├─ Coder server, built-in Terraform provisioners│
 │   └─ Render CLI ──── Render API ───┐             │
 │        │ private network           │ create /    │
 │        ▼                           │ exec /      │
 │  coder-db (Render Postgres 17)     │ suspend /   │
 │                                    ▼ stop        │
 │                  Render Sandboxes (Firecracker microVMs)
 │                   one per workspace, coder-<workspace id>
 │                   └─ coder agent ── dials out ──► coder (HTTPS)
 └──────────────────────────────────────────────────┘
```

- **Coder server**: a Render web service built from [`Dockerfile`](Dockerfile), which is
  `ghcr.io/coder/coder` plus the Render CLI, `bash` and `jq`. All state lives in Postgres, so
  the service needs no disk and its filesystem can be wiped on every deploy. The Coder image
  bundles Terraform; providers are downloaded into its cache on the first build after a deploy.
- **Database**: Render Postgres 17 (`coder-db`), reachable only over Render's private network
  (`ipAllowList: []`). Coder needs Postgres 13 or later.
- **Workspaces**: Render Sandboxes. Sandboxes have no Terraform provider, so the
  [`render-sandbox` template](templates/render-sandbox) drives them with the Render CLI from
  Terraform `local-exec`, running inside the Coder server container:

  | Coder action     | What happens                                                                 |
  |------------------|------------------------------------------------------------------------------|
  | start            | create `coder-<workspace id>` if it doesn't exist (or resume it), then `exec` the agent's init script in the background |
  | stop             | `render sandboxes suspend`: files kept, compute not billed                   |
  | delete           | `render sandboxes stop`: the sandbox is terminated                           |

  Sandboxes are created with `--idle-timeout 0 --timeout 0`. A sandbox counts as idle when no
  exec or file transfer is running, and an open connection doesn't keep it awake, so with the
  default idle timeout a sandbox would suspend under a connected user. Coder's own autostop
  takes over that job instead.
- **No inbound networking to workspaces**: the Coder agent connects *out* to
  `CODER_ACCESS_URL`, and all terminal, SSH, IDE and port-forward traffic flows through that
  connection. Sandboxes need no public URLs, exposed ports or SSH.

The CLI in the server container authenticates with `RENDER_API_KEY` and `RENDER_WORKSPACE`
(the owner ID, `tea-…`). Coder's provisioner passes non-`CODER_` environment variables through
to Terraform, so `local-exec` sees them.

## Repository layout

| Path | What it is |
|------|------------|
| [`render.yaml`](render.yaml) | Blueprint: the `coder` web service and the `coder-db` database |
| [`Dockerfile`](Dockerfile), [`entrypoint.sh`](entrypoint.sh) | Coder server image with the Render CLI (checksum-verified); the entrypoint defaults `CODER_ACCESS_URL` to the onrender.com URL |
| [`templates/render-sandbox/`](templates/render-sandbox) | Coder template: one workspace = one sandbox |
| [`spike/sandbox-spike.sh`](spike/sandbox-spike.sh) | Checks the sandbox behaviours the template relies on |

## Spike

Run this before deploying. It creates up to two 1c-2g sandboxes (it terminates them on exit,
even on failure) and leaves one filesystem snapshot behind.

```bash
brew upgrade render     # needs Render CLI 2.41 or later, for `sandboxes suspend`
render login
render workspace set    # pick the workspace the sandboxes should bill to
bash spike/sandbox-spike.sh 20 120
```

What it checks, and what the template assumes:

1. A process started in the background by `exec` keeps running after `exec` returns (the agent).
2. A sandbox with `--idle-timeout 0 --timeout 0` stays up for 20 minutes with no commands.
3. Outbound HTTPS works (the agent downloads itself from Coder and dials back).
4. After `suspend`, an `exec` resumes the sandbox, files survive, and the spike reports
   whether a process started before the suspend is still alive.
5. A filesystem snapshot can be restored into a new sandbox.
6. A suspended sandbox can be terminated (workspace delete after workspace stop).

**Results (2026-12-07, CLI 2.41.1, base image Debian 12):** all six pass.

- The base image runs as root and has `curl`, `wget`, `git` and `setsid`.
- A `setsid nohup` process kept ticking every 30s for 20 minutes with no exec, and the
  sandbox stayed `running`.
- Suspend is a full memory freeze: after 2 minutes suspended, `exec` resumed the sandbox in
  about 1s, files were intact, and the same process was **alive** and carried on (one ~130s
  gap in its heartbeat). So a stopped workspace's agent comes back on resume with its old
  token; the template kills it and starts a fresh agent on every start.
- A filesystem snapshot (4.7 MB) restored into a new sandbox in about 5s. Snapshots expire
  after 30 days.
- `render sandboxes stop` terminates a suspended sandbox.

If test 1 or 2 fails, the template doesn't work as designed. Test 4's answer only changes how
quickly the workspace reconnects: the template kills any old agent and starts a new one on
every workspace start either way.

## Deploy runbook

1. **Push this repo to GitHub** and connect it to Render.
2. **Create a scoped Render API key** (Account settings → API Keys) and note the workspace ID
   (`tea-…`, shown by `render workspaces`). Limit the key to the one workspace the sandboxes
   bill to, clear all permissions, then grant only:

   | Permission | Level | Used for |
   |---|---|---|
   | View sandboxes | Read | `sandboxes list --name` |
   | Create and terminate sandboxes | Read & write | `create` (workspace start), `stop` (workspace delete) |
   | Run commands in sandboxes | Execute | `exec` (start the agent, resume a suspended sandbox) |

   Add read access to sandbox images only if you set the template's `sandbox_image`. Render's
   docs don't list a permission for `sandboxes suspend` (workspace stop); check it with a
   short spike run using this key (`bash spike/sandbox-spike.sh 1 30`). Don't use a classic
   key: it carries your full role in every workspace you belong to.
3. **Create from the Blueprint**: Dashboard → New → Blueprint → this repo. Render asks for the
   `sync: false` values:
   - `CODER_ACCESS_URL`: leave blank to use the service's `https://<service>.onrender.com`
     URL ([`entrypoint.sh`](entrypoint.sh) falls back to `RENDER_EXTERNAL_URL`), or set
     `https://coder.<your-domain>`
   - `CODER_WILDCARD_ACCESS_URL`: leave blank (no wildcard), or `*.coder.<your-domain>`
   - `RENDER_API_KEY`, `RENDER_WORKSPACE`: from step 2

   This creates the `coder` service (Pro plan) and `coder-db` (basic-1gb), both in Oregon,
   because sandboxes are Oregon-only. `autoDeploy` is off: Coder upgrades run database
   migrations, so deploy deliberately.
4. **Optional: add custom domains** on the `coder` service (Settings → Custom Domains):
   `coder.<your-domain>` and the wildcard `*.coder.<your-domain>`. Create the DNS records
   Render shows, wait for both certificates, then set the two URL variables above and
   redeploy. Render can't serve a wildcard under `onrender.com`, so without a custom domain
   you get no subdomain apps or browser port-forward URLs. The dashboard, web terminal,
   `coder ssh`, IDE connections, path-based apps and `coder port-forward` all still work.
5. **Create the first admin**: open the access URL and complete the setup form, or run
   `coder login <access URL>` and follow the prompts.
6. **Push the template**:

   ```bash
   coder templates push render-sandbox -d templates/render-sandbox
   ```

   Optional: import a custom sandbox image (`render sandbox-groups images import …`) and pass
   it with `--variable sandbox_image=<name or id>`. The default is Render's Debian 12 base image.
7. **Create a workspace** from the template and pick a size. Check the build log, then
   `coder ssh <workspace>`.

## Known risks

- **Sandboxes are in public beta and Oregon-only.** APIs, limits and pricing can change, and
  everything has to live in Oregon to keep the agent close to the server.
- **Size is fixed at creation.** The plan (`1c-2g` … `8c-16g`) is chosen when the sandbox is
  first created; the template marks the parameter immutable. Resizing means a new sandbox,
  i.e. deleting and recreating the workspace (and losing its files).
- **Files survive suspend, not delete.** Stopping a workspace suspends the sandbox and keeps
  its filesystem. Deleting the workspace, or a sandbox that ends up `errored` or terminated
  outside Coder, loses everything in it. Push work to git. A later fix is to mount home
  directories from a shared filesystem (`--shared-filesystem NAME:PATH`, currently alpha).
- **Zero-downtime deploys briefly run two Coder servers.** Render starts the new instance
  before stopping the old one, so for a short time two Coder servers share one database.
  Coder only supports multiple replicas with a Premium (HA) license. Expect dropped
  connections during deploys, avoid deploying while workspace builds are running, and run
  exactly one instance (no autoscaling).
- **WebSocket lifetime through Render's proxy.** Terminals, `coder ssh`, IDEs and the agents
  themselves hold long-lived WebSockets through Render's load balancer. Idle or very long
  connections may be cut and have to reconnect, and every deploy drops them all. Coder
  reconnects automatically, but long-running interactive sessions should use `tmux`/`screen`.
- **Credentials in the server.** Template admins can run arbitrary Terraform in the Coder
  server and so can read `RENDER_API_KEY`; treat template admin as equivalent to that key.
  Scope the key to sandbox permissions (deploy step 2), ideally in a dedicated Render
  workspace. The key follows its creator's member role: if that person's role changes or
  they leave the workspace, workspace builds break. Render has no service accounts yet.
- **Agent token transport.** `render sandboxes exec` has no stdin, so the init script and agent
  token travel base64-encoded in the command arguments. They don't appear in build logs, and
  inside the sandbox they're written to a 0600 file.
- **Name collisions.** Sandbox names aren't unique. The template uses `coder-<workspace id>` and
  treats the newest live sandbox with that name as the workspace.
