# Noko package decisions

The first executable should compose two independent packages. The CLI
package borrows argv and caller-owned option storage. It resolves a target
without opening files, contacting providers or printing input. The adapter
checks authority and invokes the chosen Miko driver. It owns worker outcome
mapping and cleanup. A parser error or help request must cause zero dispatches.
Copy borrowed inputs before work outlives argv.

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

`odin/connectors/notion` is `noko notion`: reading Notion pages, blocks, files,
databases and comments over `transport`, with an integration token in the
`auth` store. It never writes to Notion. The host opens the store and the client
(`docs/migration/noko-notion-read.md`, `mise run verify:notion-read`).

`odin/connectors/notion` is `noko notion`: reading and writing Notion pages,
blocks, files, databases and comments over `transport`, with an integration
token in the `auth` store. A stored token writes only after the user allowed it
at sign-in (`--allow-write`), and local files are read only below folders the
user names. The host opens the store and the client
(`docs/migration/noko-notion-read.md`, `docs/migration/noko-notion-write.md`,
`mise run verify:notion-read`, `mise run verify:notion-write`).

`odin/connectors/apple` is `noko apple`: Calendar, Reminders, Notes and Mail on
this Mac, read only, through `osascript` behind an injected interface. It uses
`connectors/registry` only and gets the text decoder from its host
(`docs/migration/noko-apple-read.md`, `mise run verify:apple-read`).

`odin/connectors/apple` is `noko apple`: Calendar, Reminders, Notes, Mail,
notifications and Clock alarms on this Mac, read and changed through `osascript`
behind an injected interface. It uses `connectors/registry` only and gets the
text decoder from its host (`docs/migration/noko-apple-read.md`,
`mise run verify:apple-read`; changes: `docs/migration/noko-apple-write.md`,
`mise run verify:apple-write`).

`odin/sandbox` confines one command with macOS Seatbelt. It imports only `core:`
and never falls back to an unconfined start; callers pass HOME, the app root and
all grants. `odin/sandbox/cli` is `noko sandbox run`
(`docs/migration/noko-sandbox.md`, `mise run verify:sandbox-run`).

`odin/connectors/s3` is `noko storage s3`: the objects of one bucket on an S3
service, with a saved account that fixes the endpoint, bucket, key prefix and
rights. It uses `transport`, `auth`, `secret` and Soko's pure `sigv4` and `s3xml`
packages, not Soko's `s3` client. The local `storage` verbs and packages are
unchanged (`docs/migration/noko-s3-live.md`, `mise run verify:s3-live`).

`odin/connectors/github` downloads one public repository snapshot over that
transport, with no credential. `pkgregistry` holds the address grammar,
`pkgarchive` reads the `git archive` ZIP file, and `pkgstore/local` takes the
download as an injected service, so it links no TLS
(`docs/migration/noko-package-github.md`, `mise run verify:package-github`).

`odin/renameexcl` is the one descriptor-relative rename that never replaces its
destination. `pkgstore/local` and `pluginexec/local` use it and keep their own
recovery rules; it imports nothing from the repository. Other hosts still carry
their own binding. It is a Gekko gap.

## Agent guides

`odin/guides` holds the texts of `noko help`, one guide per top-level command of
`cmd/noko`, the request decision and the rendering. It imports nothing, so the
operator registry and its consumers do not carry the texts. A new top-level
command adds a guide file, a table row and its words in
`tests/help_guides/check.py`. Run `mise run verify:help-guides`.

## Release packaging

`odin/packaging` is the pure description of a release: unit catalog, version,
Mach-O check, archive bytes and Homebrew formula text. `odin/cmd/noko-release`
is the maintainer tool that reads and publishes the files and runs the version
command; `noko` imports neither. `mise run release:cli` builds a release into
`.raven/dist` and `mise run verify:cli-package` checks it with a fake brew
(`docs/migration/noko-cli-package.md`).

## Run traces

`odin/telemetry` judges the trace variables, records bounded spans and encodes
OTLP/HTTP JSON; it does no IO. `telemetry/export` sends them to the one address
the user typed through `connectors/transport`. `runhost` maps each committed
record to a span (`trace.odin`) and sends once after the result was printed.
See `docs/migration/noko-otlp-traces.md`; `mise run verify:otlp-traces` is the
gate.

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

```
odin/cmd/noko-app/          composition only: HOME, logs folder, exit status
  screens.odin              the registration list, one line per screen
odin/appscreens/<name>/     one package per screen: its data type, its reader, its drawing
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
* Draw what is visible, with `appshell.list_range`. A build costs time in
  proportion to the visible rows, never to the length of the data.
* Labels lie above every rectangle: never place a panel over text.
* The desktop calls that show something are bound only in
  `odin/appshell/desk_darwin.odin`. Checks use their own `appshell.Desk`.

`odin/stepgrant` is the one permission value of a run with steps: the canonical
order of every step authority, the function that seals it and the rule that
compares it. It imports only `core:`. `odin/workflowcall` holds call graphs and
frozen callees and imports only `core:`; the host gives it the seal
(`docs/migration/noko-step-union.md`, `mise run verify:step-combinations`).
