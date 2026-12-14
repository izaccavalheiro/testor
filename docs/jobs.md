# Jobs and agents

Runs usually reach a runner over SSH, started from a workstation (`task test`). **Jobs** are
runs asked for through the API (by CI, a script, a person) and taken by an **agent**, a small
program on the runner (`runner/agent.ps1`) that runs them through `run.ps1`, so they are
recorded, streamed, signed and kept like any other run. SSH keeps working as before.

Jobs are off until you turn them on, and need authentication.

## How it works

```text
CI or a person ──POST /api/v1/jobs {project, kind}──▶ testor ──queue──┐
                                                                       │ lease (long poll)
agent on the runner ◀──────────────────────────────────────────────────┘
  └─ runs agent.json's command for project/kind through run.ps1 ──▶ the run, recorded as usual
  └─ heartbeat every 10 s (renews the lease, hears a cancel) ── finish {exitCode}
```

- **A job never carries a command.** It names a project and a task (`kind`); the agent looks
  the command up in its own `agent.json` and refuses anything not there. Whoever owns the
  runner decides what can run on it; the API, or anyone holding the `execute` scope, only
  chooses among those commands.
- **Leases.** An agent holds a job for `execution.leaseSeconds` (30) and renews it with each
  heartbeat. A job whose agent stops answering goes back to the queue, up to
  `execution.maxAttempts` (3) tries, then is `expired`.
- **One job per project at a time**, so two runs never share a project's snapshot folder.
- **Labels.** A job may ask for labels (`windows`, `gpu`); an agent takes it only when it has
  all of them.
- **A git ref.** A job may name a branch, tag or commit; an agent whose project has
  `"git": true` checks it out (fetch, then a detached checkout) before running. A branch is
  taken as its remote has it (`origin` first), not as the workspace's local branch of that name.
- **Cancel.** `POST /api/v1/jobs/:id/cancel` cancels a queued job at once; a running one is
  cancelled the usual way (the run ends its own process tree) and the agent hears it at its
  next heartbeat.

An agent on testor's own machine writes its runs straight into testor's home. An agent on
**another machine** keeps its own home and sends each run to testor as it happens: see
[agents on other machines](#agents-on-other-machines).

## Turning it on

1. In `<home>/config.json`: `{"execution": {"enabled": true}}` (`leaseSeconds` and
   `maxAttempts` are optional).
2. An agent user and its token, with authentication on:

   ```sh
   read -rs TESTOR_PASSWORD; export TESTOR_PASSWORD
   task testor:user USER=runner-agent ROLE=agent
   task testor:token USER=runner-agent DAYS=30 SCOPE=agent > agent.token
   ```

3. On the runner, next to `agent.ps1` (installed in the testor home with `run.ps1` from 0.4.0,
   by `task testor:deploy` and `install.ps1 -FromRelease`), an `agent.json`:

   ```json
   { "server": "http://127.0.0.1:6767",
     "tokenFile": "agent.token",
     "labels": ["windows"],
     "projects": {
       "my-app": { "workspace": "~/test-run/my-app", "git": false,
                   "commands": { "test": "npm test", "lint": "npm run lint" } } } }
   ```

   and start it, as the account tests run as: `pwsh ~/test-run/.testor/agent.ps1 -Config agent.json` (`-Once`
   takes one job and exits). Keep it running with the system's scheduler (a scheduled task,
   a systemd unit) like the service.

4. Queue a job (a token with the `execute` scope: admins have it):

   ```sh
   curl -s -H "authorization: Bearer $TOKEN" -H 'content-type: application/json' \
     -d '{"project": "my-app", "kind": "test", "labels": ["windows"], "ref": "main"}' \
     http://my-runner:6767/api/v1/jobs
   ```

   `GET /api/v1/jobs/<id>` follows it: `queued`, `leased`, `running`, then `passed`, `failed`,
   `cancelled` or `expired`, with `runId`, the run it produced. `"clean": true` asks the agent
   to drop the task's preserved caches first.

   A command in `agent.json` may be an object: `{"command": "npx stryker run", "reports":
   ["reports/mutation/mutation.json"], "artifacts": ["reports/mutation"], "preserve":
   ["reports/stryker-incremental.json"]}`. `reports` are files testor reads when the run ends,
   `artifacts` files kept with it, `preserve` paths kept between jobs, also in isolated
   workspaces ([mutation testing](mutation.md)), and `state` paths kept by testor per branch,
   so they follow a branch from agent to agent ([snapshots](snapshots.md#incremental-state)).
   Paths are inside the workspace.

   Instead of a `ref`, a job may name a `snapshot` of a working tree, uncommitted changes
   included, sent with `runner/snapshot.ps1`; agents take them for projects with
   `"snapshots": true` ([snapshots](snapshots.md)).

## Agents on other machines

### Joining a machine

Any machine with PowerShell 7 joins with one command: a laptop, a server, a VM, the machine you
develop on, or testor's own. On testor's machine (or any admin's), make a one-time code:

```sh
task testor:join            # or the API: POST /api/v1/agents/codes {"hours": 24} (scope maintain)
```

It prints the code (valid 24 hours and for one machine) and the command to run there:

```powershell
pwsh -NoProfile -Command "irm http://testor:6767/agent-install.ps1 -OutFile agent-install.ps1; ./agent-install.ps1 -Server http://testor:6767 -Code <code>"
```

`agent-install.ps1` trades the code for an agent user of the machine's own (`<host>-agent`, or
`-Name`) and its token, downloads `run.ps1`, `agent.ps1` and `device.ps1` from testor (checked
against the SHA-256 testor lists), writes `~/testor-agent/agent.json` (labels: the OS, the
architecture and `-Labels`; `-Standby` for an overflow machine) and installs a service that
keeps the agent running: the scheduled task "Testor Agent" on Windows, the systemd user unit
`testor-agent.service` on Linux, the launchd agent `dev.testor.agent` on macOS (`-NoService` for
a container or a supervisor of your own). Run it again with a new code to update the scripts;
`-Uninstall` removes the service. The agent renews its token a week before it expires.

Add the projects the machine may run to its `agent.json` (below): an agent only runs commands
its own configuration lists.

### By hand

Give the agent a home of its own (a folder holding `run.ps1`: download it with `agent.ps1` and
`device.ps1`, and on Windows `sysinfo.ps1`, from a release, checking them against `SHA256SUMS`)
and `"upload": true`:

```json
{ "server": "https://testor.example.com", "tokenFile": "agent.token", "upload": true,
  "home": "~/testor-agent", "labels": ["linux", "gpu"],
  "projects": { "my-app": { "workspace": "~/src/my-app", "git": true,
                            "commands": { "test": "npm ci; npm test" } } } }
```

`run.ps1` records the run in that home; the agent sends it to testor while it runs (the record
as it changes, the log in chunks every second) and at its end (screenshots, artifacts, then the
final record), then deletes its copy. testor writes them into its own home as `run.ps1` would,
so the run is live on the dashboard, its specs are parsed, it is signed and its webhooks are
sent like any other. A run on another machine has `remote` (the agent) and no `pid`: its job's
lease watches it, and a run whose agent stops answering is settled as `aborted`. Cancelling it
reaches the agent at its next heartbeat; the agent asks `run.ps1` to end it.

The agent only connects out (HTTPS to testor): the machine needs no inbound port, so it can sit
behind NAT, in another network or in a cloud.

### Nodes: the agents' machines

testor's dashboard shows each agent's machine as a **node** beside its own: the same device
stats (OS, machine, CPU, memory, GPU, disks, network, battery, the busiest processes) on the
Device page, picked by node, and a strip of tiles per node on the runs page. Every run names
the node it ran on (its agent, or testor's own machine), in the history (which filters by it),
on its card while it runs, with its process tree's CPU and memory, and on its page.

An agent with `"upload": true` starts `device.ps1` beside it (in the release, next to
`agent.ps1`; on Windows it also needs `sysinfo.ps1`, from the same release, in the same
folder). It reports to `PUT /api/v1/agent/device` as the agent's user, every 3 s with full
samples while someone watches the dashboard and every 15 s otherwise, and ends with the agent.
`"device": false` in `agent.json` turns it off. A node silent for two minutes shows as offline;
one silent for a day is dropped, and testor forgets them all when it restarts until they report
again. `GET /api/v1/nodes` lists them; MCP's `get_device` takes a `node`.

Each run it sends is also **signed by the agent** with a key of its own, which testor pins to
the agent's user at its first lease: give every agent a user of its own (see
[signed by the agent](attestation.md#signed-by-the-agent)).

### Who takes a job

When an agent asks for work, testor decides in this order whether it takes the oldest job it
can (its labels and projects) or leaves it to another agent:

1. **A job with labels goes straight to an agent that has them**: the first one that asks takes
   it, whatever its load, its speed or `standby`. Pin a job to a machine with a label only it
   has (`--labels windows`).
2. **The agent that would finish it first, among those with CPU free** (35% by default, see
   [overloaded machines](#overloaded-machines)): from each agent's past jobs of the project's
   task, counting what a busy one still runs ([speed](#speed)).
3. **An agent with CPU free**: one without leaves the job to an idle one that has it.
4. **The first idle agent**: when no idle agent has CPU free, the first one that asks takes it
   at once.

Below those, a standby agent leaves a fresh job to the others for `standbySeconds`, and a job
waits `warmSeconds` (2) for the idle agent that ran its project last (its workspace is warm).

### Overloaded machines

An agent whose machine is overloaded leaves its next job to another agent. By default that is a
CPU averaging 65% or more over a minute, so 35% stays free; change it, or add a memory limit, in
`config.json` (`"overload": null` turns it off):

```json
{ "execution": { "enabled": true, "overload": { "cpu": 65, "memory": 90, "seconds": 60 } } }
```

A machine is overloaded when, over the last `seconds` (60), its CPU averaged `cpu` percent or
more, or its memory in use did `memory` percent or more (either may be left out). The points are
the ones the Device page draws: testor's own machine for an agent on it, the node's for an agent
elsewhere (so that agent needs its [device reports](#nodes-the-agents-machines)).

An overloaded agent takes no new job. One that another agent can take goes there: an agent
waiting for work (it asked within the last 5 s) that is not overloaded, has the job's labels and
runs its project (agents send the projects of their `agent.json` with each lease); that job
records `offloadedFrom`, the agent that passed it on and its load. When no idle agent able to run
a job has CPU free, the first idle one takes it at once, overloaded or not. A job with labels is
never passed on.

The dashboard's runs page shows the **Queue**: the agents seen in the last minute (idle, busy,
overloaded, with their CPU and memory), the jobs waiting and why (held for a faster agent,
passed on), and the jobs leased or running and where. `GET /api/v1/queue` gives the same. A job meant for one kind of machine says so with
labels (`"labels": ["windows"]`), and goes straight there; without labels any agent with the
project may take it, in the order above. Brokers
(`execution.queue`) choose agents themselves and do not offload.

An agent meant for overflow only sets `"standby": true` in its `agent.json`: it takes a job once
the job has waited `execution.standbySeconds` (5) with no other agent taking it (the others are
busy or gone), or at once when an overloaded agent passed it on. With a main machine and a
standby one, the main one runs everything until it is overloaded or busy, and the standby one
picks up the rest.

### Speed

Machines differ: the same suite can take 20 s on one and 90 s on another. The queue learns how
long each agent takes for each project's task, and an agent that asks for a job leaves it to
another that would finish it sooner. On by default; tune it or turn it off in `config.json`:

```json
{ "execution": { "speed": { "enabled": true, "margin": 0.25, "minRuns": 3, "maxHoldSeconds": 120 } } }
```

An agent's estimate for a task is the median time from lease to end of its last 10 full jobs of
it (passed or failed; not scoped by a selection, not a shard, not an exec job, not a cached
result), so installs and snapshot writes count, as they do for whoever waits. It needs
`minRuns` (3) of them: an agent without that many takes jobs as before, which is how it gets
them. The estimates come from the stored jobs when testor starts and change as jobs end;
`GET /api/v1/queue` lists them (`estimates`).

An agent holds a job back when another one able to take it (seen in the last minute, with the
job's labels and project, not overloaded) would be done with it in less than its own estimate
divided by `1 + margin`: at once when that one is waiting for work, after the job it runs (by
its own estimate) when it is busy. So with both idle the job goes to the fast machine, and with
the fast one in the middle of a long run the slow one takes it. The Queue says why a job waits
(`held for <agent>, done in about 20 s there against 90 s on <agent>`). A job is held for
`maxHoldSeconds` (120) after it was queued at most; then whoever asks takes it. It comes before
overload and standby, and never applies to a job with labels ([who takes a job](#who-takes-a-job));
brokers (`execution.queue`) choose agents themselves.

### Cleaning up workspaces

From the dashboard's **Maintenance** page, **Machines** asks one agent, testor's own machine
(its project snapshots not used for 10 minutes), or all of them to clean up now; an agent does
it at its next idle moment (it asks `GET /api/v1/agent/commands` every 30 s) and reports what it
removed and freed (asked with `POST /api/v1/agents/cleanup`, scope maintain).

Each job's snapshot (or clone) stays in `<home>/workspaces/<project>[@<worktree>][~<copy>]` with
its dependencies, ready for the next job (`~2` and on: the [copies](handoff.md#slots-and-workspaces)
jobs of one workspace run in at once, each cleaned up on its own, never while a job holds it). An agent deletes the ones no job used for
`cleanup.idleDays` (3), once every `cleanup.everyHours` (24, the first time when it starts), while
no job runs; the next job writes the snapshot, or clones the repository, again. Only a project's
default workspace goes, never one set with `workspace`. Turn it off with `"cleanup": false`:

```json
{ "cleanup": { "everyHours": 24, "idleDays": 3 } }
```

### Restarting an agent

**Machines** on the **Maintenance** page also restarts an agent, or all of them: **Restart**
starts it again with the scripts it has, **Update** first replaces `agent.ps1`, `run.ps1` and
`device.ps1` (and `sysinfo.ps1` on Windows) with the ones this testor serves, each checked
against the SHA-256 testor lists (a script that does not match stays as it was). The same from
the API, `POST /api/v1/agents/restart` with `{"agent": "<user>"}` or `{"all": true}` and
`"update": true` (scope maintain), and from MCP, `restart_agent` (with `list_agents` to follow it).

Until it restarts, the agent drains: testor leases it no new job, and no job waits for it (the
queue routes around it), so a busy agent becomes idle once the jobs it runs end. The Machines
table and `list_agents` show how many it still runs (`restart.running`). Only agents that can
restart drain (0.20.0 and later, which send a `boot` id when they ask for commands). It takes
the request the next time it asks for commands with no job running (every 30 s while idle; a
running job is never interrupted), says which scripts it updated
(`POST /api/v1/agent/restart`), stops its device reporter and exits with code 75. The start
script `agent-install.ps1` writes (`agent-start.ps1`) runs it again 5 s later; launchd, systemd,
a container's restart policy or Kubernetes do the same for an agent they run directly (75 is a
failure to them, so `on-failure` policies restart it too). The State column follows it: asked
(waiting for the agent to be idle), restarting, back (its new process asked for commands). An
agent that stays at restarting did not come back: read its `logs/agent.log` on its machine.

A restart only reaches an agent that asks testor for work. One that cannot reach testor, or whose
token was refused, needs its machine: `launchctl kickstart -k gui/$(id -u)/dev.testor.agent`
(macOS), `systemctl --user restart testor-agent` (Linux), `Restart-ScheduledTask "Testor Agent"`
or stopping and starting the task (Windows).

## Agents in containers and Kubernetes

`ghcr.io/izaccavalheiro/testor-agent` is the agent as an image (linux/amd64 and linux/arm64,
for Graviton, Ampere and Apple silicon hosts): PowerShell 7, git, `run.ps1` and `agent.ps1`,
unprivileged, fit for a read-only root file system. Build your projects' image from it, with
their tools:

```dockerfile
FROM ghcr.io/izaccavalheiro/testor-agent:0.12.2
USER root
RUN apt-get update && apt-get install -y --no-install-recommends nodejs npm && rm -rf /var/lib/apt/lists/*
USER 10001:10001
```

It reads `agent.json` from `$TESTOR_AGENT_CONFIG` (`/etc/testor-agent/agent.json`) and its token
from `$TESTOR_AGENT_TOKEN`; its home is `/home/agent` (a volume). A project with a
`repository` is cloned there for its first job.

The Helm chart runs them next to testor (`agents.enabled`): a Deployment of agent pods with the
chart's hardening, `agent.json` from `agents.projects`, and, with `agents.autoscaling.keda`, a
KEDA `ScaledObject` that scales them on `testor_jobs{status="queued"}` (from zero, when nothing
is queued). See [deploy/helm/testor](../deploy/helm/testor/README.md).
`scripts/container-e2e.sh` runs testor and an agent container on one network and a job through
them, as CI does.

## Schedules

Nightly suites and other recurring runs: `schedules` in `config.json` queue a job when their
cron expression matches the minute, as `POST /api/v1/jobs` would:

```json
{ "execution": { "enabled": true },
  "schedules": [
    { "name": "nightly-web", "cron": "0 2 * * *", "project": "web", "kind": "test",
      "labels": ["linux"], "ref": "main" },
    { "name": "hourly-lint", "cron": "@hourly", "project": "api", "kind": "lint" } ] }
```

- **Cron** of five fields in **UTC** (minute, hour, day of month, month, day of week): `*`,
  numbers, ranges, lists and steps (`*/15`, `9-17`, `1-5`); `@hourly`, `@daily`, `@weekly`,
  `@monthly`, `@yearly`. With both a day and a weekday, either matches, as in cron.
- **No pile-up.** A schedule whose last job is still queued, leased or running queues none.
- Its jobs are requested by `schedule:<name>` and go through the same agents, allow-lists,
  labels, secrets and isolation as any other. They need jobs on (`execution.enabled`).
- `config.json` is read every minute; a schedule that is not valid is left out, and
  `testor.log` says why. `GET /api/v1/schedules` lists them with their next time (or why not),
  for the projects one may see.

## The queue in PostgreSQL

Jobs are kept in `<home>/jobs` by default, for one testor. With `TESTOR_DATABASE_URL` they are
kept in PostgreSQL instead (12 or later):

```sh
TESTOR_DATABASE_URL=postgres://testor:<password>@db.example.com:5432/testor?sslmode=verify-full
```

- The table `testor_jobs` is made at start; give the user rights on that database only.
- `sslmode`: `verify-full` (TLS, the certificate checked against the system's roots and the
  host name; the default for any host but this machine), `require` (TLS, not checked),
  `disable` (the default for `localhost`).
- Every change is a transaction that locks the rows it reads; leasing and expiring leases also
  hold an advisory lock, so several testors on one database share one queue and still run one
  job per project at a time. If the database is out of reach, the API answers that the queue
  is unavailable, and nothing is lost.
- The Helm chart takes it from a Secret (`database.existingSecret`, key `url`).

### Several testors

Several testors can serve one team behind a load balancer, each answering any request: give
them **one testor home** (a volume they all mount: EFS, Filestore, Azure Files, NFS) and **one
database** (`TESTOR_DATABASE_URL`).

- The home holds the runs, logs, screenshots, artifacts and settings: every testor sees and
  serves every run, and an agent's run arrives whole whichever testor each request reaches.
- The database holds the queue, the approvals, and **claims**: what must happen once (a run's
  signature, archive, webhooks, commit statuses and trace; a schedule's job for a minute; the
  janitor's cleaning) is done by the first testor that claims it.
- Each testor writes its own audit trail, `audit.<instance>.jsonl` (`TESTOR_INSTANCE`, by
  default its host name; the chart gives each pod its name): a chain has one writer.
- The Helm chart: `replicas: 3`, `persistence.accessModes: [ReadWriteMany]` with a storage
  class that offers it, and `database.existingSecret`; it refuses more than one replica
  without them. Or no shared volume at all: runs in a bucket ([storage](storage.md)).

Live event streams come from the testor a browser is connected to, which watches the shared
home like the others.

## Isolation

By default a project's jobs run in its workspace (jobs of it at once in [copies of
it](handoff.md#slots-and-workspaces)), so a run finds what the one before it left: build output, caches, and anything a test or a dependency wrote there. With
`"isolate"` each job gets a workspace of its own, removed when its run ends:

```json
"my-app": { "workspace": "~/src/my-app", "git": true, "isolate": "worktree",
            "commands": { "test": "npm ci; npm test" } }
```

| `isolate` | The job runs in |
| --------- | --------------- |
| `"worktree"` | a `git worktree` of the workspace at the job's `ref` (fetched first), or at the workspace's `HEAD`: committed files only. Fast: it shares the repository's objects. Needs a git workspace (`git: true` or a `repository`) |
| `"copy"` | a copy of the workspace, uncommitted files and all (and `node_modules`, so a large one takes a while) |
| `false` (default) | the workspace itself; a `ref` is checked out there |

Isolated workspaces are under `<home>/isolated/<job id>`; one an agent could not remove (it
was stopped mid-run) goes when it starts again. The workspace itself is not changed, so a run
cannot plant something for the next one. Isolation is per job, not a sandbox: the run still
has its account's access to the machine (see [running tests in a separate
account](security.md#running-tests-in-a-separate-account), and containers for more).

## Secrets

A job's command often needs a secret: a registry token, a database password, a cloud key.
The agent hands them out: a project in `agent.json` maps the environment variables its
commands get to **where their values are**, and the agent reads them on its machine when it
takes a job. testor never sees them, a job cannot ask for others, and the run's log has `***`
in their place.

```json
{ "server": "https://testor.example.com", "tokenFile": "agent.token",
  "vault": { "address": "https://vault.example.com:8200", "kubernetesRole": "testor-agent" },
  "projects": {
    "my-app": { "workspace": "~/src/my-app",
                "commands": { "test": "npm ci; npm test" },
                "secrets": { "NPM_TOKEN": "vault:secret/data/ci/my-app#npm",
                             "DB_PASSWORD": "file:/run/secrets/db",
                             "SENTRY_DSN": "env:CI_SENTRY_DSN" } } } }
```

| Reference | From | How |
| --------- | ---- | --- |
| `env:NAME` | a variable of the agent's own environment | a Kubernetes Secret as `env`, a CI variable, a systemd `Environment=` |
| `file:PATH` | a file, without its last newline | a mounted Secret, Docker secrets (`/run/secrets`), systemd credentials |
| `vault:PATH#FIELD` | HashiCorp Vault or OpenBao, KV v1 or v2 | `VAULT_ADDR` or `vault.address`; a token from `VAULT_TOKEN` or `vault.tokenFile`, or a Kubernetes login (`vault.kubernetesRole`, the pod's service account token; `vault.authPath`, `vault.jwtFile`); `vault.namespace` or `VAULT_NAMESPACE` |
| `aws:ID[#FIELD]` | AWS Secrets Manager | the `aws` CLI and its credentials (an instance profile, IAM roles for service accounts) |
| `gcp:SECRET` | Google Secret Manager | `gcloud secrets versions access`: a name, or `projects/P/secrets/S[/versions/V]` (`latest` by default) |
| `azure:VAULT/NAME` | Azure Key Vault | the `az` CLI and its credentials (a managed identity, Azure workload identity) |
| `sops:FILE[#KEY]` | a file encrypted with SOPS | `sops --decrypt` and its keys (age, PGP, a cloud KMS) |

`#FIELD` picks a value of a secret that holds JSON. `"secretTools": {"aws": "/opt/aws/bin/aws"}`
gives a CLI's path when it is not on `PATH`. The CLIs use the machine's own identity, so the
agent needs no long-lived cloud keys: give the agent's pod or machine a workload identity that
may read those secrets only.

- **Masked.** The agent lists the variables in `TESTOR_MASK`; `run.ps1` writes their values
  (6 characters or longer, and each line of one that spans lines) as `***` in the log it keeps
  and sends, and in the run's error. The terminal of a run started by hand is unchanged.
- **Before the run.** A secret that cannot be read fails the job before anything runs, with
  an error naming the secret and its source, never a value; the CLIs' stderr is not kept.
- **For that run only.** The values are in the environment of the run's process and gone
  from the agent's once it starts. Names must be environment variable names, and not
  `TESTOR_*`.
- **Kubernetes.** The Helm chart's agents take `agents.env` (`valueFrom: secretKeyRef`),
  `agents.secretMounts` (Secrets mounted read-only), `agents.vault` and an
  `agents.serviceAccount` whose annotations give a cloud workload identity; see the
  [chart](../deploy/helm/testor/README.md).

`vault.jwtRole` logs in to Vault with the job's **identity token** (below) instead of a token
or a service account: a Vault role bound to `project` (and `kind`) gives each project its own
secrets, enforced by Vault rather than by `agent.json`.

Masking is a safety net, not a boundary: a test that encodes a secret (base64, reversed) and
prints it gets it past. Give jobs secrets meant for tests, scoped to what the tests need.

## Identity tokens

A job can prove what it is to a cloud or to Vault, and get short-lived credentials there, with
no key stored on the runner: testor issues it an **OpenID Connect ID token**, as GitHub Actions
does for its workflows, and those services trust testor as an identity provider.

1. In testor's `auth.json`:

   ```json
   "jobTokens": { "issuer": "https://testor.example.com",
                  "audiences": ["sts.amazonaws.com", "vault"], "ttlMinutes": 15 }
   ```

   `issuer` is testor's root URL as those services reach it: they fetch
   `<issuer>/.well-known/openid-configuration` and the keys at `/.well-known/jwks.json`, so it
   must be reachable from them (a cloud's token service needs a public address).
2. Register it with the service: an IAM OIDC identity provider and a role whose trust policy
   checks `aud` and `sub` (AWS); a workload identity pool provider mapping `sub` and
   `attribute.project` (Google); a federated credential on an app registration (Azure); a JWT
   auth role with `bound_claims` (Vault).
3. In `agent.json`, the project that needs it:

   ```json
   "deploy-app": { "workspace": "~/src/app", "commands": { "deploy": "./deploy.sh" },
                   "identity": { "audience": "sts.amazonaws.com",
                                 "file": "AWS_WEB_IDENTITY_TOKEN_FILE",
                                 "env": { "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/deploy-app" } } }
   ```

   The agent asks testor for the job's token (`POST /api/v1/agent/jobs/:id/token`), writes it to
   a file readable by its account only, puts the file's path in `file`'s variable
   (`TESTOR_ID_TOKEN_FILE` by default) and the token in `TESTOR_ID_TOKEN` (masked), sets `env`,
   and renews the file at half the token's life while the run lasts. AWS SDKs and the CLI read
   `AWS_WEB_IDENTITY_TOKEN_FILE` and `AWS_ROLE_ARN` on their own; for Google, point an external
   account credential file at the token file.

| Claim | Value |
| ----- | ----- |
| `iss` | `jobTokens.issuer` |
| `aud` | the audience the agent asked for, one of `jobTokens.audiences` |
| `sub` | `project:<project>:kind:<kind>` |
| `project`, `kind`, `ref` | the job's (`ref` only when it has one) |
| `job_id`, `agent`, `requested_by` | the job, the agent user holding it, who queued it |
| `iat`, `nbf`, `exp`, `jti` | `ttlMinutes` (15 by default, 60 at most) |

Only the agent holding a job's lease gets a token for it, and only for a listed audience. The
tokens are RS256, which every cloud's token service accepts, signed with a key of
`job-token-keys.json` in the secrets folder (made when `jobTokens` is first set);
`Testor.Auth.CLI.roll_job_token_key` adds a new one, the previous ones staying published an
hour. Bind trust policies to `sub` or `project` so one project's job cannot assume another's
role, and keep the `execute` scope (which queues jobs) to people who may use those roles.

## A job

| Field | Meaning |
| ----- | ------- |
| `id` | `job-<time>-<random>` |
| `project`, `kind` | what to run: names (letters, digits, `_ . -`) the agent maps to a command |
| `labels` | labels the agent must have |
| `ref` | git branch, tag or commit to check out first |
| `snapshot`, `branch`, `commit` | a snapshot to run instead of a ref, and what it was taken from ([snapshots](snapshots.md)) |
| `shards`, `batch`, `children`, `shardJobs`, `plan`, `parent`, `shard` | a batch and its shards ([sharding](sharding.md)) |
| `suggestedProfile`, `preemptions` | the profile sizing suggests, and how often the job was preempted ([zero-config](zero-config.md)) |
| `changedFiles`, `order`, `testOrder`, `impact` | what changed, and the specs ranked for it ([impact](impact.md)) |
| `select`, `workspace`, `failFast`, `cache`, `argv`, `claim`, `cached`, `watch` | scoped and affected runs, the worktree, the result cache, exec mode, watch sessions ([handoff](handoff.md)) |
| `status` | `queued`, `leased`, `running`, `passed`, `failed`, `cancelled`, `expired` |
| `requestedBy`, `agent` | who asked for it, which agent holds it |
| `offloadedFrom` | `{agent, cpu, memory}`: the overloaded agent that left it to this one ([overloaded machines](#overloaded-machines)) |
| `attempts`, `leaseUntil` | tries so far, when the current lease ends (Unix seconds) |
| `runId`, `exitCode`, `error` | the run it produced, how it ended, why it failed |
| `createdAt`, `leasedAt`, `startedAt`, `endedAt` | when |
| `traceparent`, `parentSpanId` | its W3C trace context: the trace of `POST`'s `traceparent` when given ([traces](api.md#opentelemetry-traces)) |

The run records `job` (its job's id) and an `actor` naming the agent and who asked.
