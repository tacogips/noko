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

`odin/connectors/web` is `noko web`: public pages and feeds as readable,
untrusted text over that transport, with no credential
(`docs/migration/noko-web-fetch.md`, `mise run verify:web-fetch`).

## Noko app

`noko-app` is the macOS menu bar app: a status item and a window over the runs of
the default run store (`docs/migration/noko-app-shell.md`,
`mise run verify:app-shell`).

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
odin/appshell/              window, status item, sidebar, input, frame builder
odin/appshell/decide/       pure decisions: rows, confirmation, resident turn
odin/appmodel/              the shared read-only model and the worker that feeds it
odin/appservice/            the supervisor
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
