# Conductor

**A control plane for self-hosted Rails operations.** One place to run, monitor, and maintain your apps across mixed infrastructure — whether they run with Kamal and Docker or natively with Caddy and Puma.

Conductor isn't a hosting platform and it doesn't lock you into one deployment style. It connects to servers you already own over SSH, and turns Caddy, Postgres, backups, and provider APIs into one coherent operational layer.

> **Status:** early access. Deploys of Rails, Node.js and Dockerfile apps, domains with HTTPS, a Postgres per app, backups you can test and bring back, alerts and scheduled jobs work today. Provider automation and wildcard subdomains are in progress. See the [product docs](https://kuickr.co/conductor/docs/00-index.md) for the real maturity of each area.

---

## Why

If you run a handful of apps across a few VPSs, you've probably SSH'd into each box one too many times and built `/admin/server` panels inside every app just to see what's happening. Conductor is the single pane of glass instead:

- **See the whole fleet in seconds** — health, last deploy, current issues across every server and app.
- **Deploy your way** — Docker/Kamal *and* native Puma/systemd under one control plane.
- **Take action, not just observe** — deploy, restart, run scripts, manage routes, and back up databases from the UI, the API, or an AI agent over MCP.
- **Own your infrastructure** — your servers, your providers. Running Conductor yourself costs nothing; a hosted service can charge for it (`documents/guides/billing.md`).

## Features

- Server and app management with encrypted SSH key & credential storage
- Agentless SSH command execution with **live streaming output**
- Provisioning scripts (`server-provision`, `ruby-install`, `app-setup`, `app-deploy`, `systemd-setup`)
- Docker deployment pipeline over SSH
- Server metrics and managed container status sync, logs, and restart
- Database backups to S3/R2-compatible storage, on a schedule
- Dashboard issue detection and fleet summary
- SSH-backed Caddy route management (add/remove domains)
- Recurring ops baseline (metrics refresh, container sync, scheduled backups)
- JSON API and an **MCP server** for AI agents

## Quick Start

Requires Ruby (see `.ruby-version`). Rails 8 with Turbo, Importmaps, Tailwind, and Solid Queue.

```bash
git clone https://github.com/nauman/rails-conductor.git
cd rails-conductor
bin/setup     # install gems, prepare the database
bin/dev       # boot web + assets + jobs
```

Open http://localhost:3000 and sign in with a magic link (in development, mail is captured at `/letter_opener`).

Run the tests:

```bash
bin/rails test
```

See the [product docs](https://kuickr.co/conductor/docs/00-index.md) for the full walkthrough of the web UI, JSON API and MCP server.

## How You Use It

| Surface | What it's for |
|---------|---------------|
| **Web UI** | Day-to-day operations: dashboard, servers, apps, scripts, backups |
| **JSON API** (`/api/v1`) | Scripting and external integrations (Bearer API token) |
| **MCP server** (`/mcp`) | Let MCP-compatible AI agents drive the fleet |
| **CLI** (`cli/`) | `conductor fleet`, `situation`, `server show` — for terminals, scripts and CI. Exit codes are a contract, and `conductor auth login` reads the token from stdin so it never reaches argv. [Install it](documents/guides/cli.md); [releases](https://github.com/nauman/rails-conductor/releases) |


## Documentation

- [Product docs](https://kuickr.co/conductor/docs/00-index.md) — usage, the product pillars, and where help is wanted
- [kuickr.co/conductor](https://kuickr.co/conductor/docs/00-index.md) — the published docs hub: guides, and the [delivery sequence](https://kuickr.co/conductor/roadmap/00-delivery-sequence.html) with one page per capability

## Contributing

Contributions are welcome. The fastest way in:

1. Read the [product docs](https://kuickr.co/conductor/docs/00-index.md) and pick a pillar — each lists concrete "where help is wanted" entry points.
2. Skim the matching page in the [delivery sequence](https://kuickr.co/conductor/roadmap/00-delivery-sequence.html).
3. Open an issue or PR. See [`AGENTS.md`](AGENTS.md) for collaboration and documentation conventions.

## Tech

Rails 8 · Turbo · Importmaps · Tailwind · Solid Queue · ActionCable · SSH-based execution (no agent to install on your servers).

## License & Usage

Conductor is **open source** under the [GNU Affero General Public License v3.0](LICENSE) (AGPL-3.0-only).

In plain terms:

- ✅ **You may** use, run and self-host Conductor for anything, including your own business.
- ✅ **You may** run it for your clients, give them access to it, and charge for that.
- ✅ **You may** change it, fork it and redistribute it under the same license.
- ⚠️ **If you change it** and let other people use it, over a network or as a copy, you must offer those people the source code of your version.

The apps you deploy with Conductor are not affected by its license. Versions released before this change stay under the license they were released with.

Copyright (c) 2026 Nauman Tariq (pavelabs)
