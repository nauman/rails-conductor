---
title: Deploy an app
description: Deploy method choices (kamal / native / docker) and how a deploy runs through Conductor.
order: 2
---

# Deploy an app

## Choose the app type

The type sets fitting defaults when the app is created. Each can be changed on its own.

| Type | Health check | Migrations before a release |
|---|---|---|
| **Rails** | `/up` | `db:migrate` |
| **Node.js or Next.js** | `/` | none (set a migrate command if you have one) |
| **Something else** | `/` | none |

Anything but Rails needs a Dockerfile in its repository and the **docker** method. The app must
listen on `0.0.0.0` and the port in `PORT` (3000 unless you set it). An agent passes
`app_type=node` to `conductor_app action=create`.

## Choose a deploy method

Organizations that may not run code on Conductor's own host see **docker** and **native** only.

| Method | What it does | When to use |
|---|---|---|
| **kamal** | Conductor runs Kamal as the **control machine** (in its own container): clones your repo, builds on the target's docker daemon over SSH, and deploys. You keep `kamal logs` / `kamal console`. | Containerized apps you want on Kamal. |
| **native** | Git-based release over SSH on the box: `app-setup` → `systemd-setup` → `app-deploy` (Puma + systemd). | Classic native Rails apps. |
| **docker** | Build + run a container directly. | Simple container apps. |

Set the method on the app (UI **Edit app**, or the `update_app` MCP tool).

## What a deploy does

Triggering a deploy (the **Deploy** button, or the `deploy_app` MCP tool) creates a `Deployment` and dispatches by method:

1. **Clone / sync** the repo to the target commit (using your [GitHub connection](connect-github) for private repos).
2. **Build** the release (Kamal builds on the target's daemon over SSH — no docker socket mounted into Conductor). A Kamal app can be set to build on Conductor's own machine instead (`build_venue=control`), if that machine has Docker.
3. **Release** + health-check, then mark the deployment succeeded or failed.

Watch progress live:

```
deployment_log  app_name="Your App"        # status + log
deployment_log  deployment_id=123 tail=50  # last 50 lines
```

Every deployment has two numbers. `app_deploy_number` ("Shop deploy #58") counts this app's
deploys only. `deployment_id` is **fleet-wide** — every app shares one counter — so gaps between
one app's ids are other apps' deploys, not missing ones. Tools take the id; read the number.

## Migrations before traffic moves

By default a Rails app's migrations are gated with `db:migrate` + `db:abort_if_pending_migrations`.
When the app's runtime database role cannot change the schema (a runtime/migrator role split), or
the app is not Rails, set a **migration command**:

```
conductor_app action=update app_name="Shop" migrate_command="bin/migrate"
conductor_app_config action=set_env app_name="Shop" key=MIGRATOR_DATABASE_URL scope=migration  # value via the CLI, never chat
```

On the next deploy Conductor builds the release first, then runs the command in a **one-off
container of the new image** on the app's server, on its docker network, before anything is
stopped or switched. A non-zero exit stops the deploy; the running release is untouched. The
command, image, exit code and output (secrets redacted) are recorded on the deployment.

- The container gets the app's Conductor env plus its **migration-only** keys (`scope=migration`).
  Those keys are never given to the running app. Values travel in a private env file — never on
  a command line.
- The command runs as the container's arguments, not through a shell; quote it like a command line.
- The post-deploy check stays: `db:abort_if_pending_migrations` in the live release. Turn it off
  with **migrates = false** for an app whose migrations are not Rails'.
- Not available for **native** apps (no image to run it from).

## Kamal behind host Caddy

Conductor needs to know that Caddy serves the server, because Kamal's own proxy must then stay off. If a server's web server is not on record yet, it looks before a Kamal deploy, and writes `proxy: false` into the config it generates. It records only what it is sure of, and leaves a server alone once apps have been deployed there: then the deploy log says what it saw. If the server's page shows the wrong one, or you switch from one to the other, run **Test connection** on its page.

A server that already runs Caddy does not have to be prepared. The deploy user only has to be able to use Docker.

A deploy stops when the repository's `deploy.yml` names a secret that the app does not have. If the app is meant to run without it, add it with an empty value.

## Kamal behind host Caddy without a gap

On a server where Caddy is the edge, Kamal has no proxy that can hold two releases, so by default Conductor stops the old release before the new one starts. Set `start_before_stop` to turn that around:

1. The new release starts next to the old one, on a free port of the app's own.
2. Conductor sends it real requests until it answers quickly.
3. Every hostname of the app moves to it in one Caddy change, and one request through Caddy has to succeed.
4. Only then does Kamal stop the old release.

If any step fails, the visitors stay on the old release, or go back to it. Rollbacks work the same way.

Before you turn it on:

- An app that migrates needs a `migrate_command`, for example `bin/rails db:migrate`. Both releases use the database at once, so a migration must work with the old code too.
- The server needs memory for two copies of the web container.
- The image needs `sh`, `curl` and a writable `/tmp`.
- The host port changes with every release. Read it from the app's `port`, and do not write it into other tools.
- An app that still runs as a native service must be deployed once with the setting off.

## Verification

After a deploy succeeds, Conductor checks it and records each result on the deployment
(`conductor_read action=deployment` → `verification`):

| Check | Passes when |
|---|---|
| `running_sha` | the running container's image tag is the commit this deployment shipped |
| `health` | `https://<domain><health path>?conductor_verify=<random>` answers 200 (3 tries) |
| `registry_private` | the image repository refuses an anonymous read (kamal apps; docker apps push nothing) |

A check that could not run is `unknown`, never a pass. When every applicable check passes, the
runbook's verify step is ticked; when one fails, it is unticked.

## Environment variables

Set per-app env in Conductor (UI, or `set_env_variable`). For **kamal** apps, Conductor generates `.kamal/secrets` from these at deploy time — so the UI is the source of truth for values like `SECRET_KEY_BASE` and `DATABASE_URL`. For **native/docker**, they're exported into the release.

## Status

Conductor reflects the live container state — `fleet_status` (and the dashboard) show each app as `running` / `stopped`. For Kamal apps it detects the container by its `service` label; trigger a check with `sync_app_status`.

## Rolling back

Kamal retains prior image versions (`kamal rollback`); native release-dir rollback is on the [roadmap](/docs). Until then, redeploy a known-good commit.
