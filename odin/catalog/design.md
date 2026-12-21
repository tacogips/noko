# D39 workflow catalog · design and stage report

Riela noko-catalog-session-1, design proposal for independent review only.
The latest revision connects current-head validation to modeled batch
publication in response to the [independent review](design-review.md).
Pinned Lean checked the revised model. The Raven gate, independent review,
catalog implementation and consumer fixtures remain open.

## Invariant and scope

In one host-selected project and catalog authority a successful request
adds one immutable snapshot per changed workflow and one durable receipt
in a single commit. At most one distinct edit wins against a head. Reads
see a committed prefix. A selected execution owns the exact admitted plan
until drain. A later edit, restore or lost reply cannot redirect it.

Keep authored bytes in SQLite. A directory registry permits drift between
validation and use. Re-encoding JSON breaks lossless export and flowplan
identity. Content alone misses A → B → A. Distinguish these values.

* Snapshot = authority (random 16 bytes), ID, positive i64 sequence per ID.
  Zero means never registered. Even equal bytes and deletion advance it.
* flowplan.summary supplies revision (SHA-256 of exact source including
  embedded bases) and instance (also binds effective parameters), each 32
  bytes. Record compiler semantics tag 1. Unknown tags require explicit
  migration. Reject mismatched recomputation before use.
* Host identity, grants and route are independent. No stored definition,
  digest or request field confers launch authority.

## Proposed interfaces and ownership

One catalog package imports core, flowplan and planhost. Bind macOS system
libsqlite3 privately in a Darwin file. No ORM, new dependencies, provider,
HTTP, CLI or process imports. Preserve headless planhost → flowplan. Compose
in cmd/noko with typed callbacks into flowapi and a borrowed admitted plan
entry in planhost/cli. Keep file, read-only serve and runhost routes intact.
Do not edit flowplan, runhost, vendor or gates.

| Odin procedure shape | Contract |
| --- | --- |
| open(root: Verified_Root, mode: Open_Mode, a: mem.Allocator) → (Owner, Error) | Init publishes a fresh authority in trusted host state before committing SQLite. Existing requires that binding. Stable sole handle on one thread. |
| decide(head: Head, intent: Intent, facts: Facts) → Decision | Pure refusal or next metadata and action. Facts include exact target membership, ownership, claim, live pins and capacity. Used by real transactions and replay. |
| apply(o: ^Owner, caller: Caller, key: Request_ID, change: Change, a: mem.Allocator) → (Receipt, Error) | Tagged change. Fixed receipt contains key, action, global commit and ordered new head summaries. |
| read(o: ^Owner, caller: Caller, query: Query, a: mem.Allocator) → (Reply, Error) | Tagged owned page, detail, bytes, comparison or receipt in one read transaction. |
| select_plan(o: ^Owner, caller: Caller, expected: Snapshot, caps: fp.Capabilities, a: mem.Allocator) → (Selection, Error) | Require exact live head. Compile, admit and acquire the shared deletion fence before releasing serialization. Return owned fp.Plan, key, both digests and independent pin. |
| finish(s: ^Selection), release_reply(r: ^Reply), close(o: ^Owner) → Error | Finish on the run coordinator after worker joins. Release the plan and pin exactly once without an Owner. Finalize statements, close SQLite then release lock. |

Inputs borrowed through return. Owner and Selection move by convention.
Keep live selections in stable process-local slots. Check registry identity
and the nonwrapping slot serial before touching plan memory or closing a
pin. A selection has no SQLite borrow. No callback, output or execution under transaction.
Copy SQLite columns before step/reset. Bind TRANSIENT with checked i32
lengths. Finalize on all exits. Capture reply allocator, wipe temporary
source buffers, unwind partial allocations in reverse and zero failed
outputs. No references into argv, HTTP or statement storage escape.

## Behavior

IDs use flowplan ASCII [A-Za-z0-9][A-Za-z0-9._-]{0,127} excluding adjacent
dots. Exact decoded bytes, case sensitive. Reject reserved built-ins and
competing registrations. IDs never form paths. Host selects absolute project
root independent of cwd. For CLI import and update walk relative directory
components by descriptor. Reject empty, dot, parent, absolute, symlink and
nonlocal paths. Open the leaf with `openat(parent, leaf, O_RDONLY |
O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)`. Require a regular file
via `fstat` and a local filesystem via `fstatfs` on that descriptor before
the first read. A special file returns `Invalid_Input_File` (CLI exit 1).
Sample cancellation and the monotonic budget at I/O boundaries and before
retrying EINTR. Loop short reads to EOF or cap plus one and close each owned
descriptor once. Snapshot the whole batch before opening its write transaction.
Service takes bytes only. Export writes to caller output only.

| Change or query | Observable result |
| --- | --- |
| Import ordered (ID, bytes) pairs | Create only, all IDs never seen. Register/create use this operation. Duplicate IDs or one invalid member reject entire batch. |
| Update ID, expected, bytes | Whole replacement of live definition, same root ID. A fresh request advances even on identical bytes. |
| Restore ID, expected, target | Revalidate exact retained content snapshot of same ID. Append live copy with target provenance. Only this operation may cross a tombstone with its exact expected key. |
| Delete ID, expected | Require live, user-owned, unclaimed and no live selection for this ID even on older versions. Append a tombstone without bytes. Preserve historical reads. |
| List after cursor, limit | Live summaries ascending binary ID. Cursor binds authority, global commit and last ID. Issue only if more exist. Reject changed commit as stale. |
| Versions ID, before snapshot, limit | Descending including deletion. Exact exclusive cursor must exist for same authority and ID. Unknown gives Invalid_Cursor. Later appends cannot shift older pages. |
| Show or Export ID, optional snapshot | Default live head. Show kind, parent, restore target, commit, digests and projected graph. Explicit tombstone has metadata only. Export exact bytes without newline. |
| Compare ID, left, right | Two explicit content keys in one transaction. Return keys, digests, byte equality, longest common prefix length, maximal nonoverlapping common suffix length and both intervening byte strings. Base64 fragments can split UTF-8. Applying splice must yield right exactly. |
| Lookup request ID | Same authority and principal only. Immutable receipt or Missing. |

Import, update, restore, inspect, validate, content show and selection use
planhost.open once per candidate with nil bindings and host-derived caps.
Accept both closed flowplan masks with embedded inheritance, require defaults
for this profile. Preview agent requirements only with check permission.
Launch requires actual explicit driver grant. No external resolution, unknown
effect or command even on untaken arms. Copy summary.id and planhost.project
before fp.release. Verify hashes before export/compare. No payload reads
on metadata lists. Selection checks ID, tag and both digests then hands that
same plan to local.execute after closing the SQLite owner. One-off file runs
are invocation-private selections invisible to discovery and need no catalog pin. No global overrides.

Persistent starts require the journal owner to durably bind snapshot, source,
instance and admitted route before issue and protect live pins across restart.
Until that consumer exists refuse durable catalog start/resume. Never substitute
latest. Existing durable file execution remains separate.

## SQLite ownership and failure order

One SQLite owner at a time per private local store. Require trusted 0700
directories, fixed names including an internal numeric namespace for pins,
0600 files, stable device/inode, no aliases, hard links, symlinks or
untrusted writable ancestors. Validate lock, database and sidecar entries.
Hold exclusive nonblocking flock on a stable writer lock through recovery
and SQLite close. Each CLI operation and serialized catalog server request
opens and closes its owner. Competing opens during that interval get Busy.
The host protects the namespace against same-user tampering. Check path
identity before transactions.

### Initialization and authority recovery

`Verified_Root` carries checked descriptors for the configured store and its
independently selected private project configuration directory. Its versioned authority record contains the configured
project/store binding, database device/inode and fresh random authority.
Only local administrative Init can publish this record. An Init reply is
informational. Clients never supply the expected authority.

1. Under the writer lock, require no authority record or candidate database.
   Exclusively create and validate an empty database leaf and sync its
   containing directory. Publish the host record via complete write to a
   private temporary file, durable file sync, atomic no-replace publication
   and directory sync. Preserve any existing binding. If any step fails or
   its result is uncertain, stop before the SQLite schema transaction.
2. Initialize schema and committed identity in one SQLite transaction using
   the reserved authority. Confirm publication before success output.
   Reopen requires no postcommit host-state write.
3. Existing reads the trusted record afresh. Missing or malformed binding,
   absent candidate or different database identity fails closed. After path
   and sidecar checks, permit hot journal recovery under the writer lock.
   Check application ID, schema, objects and matching authority before
   writable use and recheck in transaction. An unbound empty file or a
   reservation without a committed catalog needs explicit operator recovery.
   Init cannot overwrite either file or mint a second authority. A fresh
   process uses Existing after a committed Init, even without the reply.

### Execution and deletion fence

Assign each registered ID an internal ordinal in 1–4096 in its creation
transaction. Retain it through updates, tombstones and restores. Under the
writer lock, open a dedicated close-on-exec descriptor to the ordinal's
validated regular pin file within the private pin directory. It may be
created exclusively on demand. A rolled-back or abandoned attempt must
leave no descriptor holding a fence. The host keeps the file stable after
creation for the store's lifetime.

* Selection acquires a nonblocking shared flock before releasing the writer
  lock. Transfer the owned plan and pin to the run coordinator. Close
  SQLite and release the writer lock before the first effect. On close
  failure dispose of the selection and refuse launch. Keep the shared pin
  through terminal status, cancellation and physical drain.
* Delete, after exact-head CAS validation, acquires a nonblocking exclusive
  flock on the same file under the writer lock. Contention returns
  `In_Use` without new history, counter or receipt. Hold the exclusion
  through commit or rollback. On rollback failure retain the fence and
  writer lock until the quarantined handle is closed. Receipt replay
  returns its original result before attempting the fence. Update and restore use the writer lock
  and CAS without acquiring the deletion fence.
* A process exit closes its pin descriptors. The finite execution's
  admission ends with that process. No successor may resume or publish it.
  External effects can remain ambiguous on process loss. Durable runs
  require the separate journal authority.

### Transactions

Use rollback journal DELETE, synchronous FULL, Darwin fullfsync, foreign keys,
trusted schema off, defensive mode and zero busy timeout. Verify settings.
Use fixed prepared SQL and bound scalars/blobs only. No URI, ATTACH, extension
loading, dynamic identifiers, shell or database input as commands. Reject
unexpected triggers/views, wrong column types, sizes and ranges. No raw
SQLite diagnostics in responses.

* Meta holds authority, schema and global commit high-water. Heads by ID hold
  sequence, ownership, claim and the unique permanent ordinal. Immutable history by (ID,
  sequence) holds parent, kind, restore key, commit, tag, digests and size.
  Separate content by same key stores one bounded blob per nondelete.
  Receipts unique by (principal, request) with unique commit and ordered
  results. Enforce checked constraints and foreign keys. No pruning.
* On reopen verify contiguous receipts from 1 to high-water, one-to-one
  correspondence of receipt items and history, per-ID chains and exact head
  maxima including tombstones and unique in-range ordinals for all IDs.
  Refuse inconsistent reservations as Corrupt.
  Never scan past payloads to allocate. Bad selected content gives
  Damaged_Snapshot. Physical SQLite corruption may disable the store.
* Request is client-supplied nonzero 16 bytes. Fingerprint SHA-256 over
  domain noko-catalog-1, authority, principal, operation byte (Import 1,
  Update 2, Restore 3, Delete 4), count, then ordered ID, expected sequence,
  target sequence and exact submitted bytes. Absent fields zero/empty.
  Prefix variable bytes and encode count with big-endian u32, sequences
  big-endian u64. Validate all key scopes before fingerprinting.

First detected fault wins within each step.

1. Help/shape, closed fields, canonical unsigned decimal and lengths before
   IO. Authenticate and authorize scope before file reads or existence
   disclosure. Validate IDs, cursor shape, duplicates and aggregate limits
   in order. Snapshot permitted inputs.
2. Check owner, cancellation, deadline, identity then BEGIN IMMEDIATE for
   writes. Recheck authority and receipt. Same fingerprint returns original
   receipt even after edits subject to current access. Different gives
   Request_Conflict. For fresh requests check each item in order for package
   ownership or pending claim, existence, expected head (Conflict returns
   authorized actual summary), deletion pin, target membership and integrity.
   No mutation of package rows. Reads check access and integrity left first.
3. Compile candidates in order preserving common diagnostics. Reject root
   mismatch or projection failure. Check quotas and overflow, reserve receipt
   storage. No candidate writes before whole batch passes.
4. Insert history and content, conditionally advance each head against old
   sequence requiring one affected row, advance global counter once, insert
   receipt. Recheck cancellation, deadline and authority before COMMIT.
   Roll back all precommit failures including allocation failure. Quarantine
   handle on rollback failure. No automatic retry.
5. Successful commit linearizes publication. Late cancel cannot undo it.
   Indeterminate commit gives Unknown with key. Quarantine, reopen and
   reconcile by receipt before retrying same request. Failed output may leave
   a prefix. Report Write_Failed with key, never undo or resubmit. Preserve
   uncertainty over cleanup errors. Reads linearize at first snapshot read.

## Proposed limits and adapters

One transaction at a time, no waiting queue, 16 live selections per process
(one per CLI run), 8 definitions per
import, 1 MiB each, 4 MiB aggregate. Paths 4096 bytes, principal 128 bytes,
pages 1–100 default 25. At most 4096 IDs including deleted, 65536 history
rows, 512 MiB main file by page limit plus journal space. Reject full without
eviction. Never increment past i64 max. Process one candidate plan at a time.
32 MiB temporary arena excluding retained plans, transport and SQLite.
SQLite value limit 2 MiB, cache target 4 MiB, indexed page queries.
8 MiB encoded request and response ceilings subject to smaller transport
limits. Checked subtraction before allocation. Five-second monotonic budget
between items and via SQLite progress handler. Regression expires. No promise
to interrupt kernel IO or commit. Stop admission then drain on shutdown.

Route noko workflow catalog VERB before workflow fallback in cmd/noko.
One descriptor table drives help, discovery, grants and admission. Lowercase
tags above plus inspect, validate and run. Init local administrative only.
Import repeated ID FILE pairs, update ID FILE, other verbs positional ID
then snapshot arguments. Use --expected, --request, --limit, --after and
--before-snapshot where applicable. Snapshot tokens authority hex/ID/decimal
sequence, never paths. Require expected for run and noncreate mutations,
request key on all mutations. Preserve strict launch group. LF-terminated
JSON except raw export and existing run output. Stable stderr code and
bounded compiler location/reason without source. Exit 2 usage, 1 domain/IO,
130 cancel, 124 timeout, 0 success.

Opt-in catalog mode for workflow serve. Preserve token-first flowapi entry
and loopback constraints. Typed GraphQL catalogList, catalogVersions,
catalogShow, catalogExport, catalogCompare, catalogReceipt, catalogInspect,
catalogValidate and mutations catalogImport, catalogUpdate, catalogRestore,
catalogDelete via same handlers. Decimal strings for i64, base64 exact bytes,
error extensions with compiler phase, path, step when available and reason.
Map authenticated context to read, source, author and delete permissions,
default deny. No role from variables. One request at a time, single root
field, no alias multiplication, validate whole selection and response bound
before mutation. Expose only granted descriptors. No server launch or file
reads from request paths. Exercise actual schema in process without network.

For audit, require a nonblank UTF-8 reason up to 256 bytes without controls
on all changes (--reason or reason). Append its length-prefixed bytes to
the fingerprint. Store with principal in the protected receipt, exclude
from listing and diagnostics. No automated approval by supplying a reason.

## Acceptance fixtures · all pending

* A — Public package consumer imports examples/workflows/fanout.json as A1
  and another ID atomically. Independently hash file bytes. Poison buffers,
  export byte for byte, inspect graph and defaults. Change one literal to B2,
  diff and reconstruct both ways. Two clients restore A1 and update B2 with
  the same expected head. Force both orders. One commit, one Conflict. With
  restore first A3 has A1 bytes and a fresh key. Versions before A3 returns
  B2 then A1 with limit one. Reject A1 expected even though digests match.
  Delete at 3, deny stale recreation, restore at 4 to 5. Check exact receipt
  replay after deletion, changed request, cross-ID cursor and wrong authority.
* B — CLI and schema run the same operations on separate synthetic stores
  with fixed test identities. Compare full exit/stdout/stderr and typed
  data/errors against independent goldens, including revision, instance,
  ordered edges, splice, cursor and failing step. Test duplicate escaped keys,
  duplicate IDs, malformed expressions, ambiguous branches, cyclic bases,
  missing dependencies, invalid fanout and unknown effects in unreachable
  nodes. Bad final member leaves no writes or launches. Count actual SQL
  changes and injected driver starts. Test denial before file access, path
  escape, swapped symlink, shell-like prompt as inert data, forged principal,
  oversized response, alias mutation, short output and lost acknowledgement.
  Compare advertised operations and reachable handlers both directions.
  Run the actual CLI with a valid first import member and a FIFO leaf with
  no writer. Under an owned child with bounded wait and reap, require
  normal exit 1 with `Invalid_Input_File` and unchanged heads, history,
  counter and receipts. A harness timeout fails the fixture. Repeat on update.
* C — Start the shipped `noko workflow catalog run` at A1. An explicitly
  granted synthetic fanout driver signals first issue and pauses at a
  barrier. While paused, require a second CLI invocation to commit B2 with
  `catalog update` against A1 and return its receipt. Require a third CLI
  invocation to refuse deletion with expected B2 as `In_Use`, preserving B2
  and the high-water. Verify an unrelated ID can be deleted. In a separate
  variant use the actual in-process GraphQL request entry for the edit.
  Complete children in reverse order and check old ordered output and the
  exact inputs observed by the synthetic driver. Compare A1 admission digests
  at the shared plan handoff using test-only observation while invoking the
  public command. A stale A1 run attempt after the edit fails before issue.
  The next admitted run at B2 sees its new digests and output. After drain
  delete B2 with the previously refused request key and verify one tombstone.
  Repeat with the import file absent. Exercise two pins of one ID, unrelated
  private file runs sharing an ID, stale/duplicate finish, cancel before
  drain, and fresh deletion after owned process loss. Separately hold the
  writer lock during a transaction and require Busy.

* D — Real private SQLite files and owned child process. Force exit before
  BEGIN, after each history/blob/head write including between batch items,
  after receipt, immediately before COMMIT, via SQLite commit hook before
  durable publication, after successful return and before/after reply.
  Also interrupt during commit and inject busy, full, sync/IO and rollback
  failures. Reopen twice under fresh owner. Before commit require old state,
  after success exactly new, during commit either complete state. Compare
  heads, all bytes, sequences, receipts and reservations. Reconcile same key
  exactly once. Verify second owner, alias, foreign schema and authority
  rejection. Damage unrelated payload then index separately (RC1). Count
  zero prior blob fetches for new work and reject corrupt allocation index.
  For Init, kill the shipped CLI after the durable reservation and before
  SQLite commit, then separately after successful COMMIT and before the
  first reply byte. A fresh CLI with only the configured project must refuse
  the first cut and open the second with the original authority and empty
  high-water. Reopen again. Present another initialized store at the candidate
  path with the trusted record intact and require refusal without mutation
  or adoption. Also exercise a same-authority copy on another inode and a
  mismatched authority on the bound inode in controlled fixtures. Inject
  reservation write/sync failure and require no committed schema. These
  fixtures exercise process loss. Physical power-loss behavior remains a
  platform assumption.
* E — At min, max and max+1 of each bound, check exact error, no wrapping,
  no leaked handles and no partial reply. Fail each allocation and statement
  in turn. Pair denial with missing file, stale head with malformed bytes,
  cancellation with commit success. Check debug and speed, package dependency
  helper, linked system library and external consumer. Keep real listener,
  CLI restart and durable journal proofs distinct from schema tests.
* F — P6 extension fixture, pending resolver. Package parent, local parent
  and shared child, competing origin, reserved built-in and missing grant.
  Change child between inspection and launch. Require retained approved
  closure or stale error with zero effects. Today reject unsupported external
  references. Preserve authored references, typed IO, origin digests and
  required grants when resolution lands. Never fetch during validation.

Independent review should prove by induction over commits that rejection
preserves state, success increments exactly affected sequences within i64,
restore copies only same-ID retained content, stale edits cannot win, deletion
preserves reservations, identical replay stutters and selections are immutable.
Model two IDs, two writers, three content values, two pins, bounded sequences
including exhaustion, request reuse, rollback, lost reply and reopen in Quint.
Record init, op, all inputs and independent safe predicate with named runs.
Rust-backend ITF replay through production decide and owner operations compares
every head, history, receipt, selection and refusal initially and after each
step. Lean/Odin differential cases and pristine-mutant-restored controls
remove expected check, deletion fence and receipt guard independently.
Require predicted semantic failure, preserve seeds and minimized regressions.
Models do not verify SQLite, allocator, FFI, OS durability or authentication.

### Proof arguments for the revised boundaries

**Batch publication.** The modeled request carries typed changes rather than
replacement rows. For a fresh request with counter capacity, staging checks
every change against the same current store. The batch rejects empty input,
duplicate IDs or any failed change. Update requires a live head. Restore
uses the current expected key and copies the exact retained, same-ID bytes.
Delete requires a live head and the writer's exclusive fence. All three
use the same checked advance, including ownership, claim and sequence
guards. Import requires an unreserved ID and starts at revision 1. A
tombstone keeps the ordinal and reserves the ID. Any accepted change
appends a revision whose key is absent from that ID's history.

The commit cut publishes those derived rows, one counter increment and
one receipt together. A precommit cut, replay or rejected batch returns
the old store. The publication and append lemmas compose at every step:
the next request reads the published heads, all retained entries stay
immutable and existing ordinals survive. In particular, after an update
wins, a batch containing a second update against the original head leaves
the heads, history, reservations, high-water counter and receipts equal
to the winning state. Fixture A still needs to establish that result
through the public consumer, and D still needs to establish crash recovery.

**Selection and deletion.** Initially no run holds a pin. Admission checks
the exact head and acquires its shared fence within one writer interval.
Closing the writer keeps that fence live. An edit appends history while
preserving the immutable selected plan and the ID's ordinal. Delete
requires exclusivity at that ordinal through publication, which cannot
coexist with a live shared fence. Finish releases only an exact live slot
after its borrowers join. By induction, every admitted borrower has its
original plan and guards against deletion until drain. The writer interval
ends before execution, so a paused run cannot itself block an edit. A later
admission checks the new head. This assumes independently opened file
descriptions and stable lock inodes.

**Init and reopen.** Before durable reservation there can be no schema
commit. Between reservation and schema commit, Existing refuses the
uncommitted identity after recovery. After commit, durable host state
already contains the matching binding, so reply loss does not change what
a fresh process can open. A different file identity or authority fails
the corresponding check. This argument assumes correct file and directory
sync ordering, SQLite recovery and an intact trusted namespace.

**Leaf admission.** Reading requires a regular local descriptor. The
nonblocking open of a FIFO with no writer fails or returns a descriptor
that fails the type gate. Since the write transaction follows successful
snapshotting of all members, either result preserves durable catalog state.

Extend the Quint oracle with distinct writer and pin lifetimes, shared pins
across clients, delete exclusion and pause/edit/new selection. Model host
reservation, schema commit and reply as separate steps with crash cuts and
substituted identities. Model the descriptor type gate with the native FIFO
fixture covering the syscall order. Extend Lean obligations with ordinal
preservation, unchanged admitted plan across edits, live-pin deletion
refusal, matching committed reopen regardless of reply, and no catalog
transition after input rejection. Keep the existing commit and replay
obligations. Require independent controls for retaining the writer through
execution, bypassing the deletion fence, publishing the reservation after
COMMIT, trusting candidate identity, removing nonblocking open and bypassing
the descriptor type check. The public fixtures must distinguish these
failures. [Catalog.lean](proofs/Catalog.lean) checks these arguments at the
design-model boundary. The evidence below records the remaining obligations.

## Sources and decision ledger

Resolve references.tsv paths under .raven/evidence.i6qdmf8k/noko/ at
a5e62e1aa6e2420f1a24de437dcba95ebf516340 and riela.tsv paths under
.raven/evidence.i6qdmf8k/riela/ at 627cecc50f3877a9713f8f1dfd81c9e1d657236b.
Archived instructions are historical evidence only.

* Noko design-docs/specs/design-config-db-workflows.md §§4–5,7,
  impl-plans/active/d39-02-sqlite-workflows-schema.md and
  d39-08-cli-workflow-commands.md map to crates/core/noko-store-sqlite/src/workflows/
  schema.rs, admission.rs, model.rs, history_bridge.rs and ephemeral.rs.
  Keep authority, ownership, batch rollback, pin protection and atomic
  history. D39-08 lifecycle fences deletion against active-session pins.
  Use a per-ID OS fence for finite local runs so the public CLI can commit
  an edit during execution. Retaining the writer prevents the overlap, and
  a dedicated service owner adds a lifecycle dependency. Reserve the
  authority outside SQLite before schema commit so a lost Init reply
  cannot strand the store. Replace generation 15 and TEMP overlay with explicit initialization
  and private plans. src/commands/workflow/versions.rs resolves the cursor
  by membership. Keep that property and explicit restore intent through CAS.
  crates/core/noko-workflow/src/instance.rs and crates/services/noko-server/src/workflow_ops.rs
  separate resolution from host authority. Use flowplan/inspect.odin,
  planhost/planhost.odin and view.odin, planhost/cli/cli.odin, flowapi/service.odin
  and cmd/noko/main.odin under odin for actual shared calls.
* Riela design-docs/specs/design-workflow-definition-store.md (including
  November drift amendment), design-mutable-workflow-registry.md,
  impl-plans/completed/mutable-workflow-registry.md and
  impl-plans/active/efficient-history-04-definition-history.md map to
  Sources/RielaWorkflowRegistry/WorkflowDefinitionService.swift and
  Sources/RielaCore/WorkflowDefinitionStore.swift. Keep pinned lookup,
  audit reason, conflict and diff. Replace automatic source sync with
  explicit import/update and compare to avoid silent execution changes.
  Reuse the open/validate/read order in odin/flowrun/host_darwin.odin,
  with a descriptor-relative no-follow leaf open. B checks FIFO refusal
  through the shipped CLI.
  impl-plans/progress/plans/root-data-dir-project-root-scoping.json,
  workflow-execution-working-directory.json and workflow-id-filesystem-safety.json
  are assignments.tsv progress evidence only. B tests independent cwd,
  explicit workdir and rejection before open.
* service.tsv catalog lines under Noko impl-plans/active/ include
  p6-server-http-graphql.md:830 superseded by mixed snapshots at 841–845
  and package HTTP at 853–856. Ingress 903→905 and corrections 969–971
  do not prove current admission. p6-plugin-host-catalog.md:853 leaves
  WO-5 parity open. 1162→1171 adds Gather recovery evidence, 1221–1223
  reconciles historical gates only. Compare Riela design-docs/specs/node-addon-catalog-and-chat-reply-worker/authoring-and-resolution.md:24–38.
  B/F cover discovery and grants. Plugin records, dispatch and mixed routes
  remain separate gates.

### Open migration outcomes

Read with docs/migration/runtime.md R1–R3, assignments.md, replacements.md,
capabilities.tsv and cli-differences.tsv. Rust ported status grants no Odin
acceptance. The triage command noko workflow versions --before-snapshot
belongs to A/B. GAP-FANOUT-01 and GAP-FANOUT-02 in issues.tsv require exact
reason and zero dispatch in B. GAP-P716C3A-01 requires history discovery
parity, GAP-P716B3-01 and GAP-P716B3-02 require export guard/help parity.
No history field filter or file-write flags advertised. All remain open.

Exact replacement and assignment IDs below name proposed consumers and
fixtures. No inherited exclusion. All tests and reviewer dispositions pending.

| ID | Consumer, fixture and remaining gap |
| --- | --- |
| vemna-feature:runtime-libs.md:RielaWorkflowRegistry | owner A/D, pruning and source reconciliation open |
| vemna-feature:delta-53f3a229.md:4.6 RielaWorkflowRegistry (4 files) | CLI A/B, prompt-specific edits and undo/redo open |
| vemna-feature:cli-4.md:Part A - task handover, retention, TTS, voice, worker JSONL, entry point | journal C, voice and retention across pinned run IDs pending |
| vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions | CLI/schema A–D, listener and restart pending |
| vemna-feature:cli-4.md:Part C - package manager, registry commands, history sidecars, improvement digest | owner D/F, package sync, asset round-trip and improvement pending |
| vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve | CLI A–C, self-improve and durable resume pending |
| vemna-feature:core-b.md:Detail: workflow model and validation (components 7-11) | compiler B, wider dialect pending |
| vemna-feature:core-b.md:Detail: persistence, definition store, history coding (components 2-6) | owner D, retention pending |
| vemna-feature:core-b.md:Detail: surface catalog, events, diagnostics, registry models (components 18-25) | schema B, events pending |
| vemna-feature:runtime-libs.md:RielaWork | journal C, handover pending |
| vemna-feature:delta-53f3a229.md:Workflow editor changes | editor A/B, stale save reload and selection pending |
| vemna-feature:cli-3.md:K4. Web workflow-editor runtime shell and assistant vendor resolution | editor B, host routing pending |
| vemna-feature:cli-4.md:Web workflow editor and configured-launch HTTP handlers | service B/C, configured launch pending |
| vemna-feature:delta-53f3a229.md:11.1 What the package is | package F, origin discovery pending |
| vemna-feature:delta-53f3a229.md:11.2 Workflow structure | resolver F, inherited closure pending |
| vemna-feature:delta-53f3a229.md:11.3 Runtime features relied on | runner C/F, package runtime pending |
| vemna-feature:delta-53f3a229.md:11.5 Use as a conformance fixture | service F, end-to-end fixture pending |
| vemna-plan:completed:p5-pkgmanager-sources.md | resolver F, package acquisition pending |
| vemna-feature:app-web.md:S7. Import, install, marketplace, default profile bootstrap | importer A/B, marketplace and bootstrap deferred |
| vemna-plan:active:p8-app-instance-importer.md | app importer A/D, profile migration deferred |
| vemna-plan:active:p8-app-discovery.md | app B, instance discovery deferred |
| desktop:workflow-detail | editor A, stale selection UI deferred |
| desktop:workflows | desktop B, paged presentation deferred |

Deferred.tsv app work stays open. Activation, checkout, consolidation, purge,
self-improvement and arbitrary bundle conversion are outside this increment.
RC1 D covers catalog reservations only. Pending runhost must launch a third
run without prior payload reads. RC4 C protects existing work. Scheduler
must race old timer and successor across transfer, loss and expiry, with
one occurrence effect and visible superseded loser. RC5 D reconciles local
commit only. External partial writes remain unknown until receipt. RC6 A/C
preserve provenance. Service rerun must reject stale success after a failed
replacement, name failed prerequisite and compare regenerated producer
receipts across CLI and GraphQL. RC2 questions, RC3 handovers and RC7 review
convergence remain with their respective consumers.

## Verification evidence

### Current-head publication revision

The Rust oracle in
`crates/core/noko-store-sqlite/src/workflows/history_bridge.rs:86–119`
binds guarded history updates and catalog writes in a savepoint. Riela
`Sources/RielaWorkflowRegistry/WorkflowDefinitionService.swift:665,724`
checks the expected version and maps a lost conditional commit to conflict.
`Sources/RielaCore/WorkflowDefinitionStore.swift:506–528` checks the head
again at the store boundary. The archived paths resolve under the pinned
trees in the source ledger. The Odin design retains its conditional SQL
update and one receipt per commit. The proof replaces arbitrary staged
rows with changes derived from current heads. Complete store equality on
refusal covers the case the prior isolated head theorem missed.

The model assumes the writer supplies a validated ordinal for new IDs and
holds the exclusive delete fence through commit. It also takes compiler
verification, authentication and the recovered commit cut as boundary
facts. Fixtures A/D still own RC1 reservation integrity, RC5 recovery
and RC6 provenance. Fixture C still owns RC4 pin behavior across the
real CLI writer interval. The catalog package check log was absent here.
Package, CLI, GraphQL and fresh-process checks remain pending, including
P6 discovery and ingress in B and resolution in F.

* The initial-proof command
  `MISE_OFFLINE=1 mise exec -- .raven/raven lean prove odin/catalog/proofs/Catalog.lean`
  exited 1 before compilation with `Permission_Denied` creating its
  private Lean output directory. Complete log
  `$TMPDIR/catalog-revision-initial-proof.2G3GKh2p`. The older
  `.raven/noko-catalog-initial-proof.log` applies to the reviewed proof
  that allowed stale publication. The authoritative gate is still open.
* Pinned Lean with warnings as errors, `#print axioms` for all 35 named
  theorems and the two-request regression probe exited 0. The audit
  listed only `propext` and `Quot.sound` where axioms were used.
  Both observations were
  `(some 2, [some [200], some [100]], some 1, 2, [2, 1])`,
  in head sequence, retained bytes, ordinal, high-water and receipt order.
  Complete log `$TMPDIR/catalog-revision-audit.wgg2WRe4`.
  Proof SHA-256 `8e2717de01366bbbf283cbc35001b7366c95b070bd9af9cd2262a393f8fb938c`.

### Earlier proof revision

The earlier review resolved the writer lifetime, Init reservation and FIFO
admission findings. This revision adds the Lean model and preserves the
reviewed runtime decisions. The coordinator's native `test:tui` baseline
exited 0. Complete log `.raven/catalog-tui-baseline.log`.

The 25 theorems cover exact-head admission and stale edits, same-scope
retained restore content, the writer interval and per-ID deletion fence,
plan and ordinal preservation across edits, and exact slot release after
drain. They also cover the reservation and committed-identity checks at
Init and reopen, the atomic precommit and committed recovery cuts, receipt
replay, conflicting request reuse, counter exhaustion and whole-batch
refusal after an inadmissible leaf.

The model takes compiler verification, host authorization, descriptor
classification, slot allocation and fence acquisition as boundary facts.
It abstracts the complete staged SQLite rows and the recovered commit cut.
Fixtures A–E still need to establish those facts through production code,
including actual SQL rollback, filesystem identity, lock and sync ordering,
physical drain, crash recovery and the CLI and GraphQL observations. The
current `mise run test:planhost` and `mise run test:flowapi` tasks exercise
their existing consumers. For RC1 and RC5, D remains the catalog crash and
restart fixture. For RC4 and RC6, A/C remain the provenance and pinned
execution fixtures. P6 catalog discovery, ingress and resolver coverage
remain pending as recorded in the source ledger.

* `MISE_OFFLINE=1 mise exec -- .raven/raven lean prove odin/catalog/proofs/Catalog.lean`
  exited 1 before compilation because it could not create `.raven/olean`.
  Complete log `$TMPDIR/catalog-design-proof.O1wSa7mx`. The command-stage
  Raven audit remains pending. The initial-proof and catalog check logs
  were absent at the start of this revision.
* `MISE_OFFLINE=1 mise exec -- lean -DwarningAsError=true odin/catalog/proofs/Catalog.lean`
  exited 0. Complete log `$TMPDIR/catalog-design-lean.BFXM3wuH`.
* Pinned Lean with `#print axioms` for each theorem on a disposable copy
  exited 0 and reported only `propext` and `Quot.sound` where axioms were
  used. Proof SHA-256
  `eb4f95e25f1eafcbe1eb8c0ca459775f510cdcc81caea5e93659387fd052986b`.
  Complete log `$TMPDIR/catalog-design-audit.Y7NsHnkZ`.

The independent verification stage owns product suites and approval.

### Re-review placement retry

The reviewed contract and proof arguments correspond to design SHA-256
`6528923ee32ad4e3c97a8b39d08da393632380e385d935a047b198b3ea05c09b`
before this evidence update. The re-review found the selection fence, Init
authority handoff and descriptor check sufficient. The remaining finding was
verification placement. `proofs/Catalog.lean` awaits the independent
design-approval step. The catalog record and check logs were absent.

The verification copy used the pinned toolchain and a fresh checkout-scoped
Raven output under the queue-private `TMPDIR`. Resolve the original output
with `.raven/raven home` and the Odin build root with
`python3 -B scripts/odin_paths.py` at the source root. Keep the source
checkout's existing output links and evidence in place. Run the existing
suite from the copy with `RAVEN_BUILD_ROOT` set to a writable directory
outside that copy. The suite needs the checked-in `.riela/workflows`
fixtures and read access to Git history for its archive task.

The first copy linked and installed Raven, then the suite exited 1 in
`test:design-gate` because the copy omitted `.riela/workflows`. Complete
log `$TMPDIR/catalog-design-placement-suite.yTjxh1yW`. The next copy
included the fixtures and had byte-identical catalog design input.

`MISE_OFFLINE=1 RAVEN_KEEP_TEST_SCRATCH=1 RAVEN_QUINT_KEEP_ALL=1 mise run test`
exited 1 in the second copy. Raven bootstrap, package dependency checks,
the design-gate fixtures and both 14-case offline adapter consumer runs
passed. The existing `test:tui` stopped while preparing its durable run
because the CLI returned `noko: workflow run: clock`. Complete log
`$TMPDIR/catalog-design-placement-suite.Gx1oJJY0`.

A focused reproduction with the same executable and a fresh store exited
1 with the same CLI error. The sandbox also denied the direct read of
`kern.bootsessionuuid` with exit 1 and `Operation not permitted`.
`odin/runhost/main_darwin.odin` requires that read for its native clock
and boot identity via `odin/flowrun/pool_darwin.odin`. Complete log
`$TMPDIR/catalog-design-clock-probe.k71DC8p2`. The full suite still requires
writable checkout-scoped Raven output and a placement that permits the
native boot identity read. Catalog package, CLI, GraphQL and restart
fixtures remain pending, alongside the independent approval and proof.

The pinned Python audit exited 0. All 436 Noko and 1,117 Riela indexed
sources matched. Complete log `$TMPDIR/catalog-design-placement-audit.IiBklaAH`.

### Earlier revision evidence

The revision reran the existing suite in the foreground with
`MISE_OFFLINE=1 RAVEN_KEEP_TEST_SCRATCH=1 RAVEN_QUINT_KEEP_ALL=1 mise run test`.
Exit 1. The sandbox denied the linker write to `.raven/raven-boot` during
`build:cli`. The suite did not reach tests. Complete log
`$TMPDIR/catalog-design-revision-suite.T1BGzPYR`. The catalog-specific
fixtures and machine-checked proofs remain pending. The design review and
approval artifacts were preserved.

The pinned Python archive and design text check exited 0. All 436 Noko and
1,117 Riela entries matched their indexed hashes. The text check confirmed
the three revised boundary descriptions and checked for trailing whitespace.
Complete log `$TMPDIR/catalog-design-revision-audit.gYa4S4TZ`.

### Prior design evidence

Foreground from checkout root, queue-private TMPDIR. Complete log paths
use the queue variable for portability. No generated proofs or code.

* MISE_OFFLINE=1 mise exec -- python -B - read both TSVs and compared
  SHA-256 of every mapped file. Exit 0, 436 Noko and 1117 Riela, zero
  mismatches. Full log $TMPDIR/catalog-index.70HO7mKP.
* MISE_OFFLINE=1 mise run test exited 1. Full log
  $TMPDIR/catalog-suite.zzH1Gdlu. build:cli linker denied opening
  .raven/raven-boot under the sandbox. No suite pass. Existing
  odin/planhost/tests.md records admission, replay and CLI checks,
  odin/flowapi/check.py covers the existing service. Neither establishes
  catalog coverage. Catalog proof, package, linked CLI, GraphQL and process
  restart checks all await implementation and independent gates.
* MISE_OFFLINE=1 mise exec -- python -B - checked report mentions for
  9 catalog assignments, 5 catalog deferrals, 15 workflow replacements
  and both catalog service plan filenames, plus trailing whitespace.
  Exit 0, full log $TMPDIR/catalog-review.cC5ZZ5CJ. A mise cache write
  warning did not affect the read-only check. This verifies inventory
  coverage only.
