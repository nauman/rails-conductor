---
title: Getting started
description: What Conductor is, and the path from a fresh server to a deployed app.
order: 1
---

# Getting started

Conductor is the **control plane for self-hosted Rails ops across a fleet** — it manages servers, apps, routing, databases, backups, and provider APIs, across **Kamal, native, and Docker** deploys, driven by a web UI, a CLI, and **AI agents over MCP**.

## The core loop

```
Register a server  →  Prepare it  →  Add an app  →  Connect GitHub  →  Deploy  →  Point a domain
```

1. **Register a server.** Add a host Conductor can reach over SSH (provide its IP + an SSH key). One server can host many apps. On a new server, register the user `root`.
2. **Prepare it.** On the server's page, **Prepare this server** gets a new Ubuntu or Debian server ready in one run: Docker, a `deploy` user, the firewall, and the web proxy on ports 80 and 443. It turns off password and root logins, so add your own SSH key first if you log in with a password. It stops without changing anything if another program already uses port 80 or 443. An agent does the same with `conductor_server action=prepare`.
3. **Add an app.** Give it a name, repository URL, server, [app type](deploy-an-app) and a **deploy method**.
4. **Provision a database** (optional). **Provision database** on the app's page starts a Postgres for the app on its server. It is reachable from the app only. The next deploy gives the app `DATABASE_URL`, and a Rails app also gets `CACHE_`, `QUEUE_` and `CABLE_DATABASE_URL`; there is nothing to copy. A Rails app on the docker method also gets `SOLID_QUEUE_IN_PUMA=true`, so that its background jobs run; set it to `false` if you run a worker elsewhere. If the server has a shared cluster (Databases), the app gets a database there instead. An agent does the same with `conductor_database action=provision app_id=…`.
5. **[Connect GitHub](connect-github).** So Conductor can clone private repos.
6. **Set env vars.** `RAILS_MASTER_KEY`, API keys — managed per app in Conductor.
7. **[Deploy](deploy-an-app).** From the UI or an agent (an MCP endpoint any agent can drive).
8. **Point a domain.** Add a DNS A record that points to the server, and set the domain on the app. On a prepared server that is all: Conductor makes the route within seconds, without a deploy, and the proxy gets the Let's Encrypt certificate on the first HTTPS visit. The app's page says if the DNS record is missing or if the app did not answer its health check. An agent does it with `conductor_app action=update domain=…`.

## Topologies

Conductor doesn't force one layout:

- **Standalone** — one app on its own box.
- **Fleet** — many apps on one shared box (shared proxy + shared Postgres), for density.

Deploy method and topology are independent choices.

## Drive it two ways (CLI in progress)

- **Web UI** — the dashboard at `/dashboard`.
- **MCP** — the full toolset over HTTP: AI agents (or your own scripts via `curl`) call Conductor's tools to run the whole loop programmatically. Connect an agent by signing in through the browser (OAuth) — no token to paste. See [Deploy via MCP](mcp).
- **CLI** *(early / in progress)* — `bin/conductor` currently covers secret-safe `set-env` and a generic `call <tool>` passthrough over the MCP endpoint. A fuller command set is planned; until then, script against MCP directly.

Next: **[Deploy an app](deploy-an-app)**.
