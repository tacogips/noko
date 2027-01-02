# R6 authenticated session views

First design only. Independent read-only design review must explicitly approve
this contract before implementation. Follow [R6](runtime.md), the
[one-shot host](graphql-runtime.md) and the existing [events](noko-graphql-events.md),
[models](noko-graphql-models.md), [diff](noko-graphql-diff.md) and
[control](noko-graphql-control.md) boundaries.

## Scope and launch

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`crates/services/noko-graphql/src/session_views.rs` checked identity and read
scope before delegation. Its tests forwarded viewer scope and child selection
and propagated a missing-session code. The CLI's `ScopedLoader` filtered
children by owner. That source also offered snapshots and health. It did
not establish root result verification. Here the operator grants one local
view. Exclude listing, all-owner access, raw snapshots, health estimates,
recursive rollup and execution.

Accept exactly one Darwin launch form and standalone mode help.

```text
noko workflow serve --session-views N --store ROOT --once --allow family
noko workflow serve --session-views N --store ROOT --once --allow result
noko workflow serve --session-views N --store ROOT --once --allow progress
noko workflow serve --session-views --help
```

Keep catalog precedence. Add only the leading branch and necessary help and
expectation changes. Help exits 0 offline. Reuse canonical positive u64 and
absolute private root rules. Reject missing, reordered, duplicate, mixed or
extra operands with exit 2 before stdin, bind or store access. Preserve every
existing mode, opt-in, discovery order and operator ordinal.

Freeze ROOT, N and operation at launch. Bind a fresh opaque subject to this
tuple and this live Oneshot reservation. Reuse the runtime non-tty token
reader with 64 lowercase hex bytes, LF and EOF. Arm the 60 second deadline
and 61 second backstop before blocking. Bind IPv4 loopback port zero and
announce only the verified GraphQL URL and LF. Spend the sole attempt before
transport. Require exactly one matching Host and bearer through
`oneshot_identify`. Identity failure gives 401. No reuse after disconnect,
denial or retirement. Keep handled exchange exit 0, setup or IO failure 1
and timeout 124.

## Admission invariant

Mount only the granted argument-free Query field with `gql.mount`. Use pinned
`serve_one_with_executor` and `gql.execute_json`. Preserve whole-document
validation, operationName selection, variable and directive coercion,
fragment expansion and authorization before dispatch. Check the exact live
principal pointer, reservation, tuple, Query kind, underlying field and empty
arguments in authorization and again at resolution. Aliases convey no rights.
Reject foreign or copied subjects even for equal IDs. No request supplies a
path, run, grant or child selector. No fallback identity or environment grant.

Keep `runtime_limits` unchanged. Bound body and document to 32768 and 8192
bytes, tokens to 1024, depth to 12, container entries and selections to 128
each, input nodes to 512, aliases and fragment expansions to 32 each, raw
roots to one before merging, result and projected nodes to 2048 and 4096
and response to 65536 bytes. Keep transport framing and queue limits.

For every trace prefix, reader calls are zero or one. Only successful
preflight and first live `rs_dispatch` permit the call. Charge it before
invoking the frozen reader. A skipped root gives empty data with zero calls.
No other run or operation may be opened, even on failure. View data requires
one matching confirmed snapshot, complete projection and successful live
settlement. Consume the borrow once. Denial, interruption and failed
settlement cannot revive it. Never retry or publish partial view data.

## Public projection

Each mount returns a non-null envelope with non-null String `code` and
nullable typed `view`. Only `OK` carries a view. Every view has non-null
String `sessionId` and `revision` and nullable String `terminal` using the
CLI cause or null for nonterminal. Encode all integers as canonical decimal
strings. The following fields complete the allowlist.

| Grant and field | Additional view fields |
| --- | --- |
| family · `sessionFamily` | Nullable String `link` and nullable object `child`. Use null link for singleton and the CLI phase for family. Child exists only beyond phase none. Return non-null ordinal, attempt and phase plus nullable terminal only populated from settlement onward. The child belongs to this same journal. |
| result · `sessionResult` | Non-null String `status` is pending without a terminal, succeeded for root success and failed for any other terminal. Preserve the exact cause separately. |
| progress · `sessionProgress` | Nullable object `engine` is null only for a verified monitored chain before any engine image. Otherwise return non-null engineRevision, attempts, receipts, allowanceUsed and allowanceLeft from `recovery.inspect`. |

Result describes the confirmed receipt only. It promises no blob availability
or export verification. Never call `root_result_stage`, reconstruct an origin
seed, read result blobs or invoke the [export writer](noko-root-result.md).
No private output grant exists here. Exclude digests, refs, raw evidence,
source, prompts, answers, paths, tokens, private identifiers and payloads
from responses, diagnostics and logs. No global search or filesystem routes.

## Snapshot and failure rules

* Keep IO in `odin/runhost`. Share typed reader internals with the CLI.
  Pin private root, host, files and selected journal through final checks.
  Require matching requested ID, policy, binding, receipt, header, identity,
  revision, chain digest and complete terminal. Preserve plan pins and local
  derived manifest checks. Never join independently reopened snapshots.
* Share `family_read_open` and `family_committed` including receipt phase,
  header and device checks. Allow singleton confirmation only for the
  recognized singleton journal format under the same pinned root. Never
  downgrade arbitrary Unsupported, damaged family data or mixed layouts.
  Share the confirmed `session_read_observed` path for singleton and result.
* For [progress](noko-run-progress.md) extend that pinned read scope.
  Check v4, monitored header, manifest, grant commitment and reconstructed
  policy through the read parts of `progress_open`. Collect `observe_progress`
  during the same `committed` selection. Require exact observer head and no
  overflow. Run `progress_load_chain` with replacement records and
  `progress_restore_head`. Enforce manifest and MONITOR bounds before indexing.
  Select evidence by revision and journal digest. Ignore orphans. Recheck
  manifest, evidence commitments, selected image and receipt bindings before
  release. Reject changed selection. Never infer activity from heartbeat,
  directory order or clock. No owner open, sync, repair, write or worker.
* Preserve distinct typed reasons at the check that detects them, before
  generic reader errors collapse them. Missing required files give `MISSING`.
  Invalid encoding, checksum or impossible chain gives `CORRUPT`. Valid
  conflicting identities, modes or commitments give `MIXED`. A lagging
  receipt, superseded head or changed pin gives `STALE`. Only a confirmed
  ordinary nonmonitored run without a monitor manifest gives `UNMONITORED`
  on progress. Unsafe traversal gives `POLICY`, unsupported formats
  `UNSUPPORTED`, exhausted bounds `LIMIT` and other read failure `IO`.
  Stop at first failed check. Return only code and null view for authorized
  domain refusals. Keep pinned transport, validation and resolver errors
  for admission, allocation, projection and settlement failures. Never
  expose store reasons before authorization.

## Ownership and checks after approval

Keep schema, principal, transport and injected reader composition in dedicated
Darwin files in `odin/cmd/noko`. Put pure admission and release decisions in
`odin/sessionview` so replay avoids Darwin, runhost, GraphQL and providers.
Reuse `runtimesession` for lifecycle. Keep runhost independent of GraphQL and
flowapi independent of runhost. Borrow launch and schema through serving.
Copy only approved scalars into the checked request arena before reader
return. Check arithmetic and every allocation. Wipe and free owned monitor
scratch, close pins and descriptors on every return. Release response,
listener and service in lifetime order. Wipe credentials on orderly exit.

1. Build fresh debug and `-o:speed` CLI binaries and external Odin consumers
   in both modes. Exercise public readers and decisions from outside their
   packages. Check private probes fail specifically for visibility. Run
   pinned deps.py before and after for existing owners and after creation
   for new entries. Inspect direct imports and transitive closure including
   replay. Track allocations, inject failures and check descriptor balance.
2. In both modes POST real JSON through fresh controlled loopback processes.
   Compare exact keys, types, nulls and values against reopened
   `noko session family N --store ROOT --output json`, confirmed status and
   independent monitor fixture expectations. Cover singleton, reserved,
   started, settled and consumed links, child failure, pending, success,
   cancellation, derived receipt with inaccessible origin, absent result
   blob, no engine yet, heartbeat alone, replacement charges and restart.
   A successful receipt with a missing blob must never imply exportability.
3. Race deterministic swaps at final checks. Test symlinks, unsafe modes,
   absent files, torn receipt, stale valid receipt, swapped run bindings,
   broken family phase, stray manifest, unmonitored run, missing evidence,
   replaced image, older valid image, orphan image, bad replacement record
   and overflow. Assert exact codes and no partial data. Instrument reader
   calls and opened IDs with two distinct runs. Check zero foreign opens,
   zero launches, unchanged names, bytes, modes, inodes and mtimes and no
   private canaries on any channel.
4. Exercise production execution with a changing reader. Check aliases,
   inline and named fragments, defaults, skips, wrong variables, cycles,
   invalid skipped fields, multiple operations, repeated roots before merge,
   mixed allowed and forbidden selections in both orders, mutations,
   subscriptions, private fields and reciprocal isolation across mounts.
   Assert exact engine errors and counts at and beyond limits. Test wrong,
   copied and retired subjects, duplicate headers, malformed stdin and
   framing, disconnect, slow reader, deadline and second connection refusal.
   Reap every process.

## Proof and integration

Run a Lean induction over the admission invariant above. Prove exact grant
agreement at dispatch, at most one read and no view after refusal or failed
settlement. Run boundary examples including zero and maximum IDs. No admits
or new axioms. Assume truthful engine and reader evidence. Native checks
cover those assumptions, memory and transport.

Model reserve, identify, plan, skip, dispatch, read outcome, projection,
interrupt, settle and finish in Quint. Record init and every action input.
Run seeded traces and deterministic witnesses for all grants, late denial,
each snapshot refusal, repeated dispatch, interruption and failed settlement.
Replay inputs only from a separate package through production decisions and
runtimesession. Compare grant, borrow, acceptance, call count, reason and
publication at init and each step. Require clean replay, witnessed divergence
for compiled mutants ignoring subject, run, operation, stale head, second
read or failed settlement, then clean replay again. Build failures never
count. Retain seeds and minimize genuine failing ITF regressions under tests.

Add `verify:graphql-session-views` in mise.toml and the test aggregate using
the existing Raven wrappers. Include all scoped checks. Preserve gates,
proofs, pins and gitlinks. Fail closed on missing prerequisites. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP and
synthetic fixtures. Separate owned builds, traces, mutants and retained logs
under .raven. Clean only owned scratch. Use foreground processes and disposable
test tokens. No live providers, secrets, user workspaces, UI or external
services.

The verification node owns the following commands and records each final
exit status and complete log path.

```sh
git diff --check HEAD
mise run --jobs 1 verify:graphql-session-views ::: verify:graphql-runtime
```

The coordinator runs `mise run test` on integrated sources. Acceptance stays
open pending evidence and independent final review.
