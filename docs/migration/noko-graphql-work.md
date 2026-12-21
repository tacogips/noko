# R6 committed work list

First design against 1cb25a7. Approved by read-only design review.
Implemented in this checkout. The gate `verify:graphql-work` has not yet
passed, so no acceptance is claimed and R6 and ODIN-MIGRATION.md are not
updated. This covers
only the task read in [R6](runtime.md#r6-expose-the-same-operations-through-a-bounded-service).
Keep the [runtime contract](graphql-runtime.md) and its authority intact.

## Public contract

On Darwin accept exactly `noko work serve --store ROOT --topic TOPIC --once`.
Route leading `serve` inside the existing work branch in `odin/cmd/noko`.
All other work arguments still go to workcli. Use the list parser's absolute
path and canonical `topic:SLUG` rules. Freeze both operands at launch.
Reject missing, repeated, reordered or extra arguments, including write
grants, with usage and exit 2 before stdin, store access or bind.
`noko work serve --help` exits 0 offline.

Expose one argument-free non-null query root. A full selection is

```graphql
{
  workList {
    topic storeVersion totalRows truncated
    rows { id anchor title status revision }
  }
}
```

For an admitted read let V and R be `store_version` and `view.rows` from
`noko work list --store ROOT --topic TOPIC --json` on the same snapshot.
Return the exact topic and V. Return the first six rows of R or all if
shorter. Include the anchor in CLI ID order. Preserve folders, projects
and tasks. Never sort by lane or position. Set totalRows to the full
length including the anchor and truncated exactly when it exceeds six.
Use non-null fields and list elements. Counts are Int, flags are Boolean
and all other scalars are String. Preserve decimal u64 strings, status
spellings and complete titles. Six rows leave room for escaped 4096-byte
titles under the normal full selection. Enforce the encoded response cap
even for repeated nested selections. Never clip text or emit partial data.

The read point is the single committed snapshot taken after admission.
The version is board-wide. An edit in another topic can advance it.
There is no launch-time cache, second version lookup or request-selected
version, store, topic or cursor. Exclude details, comments, links, paths,
other roots, writes, subscriptions, providers and registration.

## One attempt and one read

* Extract the Darwin one-shot loop from `runtime_serve_darwin.odin` into
  a shared file in cmd/noko. Pass a stable session pointer, principal,
  mount and executor with borrowed context. Keep each schema and read
  callback separate. Both hosts use the same signal setup, catalog secret
  and authority helpers, poll, bind, announcement, identification,
  transport call and cleanup. Leave file and catalog behavior unchanged.
* Start the 60 second lifetime and 61 second hard alarm before blocking.
  Require non-tty stdin with 64 lowercase hex bytes, LF and EOF. Verify
  the ephemeral IPv4 loopback bind. Print only
  `http://127.0.0.1:PORT/graphql` and LF. Reserve the attempt with
  runtimesession before entering pinned `serve_one_with_executor`.
  Require exactly one matching Host and one Authorization header with
  the launch bearer. Reuse full-length comparison. Failed identity gets
  HTTP 401. Denial and disconnect consume the attempt.
* Use pinned odin-graphql and flowapi service limits with root_fields
  reduced to one. Keep 32 KiB body, 8 KiB document, 64 KiB response and
  all other budgets. Validate framing, JSON, selected operation, variables,
  fragments, aliases, argument types and budgets before resolution.
  Require the exact non-null mount principal, query kind and workList
  root. No resource arguments. Invalid or unauthorized operations perform
  zero board opens and zero reads. Preserve pinned transport and GraphQL
  errors. Output budget failure after resolution cannot trigger a retry.
* Use the existing rs transitions unchanged. Only a successful rs_check
  and first rs_dispatch under a live identified borrow permit the
  injected list read. Count calls immediately before entry. Settle once.
  Settle an interrupted grant unavailable before finish. Release listener
  before service after the borrow ends. Wipe the token on orderly exits.
  Hard exit relies on kernel cleanup. Keep runtime exit behavior including
  0 for a handled exchange, 1 for setup or I/O failure and 124 on expiry.
  Use fixed diagnostics. Never log bearer, request, paths or board data.

## Ownership and failures

In workcli factor the existing list branch into one typed synchronous
read used by both CLI and mount. Construct only workplan.List_Req with
the same local read capability. Share static admit, open_dir, store.open,
store.snapshot, facts_of, decide and workview.project. Require a List
Query for the bound topic. No dispatch or store.apply path from this
entry. Preserve all CLI reports, reasons, versions and exit codes.
Do not parse CLI output, spawn a command or add a second dispatcher.

Retain component-wise no-follow opens, pinned descriptors, owner, ACL,
0700 directory and single-link 0600 file checks, image validation and
64 MiB cap. Use no writer lock, create, sync, repair or retry. Pass a
borrowed view to a synchronous consumer. Copy selected values into the
request arena with checked allocations. Release view before state, then
close store and all remaining descriptors on every return. Keep argv,
schema arrays and principal stable until transport returns. Retain no
request slices. Transport owns the connection and response.

CLI ok and empty with a valid view are successes. An anchor-only view
has one row and zero ordinary items. An empty directory yields version
zero and missing_topic in the CLI. Registration alone gives no_anchor.
Neither yields a view. Map both and every missing, unsafe, unreadable,
corrupt, rejected or failed read or projection to resolver failure with
HTTP 200, null data and code `RESOLVER`. Expose no reason or version on
failure. Allocation failure must never produce successful partial data.

Keep the work schema and resolver in dedicated cmd/noko files. Place
the pure work admission predicate and prefix calculation in
`odin/workgraph`. Import it from the mount. Keep OS, store, CLI, vendor
and provider imports out of that package. Keep tests, proof, model and
replay separate from production files. Use an external consumer and
the pinned deps.py compiler source lists with direct import checks.
Check the host requires workgraph, workcli, runtimesession and pinned
GraphQL. Forbid host and vendor dependencies in workgraph. Keep
workplan and workview independent of transport. No gitlink changes.

## Discovery and integration

Append Serve_Work at 71 after Serve_Runtime at 70. Keep documents at
68 and 69, document_count at two and the first 71 IDs unchanged.
Append a separate Work_Service group titled `local work list over loopback GraphQL`.
Register `noko.work.serve` with the exact syntax above, Reads_Store and
Listens effects, Loopback grant and Stream result. Show a stdin example,
private root, single topic, token format, limits, offline list equivalent
and help. Add the help route to the root footer and work help outside
the workplan operation loop. Mode help includes the selection above,
anchor and prefix rules, deadlines and unavailable behavior.

Pin all 72 IDs, new metadata, section order, footer, examples and exact
help bytes independently in operator tests, tests/operator_consumer,
odin/operator/tests/check.py and mode-specific native and process oracles
as applicable. Replace runtime-last assumptions with exact positions.
Keep the root byte cap and existing test counts. Update ODIN-MIGRATION.md
and R6 status after acceptance. Leave remaining R6 controls open.

## Acceptance before merge

Add `verify:graphql-work` to mise.toml and aggregate test dependencies.
Follow verify:graphql-runtime prerequisites and Raven runner conventions.
Fail on missing pins, unsupported host, missing binaries, skipped cases,
wrong test or witness counts, incomplete logs or unexpected exits.

1. Run a standalone pinned Lean proof without admits or new axioms.
   Prove for arbitrary inputs that a grant requires valid scope, exact
   identity, validated query and root, live admission and unused dispatch.
   Prove denial emits no rows and success preserves V and exactly
   `take 6 R` with correct count and truncation. Check executable vectors
   against production including 0, 1, 5, 6, 7, maximum rows and u64 limits.
   Require negative controls dropping identity and changing the bound to
   fail for the intended theorem. This proof assumes the snapshot and
   parser contracts. Exercise those separately.
2. Check an independent finite Quint model. Record init, operation and
   inputs at each step. Require deterministic witnesses for each denied
   guard, success, unavailable, repeat dispatch, disconnect, timeout,
   borrowed release refusal, orderly close and hard exit. Replay every
   step through the production predicate and rs transitions. Compare
   acceptance, phase, identity, admission, borrow, attempts, reads,
   settlement, prefix and release counts from actual outputs. Assert
   zero reads before admission, at most one thereafter and no release
   while borrowed. Require isolated mutants accepting foreign identity,
   wrong root, second read or seven rows to diverge at named witnesses.
   Compilation failure is no witness. Minimize real failing traces before
   retaining regressions under tests.
3. Run checked allocator and failure injection tests in debug and speed.
   Count actual read entries and opens. Exercise bad framing, size limits,
   JSON, documents, variable coercion, mixed roots, alias amplification,
   fragments, mutations, scope arguments, foreign principal and missing,
   wrong or duplicate Host and bearer. Require zero reads on rejection.
   Test valid subsets, refused aliases, escaped Unicode, maximum titles,
   response overflow, disconnect, stalled input, slow reader, deadline,
   closure and denied reuse. Check sentinels across replies and logs.
4. Exercise fresh debug, `-o:speed` and shipped CLI binaries over real
   loopback HTTP. Create private synthetic boards with shipped work
   commands and explicit local write grants only in fixture setup.
   Compare independently decoded JSON list projections before and after
   each query. Interleave two topics, a nested project and tasks with
   different statuses. Assert exact anchor, order, version, six and seven
   row boundaries and absence of foreign titles. Commit a retitle between
   listener processes. Require changed title, revision and version on
   reopen and unchanged other-topic rows at the new board version.
   Check empty directory, register-only, missing root, unsafe mode,
   symlink and truncated image against both interfaces. Compare directory
   entries, modes and bytes around reads and refusals. Reap every child.

Use only pinned mise tools. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private
scratch. Isolate HOME, TMPDIR, TMP and TEMP there. Clean only that run.
Separate build outputs, verification binaries and traces under .raven.
Use disposable synthetic tokens and loopback only. No user stores,
external services, UI or provider calls.

After explicit approval and implementation the verifier owns

```sh
git diff --check HEAD
mise run --jobs 1 verify:graphql-work ::: verify:graphql-runtime ::: verify:work-operator ::: verify:discovery
```

Record final exit status and complete log path for each foreground check.
The coordinator runs `mise run test` on integrated sources. Preserve
existing GraphQL, work, discovery and independent review gates.
