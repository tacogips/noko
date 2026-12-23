# Loopback console reads

Design approved by the independent Neon review. The implementation is in
`odin/webreads` (pure decisions), `odin/webhost/console_darwin.odin` (Darwin
reads) and `odin/webcli` (launch grammar). `verify:web-console-reads` checks it.

## Invariant

Every data response belongs to one admitted GET, one launch grant and one
complete snapshot. Every returned record has exactly one matching key in
that grant. Denied requests perform zero domain reads. No request writes,
locks for writing, launches, reloads, authenticates, probes another service
or changes published state. A failed read publishes no partial data.

## Wire contract

At `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, the surface catalog gives
these six WebApi.console bindings. The server application delegates after
admission. The HTTP cases and expected snapshots establish the last column
for a default launch. All paths below follow the literal `/api/v1/`.

| Operation | GET suffix | Default example |
| --- | --- | --- |
| workflow-sources | `workflows/sources` | 200 empty inventory |
| workflow-definition | `workflows/sources/{sourceId}/definition` | 404 workflow_source_not_found |
| instance-executions | `instances/{identity}/executions` | 404 instance_not_found |
| instance-execution-detail | `instances/{identity}/executions/{sessionId}` | 404 instance_not_found |
| execution-detail | `executions/{sessionId}` | 404 session_not_found |
| instance-environment | `instances/{identity}/environment` | 409 profile_or_instance_conflict |

Use `nonexistent-source`, `nonexistent-instance` and `nonexistent-session`
as applicable. The exact empty body is
`{"directories":[],"discovered":[],"profile":"default","projectDirectories":[],"repositories":[],"revision":2}`.
The 404 body is `{"error":{"code":C,"message":M},"revision":2}` with
“Workflow source was not found”, “Workflow instance was not found” or
“Workflow session was not found” respectively. The conflict body is exactly
`{"error":{"code":"profile_or_instance_conflict","message":"Select the current profile and instance."}}`.
Use HTTP 409 Conflict. Preserve JSON headers, hardening, no-store and exact
byte lengths. Revision 2 is the envelope version. Bootstrap stays at 0.

Keep `localweb.admit`, including loopback peer, exact Host and bound port,
single segment decoding, header uniqueness, bearer syntax, browser origin,
CSRF and media checks, framing, deadlines and streamed caps. Specialize
only admitted Unknown_Api requests. Match the entire raw canonical GET path
without query or escapes. Other methods including HEAD and near paths keep
the existing rejection or unknown API reply. Reject invalid identifier
syntax, query, encoded aliases and nonempty bodies on recognized reads
with 400 `{"error":"invalid_request"}` after existing refusals take
precedence. Copy bounded operands and profile selection into each connection
before scratch expires. Dispatch only after complete body validation.
Either accepted profile header must equal the launch profile if present.
A mismatch gives the conflict above before lookup. Headers confer no grant.

## Local authority and snapshot

The following positive schema and launch rules are migration choices.
Keep existing serve and probe forms. Add optional serve-only
`--console-source FILE` (up to 16) and `--console-runs ROOT` with one to
16 `--console-run N ID` pairs. Run grants require a source and the existing
`--store ROOT --scope user|project`. Use the latter target for instance
reads and the existing launch profile throughout. Separate run and instance
roots. Never search HOME, cwd, repositories or environment for console data.
Reject bad syntax, duplicates, mixed probe options, missing dependencies,
noncanonical positive u64 N or invalid absolute paths with usage exit 2
before IO. Validate new grants before bind or publication. Unsafe, missing,
ambiguous or inconsistent grants fail startup with exit 1 and a fixed
diagnostic without input. Preserve legacy launches without new grants.

* Require private local operator-owned roots and regular single-link files.
  Walk components without following links, reject traversal, special files,
  extended grants and mount escapes. Pin descriptors and check named identity
  and metadata before and after reads. Use the existing store privacy rules.
  Accept at most 1 MiB per explicit file. Compile with `flowplan.compile`
  without a resolver and admit the same literal compute subset as instances.
  Copy public summary fields before release. No imports or execution.
* Use `instances.public_id` syntax for workflow, instance and lookup tokens.
  Source key is (profile, workflow ID), with workflow ID as sourceId.
  Reject duplicate IDs. Instance key is (profile, scope, identity). Read
  through `instances.execute` Show or a single List with all rows, checking
  target and immutable binding. Never parse SQLite. Session key is (profile,
  scope, granted run root, N), rendered as decimal sessionId. A well-formed
  token outside the granted set is unknown. Never derive paths from HTTP.
* A journal header has no named instance owner. The operator explicitly
  assigns each N to exactly one ID. Require a live row, matching workflow,
  plan revision and plan instance from the source summary, and a confirmed
  `runstore.committed` read with matching run ID and definition revision.
  Pin the full journal identity including policy and the row revision.
  Equal workflows alone never authorize a join. Support ordinary matching
  plan journals only. This assignment does not establish historical authorship.
* Freeze validated source summaries and run receipts at launch. Collect all
  selected receipts twice in the same order around one instance List and
  require equal identities, revisions and digests under the store's monotone
  publication contract. Refuse drift. Keep only safe fields and binding
  evidence. A restart refreshes documents and receipts. At request time
  check the current row against the launch binding and revision before
  returning any assigned run, including global detail. A changed row gives
  conflict. A removed row gives instance missing on scoped reads and session
  missing globally. Resolve scoped instance first, then session membership.
  Wrong owner and unknown session both give session missing. A live instance
  without grants has an empty list. Environment reads use one current Show,
  with conflict for absent target or row. Extract configured names with
  `env_next` and validate through envlive. Never call cache apply or imply
  these names are a live generation. Store errors, unsafe reads, allocation
  failure or response overflow give 503 `{"error":"unavailable"}`.

## Complete success fields

All 200 bodies contain profile and numeric revision 2. Allow only these
additional fields. Sort identifiers and names by byte and sessions by N.

* Sources retain the three empty location arrays above. Each discovered
  entry contains sourceId and workflowId. Definition adds sourceId,
  workflowId and numeric nodes, steps and edges from the plan summary.
* List adds identity and executions. Each entry contains sessionId,
  sessionRevision (decimal string) and status (pending, succeeded or failed
  from the confirmed terminal cause). Both details add identity, workflowId
  and the same three entry fields directly to the envelope.
* Environment adds identity, instanceRevision (decimal string) and
  environmentVariables, each with name, isSet true and masked `********`.
  Omit values, process environment, labels, paths, digests, payloads,
  prompts, logs and raw diagnostics from responses and diagnostics.

## Ownership and checks required for acceptance

Keep syntax in webcli and admission in localweb. webhost owns Darwin IO,
store adapters, launch lifetime and per-connection storage. Import pure
webreads there for selection, joins and bounded projection. Replay must
need no socket, database, CLI or provider. Borrow facts for one call,
release instance results with result_release, wipe private scratch and
close handles on failure, cancellation and shutdown. Keep helpers private.

1. Replace the 1536-byte response assumption for these reads. Bound the
   whole frame to 16384 bytes, reserving 512 for checked headers. In Lean
   under webreads prove for natural interpretations of u64 used, count,
   width and cap that the guarded test `used <= cap` and
   `width == 0 or count <= (cap - used) / width` iff
   `used + count * width <= cap`, including representability of the product
   and sum on success. Apply before reserving repeated encoded rows using
   actual maximum encoded width including separators, then check each append.
   No admits or new axioms. Compare production arithmetic at zero, exact fit,
   one over and u64 extremes. Check short sends and backpressure without
   blocking other clients. Arithmetic alone proves neither encoding nor IO.
2. Model init, grant, admit, fragmented completion, refusal, lookup, stale
   observation, reply and disconnect in Quint with two connection slots.
   Record op and all inputs in post-state. Check isolation, grant membership,
   at most one dispatch per request, zero reads on denial and unchanged
   snapshots. Replay init and every step through public production decisions
   from an external Odin package. Compare route, operands, phase, read count,
   status, code, projected keys and state independently. Require witnesses
   for each route and refusal. Mutants swapping detail routes, skipping scope
   or revision, dispatching early and changing expected observations must
   fail at the intended comparison. Keep generated artifacts under .raven.
3. Check imports with the package dependency helper and public and private
   consumer probes. Exercise real debug and optimized noko serve on ephemeral
   loopback in isolated synthetic homes. Use two distinct nonempty stores
   with overlapping IDs, different plans, receipts and names, both scopes,
   multiple profiles and two owners of the same workflow. Assert exact
   headers and full JSON, including exclusions and sentinel absence. Cover
   all six historical examples and successes, empty lists, wrong bindings,
   tombstones, stale revisions, malformed and unsafe grants, simultaneous
   clients with split bodies, changing journals during collection, restart,
   corrupt data and limits. Compare trees, bytes, revisions and cache state
   before and after reads with setup and controlled changes isolated.
4. Preserve bootstrap, probes, health, overview, environment control and
   doctor. Of the other pinned cases, three GraphQL queries, six instance
   writes and seven editor operations stay outside these reads. Exercise
   explicit wrong verbs, suffixes, editor launch/status, run evidence,
   editable copy, cancellation, forged headers and invalid framing with
   exact existing refusals and zero dispatch. No UI, credentials or egress.
5. Add only `verify:web-console-reads` once to test, using tests/web_reads
   and the four named packages. Preserve pins, proofs and all prior gates.
   Coordinator owns diff and baseline checks, vetted checks of noko, webreads
   and webhost and serial reads, bootstrap and live environment gates.
   Record complete log paths and terminal exits separately for proof, model,
   replay, mutations and native checks. No verification or coverage claimed here.

## Implementation notes and limitations

* Without `--console-source` there is no console grant. The routes answer the
  default examples and read no store, also when `--store` is given.
* A run root without `--store`, or equal to the instance root, is a usage error.
* The drift comparison of the two receipt passes has a unit test. No test
  changes a journal between the passes of a running launch.
* The nonblocking partial-send path is not forced. The large-reply case uses a
  small receive buffer, which the loopback send buffer may still absorb.
* Allocation failure and response overflow in the host are not injected. The
  encoder overflow refusal is tested on the public encoder only.
* The `pending` session state is covered by unit tests only. The executable
  journey creates succeeded runs and one `failed` run stopped by its step limit.
* Extended ACL refusal and mount escapes of console grants have no fixture.
* The Lean theorem covers the append arithmetic, not encoding or IO.
