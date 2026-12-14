# Changelog

Every notable change to testor. The format follows [Keep a Changelog](https://keepachangelog.com)
and testor follows [Semantic Versioning](https://semver.org): see [VERSIONING.md](VERSIONING.md)
for what a version number promises. Sections use **Breaking**, **Added**, **Changed**,
**Deprecated**, **Removed**, **Fixed** and **Security**.

## Unreleased

## 0.23.0 - 2026-12-14

### Added

- **Jobs of one workspace run side by side**: an agent gives each job of a workspace a copy of
  its own (`<workspace>`, `<workspace>~2`, ...), so two never share a working tree,
  `node_modules` or output, and a pipeline's e2e no longer waits for its unit tests from the same
  worktree. A copy is held while its job runs and reused by the next; `"copies"` in `agent.json`
  caps them per workspace (2). Cleanup treats each copy as a workspace of its own and skips one
  a job holds. The lease's `copies` says an agent keeps copies; testor still gives an agent that
  does not (before 0.23.0) no job of a busy workspace.
- **`"exclusive": 2`**: jobs of exclusive commands may run together, up to that many, never
  beside a job that is not exclusive (`true` is 1). While they run the agent asks testor only
  for exclusive commands with room (the lease's `only`).

### Fixed

- **A `memoryGuard` in `agent.json` is accepted again**: PowerShell 7 reads the file's numbers as
  `Int64`, and the agent checked for `Int32`, so every job of a command or project with a guard
  failed with "memoryGuard ... is { warn, stop }". Whole percentages of either size pass now; a
  guard whose `warn` is above `stop`, or that is not whole percentages, is still refused.

## 0.22.0 - 2026-12-01

### Added

- **An agent asked to restart drains first**: testor leases it no new job and no job waits for
  it, so a busy agent restarts once the jobs it runs end instead of whenever it happens to be
  idle. The Machines table, `list_agents` and `restart_agent` show how many jobs it still runs
  (`restart.running`). Only agents that send a `boot` id (0.20.0 and later) drain.

## 0.21.0 - 2026-12-01

### Breaking

- `execution.overload.maxWaitSeconds` is ignored: a job no longer waits in the queue while every
  agent is overloaded; the first idle agent takes it. A job with labels no longer waits for a
  faster, less loaded or main (non-standby) agent that has them.

### Changed

- **Who takes a job, in one order** (docs/jobs.md, "Who takes a job"): a job with labels goes
  straight to an agent that has them, the first that asks, past speed, overload and standby;
  a job without labels goes to the agent that would finish it first among those with CPU free,
  else to one with CPU free, else to the first idle agent, at once. Overloaded now means less
  than 35% CPU free by default (`execution.overload.cpu` 65, was 70).

### Fixed

- An agent's log says a restart or a cleanup was asked from testor (dashboard, API or MCP), not
  "from the dashboard" whichever way it came.

## 0.20.0 - 2026-12-01

### Added

- **Restart an agent from testor**: Maintenance > Machines has **Restart** and **Update** per
  agent and **Restart all**; `POST /api/v1/agents/restart` (`agent` or `all`, `update`; scope
  maintain); MCP `restart_agent` and `list_agents`. The agent takes it the next time it asks for
  work with no job running, with `update` replaces its scripts with testor's (SHA-256 checked),
  stops its device reporter and exits with 75, and its start script or service starts it again.
  The Machines table shows each agent as asked, restarting or back, the scripts it updated, and
  whether it is asking for work at all.

## 0.19.0 - 2026-11-29

### Added

- **Jobs go to the agent that finishes them first** (`execution.speed`, on by default: `margin`
  0.25, `minRuns` 3, `maxHoldSeconds` 120). The queue keeps how long each agent took for each
  project's task (the median of its last 10 full jobs), and an agent that asks for a job leaves
  it to another able to take it that would be done sooner: at once when that one is waiting,
  after its running job when it is busy. The Queue says which agent a job is held for and why;
  `GET /api/v1/queue` lists the estimates.
- **`testor run --file a` and `--name x`**: one selection value each, taken as it is, so a
  test runner's flag (`--project=desktop`, `-g`, a lone `--`) can go in a selection.

### Changed

- The Device page's full sample comes every 10 s instead of 3 s while the CPU is at the overload
  limit (`execution.overload.cpu`, else 90%): sampling took a good part of a core from a busy
  runner.

### Fixed

- **Selections reach string commands.** The agent wrapped its list of passes twice, so a command
  given as a string (not `argv`) got no `TESTOR_SELECT_FILES` or `TESTOR_SELECT_NAMES` and ran
  everything, and an affected-then-all job ran its two passes as one.
- **testor no longer runs below normal priority on Windows.** A scheduled task's default
  priority (7) made the server below normal, so tests on the same machine starved it: its answers
  to agents and clients timed out (500s, cancelled jobs) whenever the runner was busy. The task is
  now registered at 3, and the server runs at normal. Reinstall (`task testor:deploy`) to apply it.

## 0.18.0 - 2026-11-29

### Added

- **Overloaded machines pass their jobs on** (`execution.overload` in config.json: `cpu`,
  `memory`, `seconds`, `maxWaitSeconds`). An agent whose machine averaged that much CPU or
  memory over the last seconds (its device history: testor's own machine, or the node it
  reports) takes no new job: it goes to another agent that is waiting for one, not overloaded,
  and has the job's labels and project (agents now send their projects with each lease), and
  records `offloadedFrom`. When every agent able to run it is overloaded, the job waits in the
  queue until one is not, for `maxWaitSeconds` (900) at most.
- **The queue on the dashboard**: the runs page's Queue shows the agents seen lately (idle, busy,
  overloaded, their CPU and memory), the jobs waiting and why, and those running and where;
  `GET /api/v1/queue`.
- **Standby agents** (`"standby": true` in agent.json): an overflow agent that takes a job once
  it has waited `execution.standbySeconds` (5) or at once when an overloaded agent passed it on,
  so a main machine runs everything until it is overloaded or busy.
- **Daily cleanup of what testing leaves, on by default.** testor deletes the project
  snapshots no run used for `maintenance.snapshotIdleDays` (now 3, was 14) every
  `maintenance.autoCleanHours` (24; 0 turns it off), while nothing runs, whether or not
  `maintenance.enabled` is set; the Maintenance page says so and marks that cleaning
  "on its own". Agents do the same with their job workspaces: `cleanup` in agent.json
  (`everyHours` 24, `idleDays` 3; `false` keeps them).

- **Machines join as agents with one command.** `task testor:join` (or
  `POST /api/v1/agents/codes`) makes a one-time code; `agent-install.ps1`, served by testor,
  trades it for an agent user and token, downloads the agent's scripts from testor (checked by
  SHA-256; releases carry them), writes agent.json and installs the service on Windows, Linux
  or macOS. Agents renew their token before it expires.
- **Space cleanup per machine** from the Maintenance page: one agent, testor's machine, or all.

### Changed

- **Overload handoff is on by default** at 70% CPU (30% left); `"overload": null` turns it off.
- The workstation tasks (`testor.yml`, `remote.yml`) send their script as a file and run it
  with `pwsh -File`: antivirus software refused SSH commands that decode a script from base64.
- **The runs page is in tabs**: Overview (running now, the last day, each machine's load, a
  word when jobs wait), Queue, Latest, History and Storage, each with its address
  (`#/runs/history`). Only the tab on screen is drawn and the queue is fetched only while it
  shows; a browser tab hidden for a minute lets go of the live stream, so testor samples its
  machines lightly. The device strip is half its height, with every value kept.

### Fixed

- **An agent's machine on macOS showed no memory, GPU or disk most of the time.** testor keeps
  nodes in memory and an agent sent its machine's details hourly, so after every restart
  they were missing for up to an hour: testor now asks for them in its answer. device.ps1 on
  macOS also reports the physical disks, disk read and write rates, and the GPU's load and
  memory (ioreg), and the strip shows a Mac's disk throughput where it has no busy share.
- **A deploy on Windows could fail and leave testor stopped** ("access denied" on
  `beam.smp.dll`): the installer deleted the old release while its VM was still ending. It now
  also stops any process run from the release's files and tries the delete again for 30 s.
- **`testor run --labels macos` failed with a 500**: with one label, the client sent it as a
  string, which crashed the result cache's lookup of a snapshot job. The client now sends a list,
  and a job whose labels are not one is turned down (400) as before.
- **Running runs' cards overflowed a phone's screen**: a long command (kept on one line) widened
  the card past the window, hiding the elapsed time and Cancel. Cards now keep to the screen's
  width, the command is cut short with an ellipsis, and the card's top line wraps.

## 0.17.0 - 2026-11-29

### Added

- **Nodes: agents' machines on the dashboard.** An agent on another machine (`"upload": true`)
  now reports that machine's device stats (`runner/device.ps1`, started by `agent.ps1`;
  `"device": false` turns it off): OS, machine, CPU, memory, GPU, disks, network, battery and
  the busiest processes, the same as testor shows for its own machine (`sysinfo.ps1`'s
  functions on Windows, a PowerShell port of `Device.Unix` on Linux and macOS). The Device page
  picks a node, the runs page shows a strip of tiles per node, and every run names the node it
  ran on (history column and filter, running cards with the job's CPU and memory, the run's
  page). `PUT /api/v1/agent/device` (scope agent), `GET /api/v1/nodes` and
  `/api/v1/nodes/:name`, the `nodes` field of the dashboard's snapshot, the `node_device` and
  `node_static` events, and `get_device`'s `node` argument. Releases ship `device.ps1` and
  `sysinfo.ps1`; the agent image has `device.ps1`.

### Fixed

- **A job's branch ran at the clone's stale commit**: the agent fetched, then checked out
  `ref` as given, so `main` named the workspace's local branch, which stays where the clone
  left it, and a job ran old code. A ref is now resolved after the fetch: a branch as its
  remote has it (`origin` first), else the ref itself (a tag, a commit, `origin/main`); the
  same commit serves an isolated worktree. `scripts/smoke.ps1` checks it.

## 0.16.1 - 2026-11-27

### Fixed

- **A shard run again after its agent stopped could fail its batch**: the job, queued again,
  linked the aborted run of its earlier attempt (it carries the same job id), so the run of the
  agent that took it over was refused (`other_run`) and the batch ended failed. A job queued
  again (preempted, or its agent stopped answering) now remembers its earlier runs
  (`pastRuns`) and links only a run of its current agent. This was the intermittent failure
  of `scripts/shard-e2e.sh`.
- The commit-subject check accepts Dependabot's subjects (`build(deps): Bump …`).
- The dashboard's end-to-end job installs Chromium's libraries from Ubuntu's archive only (an
  extra apt source answering 403 failed it before any test ran).

### Changed

- Postgrex 0.23.0 (the PostgreSQL driver), Playwright 1.65.1 for the dashboard's end-to-end
  tests, and newer pinned GitHub Actions (scorecard, upload-sarif, sbom-action).

## 0.16.0 - 2026-11-27

### Added

- **The dashboard's end-to-end tests** (`e2e/dashboard`, `scripts/dashboard-e2e.sh`, in CI):
  Playwright drives every page and feature (runs, history filters, a run's specs, screenshots,
  video, coverage, mutation score, shards, a live run, artifacts, screenshots, device,
  maintenance, hub, approvals, cancelling and deleting) against a seeded testor container, at
  desktop and phone widths, with a screenshot of every test.
- **A dashboard tour** in the documentation ([Dashboard tour](website/docs/features/dashboard.md)):
  each page and feature in screenshots, taken by those tests.
- `TESTOR_MAX_STREAMS_PER_CLIENT`: the event streams one user may hold open (16 by default).

### Fixed

- **Screenshots that were not images**: run.ps1 kept any file with an image name from the
  screenshot folders (test-results, `__screenshots__`, `screenshots`, `.vitest-attachments`),
  so the dashboard showed broken images. It now keeps only real images and videos (PNG, JPEG,
  GIF, WebP, WebM, MP4, checked by their first bytes).
- **The dashboard on a phone**: the header and its links wrap instead of being cut off, wide
  tables scroll inside their panel instead of the whole page scrolling sideways, the device
  strip shows two tiles a row.
- The dashboard connects again by itself when its event stream is refused or ends (a restart,
  too many streams), instead of staying "disconnected"; a run's page says "No such run" only
  for a run that is not there.
- A maintenance scan that ended quickly stayed "Scanning…" on the dashboard.
- Going back from a run returns to where the run list was left; a short log no longer sits in
  a box of 60% of the window.
- The hub says why a testor cannot be reached in words ("connection refused"), not as an
  Erlang term; the approvals name the run (its project and task); a batch's page no longer
  shows an empty pid; the artifacts' tables line up; the live mutation progress bar had no
  track colour.
- The screenshots' and artifacts' totals counted runs only once they were seen running: runs
  that arrive finished (from agents) are counted too.

## 0.15.0 - 2026-11-26

### Added

- **Runs in Azure Blob Storage** ([docs/storage.md](docs/storage.md#azure-blob-storage)):
  `"type": "azure"` in config.json's `storage` keeps runs in a container (`Testor.Blob.Azure`,
  the Blob REST API without an SDK): Shared Key (`AZURE_STORAGE_KEY`, with SAS links for
  browsers) or Microsoft Entra workload identity, MD5-checked uploads in blocks past 64 MB, the
  SHA-256 kept as metadata, protected blobs left alone. Everything S3 storage does works on it:
  several testors without a shared volume, the migration CLI, the audit trail. Tested against
  Azurite in CI.

## 0.14.0 - 2026-11-26

### Added

- **A batch's shards on the dashboard**: the run page of a batch shows one bar per shard (its
  time and status, a link to its run), and the run list tags batches and shards;
  `GET /api/v1/jobs/<batch>` shows each shard's attempts and preemptions.

### Fixed

- The release publishes the Helm chart: 0.13.0's push to `oci://ghcr.io/izaccavalheiro/charts`
  was refused (`helm registry login`'s probe is denied to the workflow's token), so 0.13.0 has
  no chart there.
- An agent renews its lease while it writes a large snapshot: a first snapshot of 10,000 files
  could outlast the 30 s lease, and testor queued the job again.
- An agent with slots stopped with SIGTERM ends its slots' jobs as preempted: it signalled them
  through `/bin/kill`, which the agent image lacks, and they came back only when their leases ran
  out.

## 0.13.0 - 2026-11-26

### Added

- **Mutation testing, first class** ([docs/mutation.md](docs/mutation.md)): a run hands over
  report files (`run.ps1 -Reports`, `REPORTS` in `remote.yml`, `reports` in `agent.json`);
  testor reads the mutation-testing-report schema (StrykerJS, Stryker.NET, Stryker4s), or a
  Stryker log's summary, into a signed `mutation` summary, shows the score, a table per file
  and the surviving mutants, a live bar while it runs, and a `?metric=mutation` badge; release
  gates take `minMutationScore` and `maxSurvivors`.
- **Universal result formats** ([docs/result-formats.md](docs/result-formats.md)): JUnit XML,
  TRX, CTRF and TAP reports give the spec table (`specsFrom`), flaky detection and gates of any
  framework; LCOV, Cobertura and Istanbul give `coverage`, a `minCoverage` gate and a coverage
  badge; `report.junit.xml` and `report.ctrf.json` export a run's results; hotspots
  (`/api/v1/projects/<p>/hotspots`, MCP `find_hotspots`) rank the costliest spec files. XML is
  read with OTP's xmerl, entities refused.
- **Job queues on a broker** ([docs/queues.md](docs/queues.md)): `execution.queue` dispatches
  jobs through SQS FIFO queues or NATS JetStream (a client of NATS's protocol, no dependency),
  chosen by labels, while records stay in the store and agents keep leasing through testor;
  `queue` in `/api/health`, `testor_queue_depth` and `testor_queue_errors_total`, and a KEDA
  trigger of your own for the chart's agents. RabbitMQ is not built (see the design).
- **Runs in object storage** ([docs/storage.md](docs/storage.md)): `storage` in config.json
  keeps runs in an S3-compatible bucket with the home as a cache (trimmed to `cacheMB`, records
  restored on an empty home); stored runs' logs, reports and attestations fetched when read,
  their images, videos and downloads served as presigned links after testor's access check,
  HTML and text proxied in its sandbox; multipart uploads with per-part checksums, batch
  deletes that leave Object Lock alone, and the audit trail sent to the bucket. With
  PostgreSQL, testors share no volume: the run index is the table `testor_runs`, live logs go
  as segments announced over `LISTEN`/`NOTIFY`, and so do runs' changes and the dashboard's
  job and approval events. SigV4 and AWS credentials are `Testor.Aws` now.
- **Moving a home into a bucket** (`Testor.Storage.CLI`): `migrate` copies a home's runs, audit
  trail and pinned keys into the bucket and the index, resumably (objects compared by SHA-256);
  `verify` reads every stored run's attestation and signed objects again; `export` copies a
  bucket back into a home. The Helm chart takes `storage.s3`, `config` (config.json as a
  ConfigMap, `TESTOR_CONFIG_FILE`), `keys.existingSecret` and `persistence.enabled: false`,
  and runs several replicas without a ReadWriteMany volume; so does the Terraform module
  (`storage_s3`, `keys_secret`, `service_account_annotations`). `TESTOR_SIGNING_KEY` signs
  attestations in place of `signing.key`; agents' pinned keys are kept in PostgreSQL for
  testors that share no volume.
- **AI-era verification** ([docs/mcp.md](docs/mcp.md)): MCP tools to offload work (`queue_job`,
  `offload_change` with `testor run --snapshot-only`, `run_mutation_check` returning the
  surviving mutants of the changed files, `open_session`, `push_change`,
  `get_session_results`), read it (`get_run_digest`, `get_capacity`), all under a per-caller
  budget (`mcp.jobBudget`) and never with a command; a verification loop in the docs.
- **Zero-config, sizing and spot agents** ([docs/zero-config.md](docs/zero-config.md)):
  `agent.ps1 -Detect <folder>` (`runner/detect.ps1`) proposes agent.json entries for Node
  (Vitest, Jest, Playwright, Stryker), Python, Go, Rust and .NET projects and monorepos, reading
  files only. Runs record `memory.peakMB`; `"shards": "auto"` with a `target` sizes a batch from
  the p95 duration and the agents' slots, and `execution.profiles` give a `suggestedProfile`
  (`"profile": "auto"` applies it). An agent stopped with SIGTERM ends its job as preempted,
  its state saved: testor queues it again without spending an attempt
  (`execution.maxPreemptions`). The chart takes `agents.terminationGracePeriodSeconds`,
  `agents.podDisruptionBudget` and per-profile `nodeSelector`, `tolerations` and `affinity`.
- **Sharding** ([docs/sharding.md](docs/sharding.md)): `"shards": N` makes a batch of N shard
  jobs leased at once (`TESTOR_SHARD_INDEX`, `TESTOR_SHARD_TOTAL`), planned for a snapshot by LPT
  over the tests' p75 durations or the files' mutants (`TESTOR_SHARD_FILES`), and merged when the
  last ends into one signed run: specs, mutation score recomputed, coverage, wall and CPU time,
  each shard's attestation digest. Gates and statuses read the merged run, not the shards.
- **Impact analysis** ([docs/impact.md](docs/impact.md)): `POST /api/v1/projects/<p>/impact` and
  MCP `get_impacted_tests` rank spec files for changed files from co-failures, mutation
  coverage, naming and recent failures; runs record `changedFiles`; jobs take `"order":
  "impact"` (`TESTOR_TEST_ORDER`) and `"impact": {"first": n}`; `Testor.Impact.replay/1`
  measures the ranking (APFD).
- **Handing test runs off** ([docs/handoff.md](docs/handoff.md)): `runner/testor.ps1 run` sends
  the working tree as a snapshot, queues the job and follows it, stdout on stdout and stderr on
  stderr (run.ps1 marks each log line's stream), exiting with the run's code; Ctrl+C cancels it.
  Jobs take a `select` (files, test names) that agents pass as separate arguments (`argv` and
  `select` in agent.json), or `affected` (`then-all`, `failFast`): testor counts the files changed
  since the branch's last snapshot, and the agent runs the tool's own selection, the tests named
  after the change, or a full run when a lockfile or configuration changed. A result cache
  answers the same snapshot and inputs at once (`"cache"` in agent.json). Watch sessions
  (`testor watch`, `/api/v1/watches`) feed a remote watch command each save. Agents run `slots`
  jobs at once, one per project and workspace. Exec mode sends an argv to an agent that lists
  its sender, with the `exec` scope (role `exec-admin`) and a claim testor signs. A failure
  digest (`/api/v1/runs/:id/digest`, `--digest`, MCP `get_run`). `remote.yml`'s `MODE=agent`.
  Gates and commit statuses leave scoped and session runs out unless a gate says `"scoped": true`.
- **Snapshots and incremental state** ([docs/snapshots.md](docs/snapshots.md)): a job can run
  a content-addressed snapshot of a working tree (`runner/snapshot.ps1`, `SYNC=cas`) instead of
  a ref: testor keeps contents by SHA-256 (`POST /api/v1/projects/<p>/snapshots`,
  `PUT /api/v1/blobs/sha256:<hex>`) and agents of projects with `"snapshots": true` fetch and
  write only what changed. `remote.yml`'s `sync` sends only changed files (`SYNC=full` for the
  whole tree). A command's `"state"` paths are kept per project and branch, restored before a
  run (from the default branch on a branch's first) and saved after. The queue waits
  `execution.warmSeconds` for the agent that ran a project last, and the chart's
  `agents.persistence` runs agents as a StatefulSet with a volume per pod.
- **Heavy jobs** ([docs/heavy-jobs.md](docs/heavy-jobs.md)): timeouts (a command's, a job's
  shorter one, `execution.defaultTimeout`, `run.ps1 -TimeoutSeconds`, `TIMEOUT`), a memory guard
  that ends a run before the OOM killer does, `TESTOR_CPUS` and `TESTOR_MEMORY_MB` from the
  cgroup (and `"limits": "auto"` for Go, Cargo, .NET, Node and pytest), cgroup limits in device
  stats, agent profiles in the Helm chart (a Deployment each, or a KEDA ScaledJob per run) on
  per-label queues (`testor_jobs{status,label}`), a per-project lock and `ISOLATE=copy`
  workspaces for SSH runs, and a container executor.
- **Commands as objects** in `agent.json` (`command`, `reports`, `artifacts`, `preserve`), a
  plain string still working; preserved caches survive isolated workspaces; `KEEP` takes
  paths, `PRESERVE` and `CLEAN=1` in `remote.yml`, and `"clean": true` on a job.
- **The dashboard shows testor's version** beside its name (`version` in `/api/state` and the
  event stream's snapshot), updated when a reconnect follows an upgrade.
- **Certificates from ACME** for the built-in TLS: `tls.acme` in config.json (or
  `TESTOR_ACME`) orders the certificate from Let's Encrypt or any RFC 8555 CA over HTTP-01,
  checks it, serves it without a restart, and renews it at two thirds of its lifetime or in the
  CA's renewal window; `testor_tls_expiry_seconds`. The Helm chart takes `tls.acme`.
- **A Terraform module** (`deploy/terraform/testor`) over the Helm chart, with three examples
  checked in CI and applied on kind; the chart is published with each release to
  `oci://ghcr.io/izaccavalheiro/charts/testor`, signed with cosign.

### Fixed

- The release caps the runtime's port table (`ERL_MAX_PORTS`, 65536 unless set): where the
  open-files limit is near 2^30 (containerd, kind) it sized its tables from it and was killed
  for memory under the chart's 1 GiB limit.
- The Helm chart turns Kubernetes service links off: a release named `testor` made a Service
  whose variables (`TESTOR_PORT=tcp://...`) testor read as its own and failed to start.

### Security

- **File links bound to the viewer and minutes long**: screenshot and artifact links are now
  `/s/v2.<expiry>.<viewer>.<mac>/...`, valid for `linkMinutes` (auth.json, 15 by default) and
  refused with `403` for another signed-in person. The dashboard renews them before they
  expire. Links made before this release (one to two days long) open until they expire.

## 0.12.2 - 2026-11-26

### Fixed

- The orchestrator's image is published under the version's tags again. 0.12.1's manifest job
  took testor-agent's digests as well as its own, so `ghcr.io/izaccavalheiro/testor:0.12.1`
  was never tagged and `:0.12` and `:latest` stayed on 0.12.0. The 0.12.1 Helm chart's default
  image does not exist: use 0.12.2 (the agent's 0.12.1 image and the release archives are fine).

## 0.12.1 - 2026-11-26

### Changed

- The test suite runs in partitions at once (`orchestrator/test/partitions.ps1`, coverage
  merged with `mix test.coverage`): about a minute instead of three on the runner. Container
  images build for amd64 on pull requests; arm64 builds on tags only, on native arm64 runners,
  joined with amd64 in one index.

### Fixed

- **Sessions** name the project of `remote.yml`'s commands again. Since its prelude takes an
  absolute workspaces folder, every command without `KIND` (`sync`, `npm ci`) was listed as a
  session of `.testor`, testor's home.
- `task testor:test` and `task testor:smoke` (and `testor:ci`) are recorded through the
  runner's `run.ps1`, as runs of the project `testor` (`PROJECT=` changes it). The test run
  keeps the HTML coverage report. They were unrecorded sessions. Sessions in testor's own home
  (`testor.yml`'s upload, deploy, status and logs) are no longer listed: they maintain testor.

## 0.12.0 - 2026-11-26

### Added

- **The hub**: `hub.json` (in the secrets folder) lists other testors with a read token and
  labels; this testor asks each for its projects every 15 seconds and shows them on a **Hub**
  tab and at `GET /api/v1/hub?label=`, with each project's latest result and a link back.

## 0.11.0 - 2026-11-26

### Added

- **Several testors serving one team**: with one shared home (a ReadWriteMany volume) and one
  PostgreSQL, testors behind a load balancer each answer any request; claims in the database
  make one of them do what must happen once (a run's signature, archive, webhooks, statuses
  and trace; schedules; the janitor), approvals are shared, and each keeps its own audit trail
  (`audit.<instance>.jsonl`, `TESTOR_INSTANCE`). The Helm chart's `replicas`.

## 0.10.0 - 2026-11-26

### Added

- **The job queue in PostgreSQL**: with `TESTOR_DATABASE_URL`, jobs are kept in PostgreSQL
  (TLS checked by default), each change a transaction with row locks and leases under an
  advisory lock, so testors sharing a database share one queue. The Helm chart's
  `database.existingSecret`. Files stay the default.
- **Archive to object storage**: `archive` in `config.json` copies each finished, signed run
  (record, log, screenshots, artifacts, attestations) to an S3-compatible bucket (AWS S3,
  MinIO, R2, GCS, Ceph), with server-side encryption (`AES256`, or SSE-KMS with your key) and
  optional Object Lock retention; each object's SHA-256 is checked by the server. SigV4 with no
  SDK; credentials from the AWS variables or a web identity (IRSA) through STS. `archived` on a
  run.

## 0.9.0 - 2026-11-25

### Added

- **Release gates**: `gates` in `config.json` (a project and the kinds a release needs, an
  optional agent signature and age); `GET /api/v1/gates/<name>?commit=<sha>` answers whether
  the commit passes from each kind's latest run of it from a clean tree, checking testor's
  attestation again with its key, for a pipeline or an OPA policy. `GET /api/v1/gates`.
- **Status badges**: `GET /api/v1/projects/<p>/badge.svg?kind=` (public for `config.json`'s
  `publicBadges`), and a Backstage guide with a catalog annotation (`testor.io/project`) and a
  proxy configuration (`deploy/backstage`).
- **DORA metrics**: `GET /api/v1/projects/<p>/dora?kind=deploy&days=30` gives deployment
  frequency, change failure rate, time to restore and lead time for changes from the runs of
  the task that delivers a project. Runs record when their commit was made
  (`source.committedAt`, from the agent and `remote.yml`).
- **Approvals for AI agents' actions**: `approvals` in `config.json` lists MCP tools (such as
  `delete_run`, `cancel_run`) that wait for a person: the agent's call records a request that
  someone else with the tool's scope approves or denies (the dashboard, `/api/v1/approvals`),
  and testor then calls it as the agent, checking its access again; `get_approval` reads the
  result. Requests expire (`ttlMinutes`, 30).
- **Commit statuses**: runs of a commit show on its pull request in GitHub (including
  Enterprise) or GitLab: `testor/<kind>` pending while it runs, then success or failure with its
  counts and a link, from `statuses.json` in the secrets folder.
- Attestations sign the run's `source` (commit, branch, dirty) and `job` too.
- The agent records the commit it checked out (`TESTOR_COMMIT`, `TESTOR_BRANCH`,
  `TESTOR_DIRTY`) for a git workspace's runs.

## 0.8.0 - 2026-11-25

### Added

- **Per-project access**: a user (and their tokens) can be limited to projects
  (`"projects": ["web", "lib-*"]` in `auth.json`, `task testor:projects`, or
  `Testor.Auth.CLI.projects`). Another project's runs, jobs, logs, files, attestations and
  event streams answer `404`; lists, the dashboard's state, live streams and MCP's tools leave
  them out; what spans every project (maintenance, audit, metrics, sessions, agents' keys)
  answers `403`; jobs are queued and taken only for one's projects. A list that cannot be read
  fails closed. `/api/v1/auth/me` shows `projects`.
- **A role per project**: `"projects": {"web*": "operator", "docs": "viewer"}` in
  `auth.json` (or `task testor:projects PROJECTS="web*=operator docs=viewer"`): acting on a
  project (runs, jobs, leases, MCP's tools) needs a scope its role grants (`403` otherwise), and
  lists show what a role may read. `/api/v1/auth/me` shows `projectRoles`.
- **Tokens anyone can verify**: tokens are signed with Ed25519 (`EdDSA`, `kid` the key's
  JWK thumbprint) and the public keys are published at `GET /.well-known/jwks.json`, so a
  gateway, a hub or another service verifies a testor token without a secret.
  `Testor.Auth.CLI.roll_token_key` adds a new key while the previous one verifies its tokens
  until they expire; `TESTOR_TOKEN_KEY` shares one key across replicas.
- **OpenTelemetry traces**: with `OTEL_EXPORTER_OTLP_ENDPOINT` (or `_TRACES_ENDPOINT`), testor
  sends a span per job and per run (its child) as OTLP/HTTP JSON, with no SDK. `POST
  /api/v1/jobs` takes CI's W3C `traceparent`, so the pipeline, the job and the run are one
  trace; the run gets `TRACEPARENT`, which `run.ps1` records.
- The agent image (`ghcr.io/izaccavalheiro/testor-agent`) is built for **linux/arm64** too.
- **Scheduled jobs**: `schedules` in `config.json` queue a job when their cron expression
  (UTC, five fields or `@daily`...) matches the minute; none while the last one has not ended.
  `GET /api/v1/schedules` lists them with their next time.
- **Isolated workspaces for jobs**: `"isolate": "worktree"` (a git worktree at the job's ref)
  or `"copy"` in a project of `agent.json` runs each job in a workspace of its own under
  `<home>/isolated`, removed when its run ends, so nothing one job writes is there for the next.
- **Secrets for jobs**: a project in `agent.json` maps environment variables to where their
  values are (`env:`, `file:`, `vault:`, `aws:`, `gcp:`, `azure:`, `sops:`); the agent reads
  them on its machine for each job, so testor never sees them, and `run.ps1` masks them in the
  log. A secret that cannot be read fails the job naming the secret. The Helm chart's agents
  take `agents.env`, `agents.secretMounts`, `agents.vault` and `agents.serviceAccount` (cloud
  workload identity, Vault's Kubernetes login).
- `run.ps1` also masks each line of a secret that spans lines.
- **Identity tokens for jobs**: with `jobTokens` in `auth.json`, testor is an OpenID Connect
  issuer for its jobs (`/.well-known/openid-configuration`, RS256 keys in the JWKS): the agent
  holding a job gets a short token for it (`sub` = `project:<p>:kind:<k>`, `ref`, `job_id`...)
  that AWS, Google Cloud, Azure and Vault trade for short-lived credentials. A project's
  `identity` in `agent.json` writes it where the run's SDKs look (`AWS_WEB_IDENTITY_TOKEN_FILE`)
  and renews it; `vault.jwtRole` logs in to Vault with it. `Testor.Auth.CLI.roll_job_token_key`.

- **Single sign-on**: the dashboard signs people in with an OpenID Connect provider (`oidc` in
  `auth.json`): the code flow with PKCE, ID tokens checked against the provider's JWKS
  (RS256, ES256, EdDSA), groups mapped to a role and to projects, a session cookie
  (`HttpOnly`, `SameSite=Lax`, `Secure` over https) that is not a Bearer token. A visitor is
  sent to the provider; `/?basic` keeps the password sign-in for break-glass use. The
  dashboard shows who is signed in and signs out.

### Changed

- New tokens are EdDSA. HS256 tokens (all of those issued before) are still accepted until
  the next major version; `"tokens": {"acceptHs256": false}` refuses them,
  `"tokens": {"algorithm": "HS256"}` keeps issuing them. `rotate_key` now replaces the token
  keys too. Back up `token-keys.json` with `jwt.key`.

### Documentation

- **Encryption at rest**: why testor leaves it to the disk or volume (BitLocker, LUKS,
  FileVault, encrypted StorageClasses and etcd), and what it protects.

### Fixed

- The agent passes a job's command to PowerShell encoded: a command holding double quotes
  (`npm test -- --grep "login"`) reached it broken.

### Security

- `run.ps1` masked one of two secrets of the same length only (its list was made unique by
  length): the other was written to the stored log, and sent by remote agents, in clear. Every
  secret is masked now. Runs recorded before may hold such values: delete their logs if so.

## 0.7.0 - 2026-11-25

### Added

- **Runs signed by their agent** (the agent protocol's third step): an agent makes an ECDSA
  P-256 key on its first start and presents it with each lease; testor pins the first key of
  each agent user and refuses another (`Testor.Auth.CLI.forget_agent_key` resets it). Each run
  an agent sends carries its own in-toto attestation (DSSE), which testor keeps only when its
  signature holds and its digests match the files received exactly. `agentAttested` on runs,
  `GET /api/v1/runs/:id/attestation?by=agent`, `GET /api/v1/agents`; verifiable with OpenSSL.
  Give each agent a user of its own.

## 0.6.0 - 2026-11-25

### Added

- **Agents in containers and Kubernetes**: the agent image `ghcr.io/izaccavalheiro/testor-agent`
  (`runner/Dockerfile`: PowerShell 7, git, unprivileged, read-only root), published with
  provenance; the Helm chart's `agents` (a Deployment of agent pods, their `agent.json`, and an
  optional KEDA `ScaledObject` scaling them on queued jobs); `testor_jobs{status}` in
  `/metrics`. A project in `agent.json` may name a `repository`, cloned for its first job.
  `scripts/container-e2e.sh` runs testor and an agent container through a job, in CI.

### Added

- **Vitest 5**: spec results from Vitest's verbose reporter (` ✓ tests/a.test.ts > adds 3ms`),
  counted per file. Vitest 5's default reporter prints only failed files when it is not on a
  terminal, as under testor: run it with `--reporter=verbose` to see every file. A file's own
  line keeps its totals, so its tests are never counted twice.

### Changed

- The example project uses Vitest 5 with `--reporter=verbose`; its audit is clean (the
  advisories in tinypool and Vitest 3 are gone).

## 0.5.0 - 2026-11-25

### Added

- **Agents on other machines** (the agent protocol's second step): with `"upload": true`, an
  agent keeps a home of its own and sends each run to testor while it runs (its record, its log
  in chunks at offsets, then screenshots, artifacts and the final record), then deletes its
  copy. testor writes them into its home, so remote runs are live, parsed, signed and sent to
  webhooks like local ones. Agents only connect out. A remote run's job lease watches it (an
  agent that stops answering aborts its run), and cancelling reaches the agent at its next
  heartbeat. `PUT /api/v1/agent/jobs/:id/run`, `POST .../log?offset=`, `PUT .../files/...`;
  runs record `remote`.

## 0.4.0 - 2026-11-25

### Added

- **Jobs and agents** (opt-in, the first step of the agent protocol): `POST /api/v1/jobs`
  (scope `execute`) queues a run of a project's task; `runner/agent.ps1` takes jobs by lease,
  runs them through `run.ps1` with the commands of its own `agent.json` (a job never carries a
  command), sends heartbeats and reports the result. Leases, labels, a git ref to check out,
  one job per project at a time, retries when an agent disappears, cancelling. Off until
  `execution.enabled`, and only with authentication. Runs record their `job`. A new `agent`
  role; `admin` gains the `execute` scope. See docs/jobs.md.

## 0.3.1 - 2026-11-25

### Fixed

- `run.ps1` printed `testor: cancel watcher: The pipeline has been stopped.` on stderr at the end
  of every run: stopping its cancel watcher is not an error. The terminal is unchanged again; the
  smoke test now checks that a run's stderr holds nothing of testor's own.

## 0.3.0 - 2026-11-25

### Breaking

- **While authentication is off, only private addresses are answered**: loopback, RFC 1918,
  link-local, Tailscale's 100.64.0.0/10 and IPv6 unique-local, so a runner on a public address
  is no longer open to the internet. Health checks stay public. `TESTOR_ANONYMOUS=any` restores
  the previous behaviour; adding a user (`task testor:user`) is better.
- **Requests for an unknown host name are refused** (`421`): an IP address, `localhost` and
  the machine's own name are answered; any other name (a reverse proxy's public name, a
  Tailscale MagicDNS full name) must be listed in `TESTOR_ALLOWED_HOSTS`.

### Security

- DNS rebinding: the `Host` allow-list above. The `Origin` check alone did not stop it: after
  rebinding, a page's origin and the request's host are the attacker's name.
- Symbolic links and junctions are never followed: not by the file routes (a run could link
  its artifact folder to `jwt.key`), the directory walks (a link loop made them endless), run
  records and logs, nor by `run.ps1` when it copies screenshots and artifacts.
- Cancelling a run checks the process its record names first: never testor itself or a
  process above it, nor a process that started after the run (a reused pid); the run is then
  cancelled without killing anything, with a warning. A record whose pid was not a number
  crashed the store.
- Limits: at most 256 event streams, 16 per user or address (`503`); a log read is 8 MB at
  most (was 64 MB); password hashes run at most twice the schedulers at once (`503`); a user
  is refused after 30 failed passwords in 15 minutes from any addresses, while credentials
  already verified keep working.

### Added

- `TESTOR_TRUSTED_PROXIES`: reverse proxies whose `X-Forwarded-For` names the client, for rate
  limiting, the audit log and the anonymous-access check.
- `TESTOR_ALLOWED_HOSTS`, `TESTOR_ANONYMOUS`, and `TESTOR_SECRETS_DIR` (where `auth.json` and
  `jwt.key` live).
- `install.ps1 -Bind -AllowedHosts -TrustedProxies -Anonymous -SecretsDir` (and `BIND`,
  `ALLOWED_HOSTS`, ... on `task testor:deploy`): the service's environment, saved in
  `<home>/service.json` and kept by later deploys. The Linux unit adds `NoNewPrivileges` and
  `UMask=0077`.

- **Install without Elixir**: `install.ps1 -FromRelease <version|latest>` installs a prebuilt
  release after checking it against the release's `SHA256SUMS` and, with `gh`, its provenance
  attestation (`-RequireAttestation` to insist).
- **Container image** (`orchestrator/Dockerfile`, published as `ghcr.io/izaccavalheiro/testor`
  for linux/amd64 and linux/arm64 with provenance): unprivileged, read-only root, logs to
  stdout (`TESTOR_LOG=stdout`), `TESTOR_ANONYMOUS=loopback` until a user exists; a Compose
  example in `examples/compose`. `bin/testor eval 'Testor.Probe.check()'` is a health probe
  for images without an HTTP client.
- Releases carry `run.ps1`, `install.ps1` and `setup.ps1` (in `SHA256SUMS` and the provenance
  attestation) and an SPDX SBOM with its own attestation; the quick start downloads
  `setup.ps1` from a release instead of the `main` branch.
- An OpenSSF Scorecard workflow, and Dependabot for the image's base images.

- **Signed run attestations**: when a run is finalized, testor signs its record and the
  SHA-256 of its log, screenshots and artifacts (in-toto Statement v1 in a DSSE envelope,
  Ed25519, `signing.key` in the secrets folder). `GET /api/v1/runs/:id/attestation`,
  `GET /api/v1/attestation/key`; verifiable offline with OpenSSL (docs/attestation.md). Runs
  have `attested`.
- **Cooperative cancel**: cancelling writes `cancel/<id>` and `run.ps1` ends its own process
  tree, so the service never kills processes of another account; testor kills the tree itself
  only when the process is still there after 5 s (`run.ps1` from before 0.3).
- **Tests in a separate account**: documented (docs/security.md) and checked in CI in a
  container (`scripts/two-accounts`): the test account cannot read the secrets, change
  `run.ps1` or replace the testor home, and its runs are followed, signed, cancelled and
  deleted. `remote.yml` accepts absolute `WORKSPACES` and `HOME_DIR`.
- **Who started a run**: `run.ps1` records `actor` (the account and SSH client address the
  runner sees, and `TESTOR_ACTOR`, which `remote.yml` sets to `<user>@<workstation>` or `ACTOR`);
  in the API and on the run page.

- **Prometheus metrics** at `GET /metrics` (scope `read`): runs by status, the latest result,
  end and duration of every task, event streams, disk, stored bytes, CPU and memory.
- **Webhooks**: `run.finished` POSTed to the endpoints in `webhooks.json` (secrets folder),
  signed with HMAC-SHA256 over the timestamp and body, retried after 1, 10 and 60 s, HTTPS
  checked against the system's roots.
- **Tamper-evident audit trail**: `audit.jsonl`, an entry per state-changing request and failed
  sign-in, chained by SHA-256 and signed with the attestation key; `GET /api/v1/audit` (scope
  `maintain`) verifies it.
- **Built-in TLS**: `TESTOR_TLS_CERT` and `TESTOR_TLS_KEY` (installer `-TlsCert -TlsKey`,
  deploy `TLS_CERT TLS_KEY`) serve HTTPS only, with strong ciphers and HSTS.
- **Secrets masked in stored logs**: `run.ps1` writes `***` for the values of secret-looking
  environment variables and those named in `TESTOR_MASK`; the terminal is unchanged.
- **MCP output fenced as untrusted**: `get_run_log` wraps run output in
  `<untrusted-output>` with any fence inside defused, and the server's instructions tell agents
  to treat run data as data (prompt injection).

- **Flaky specs**: finished runs keep each spec file's outcome and `remote.yml` records the
  commit, branch and whether the tree had changes (`source`); `GET /api/v1/projects/:project/flaky`
  and the MCP tool `find_flaky_specs` list spec files that passed and failed on one clean commit.
- **Helm chart** (`deploy/helm/testor`): one replica on a persistent volume, hardened pod,
  NetworkPolicy, optional ingress, built-in TLS, admin user from a Secret, ServiceMonitor;
  linted and validated against Kubernetes' schemas in CI.
- Designs for the agent protocol, storage and queue ports, and identity (`docs/design`).

### Fixed

- `task testor:test` clears the runner's ExUnit `tmp` folder: a junction a failed test left
  there failed every later run.

## 0.2.0 - 2026-11-24

### Added

- **Versioned API** (`/api/v1`): runs filtered and paged, a run's log searched with context,
  projects, sessions, stats, device, screenshots, artifacts, maintenance, cancel and delete;
  described by `GET /api/v1/openapi.json` (OpenAPI 3.1). The dashboard's routes are unchanged.
- **MCP server** (`POST /mcp`, Streamable HTTP, stateless): tools `get_status`, `list_runs`,
  `get_run`, `get_run_log`, `wait_for_run`, `list_projects`, `get_device`, `cancel_run`,
  `delete_run`, filtered by the caller's scopes.
- **Authentication**, off until `auth.json` lists a user: HTTP Basic and HS256 JWT bearer
  tokens (`POST /api/v1/auth/token`, client credentials), roles `viewer`/`operator`/`admin`
  granting the scopes `read`/`operate`/`maintain`, PBKDF2-SHA256 passwords, revocation and key
  rotation, rate limiting of failed attempts, signed expiring links for screenshots and
  artifacts, an audit log of state-changing requests. Managed with `task testor:user` and
  `task testor:token` (or `Testor.Auth.CLI` through the release). `TESTOR_BIND` sets the
  listening address.
- **Artifacts**: `ARTIFACTS` in a task (`remote.yml`; `run.ps1 -Artifacts`) keeps the files and
  folders a run writes (coverage, HTML reports, Markdown, JUnit XML, ...) with the run, up to
  `artifacts.maxRunMB` per run; Playwright's videos and `$env:TESTOR_ARTIFACT_DIR` are kept too.
  Run pages list them (reports as one entry, videos with a player), an Artifacts page lists
  every run's, and the janitor limits them by age and size (`artifacts.*`). They are served
  sandboxed (`Content-Security-Policy: sandbox`), with byte ranges.
- **Maintenance**: a Maintenance page and `/api/maintenance` measure what testing leaves on the
  runner (idle project snapshots, old temporary files, the npm, pip, Go and Cargo caches, old
  Playwright browsers) and delete the targets chosen and confirmed, when `maintenance.enabled`
  is set in `config.json` and nothing runs.
- **Documentation site** (`website/`, Docusaurus): concepts, guides for every feature, real
  deployment scenarios, caveats, configuration and operations, the reference pages from
  `docs/`, the roadmap; published to GitHub Pages from `main`.
  Production builds of the site load the Monoid analytics tracker; its origin is the only
  one the site's Content Security Policy allows besides its own.
- **Semantic versioning** ([VERSIONING.md](VERSIONING.md)): the public surfaces a version covers,
  Conventional Commits checked on pull requests, `scripts/release.mjs` (`next`, `bump`, `check`,
  `notes`, `lint-commits`), and a release workflow that builds and attests per-OS archives and
  publishes the GitHub release from a `v*` tag.
- Project files: `CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md`, `ROADMAP.md`, issue and
  pull request templates.
- Tests: integration tests that run the whole server, 100% line coverage enforced (platform
  adapters excepted), a smoke test that covers the API, MCP, cancelling a process tree and
  authentication; `task testor:ci`, `task testor:smoke` and `task testor:format` run them on
  the runner.

### Changed

- State-changing requests are also accepted with a JSON body or a Bearer token instead of
  `X-Testor: 1`, and refused from another `Origin`.
- `GET /api/health` reports versions and paths only to callers with the `read` scope.
- The janitor leaves a run's empty screenshot or artifact folder alone for an hour, so a run
  the store has not seen yet keeps it.

### Fixed

- The store forgets a run whose record disappears even when a scan failed halfway, and does
  not write back the record of a run that was deleted while its tracker settled it.
- Vitest spec lines with a project label (`|unit| tests/a.test.ts`) are parsed.
- `install.ps1` exits 0 when it succeeds.

## 0.1.0

The first release. Runners can be Windows, Linux or macOS machines, and the workstation any of
them: commands run in PowerShell 7 everywhere and reach the runner base64-encoded.

### Added

- **Orchestrator** (Elixir/OTP, Bandit + Plug): follows the runs `run.ps1` records, parses spec
  results from their output (Vitest, Playwright, pytest, go test, cargo test), and streams runs,
  logs and progress to the dashboard over server-sent events. Cancels runs (process tree),
  settles aborted ones, flags overlapping runs of one project, cleans up old runs and
  screenshots.
- **Dashboard**: running runs with live progress and log tails, history with filters, a board of
  the latest result per project and task, run pages with streaming output, spec files and
  screenshots, a screenshots gallery, and device stats (OS, CPU per core, memory, GPU, storage,
  network, battery, top processes, per-run CPU and memory).
- **Runner**: `run.ps1` (records a run, output and exit code unchanged), `install.ps1` (release,
  installed as a scheduled task on Windows, a systemd user service on Linux, a launchd agent on
  macOS), `setup.ps1` (prepares or checks a machine).
- **Taskfiles**: `testor.yml` (manage testor from the workstation), `remote.yml` (run a
  project's checks on the runner).
