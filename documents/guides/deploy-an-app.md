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

## Run an app somebody else publishes

A **docker** app can run a published image instead of building a repository. Give the image with
its tag or digest; without one, Docker would run a different version every time.

```
conductor_app action=create name="Shop" deploy_method=docker server_name="my-server" source_image="ghcr.io/acme/shop:v1.2.0"
conductor_app_config action=set_env app_name="Shop" key=PORT value=8080      # the port the image listens on
conductor_app_config action=generate_env app_name="Shop" key=JWT_SECRET      # made by Conductor, never shown
```

- A deploy pulls the image and keeps it on the server under the app's own release tag, so a
  rollback runs the image that ran before, even if the publisher moved the tag.
- To upgrade, change the tag and deploy. A push to the app's repository does not redeploy it.
- The image must be pullable without a login. Changing it needs an organization owner.
- One container per app. An app that needs several of its own (a Compose file) is not supported yet.

## Storage and limits

For **docker** apps, in **Edit app** or with `conductor_app action=update`:

| Setting | Example | What it does |
|---|---|---|
| Storage (`volumes`) | `uploads:/app/uploads` | A named Docker volume, kept between releases and rollbacks. |
| Memory limit (`memory_limit`) | `512m`, `2g` | The container is stopped if it uses more. |
| CPU limit (`cpu_limit`) | `0.5` | Cores it may use. |
| Process limit (`pids_limit`) | `512` | Processes and threads it may have. |

They take effect at the next deploy. If the server refuses one (more CPUs than it has, say), the
deploy stops before the running release is touched.

- With a deploy that has no downtime, the old and the new release share the storage for a moment.
  An app that locks its files, such as one on SQLite, may refuse to start twice.
  What the new release writes there is also what the old one reads, and a deploy that then fails
  does not undo it: back up before an upgrade that changes the app's own files or database.
- Database backups do not include storage, and moving an app to another server does not copy it.
- The path must be a folder in the image, not a file.
- Folders of the server itself cannot be mounted.

## What a deploy does

Triggering a deploy (the **Deploy** button, or the `deploy_app` MCP tool) creates a `Deployment` and dispatches by method:

1. **Clone / sync** the repo to the target commit (using your [GitHub connection](connect-github) for private repos).
2. **Build** the release (Kamal builds on the target's daemon over SSH — no docker socket mounted into Conductor).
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

If a container is up, its app reads as running, whoever started it. A container that is older than
a failed deploy is still the previous release, and the app says so.

## Rolling back

Kamal retains prior image versions (`kamal rollback`); native release-dir rollback is on the [roadmap](/docs). Until then, redeploy a known-good commit.
