# Connector shipping source inventory

Baseline `e4fba797161da1f08ec9aae6e3ad403a5c0a5e35`. The reported
`cbscan97` refusal is real. Calendar sorts first. Removing that occurrence
alone exposes Document OCR. This inventory preserves the source baseline
and the boundary review of `6f39ea51ca2c7943b0396f2a66cf4fb57449cfbb`.
It records no execution verdict.

## Decision for this candidate

The review found two independently valid changes. Implement **Slice 1**
(registry consolidation with its lock review and paired tests) first, then
**Slice 2** (transport upgrade socket ownership with its paired tests).
The first addresses the third loop of `source_rules()`, the second its
second loop. Neither changes the first loop or any of its 21 findings.
Both slices leave the Calendar refusal, plugin catalog and Matrix conflicts
open. Full shipping isolation still needs design and independent review.

Keep each comparison against its own parent. For later `itc98` integration
retain the original evidence and compare the combined tree against the
actual integration parent. Account for intervening changes separately,
including overlapping paths, test selections and snapshot bytes. Do not
reapply a lock delta or transfer a verdict to a different revision.

## What must hold

[Connector base](noko-connector-base.md) §9 and the original gate in
`d9da21ba6` agree. The later edits to `tests/connector_base/check.py`
did not withdraw the source obligations. In particular, the switch to a
real Gmail reader did not grant other commands fixture authority. See also
[Google auth](noko-google-auth.md), [Gmail read](noko-gmail-read.md)
and the comment on `transport.Test_Grant`.

* `proofs` calls `source_rules()` before the table comparison. The first
  loop reads sorted recursive *.odin under odin/cmd and odin/connectors,
  excluding the transport subtree and names ending in `_test.odin`.
  Only in connectors/gmail/run_darwin.odin does it excise the first
  brace-counted `when FIXTURE {` block. The word match
  `\bTest_(Setup|Grant)\b` sees aliases' member names, comments, inactive
  branches, tagged sources and unrelated entry packages. Neither compiler
  selection nor an unreachable caller makes a match legal.
* Direct non-test-suffix transport and auth files retain every ban on
  environment, OS import, process, logging and printing patterns. Transport
  additionally admits only `cert_store.Store` and `tls_wrap(` among the
  matched TLS forms. Nested auth/replay is outside this direct glob.
* Every direct registry *.odin, **including tests**, must be registry.odin,
  registry_test.odin or full-match `family_[a-z0-9_]+\.odin`.
* A shipping caller cannot provide private roots, a grant, resolver, clock,
  sleep, dial or first-write hook through input, configuration or an indirect
  opener. Keep host and credential decisions in the real client on every
  hop. Keep existing endpoint mode separate. A failed fixture must never
  switch to a live route. Keep the raw source predicates and add coverage
  for actual selection and wiring. A list below is evidence of work to do,
  never a list to subtract from the scan.

## Complete first-loop findings — all 21 paths open and excluded from both slices

The Calendar parameter arrived in `fdb5309e7`, its journey in `c20b302df`.
Earlier introductions include chat `1e0cae0b4`, Wrike `345ec48d2`, Resend
`a1f3fd9a5`, OCR `64e14e29a`, Docs `2766e5210` and Sheets `95d3e1dc2`.
The shared social context came with `eb0d5fefd`, followed by Threads
`8e57727d7` and Meta `5bdc1f993`. The first diagnostic reflects path order.
For earlier structural remedies see the public workflow and Home Assistant
staging changes around `cafd8de38` and `a0c284ef0` and the external GitHub
opener in `a9e67a972`. None requires expanding Gmail's exception.

Paths relative to odin. S and G are source lines naming Test_Setup and
Test_Grant respectively, including the comment. There are 28 S and 7 G
across 21 failing files. The first twelve rows use prefix `cmd/noko/`
and suffix `_darwin.odin`. The rest use prefix `connectors/`.

| Source | S | G | Use |
|---|---|---|---|
| calendar_workflow | 252 | | calendar_dispatch_at, two clients, shipping nil |
| connector_documentocr | 209 | 210 | OCR_Client_Options, per-origin offline client |
| connector_resend | 59 | 60 | Resend_Fixture, API and download |
| connector_wrike | 90,171,185,192 | 172,187 | host parameter, setup, peer and opener |
| docs_workflow | 56,61 | 55 | peer and return type, OAuth and Docs |
| events_chat | 35 | | ees_chat_open, optional explicit setup before test fallback |
| events_checkpoint | 55 | | Ees_Relay_Options.test |
| events_relay | 34,263 | | test global and supervisor argument local |
| events_reply_fixture | 23 | | inert size_of for vet, already #+test |
| events_reply_worker | 28,234 | 27 | cuts peer and ees_reply_exchange |
| sheets_workflow | 148 | | sheets_workflow_dispatch, two clients, shipping nil |
| specialist_matrix | 232 | | ODIN_TEST global, settings.test assigned at 249 |
| eventchat/client.odin | 171 | | open final optional argument |
| metamarketing/host_darwin.odin | 24 | | Host.test to effects |
| metamarketing/provider_darwin.odin | 20 | | Provider.test to verification |
| resend/execution/host_darwin.odin | 28 | | Environment.routing, including anonymous download |
| soceffects/contract.odin | 70 | | Context.test_transport shared by social families |
| thread/provider_darwin.odin | 21 | | Provider_Context.test, separate from private effects |
| webhooky/supervise.odin | 32 | | supervisor_open, borrowed through close |
| wrike/client_darwin.odin | 19 | | Env.test used by session and OAuth |
| x/reader_probe/main.odin | 2,148 | 147 | comment and independent ordinary executable |

The five transport/transport.odin sites are 37,44,45,58,494. Preserve
Gmail's literal plain 127.0.0.1 grant and setup at 225–226 inside the block
starting at 224, plus the separate fixture switches and controls in
tests/gmail/check.py. No second block receives that treatment.

The skipped command sources (append `_darwin_test.odin`) are
calendar_workflow, connector_instagram_{features,private,upload},
drive_workflow, events_chat, events_inboxproof_relay,
events_inboxproof_relay_fixture, events_relay, gmail_draft_workflow,
sheets_workflow and specialist_classifier. Skipped connector test stems
with the same suffix are metamarketing/plan_recovery,
soceffects/{processing,processing_tls} and x/{execution_regression,execution_tls}.
Keep their test tags and real test modes. Outside both roots,
pluginexec/local/types.odin:18 and specialistmatrix/lanes_darwin.odin:32
are explicit driver seams. telemetry/export/export_test.odin:125 is a test.

**Overlapping guards.** tests/plugin_catalog/check.py:rules requires only
types.odin in pluginexec, no setup substring in nonsuffix command sources,
no transport assignment by plugin callers and the exact perform inventory.
Even moving everything to command tests would fail `verify:matrix`
(mise.toml:5836–37). It searches all of odin/cmd and odin/specialistmatrix,
including the twelve command tests, except the named lanes file, and
separately rejects `test[[:space:]]*=` in specialist_matrix_darwin.odin.
The guarded assignment at 249 fails independently. Keep both predicates.

## Slice 1 — registry only

`7c3e032e7` and `d9d503c14` added shared social contracts, discovery and
tests. `5da45be49` integrated assertions into the counted suite. The three
offending files describe shared registry behavior. None registers a new
family. Follow the registry header and SOCIAL-HANDOFF.md.

1. In odin/connectors/registry append the declaration bodies of
   social_contract.odin then social.odin to registry.odin, retaining comments,
   order, visibility, constants and signatures. Both are import-free.
   Append social_registry_test.odin's two private helpers to
   registry_test.odin. Keep one package header, the leading `#+test`,
   one core:testing import and add the existing `ga "../googleanalytics/spec"`
   import there only. Retire exactly the three old files. Compare moved
   declaration text independently. Leave all 27 family files untouched.
2. No exported API or layout change. Preserve `Family.social: ^Social_Metadata`,
   `social_families :: proc "contextless" () -> ([Social_Family]^Family, bool)`,
   `social_metadata_valid :: proc "contextless" (family: ^Family) -> bool`,
   `validate :: proc() -> Registry_Error`, `find :: proc(id: string) -> (^Family, bool)`
   and `all :: proc(out: []^Family) -> int`. Keep static immutable metadata,
   selector words and family pointers owned by their registrations. Readers
   borrow them for process lifetime. Preserve the 64-family overflow latch,
   validation before publication, stable order, empty failure, exact rights,
   bounds, effects, examples, help cap, aliases and collision refusals.
   No allocator, initializer, dependency or authority is added.
3. Preserve exactly `connector_registry.shipped_table_is_valid` calling
   `shipped_social_inventory_and_selectors(t)` and
   `connector_registry.bad_tables_grant_nothing` calling
   `social_registration_rejects_drift_and_selector_collisions(t)`.
   Both helpers remain `proc(t: ^testing.T)`. Keep all assertions including
   the eight counts 251/42/54/30/37/9/65/11 in enum order. Keep the two-test
   contracts in connector-base, package GitHub, Matrix and
   tests/native_completion/social/{shared.sh,matrix.json}. Check discovery,
   frozen inventory, external projections, service selectors and importers.

### Slice 1 lock review and paired tests

Pair the moved declarations with both counted tests in the same change.
Require the registry dependency and unit checks from `verify:matrix`,
the connector-base and package GitHub selections, and the named social
registry and consumer cases independently if an earlier gate stops execution.
Record the enclosing failure separately.

Follow [the graph review](cli-browser-graph-review.md) and
[browser launch gate](browser-launch-gate.md). The current lock already
reflects `0c03b0f60`. Do not apply its CLI removals twice. Freeze and
reconcile parent first. For **each** Darwin amd64 and arm64 graph in
tests/browser_account/launch.json expect these exact deltas:

| Build ID | Removed registry paths |
|---|---|
| odin/cmd/noko | social.odin, social_contract.odin |
| odin/webcli:test | both above and social_registry_test.odin |
| other five IDs | none |

Remove only those three obsolete odinEdges keys. registry.odin still has
no imports. registry_test.odin imports become
`["../googleanalytics/spec","core:testing"]`, with unchanged package, loads
and links. The spec already has a production route via family_googleanalytics.
No other field delta expected. Require sorted unique arrays, exact edge
union, all fourteen source comparisons, real compiler exports, loads,
libraries and pinned bytes. Preserve old-lock failure at the intended graph.
Separate any pre-existing discrepancy before attributing a delta. The
historical core-only description cannot be assumed of today's family spec
imports. Preserve every actual require/forbid, including registry's auth,
transport, gmail, vendor and cmd exclusions. Investigate any violation.

The move needs independent lock review and atomic integration of the exact
manifest delta and matching raw-byte MANIFEST_SHA256 literal in gate.py
under that process. No validator logic changes. If pin edits are unavailable,
the source move remains pending integration. Never refresh from observed
output. Require both launch gates, their controls and separate CLI test
exports. Reconcile services/export.py in tests/native_completion independently.
Its platform_file excludes test stems but follows Darwin nonsuffix files
even with #+test. Rebind reviewed source snapshot bytes, preserve toolchain,
driver and before/after pins. No graph, source or pin edits in this design.

## Slice 2 — independent transport finding

After the first loop, upgrade_darwin.odin:61 matches `tls.tcp`.
`d96f91bbf` introduced Webhooky upgrade shutdown. This is a local cast
of conn.user to ^http.Tls_Conn to wake the socket before close joins
workers. The other matches are the permitted transport.odin:46 roots
and dial_darwin.odin:200 wrapper. Source inspection found no other direct
transport/auth pattern violations.

Remove the representation dependency. Keep `dial :: proc(user: rawptr,
t: ^http.Target, l: http.Limits) -> (http.Conn, http.Error, http.Phase)`
as the callback and extract its body into a Darwin procedure with
package visibility (`@(private)` across both files)
`dial_with_socket :: proc(user: rawptr, t: ^http.Target, l: http.Limits,
out_socket: ^net.TCP_Socket) -> (http.Conn, http.Error, http.Phase)`.
The callback passes nil. Only upgrade_open supplies stable storage
`&s.socket` in Upgrade. Publish the borrowed connected sock at final
successful return only. Keep the TLS-only target check. Install s.conn
before any subsequent failure. Use the existing non-nil conn.close guard
for validity, never a numeric descriptor sentinel. In
`upgrade_close :: proc(s: ^Upgrade)` shut down the borrowed socket in
both directions before calling the owning close exactly once, then clear
the borrow with the connection. No second close or access after join.
Preserve handshake failure ownership, guard clock, admission synchronization,
wipe, cancellation, deadlines and all framing bounds. Check dial mutation
anchors and existing relay/Inboxproof peers, failed handshakes, failed
upgrade after dial, stalled close, cancellation, repeated close and reuse.

### Slice 2 paired tests and evidence

Pair the dial change with offline upgrade coverage through Webhooky,
relay and Inboxproof. Observe failed TLS handshake with no published
borrow, then a successful dial followed by rejected upgrade with one
owning close. Exercise a stalled peer and cancellation through shutdown
and join. Repeat close after descriptor reuse and require the replacement
connection to remain usable. Keep the ordinary callback path covered by
transport tests and the `CONNECTOR_MUTANT=address_unchecked` control.
Retain the full connector-base obligations in the ledger even when an
earlier refusal prevents the table comparison or replay.

Preserve the exact transport count of seven in the existing gate. The
baseline has seven test declarations in policy_test.odin plus one in
signed_copy_test.odin. Reconcile actual parent and candidate selection
independently before claiming a count verdict. Keep the signed URI wipe
assertion and every policy case. No filtering or count change is authorized.
Both Darwin files already import core:net. Expect no graph delta from this
slice and independently review the changed service snapshot bytes.

## Further design required outside the candidate

The first-loop rows divide into two private workflows, eight public
connector declarations, one X driver and ten other command files. Keep
all of them open. No Odin package under `odin/`, including command tests,
may depend on `tests/` for this work. Keep fixture members out of ordinary
`main` and never combine an executable main with test-only members
as a workaround. Do not hide setup construction behind a helper import, generate
a second API for tests or move a match to satisfy a text search.

**Public transport contract.** Keep `client_open :: proc(c: ^Client, o: Options,
allocator := context.allocator) -> Code` and `client_close :: proc(c: ^Client)`.
Options.test stays `^Test_Setup`. Test_Setup borrows grants `[]Test_Grant`,
roots `^cert_store.Store` and `ctx: rawptr`. Keep the five callback types
in transport.odin:44–53 exactly.

```odin
resolve: proc(ctx: rawptr, host: string, out: []Address) -> int
sleep: proc(ctx: rawptr, d: time.Duration)
wall: proc(ctx: rawptr) -> i64
dialed: proc(ctx: rawptr, a: Address, port: u16)
first_write_admitted: proc(ctx: rawptr)
```

Each grant has host string, address [4]u8, port u16
and plain bool. Preserve all validation and hook ordering. Clients are
initialized in place with thread-safe backing, never copied. The owner keeps
hosts, grants, callback data and roots stable until last call, cancellation,
guard and worker join and client_close. Close partial clients, destroy roots
once and release storage with its original allocator. No global routing,
untyped setup pointer, type alias, inferred-field workaround or new switch.

### Private workflows and command tests (F2)

Calendar and Sheets currently pass nil from shipping callers. Their
command tests own the setups passed to `calendar_dispatch_at` and
`sheets_workflow_dispatch`. Matrix scans even the tagged command tests.
An import back into the test tree would also break the assumption that
staging can copy Odin alone. Empty production peer types with test-only
members do not resolve either ownership or driver selection.

A separate review must establish how an external harness can exercise
these private dispatchers and the shared `gmail_draft_fixture_main`
adapter. The harness cannot import private procedures from the command.
Identify a callable production operation and the binding of its production
opener before moving any driver. Evaluate the typed opener below only
at that boundary. Keep the ordinary CLI unable to select a fixture.
Reconcile any change to test location or selection with the pinned
`tests/native_completion/productivity.sh` journeys
`main.calendar_loopback_workflow` and `main.sheets_saved_loopback_workflow`,
their environment, output markers and staged trees. An empty-input return
earns no credit. Until that review, retain both journeys and their stems.

Preserve admission, bind and run callbacks, grants, leases, claim and
receipt order. Open OAuth first and the API second with the existing
host lists and allocator, retaining short circuit, .Failed on either
open and deferred cleanup. Keep the two fixed loopback grants, ports
checked in 1–65535 before narrowing, both private roots and zero-answer
resolver. Preserve Calendar's non-loopback and fallback refusal (exit 46)
and after-receipt cut, and Sheets' first-write cut after claim (exit 42).
Keep callback data in place until all physical workers join. Publish only
on complete success and unwind partial initialization.

The other ten skipped command tests above and the separate Matrix setting
assignment remain open under the same command-wide predicate. Preserve
Drive, Gmail draft, Instagram, chat, relay and classifier test stems,
all cut controls and the nil production path. Require a reviewed driver
boundary for each before changing any of them.

### Public consumers (F3)

Exact declarations currently include
`eventchat.open :: proc(c: ^Client, desc: evs.Remote_Descriptor, binding: evs.Digest,
token: string, a: runtime.Allocator, test: ^transport.Test_Setup = nil) -> bool`
and `webhooky.supervisor_open :: proc(s: ^Supervisor, endpoint, uuid: string,
test: ^tr.Test_Setup, a: mem.Allocator) -> bool`. The eight connector
declaration rows above (excluding the probe) include these and six public
pointer fields. Ordinary external drivers use them. In particular Context
feeds soceffects/session, thread/private and youtube, Meta forwards both
host and provider inputs and clears hooks for reconciliation. X saved and
race drivers inspect and change the actual callbacks. Preserve these calls,
nil behavior and active checks. Simply putting the declarations under
ODIN_TEST breaks ordinary drivers and still fails the scan.

Literal retention of those declarations in the same files **conflicts**
with §9. Hold them for separate interface review. For consumers that can
adopt an explicit opener under a separately reviewed contract, follow
github/registry.odin's Registry_Client_Open exactly,
`proc(ctx: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code`.
The production entry binds a private hosts-only opener. The independent
driver owns the concrete peer, invokes the same operation with its opener,
and calls the real client_open with unchanged hosts and allocator plus its
setup. No caller-supplied host override or fallback on open failure.
The receiver owns and closes the client. Context lifetime extends through
close for persistent clients. This does not preserve literal field access.

Require a caller-by-caller compatibility decision before adopting this
interface. Neither a divergent private build tree nor a conditional public
declaration preserves the ordinary contract. Do not silently migrate
callers, duplicate business logic or use staged builds to prove that API.

### X reader probe (F1)

Defer `x/reader_probe/main.odin` together with the public
`soceffects.Context.test_transport` decision. The ordinary driver from
`cc6f6ce26` installs its setup in `host.effects`. Removing the field
breaks that assignment even if a helper owns the peer. Keep the current
pair intact pending review. A relocation would need a separate contract
for the entire offline driver and its tagged policy test outside shipping
sources, with shared access to `fixture_env` and `setup`. Leaving an
ordinary main under connectors to forward to a test package is excluded.

Preserve both `x-reader-units` (exactly one
`reader_probe.reader_probe_installs_and_binds_reader_policy`) and
`x-reader-probe` (ordinary build and peer script). Review entry paths,
`probe.py` pin, test identity and missing/duplicate controls together in
tests/native_completion/social/{x.sh,matrix.json,test_social.py}. Require
the fixed origin, real reader, bound policy and dial observations.

### Remaining command contracts and dedicated builds (F3)

Keep chat's explicit setup precedence and fallback, checkpoint and relay
options and supervisor lifetime tied to the eventchat and webhooky interface
review. Specialist Matrix needs both its global and assignment resolved
under the two unchanged predicates. The other six command files depend
on the following direct-build contracts. Reconcile them separately with
connector-base, plugin catalog and Matrix before changing any source.

* NOKO_DOCS_FIXTURE retains HOME, clock, claim and receipt cuts and separate
  OAuth/Docs peers. NOKO_WRIKE_OFFLINE retains all spec hosts, bounded CA
  read and time/cut handling. NOKO_RESEND_FIXTURE retains HOME, time,
  optional API/download grants and refusing resolver. DOCUMENT_OCR_OFFLINE_FIXTURE
  retains OAuth, storage and API selection and distinct CA/port checks.
  tests/native_completion/productivity.sh, social/services.sh and its
  matrix, and tests/flowproof/runtime.py build different define combinations
  against real cmd/noko. Preserve RUNHOST_DRIVER and each combination.
* [Reply split](cli-reply-split.md) explicitly requires the nonsuffix tagged
  reader's inert helper, ordinary worker's cuts-only peer and the exact
  exchange signature. That byte/location requirement conflicts with both
  source scans. Preserve all four ordinary/test × EES_REPLY_TEST_CUTS
  off/on selections. Ordinary cuts-on needs the sender. Only test plus
  cuts adds main.events_reply_process_fixture. Preserve explicit setup
  precedence, nil fallback, credential and ticket checks, unknown on setup
  failure, private CA, one api.fixture.test peer, six cuts and cleanup.
  tests/event_reply_worker/check.py takes prebuilt inputs. It supplies
  neither compilation nor test selection. No suffix-only fix.

For any future staged split, freeze the exact entry, flags, selected files,
parent bytes, unique replacement sites, fragment bytes, expected imports,
result bytes and expected consumers per recipe before implementation.
Reject extra, missing, duplicated, moved or stale sites and any change
outside that inventory. Verify the original tree independently. No staged
checkout as input to source_rules. Direct-build contracts including reply
and service fixtures stay open until independently reconciled. Never
introduce an exception for a path, tag, define, block or matching line.

## Acceptance ledger for the coordinator

1. Use complete pinned inputs. Compare parent and candidate separately.
   Preserve the actual cbscan97 diagnostic. Require independent registry
   filename and moved-body evidence even while Calendar masks later checks.
   Keep the original proofs invocation red until all obligations hold.
   On a clean candidate introduce each forbidden name separately, including
   a comment, inactive branch, nonsuffix tagged file and outside Gmail's
   block. Require the original diagnosis. Also require refusal of unexpected
   registry ordinary and test names, TLS member access, environment, spawn
   and output samples. Check Matrix and plugin predicates independently.
2. Preserve existing staged consumers. Public workflow and Home Assistant
   inject signatures and peers in private copies. GitHub driver_rules
   requires client_open and rejects connector_github.open. Catalog parity
   gmail_collection and productivity Gmail action patch exact host opens.
   Productivity consumer/stage.py copies Odin, patches client_open and main
   once and installs fixture_darwin.odin.txt. Google service patches its
   two perform sites. Keep suffix-filtered copies, command steps, GraphQL
   dispatch, Deskproof, Inboxproof ordered inventories and input seals,
   runhost test roster, dedicated journeys, social drivers and offline
   negative controls. Verify active fixture observations, not early returns.
3. Require real source closures for ordinary, test and each dedicated build,
   no new fixture reachability in shipping, and the existing package checks
   for secret, registry, transport, auth, Gmail and all importers. Preserve
   vet, safety, check modes, fatal bad memory, cancellation and allocator
   failure checks. Run the unchanged connector-base gate including counts
   3/2/7/6, canceller, atomic plain-read control, all 22 cases, TLS, secret,
   store and Gmail denials. Require clean before/after and exact single
   observations for credential_follows, address_unchecked, no_reread,
   retry_unsafe and revoke_lost. Preserve loopback confinement and synthetic
   inputs throughout.
4. Retain all proof bans, four required Hop theorems and byte-equal 652
   rows, refresh safe simulation (Rust, 2,000 × 30, seed 12345), six named
   witnesses and twenty seeds 1–20 at 30 steps with real store replay.
   Keep every independent formal, native and mutation gate. No new state
   machine or exact algorithm is introduced by consolidation or isolation.
   A later change to either needs its own reviewed invariant or theorem first.
   Coordinator owns verification, safety, final integration and release
   checks. Record revision, complete log path and terminal status for each.
   Missing, partial or timed-out evidence leaves the corresponding gate open.
