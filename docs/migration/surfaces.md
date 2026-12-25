# Noko operator experience and acceptance plan

## Evidence and scope

Rust paths below are relative to Noko at `a5e62e1`. Inspect them with
`git show a5e62e1:src/cli/toplevel.rs`. Riela paths refer to the sibling
repository at `627cecc50f3877a9713f8f1dfd81c9e1d657236b`. These are behavioral
references. Keep live configuration, credentials, recordings and user data
out of test fixtures.

The local Odin candidate includes `odin/cmd/noko/main.odin` and
`odin/{cliargs,aicli,adapter,pdfcli,flowgraph,flowapi,flowrun}`. Its routes
cover a single authorized Claude Code turn, local PDF info/pages/text,
inspection of a local graph, an immutable local GraphQL view and bounded
local workflow execution. Serving one graph does not supply the daemon,
operator UI, persistent run history or general mutation API. Root discovery
is now rendered from a value-only registry (see Discovery state below).
Treat all further work below as open until the corresponding user path has
independent evidence.

## Discovery state

`noko --help` and `noko -h` (exactly one argument) print an index of the
shipped operations (the count is dynamic, see Registry integration) from `odin/operator`, in registry order, each with its
qualified stable ID (`noko.workflow.run.durable`, `noko.ai.run`, ...), syntax,
worked example, effect, required authorization and offline alternative. The
registry returns entries by value (`count`, `at`, `lookup` with exact IDs) so a
future TUI or desktop can import only `odin/operator`. Narrow `noko ai --help`,
`ai run --help`, `pdf`, `tui`, workflow and session routing, exit codes and
no-argument behaviour are unchanged; the old PDF/TUI suffix on AI help is gone.

Baseline. The original 18 operations (`noko.cli.version` through
`noko.pdf.text`, in that order, IDs unchanged) independently passed
`verify:packages`, `verify:discovery`, `test:cliargs`, `test:aicli`,
`test:pdfcli`, `test:flowgraph`, `test:tui`, `build:noko` and `test:miko`, and
were pushed in 71b0451. That statement covers only those 18.

Local profile extension. Nine operations are appended after the
original 18 in a new `local` group: `noko.config.path`, `noko.config.init`,
`noko.config.show`, `noko.config.validate`, `noko.config.set`,
`noko.environment.status`, `noko.environment.reload`,
`noko.environment.session` and `noko.doctor`. `noko version [--output
text|json]` is an alternate form of `noko.cli.version` and shares its ID.
Syntax comes from `odin/cmd/noko/local_args.odin`. Effects are honest: only
`config.init` and `config.set` write (new effect `Writes_Profile`, grant
`Profile_Write`: an existing private profiles directory and, for set, the
current revision); `config.path` opens nothing; the others read profile
metadata or settings, and `environment.session` additionally reads the
configured run store read-only. Scope is this process: no daemon is contacted
or reloaded and no live service state is reported. Nothing runs a program or
uses the network or credentials. Help (`config|environment|doctor|version`
with `--help` or `-h`) is offline and effect free. The root index still lists
no launch or write without the explicit options shown.

Status of evidence. Nothing for the nine local operations has been compiled or
run by the author of this change; no result is recorded until the independent
gates pass. Reproduce with, serially: `mise run --jobs 1 verify:packages`,
`verify:discovery`, `verify:localconfig`, `test:cliargs`, `test:aicli`,
`build:noko` (the remaining original gates `test:pdfcli`, `test:flowgraph`,
`test:tui`, `test:miko` are still required for the whole branch). Coverage:

* `odin/operator/operator_test.odin`: table order, distinct IDs, exact lookup,
  out-of-range access, exact and one-byte-short rendering.
* `odin/operator/proofs/Operator.lean`: distinct reference order implies unique
  occurrence and unambiguous exact lookup (not yet checked by Lean).
* `tests/operator_consumer`: independent Odin consumer importing only the
  operator package.
* `odin/operator/tests/check.py`: independently authored exact index bytes on
  the built binary via pipe and regular file, block deletion/duplication
  mutations, closed stdout and broken pipe, narrow help, dedicated route help,
  and no-effect checks in an isolated HOME with spaces; the full-index oracle
  keeps the original 18 first, and a section checks local help, syntax
  rejection (exit 2) and diagnosis of an absent profile (exit 1) in a fresh
  process, with no created files, secrets or launches.
* Root assertions updated in the pdfcli, flowgraph, aicli and tui suites.

Local user notes extension (pending, S6 subset). Eleven operations are appended
after the catalog in a new `knowledge` group, in this order:
`noko.knowledge.create`, `.show`, `.export`, `.list`, `.find`, `.edit`,
`.attach`, `.read-attachment`, `.link`, `.related` and `.delete`. They are
served by `odin/knowledgecli` on the approved `odin/knowledge` store and add no
authority: every call mints a fresh User grant for one exact scope with the
minimal operation set, `Store_Write` is a condition for the six writes only,
and the registry stays value-only. The root index gains `SCOPE` and `CONSENT`
key lines and the root buffer grows to 64 KiB; earlier entries keep their
meaning. Original verbs of the Rust `noko knowledge` at a5e62e1 map as follows.

| Original | Now | Gap |
| --- | --- | --- |
| add | create | caller-chosen ID, no UUID or SQLite migration, Markdown only from a file or stdin |
| show | show, export | metadata and bindings by `show`, bytes only with `export --raw-stdout` |
| list | list | one exact scope, ascending IDs; no all-topic or chat category |
| search | find | title slug equality only; no body, ranked, class or index search |
| update | edit | checked revision, tags kept unless replaced or cleared; the topic cannot move |
| attach | attach, read-attachment | immutable bytes, verified reads, no output path |
| link | link, related | outgoing edges to readable peers; `delete` is new |

Not offered, by design: chat ingestion, system or AI notes, distillation,
research, history, remote or feed access, indexes and verb aliases. Writes need
`--actor user`, the printed store version, the note revision and an independent
`--confirm` token equal to the command; any mismatch, stale version or stale
revision refuses before a payload is opened or stdin is read. Reads and writes
are only for same-user callers of a private store: there is no authentication
between processes of one user, and named sources, revocation and handover from
`replacements.md` remain open. Evidence is pending the `verify:knowledge-operator`
gate; nothing here has been compiled or run by its author.

Integrated local scope (notes plus search). `noko.search` follows the eleven knowledge operations. Its only effect is `Reads_Store` with no grant. The root help
points to `noko knowledge --help` and `noko search --help`. One executable
serves both commands: a fresh `noko search --scope notes` process sees the
latest committed note state of a store named on its command line, and reads and
refused writes leave every file unchanged. Search is local lexical coverage
over committed tasks, comments and notes, built in memory per invocation; it is
not a persistent index, semantic retrieval or a remote service, and
`knowledge find` stays title-only. Other providers and later capabilities are
separate work. `verify:search-operator` runs a cross-process Japanese Markdown
lifecycle (create, title and one-, two- and multi-character body queries, edit,
stale edit refusal, delete) on the debug and speed binaries; its Quint checks
use the loopback helper in `scripts/local_quint.py`. Evidence is pending the
serial gate run.

Registry integration. The registry count is dynamic. Read it from
`operator.count()` or from the ID list that `odin/operator/tests/check.py`
asserts, and do not copy a figure here. In order the registry holds the 41
above (18 original, outline, nine local, 13 work),
then `noko.workflow.catalog.VERB` for the 14 verbs of `odin/catalog/clispec`
and `noko.workflow.serve.catalog` (the definition and catalog GraphQL route),
followed by 11 note operations, search, document detection and conversion and
`noko.workflow.serve.runtime` (the authenticated runtime GraphQL route). The
runtime route binds 127.0.0.1, reads one saved run's confirmed receipt once,
takes a 64-hex bearer token on stdin, serves `sessionStatus` only and never
launches or writes.

Document operations are typed index entries. Detect and convert accept CSV,
text, Markdown, RTF, PDF text, EPUB and Office documents. Ordinary file detection probes only a
prefix, but the bundled EPUB reader needs the whole file, so an eligible,
authorized, size-capped EPUB is read in full even by detect. `noko --help`,
`noko document detect --help` and `noko document convert --help` all state
this, and the independent oracles reject the earlier prefix-only wording.
Office documents (docx, pptx, xlsx, odt, ods, odp, doc, ppt and their macro and
show variants) are read by `noko document` only; `noko connector` still refuses
them (see noko-office-read.md). Binary XLS, XLSB, other archives and OCR stay refused. Durable run, resume, model inspect and
model set describe both the legacy `--model` form and launch profiles, in
place. `odin/catalog/clispec` is the single table behind the parser, dispatch
and registry. The rendered index must stay within the 65536-byte host buffer;
the operator tests and `odin/operator/tests/check.py` assert it. Execution of
every advertised catalog example against a private fixture lives in
`odin/catalog/check_cli.py` and runs from `verify:discovery` and `test:catalog`.

Remaining gaps. `setup`, Rust profile
management compatibility, and any daemon service are not
shipped or not listed; `doctor` inspects file metadata only and does not run container tools. `config` and `environment` require `--profile-dir` and
`--profile`; there is no implicit home or environment lookup. Rust-only commands, multi-provider profile
management, daemon, desktop and remote services are not listed because they
are not shipped. `workflow inspect` and `session status` have no dedicated
help. Help for durable workflow verbs accepts only a sole `--help` (no `-h`).
The registry carries input limits and result kinds that the index does not yet
print. Generated shell completion and a per-operation call test of each
advertised example remain open.

Three mismatches change the implementation order.

* The 32-command estimate in `design-docs/specs/design-server-cli-bots-ask.md`
  predates the 42 top-level spellings in `src/cli/toplevel.rs`. The generated
  `docs/commands/noko.md` contains 329 level-two headings including the root,
  intermediates and aliases. The table below accounts for all 42, including
  the two GraphQL spellings. Neither figure counts unique capabilities.
* `design-docs/specs/design-gpui-desktop.md` specifies seven connected groups.
  `crates/desktop/noko-desktop/src/lib.rs` explicitly describes a visual
  prototype with zero backend I/O. Its `views/secondary.rs` contains previews.
  Use real host operations to close that gap. A screenshot of the prototype
  cannot serve as a functional test.
* `impl-plans/completed/p7-tui-bot-orchestrator.md` still defers formal
  replay. Review `impl-plans/active/fr10-cli-commands-specialist-tui.md`
  alongside `design-docs/specs/design-tui-bot-orchestrator.md` and
  `crates/tui/noko-tui/tests`. Treat reviewed code, fixture behavior and
  prospective requirements separately, even where a plan says completed.

## Operator contract and work breakdown

Give each operation a stable typed request and outcome. Keep a single
registry of availability, effect, required grant, input limits, result
shape and help examples. Each CLI invocation, terminal action, native
control or authenticated browser operation goes through the same host
authorization and revision checks. UI visibility never grants permission.
A query can return unsupported, offline, stale, empty or denied as distinct
outcomes. A write needs an operation ID, a target profile, an expected
revision and an explicit grant. Reserve before dispatch. Reconcile an
ambiguous outcome before retrying. Keep display labels and machine IDs
separate and preserve selection by qualified ID.

Proposed Odin packages are private to Noko unless independently useful.
Use a small value-only `operator` package, packages for domain decisions,
and concrete adapters in the executable composition layer. A worker owns
its storage and I/O. Publish owned immutable snapshots through bounded
mailboxes. Coalesce superseded progress, preserve terminal events, and
return a rejected request to its caller when full. A profile or connection
change invalidates old replies and cancels subscriptions. Join workers
before freeing arenas. Never let an input handler hold a database cursor
or a pointer into a retired snapshot.

| Slice | Rust roots accounted for | User capability and completion scenario |
|---|---|---|
| S0 Discovery and profiles | version, config, environment, doctor, setup | Initialize and validate a profile, show resolved paths, change settings, reload environment, diagnose stores and container prerequisites. Invalid configuration leaves the last working snapshot active. Help, version and diagnosis run without a provider. |
| S1 Author and execute | workflow, run, rrun, call-step, workflow-call | Create, list, inspect, validate, edit, export, import, register, activate, version, restore and consolidate definitions and manifests. Compare versions, run locally or remotely, call steps and nested workflows, inspect usage and evaluate proposed improvements before publishing. Reject unresolved callees and cycles before effects. |
| S2 Observe and intervene | session, loop, send | Inspect status, progress, health, logs and per-step evidence, follow, resume, rerun, continue, message, hand over, export, reconcile and prune. Compare loop baselines, findings, evidence, gates, history and regressions. Promote or recover by revision. Reconnecting after a missed event recovers one terminal state. |
| S3 Manage a service | serve, auth, graphql, gql, events, hook, instance, routine | Start and inspect a host, authenticate, invite and revoke, query schema and documents, inspect manager sessions and retry communication. Validate, emit, replay and inspect event replies, schedules and hooks. Create, edit, reload, run, inspect, cancel and remove instances. Enable, disable, complete and delete routines with overlap control. Revoke during a stream and reject its next protected action. |
| S4 Install and choose capabilities | package, node, plugin, provider, model | Search catalogs and inspect models. Resolve and validate dependencies, package, publish, install, link, checkout, synchronize, update or remove. Support isolated temporary runs and CI. Review trust, configuration, logs and action metadata before enabling or executing. Refresh providers with explicit credential references. A failed update preserves the last usable version. |
| S5 Organize and execute work | topic, board, task, specialist, drone, mesh | Manage topic policy, task hierarchy, boards and reviews. Launch, monitor, pause for answers, approve, cancel and take over work. Discover specialists, reconcile submissions, inspect workers, peer permissions, delegation policy and telemetry. One decision wins a race between two clients. |
| S6 Knowledge and retrieval | knowledge, search, memory, research | Capture, edit, attach, classify, link and find notes and tasks. Inspect related memory IDs, tags, metadata, history and versions. Save, load, restore, undo, redo and retire history. Ask, follow, close and promote a research thread with provenance. |
| S7 Maintenance | sandbox, cache, storage, gc | Inspect and configure confinement, open and maintain caches, protect entries, prune, reconcile, compact and reclaim. Preview affected entries, refuse out-of-scope targets, preserve active leases and resume interrupted cleanup. |
| S8 Interactive clients | tui, voice | Run the terminal, inspect devices and capture utterances into a selected inbox. Test the macOS desktop and optional authenticated browser independently below. |

Inventory drivers are `impl-plans/completed/p7-cli-noko-root.md`,
`impl-plans/active/d39-07-composition-config-cli-router.md`,
`d39-08-cli-workflow-commands.md`, `d39-09-cli-package-sync-commands.md`,
`d39-10-cli-run-session-task-commands.md`, `d39-11-cli-services-maint-plugin-commands.md`
and the matching decomposition under `src/commands`. Generate help,
shell examples and machine-readable operation discovery from the registry.
Run a test that calls each advertised operation in a disposable profile and
rejects unknown or undocumented production routes. Collapse aliases to one
implementation. Replace old flag spellings, schemas and status numbers
while preserving distinct outcomes for usage failure, rejected requests,
suspension, interruption, uncertain effects and success.

## Work, research and search

Deliver a local read and write path first, then use it from multiple clients.
Use the decision contracts in `design-docs/specs/design-work-pkg-registry.md`,
`impl-plans/active/p5-work-runtime.md` and
`impl-plans/completed/p7-tasks-knowledge-stores.md`. The following regressions
come from `tests/integration/cli_*.rs` at the reference revision.

1. **Board and topic store.** Model task, comment, topic and relationship IDs
   independently. Validate moves against the parent chain and expected version.
   Persist ordering, placement, unplacement, status, directed links, comments
   and once-only promotion in one transaction per action. A read of an absent
   topic never creates it. Handle corrupt cycles and missing parents in a
   bounded traversal. Exercise `cli_board.rs` and
   `crates/tui/noko-tui/tests/tui4_task_hierarchy.rs` through both list and
   detail views. Compare visible lane order after reopening.

   Local operator status. `noko work ACTION --store DIR --topic topic:SLUG` now
   covers `register`, `create`, `retitle`, `move`, `locate`, `unlocate`, `status`,
   `link`, `comment`, `promote` and the reads `list`, `lanes`, `show`, planned by
   `odin/workplan`, projected by `odin/workview` and hosted by `odin/workcli`
   over `odin/workboard/store` only. Edits need an explicit private directory,
   `--profile local --target local --operation noko.work.ACTION --write` and
   `--expected VERSION`. Worked journeys are in
   `impl-plans/noko-work-cli/worked-examples.md`. Source and tests are written but
   not yet compiled or run; no result is recorded until the independent
   `verify:work-operator` gate passes. Still out of scope: topic chat, an API
   service, memory, delivery and TUI changes.
2. **Delegation.** Use `src/commands/work/task/{claimed,remote,run}.rs`,
   `src/commands/work/specialist`, `src/commands/drone.rs` and
   `crates/services/noko-tasks/src/autonomous_review.rs`. Preview execution
   without effects, reject drafts, fence work on a versioned claim, renew or
   release it, seal evidence and suspend the calling chain on handover.
   Adopt only an eligible attempt. Model single-resolution approvals,
   answer and cancel races, lost hosts, invalid nested workflows and
   snapshot failure before and after fencing. Use `cli_task_takeover.rs`,
   `cli_work_task_cross_workflow.rs` and `cli_drone.rs`. Riela's
   `Sources/RielaWork/HandoverCoordinator.swift` carries an expected task
   version, producer, owner state and predecessor outcome. Use that boundary
   and `HandoverRedaction.swift` to prevent publishing stale or private evidence.
3. **Knowledge.** Use `crates/services/noko-knowledge/src/{notes,attachments,tags,changes,chatlog,distill}.rs`
   and `src/commands/{knowledge,research}.rs`. Validate bounded input from
   stdin or regular files, reject symlinks and reserved chat tags, preserve
   note revisions, category filters, optional topics and link direction.
   Write attachments by content ID and recover interrupted writes without
   exposing a broken note. Track research turn IDs and original citations
   through close and promotion. Test duplicate promotion after reconnect
   and recover a topicless note. Derive cases from `cli_knowledge.rs` and
   `cli_research.rs`.
4. **Retrieval.** Keep authoritative notes and tasks separate from the
   rebuildable index. Pin Hako through a Git submodule and check its actual
   tokenizer and ranking API first. Project versioned changes and tombstones
   into SQLite FTS5. Advance the durable watermark only after successful
   indexing, replay idempotently, and rebuild in a shadow generation before
   swapping readers. Keep eligibility filters ahead of ranking and verify
   source revision and access before returning bounded snippets. Preserve
   scope, topic, class, link relevance, stable tie order and optional
   authorized relevance scoring. Report scorer unavailability separately.
   Adapt `crates/services/noko-search/src/{analyzer,indexer,watermark,pagerank,retrieve,relevance}.rs`
   and `src/commands/search.rs`. Use `cli_search.rs` for CJK, task snippets,
   limits and unknown topics. Add Japanese one- and two-character queries,
   combining marks, interrupted rebuild, deletion and access revocation.
   Compare hits against a brute-force eligible corpus and record recall,
   p95 latency, peak allocations and index size. A trigram-only index needs
   an explicit short-query path.

## Interactive delivery

**Terminal.** Start with the command registry and a deterministic offscreen
cell renderer. Exercise keyboard navigation, Unicode cell widths, resize,
paste, focus return, filter state, disconnect, cancellation, suspended turns
and terminal restoration on input failure. Port the eight actual panes in
`crates/tui/noko-tui/src/views` as independent projections. Cover agent and
mesh status, bot chat, drone inspection, pending decisions, plugins, settings,
tasks and knowledge, and workflows. Test a full or disconnected channel
against `views/mod.rs`, and interrupt a running delegation with
`tests/busy_turn_control.rs` and `tests/running_acp_handoff.rs` under that
crate. Use a pseudo-terminal against the executable as well as cell snapshots.

**Desktop.** Use Emaki for reusable editor and toolkit components and its
pinned Gekko for macOS windows and rendering. Keep platform GPU details in
Gekko. The first vertical path opens a profile, selects a real workflow,
launches a fixture, displays its timeline, cancels, reopens and inspects
durable evidence. Next add graph editing with validation and revision
conflicts, registry and marketplace, session command deck and stall warnings,
bot activity, memory, jobs and suggestions, Ask with streaming cancellation,
task and schedule administration, model and remote pairing settings.
Implement a single profile owner, menu-bar actions, activation and orderly
shutdown. Exercise repeated open/close, invalid profile paths, multiple
displays, display removal, scaling, clipping, keyboard traversal and Japanese
IME. Reject any panel backed only by preview data. Use Riela's
`Sources/RielaApp/EntryPoint+Menu.swift`,
`DaemonWorkflowWindowController+Navigation.swift` and
`Sources/RielaViewer/WorkflowExecutionTimelineLayout.swift` for navigation,
concurrent lanes, event connectors and time bounds. Keep all I/O off the UI
thread. The old design's Linux packaging remains an open platform decision
outside the current macOS graphics target.

**Browser.** Keep the service usable without a desktop. Riela's
`Sources/RielaApp/RielaAppWebRouter.swift` separates API, GraphQL and frontend
navigation. Its `web/src/views/{InstancesView,RunDetailView,RunTrace}.tsx`
and `web/src/{routes,transport}.ts` are references for a remote client.
The Rust web plugin is a separate content collection tool. Treat a remote
operator console as an additional Riela-derived target. Use the same
authenticated operations, enforce profile boundaries at the server, and
test reload, stale action rejection, read-only roles, session revocation
and subscription recovery. Keep the native app independent of browser assets.

**Voice.** Use `src/commands/voice{,/helper}.rs`,
`crates/app/noko-app-core/src/voice/{listen,inbox}.rs`,
`tools/apple/voice-capture` and `impl-plans/active/d39-13c-tests-plugin-sandbox-auth-voice.md`.
Separate an opt-in macOS audio adapter from a pure segmenter and a bounded
inbox writer. Preserve device selection, processing toggle, threshold,
pre-roll, minimum speech, silence cutoff, maximum segment and retention.
Publishing a WAV does not authorize transcription or transmission. Replay
synthetic PCM and fake devices from `tests/fixtures/voice` and
`crates/app/noko-app-core/tests/voice_vad.rs`. Check hysteresis, exact
header and sample counts, flushing on cancellation, zero retention keeping
existing files, partial writes, device loss and permission refusal. Keep
microphone testing separate and require explicit consent.

## Evidence before closing a slice

Ship S0 first. Develop S1–S4 with the runtime and S5–S6 against isolated
stores. Connect each working operation to clients incrementally. Deliver
S7 before exposing destructive maintenance. Start S8 with read-only views
as soon as the host publishes snapshots. For every slice keep a fixture,
an expected state and observable side effects, a CLI transcript and the
actual client evidence. Prove pure bounds and precedence with Raven Lean.
Use Quint's Rust simulator and replay through production Odin for request
lifetimes, revision conflicts, cancellation, handover, subscription recovery
and index publication. Mutate a guard, require the intended witness and
rerun restored code. Check debug and speed builds for leaks, then run the
complete project test suite. Record unsupported paths explicitly. A review
of one adapter cannot close an operator workflow.
