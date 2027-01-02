# Noko package decisions

`odin/cmd/noko` composes the standalone CLI, workflow hosts and connector
handlers. It routes embedded guides before choosing a handler that can do work.
The pure CLI parser borrows argv and caller-owned option storage. It resolves
a target without opening files, contacting providers or printing input. The
agent adapter checks authority, invokes the chosen Miko driver and owns worker
outcome mapping and cleanup. A parser error or help request must cause zero
dispatches. Copy borrowed inputs before work outlives argv.

Keep provider protocols in the pinned Miko submodule. Keep the shared
agent contract independent of provider packages. Add service packages
by capability and authority when porting the Rust binaries. Avoid a package
per binary if several commands exercise one API and lifetime.

Run `mise run verify:packages` for Miko and CLI isolation and to verify the
adapter imports Miko without importing the parser. Exercise dispatch with
offline fixtures.

## Miko integration at 889a3f2

The adapter's round 3 review used Miko `421561a`. Its `agent` package
is unchanged at `889a3f2`. The shared process package now handles launch,
shutdown and reaping. The wire package provides bounded JSON processing
and memory wiping. The Claude driver still latches cancellation on a
refused event. A local allocation failure in Miko's core still takes
precedence over that latch under D4a when no earlier cause exists.

The new Miko pin also supplies a Codex driver. Neither driver belongs
in the shared agent contract. Noko still exposes the concrete Claude
launcher and accepts injected Miko drivers. Updating the pin does not
select a new provider.

## Workflow inspection and local GraphQL

`odin/flowgraph` reads and validates one workflow snapshot. The CLI routes
`noko workflow serve [--once] FILE` to `odin/flowapi`. It exposes read-only
topology on loopback using the pinned `vendor/odin-graphql` transport and
engine. A launcher supplies a fresh secret via standard input. See
`noko workflow serve --help` for the protocol. The server does not execute
workflows or start Miko agents.

Run `mise run test:flowapi` to verify Lean contracts, replay Quint traces
with the Rust evaluator, and exercise the CLI with local clients. The
loopback checks need a local listener and use synthetic inputs.

## Connector base

Service connectors share four packages under `odin/connectors`. `secret` holds a
value that does not print. `transport` is the only HTTPS client for connectors
and reuses the pinned client's TLS and HTTP. `auth` is the private credential
store. `registry` lists one `family_<name>.odin` per family without linking TLS.
`transport` and `auth` do not import each other; a family package joins them.
`connectors/catalog` stays the closed table of local document handlers. See
`docs/migration/noko-connector-guide.md`; `mise run verify:connector-base`
checks these boundaries.

`connectors/google` is the Google sign-in behind `noko google auth`: the
authorization code flow with PKCE and a loopback callback, refresh, revoke and
`google.lease` for connectors. It uses `auth`, `transport` and `secret`; the
host opens the store and the client. `mise run verify:google-auth` checks it
(`docs/migration/noko-google-auth.md`).

`connectors/googledocs` is `noko gdocs`: the 26 read and 30 write commands for
Docs, Sheets and Drive with the sign-in of `connectors/google`. A change needs
the writer access of its product. The host opens the store and the two clients.
`mise run verify:gdocs-read` and `verify:gdocs-write` check it
(`docs/migration/noko-gdocs-read.md`, `noko-gdocs-write.md`).

`odin/connectors/web` is `noko web`: public pages and feeds as readable,
untrusted text over that transport, with no credential
(`docs/migration/noko-web-fetch.md`, `mise run verify:web-fetch`).

`odin/connectors/calendar` is `noko calendar`: Google Calendar reads and changes
with the account of `connectors/google`. It owns argument checks, the change
protocol (`change.qnt`) and its own strict JSON; the host owns HOME, the store
and the clients. `mise run verify:calendar` is its gate
(`docs/migration/noko-calendar.md`).

`odin/connectors/notion` owns reads and writes for `noko notion`. Reads cover
pages, blocks, files, databases and comments. The host opens the transport
client and credential store. Login with `--allow-write` records write consent
for the integration token, and the client checks that permission before writing.
Local file reads for uploads stay within user-named folders
(`docs/migration/noko-notion-read.md`, `docs/migration/noko-notion-write.md`,
`mise run verify:notion-read`, `mise run verify:notion-write`).

`odin/connectors/apple` owns local automation for `noko apple` behind an
injected interface. Calendar, Reminders, Notes, Mail and Clock alarms have read
operations and specific changes. Notes supports create and delete, Mail supports
flag changes, and notifications support posting. `odin/cmd/noko/apple.odin`
supplies `osascript` and the text decoder
(`docs/migration/noko-apple-read.md`, `docs/migration/noko-apple-write.md`,
`mise run verify:apple-read`, `mise run verify:apple-write`).

`odin/sandbox` uses the Odin standard library and `base:intrinsics`. It takes
the caller's HOME, app root and grants, and uses `/usr/bin/sandbox-exec` to
confine one command under macOS Seatbelt. If it cannot apply that policy, it
refuses to start the command. `odin/sandbox/cli` owns `noko sandbox run`. The
Darwin entry point uses `approot` and calls `sandbox.run`. Other platforms
parse arguments and handle help but refuse execution. `odin/containercli`
owns `noko sandbox container`
(`docs/migration/noko-sandbox.md`, `mise run verify:sandbox-run`).

`odin/connectors/s3` owns `noko storage s3`. The saved account determines the
endpoint, region, bucket, key prefix, rights and object size limit. The host
opens the credential store and configures the shared connector transport for
the saved host. Soko's `sigv4` signs requests, its `s3xml` parses responses, and
`connectors/transport` performs network I/O. The `cmd/noko` dispatcher matches
`storage s3` before handing other `storage` arguments to `storagecli`
(`docs/migration/noko-s3-live.md`, `mise run verify:s3-live`).

`cmd/noko` distinguishes package store verbs from local `pkgcli` verbs.
`pkgregistry` parses GitHub repository and tree URLs. The Darwin package
store host injects an archive download implemented by `connectors/github`,
which uses anonymous transport restricted to `github.com` and
`codeload.github.com`. `pkgstore/local` consumes the download's publication
status for staging and recovery, and uses `pkgarchive` to read and extract
the ZIP archive
(`docs/migration/noko-package-github.md`, `mise run verify:package-github`).

`odin/renameexcl` is the one descriptor-relative rename that never replaces its
destination. `pkgstore/local` and `pluginexec/local` use it and keep their own
recovery rules; it imports nothing from the repository. Other hosts still carry
their own binding. It is a Gekko gap.

## Agent guides

`odin/guides` embeds the guide index and texts and handles request selection
and rendering for `noko help [COMMAND]`, `noko --skill` and
`noko COMMAND --skill`. It imports the typed Google Service spec for
connector guide selection. `cmd/noko/help_main.odin`
writes the rendered result. A new top-level command adds a guide file, a table
row and its words in `tests/help_guides/check.py`. Run
`mise run verify:help-guides`.

For workflow command steps on macOS, `runhost` calls `odin/commandrun`.
`commandrun` uses Miko's `process` package to launch and manage the guard,
which enters through a private verb in `cmd/noko`. Standalone Seatbelt
execution has its own `sandbox run` route. Run
`mise run verify:command-steps`.

## Release packaging

`odin/packaging` is the pure description of a release: unit catalog, version,
Mach-O check, archive bytes and Homebrew formula text. `odin/cmd/noko-release`
is the maintainer tool that reads and publishes the files and runs the version
command; `noko` imports neither. `mise run release:cli` builds a release into
`.raven/dist` and `mise run verify:cli-package` checks it with a fake brew
(`docs/migration/noko-cli-package.md`).

## Darwin desktop delivery

`odin/desktopdelivery` owns the portable bundle and transaction contract.
The Darwin `deliverylocal` package in `odin/desktopdelivery/local` owns
descriptor custody, metadata and the private receipt. Import it as `local`
in consumers. The Darwin launcher binds an independently pinned run owner
as the metadata store. That owner outlives its workspace binding. Staging
seals observations there before publishing the app generation, and the
installer checks the same evidence after opening the staged app. The v3
installer receipt keeps separate observations for objects the installer
creates and moves. [Darwin installer integration](docs/migration/desktopdelivery-install.md)

## Run traces

`odin/telemetry` reads configuration values supplied by the host, records
bounded spans and encodes OTLP/HTTP JSON in memory. `OTEL_SDK_DISABLED=true`
disables tracing. `NOKO_OTEL_ENDPOINT`, when set, takes precedence over
`OTEL_EXPORTER_OTLP_ENDPOINT`. An explicitly empty `NOKO_OTEL_ENDPOINT` disables
export. `telemetry/export` trims the base path's trailing slashes and appends
`/v1/traces`. It uses `connectors/transport`'s endpoint mode. Plain HTTP
requires loopback, and the exporter maps HTTP `localhost` to `127.0.0.1`.

`runhost` enables tracing for run, resume and continue, and maps selected
committed events to step starts and ends. It renders the report and then
attempts one best-effort flush, which may send multiple batches with one
attempt per batch. Export preserves the report's exit code.
See `docs/migration/noko-otlp-traces.md` and `mise run verify:otlp-traces`.

## Noko app

`noko-app` is the macOS menu bar app: a status item and a window over the runs of
the default run store (`docs/migration/noko-app-shell.md`,
`mise run verify:app-shell`). The Topics screen shows the topics, their board
tasks and agent tasks, with cancel, pause and resume
(`odin/appscreens/topics`, `docs/migration/noko-app-topics.md`,
`mise run verify:app-topics`).

The Instances and Settings screens (`odin/appscreens/instances` and
`odin/appscreens/settings`, with `appscreens/fence` for stamped click keys,
`appscreens/profiles` for the profile catalog and the worker route client in
`odin/webhost`) manage named instances, profiles and the workers of a running
`noko serve` (`docs/migration/noko-app-instances.md`,
`mise run verify:app-instances`).

The sidebar registers Runs, Timeline, Operations, Instances, Settings,
Workflows and Topics in that order. `cmd/noko-app` gathers screen sources into the
`appmodel` hub, gives the hub and native desk to `appshell`, and starts the hub
service through the `appservice` supervisor. On exit it stops the hub, then
joins the service before freeing the shell, hub and HOME storage. If it
cannot confirm the join, it retains the worker data and returns failure.

```
odin/cmd/noko-app/          startup, service lifecycle and exit status
  screens.odin              the registration list, one line per screen
odin/appscreens/<name>/     one package per screen: its data type, its reader, its drawing
odin/appscreens/runs/       Runs: browse and select runs (docs/migration/noko-app-runs.md, `mise run verify:app-runs`)
odin/appscreens/flows/      Workflows: browse workflows, install packages (docs/migration/noko-app-workflows.md, `mise run verify:app-workflows`)
odin/appscreens/flows/canvas/  pure canvas geometry: layout, edges, viewport
odin/appshell/              window, status item, sidebar, input, frame builder
odin/appshell/decide/       pure decisions: rows, confirmation, resident turn
odin/appmodel/              the shared read-only model and the worker that feeds it
odin/appservice/            the supervisor
odin/appscreens/timeline/   screen: the steps, events and output of one run, read without its owner lock
odin/appscreens/timeline/decide/  pure decisions: the time bar and the follow rule
odin/appscreens/timeline/trace/   journal records folded into attempts, no IO
odin/appscreens/operations/ screen: run counts, runs that need attention, the service log
```

Rules for every screen:

* A screen package exports `SCREEN`, an `appshell.Screen`, and is registered by
  one line in `odin/cmd/noko-app/screens.odin` with its import.
* All IO is in the screen's `Source`, which runs on the worker thread. `build`,
  `event` and `menu` run on the main thread and must not open a file, wait or
  start a process.
* Snapshots are immutable. Any screen may read another screen's data with
  `appshell.view_data`.
* Use `appshell.list_range` to draw the visible rows. Drawing cost must scale
  with the number of visible rows.
* Labels lie above every rectangle: never place a panel over text.
* The desktop calls that show something are bound only in
  `odin/appshell/desk_darwin.odin`. Checks use their own `appshell.Desk`.

`odin/stepgrant` is the one permission value of a run with steps: the canonical
order of every step authority, the function that seals it and the rule that
compares it. It imports only `core:`. `odin/workflowcall` holds call graphs and
frozen callees and imports only `core:`; the host gives it the seal
(`docs/migration/noko-step-union.md`, `mise run verify:step-combinations`).
