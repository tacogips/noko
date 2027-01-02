# Local run journal on Darwin

Design proposal and stage report for noko-runstore-session-3. Scope is one
private local store, one owning process and serialized operations. The journal
is the sole durable run authority. The catalog can rebuild its projection.
This document proposes the contract for review. No implementation, proof,
command acceptance or review approval is claimed.

## Invariants

1. For each reserved ID there is either no published run or exactly one
   selected history H. H starts with an immutable header at revision 1.
   Every accepted append preserves the entire previous header and record
   prefix and adds exactly one runstate.Record at expected + 1.
2. Only a live exclusive owner comparing the exact identity and selected
   revision may publish. A losing comparison, stale handle or rejected
   transition changes no committed bytes. At most one winner per predecessor.
3. Acknowledgement implies a synchronized file and directory entry. Before
   publication a crash leaves the previous history. Across publication
   without acknowledgement either complete history may survive. An
   unvalidated or unavailable head confers no authority.
4. Executable replay equals folding runstate from create through every
   selected record with the original admitted inputs. A failure exposes
   no partial workspace. Neither replay nor catalog access launches work.
   Terminal receipts remain fixed. Uncertain dispatch never becomes an
   automatic retry.
5. Only fixed metadata crosses the journal boundary. No definition text,
   prompts, outputs, credentials, paths, provider errors or workspace images.

Assume a trusted coordinator and private namespace, cooperating processes,
local storage with exclusive flock, same-directory crash-atomic replacement
and honored file and directory barriers. Reject unsupported storage. Verify
these assumptions on the target volume before claiming power-loss safety.
Checksums detect accidental damage under the collision assumption. They do
not authenticate a malicious owner or detect rollback of an entire valid
store without an independent checkpoint. Clients retaining a revision and
digest must enforce that checkpoint. No external exactly-once guarantee.

## Consumer boundary

Use one package with private codec, pure comparison decisions and Darwin
I/O in separate files. Import ../runstate (rs), ../flowrun (fr) for the
actual plan and nested types, base/core including crypto/sha2 and system
calls. No new dependency. Flowrun already brings adapter and Miko transitively.
No direct driver, CLI, service, catalog, SQL or Raven runtime imports in
production. Keep runstate independent of storage. Unlike flowrun/run.odin's
self-driving sched_issue loop, only rs.prepare decides the next change.

Public operations below specify argument order and results. All owners are
caller-allocated, initially zero, address-stable and noncopyable by contract.
Validate self address, owning PID and live generation on each call before
using descriptors. Use a process-wide checked increasing u64 generation
per acquisition, never reuse on release or wrap. Require the returned token
on every operation including close. Never send tokens across processes.
One coordinator thread serializes use including teardown, with no reentry.

| Operation | Contract |
| --- | --- |
| acquire(out ^Owner, trusted_root_fd, expected_device_and_inode) → token or error | Pin a private root and take the store lock. No implicit path lookup or fallback. |
| create(owner, token, header rs.Header, binding, out ^rs.Workspace) → commit result | Require an admitted matching plan and rs.create. Reserve a new ID and publish revision 1 only on absence. |
| inspect(owner, token, identity, checkpoint?) → Summary or error | Validate the selected image structurally, return copied identity, revision, chain digest and terminal metadata if present. Mark as metadata only. No blob reads or claim. |
| rebuild(owner, token, expected_header, checkpoint?, binding, read_result, ctx, a, b ^rs.Workspace) → head, stamp or error | Validate and replay the entire selected revision. Return one of two distinct unpublished buffers and a stamp bound to owner generation, identity, revision and digest. |
| append(owner, token, stamp, current ^rs.Workspace, binding, sample rs.Sample, command rs.Command, record rs.Record, scratch ^rs.Workspace) → commit result | Require current from this owner's successful create/rebuild or last acknowledged swap, immutable until return. Recompute rs.prepare and require Prepared and exact record equality. No caller-selected replacement state. |
| close(owner, token) → status | Revoke first, invalidate outstanding stamps, release each descriptor once in reverse order. A second close cannot close a reused descriptor. |

Create leaves its output unpublished until success. Each cursor gets a
fresh checked u64 sequence in the stamp, even for a rebuild at unchanged
revision. Refuse exhaustion. Enforce the recovery gate inside append, with
only the private recover path and trusted Clock_Lost stop allowed through.
Reject caller-supplied internal Exhausted unless the actual prepared
transition produces it at the revision bound.
The coordinator owns workspace integrity. Bind the live cursor to its address
and stamp, invalidate on another create/rebuild, allow only one active cursor
per owner. A failed rebuild discards its cursor. Use inspect by known ID for
catalog refresh, keyed by (identity, revision, digest). The future catalog
supplies the list of reservations and handles missed notifications. It cannot
authorize a write, infer a missing run from a cache miss or turn a metadata
summary into an executable result.

Binding borrows an immutable admitted ^fr.Plan and independently verified
rs.Identity. The trusted host compiles from the same frozen source it hashes
with SHA-256 and hashes a canonical nonsecret policy including compiler and
dialect version, semantics and launch constraints. Compare both digests,
run ID and all header limits and times on open. A plan pointer alone cannot
prove this association. Keep plan and binding alive and unchanged through
the cursor lifetime. A changed definition or grant requires fresh admission.
The journal grants no provider access.

The host calls rs.prepare with the committed head, exact revision, trusted
sample and command. Forward only Prepared and its canonical record to append.
Reuse the candidate buffer as scratch for validation after copying the record
by value. Borrow command and sample unchanged through both preparations.
Take command.payload as agent success bytes only for a canonical Complete/Success
of an agent, after checking the ticket against the live dispatched key
before plan indexing. Require the host to durably stage immutable protected
bytes by (identity, ticket, attempt, Ref) before append. Recheck exact size,
fr.text_valid and SHA-256 against the matching success receipt. All other
records use empty replay bytes, including a completion normalized to Stop.
Do not stage or hash a losing payload. As a final pre-write check run
rs.apply_record with those replay bytes into the same disjoint scratch.
Orphans confer no rights. A failed stage leaves dispatch unresolved.
Read_result(ctx, key, ref, dst) returns count and status, with exact EOF,
at most 4096 bytes, no retained slices. Missing, changed and unavailable
results block rebuild distinctly. Regenerate literal, pass and joined text
through rs. Terminal metadata remains inspectable without the blob.

Only Committed returns the successor stamp and permits swapping workspaces.
Only a newly acknowledged Dispatch record for the matching key under
continued ownership permits one launch, after the host's final authority
and cancellation checks. Do not infer dispatch from the requested command.
On reopening a nonterminal head require rs.prepare(Recover) before ordinary
work. Gate the cursor until that change commits or the store itself observes
Idle from Recover with no active entries (provide recover(owner, token,
stamp, sample, scratch) using the bound head and plan). Allow trusted stop
for clock loss. Reserved work gets fresh attempts, outstanding dispatch
retains uncertainty even under timeout or cancellation. Terminal heads
remain read-only. No launch on recovery. Stop issuing, signal and physically
join owned jobs before voluntary transfer. After a crash assume prior
workers may survive. Never transfer an old launch permission.

## Version 1 bytes

One complete image per run. Logical append uses copy-on-write replacement.
This trades bounded prefix copying for one selection point. An in-place
append with EOF as commit cannot distinguish an acknowledged truncated
suffix from an interrupted write. A second mutable head file needs another
recovery protocol. SQLite remains a catalog option outside this package.

Use unsigned little-endian integers, raw byte arrays, no padding or native
struct dumps. Concatenate fields in listed order. SHA means SHA-256 over
the exact concatenation, with no implicit terminator. Check length before
reading or slicing. All magic strings below are eight ASCII bytes.

| Region | Encoding |
| --- | --- |
| Header, 144 bytes | `NOKORUN1`, version u16=1, frame size u16=1088, Identity, limit u32, start_ms, deadline_ms, stall_ms as u64, SHA of preceding 112 bytes. Call this hash D1. |
| Each successor, 1088 bytes | `NOKOREC1`, version u16=1, body size u16=1042, reserved u16=0, body below, Di = SHA(D(i−1) followed by these 1056 bytes). |
| Final seal, 80 bytes | `NOKOEND1`, selected revision r u64, Dr, SHA of these 48 bytes. Require physical EOF. |

Identity is run_id u64, definition[32], policy[32]. Ticket is run_id u64
then serial, step, wave, item u32. Key is Identity, Ticket, attempt u64.
Ref is size u32 and hash[32]. Receipt is Ticket, attempt and revision u64,
disposition byte, output Ref, failure byte. Terminal is Identity, revision
u64, cause byte, decisive Key, used u32, highest_attempt u64, sink Ref,
two uncertain Keys and uncertain_count u32.

Body is Identity, expected, revision and now_ms u64, event (op byte, Key,
outcome byte, reason byte), two issued Keys, issued_count u32, two closed
Receipts, closed_count u32, has_route byte, route (kind byte then next,
worker, join, n, c u32), Terminal. Sizes sum to
96 + 107 + 212 + 160 + 22 + 445 = 1042. Encode both slots even when empty.
The following lists assign consecutive bytes starting at zero, independent
of future Odin enum changes.

* Operation — Reserve, Dispatch, Progress, Complete, Stop, Poll, Recover.
* Outcome — None, Success, Failed, Internal, Out_Of_Memory, Cancelled, Timeout, Lost.
* Stop reason — None, Cancel, Clock_Lost, Internal, Out_Of_Memory, Exhausted.
* Cause — None, Succeeded, Failed, Step_Limit, Timeout, Cancelled, Stalled, Ambiguous, Exhausted, Internal, Out_Of_Memory.
* Disposition — Absent, Success, Failure, Unlaunched, Uncertain.
* Route — Sink, Local, Fanout. Boolean — false, true.

Reject unknown tags before conversion, counts above two, nonzero unused
slots/absent fields, mismatched identities or revisions, invalid ticket and
reference bounds, noncanonical encoding, records after terminal and a
nonterminal at rs.MAX_REVISION. Use rs.header_valid. Structural checks do
not establish route correctness. Require exact production replay for that.
Read the seal independently from the pinned file end. Require 1 ≤ r ≤ 4096
and exactly 224 + (r−1) × 1088 bytes, maximum 4,455,584. Compare retained
checkpoint at its own prefix, reject missing or divergent prefixes. Never
accept a shorter valid-looking prefix on failure.

## Ownership and commit order

1. Host supplies a trusted, already provisioned directory capability opened
   component by component from a trusted anchor with no symlinks, dot
   traversal or user-chosen database paths. Open an independent directory
   description via openat of dot, directory-only, no-follow, close-on-exec.
   Check expected device/inode, effective uid, 0700 and private access
   including ACLs. Use a permanent regular zero-length owner.lock in that
   directory, created exclusively if absent. On existence open without
   truncation. Check all files by fstat, same device, owner uid, 0600,
   no extended grants, one link, regular, no-follow, nonblocking and
   close-on-exec. Reject special entries by no-follow stat before open and
   compare pinned identities after open. Never chmod or repair on rejection.
2. Take flock exclusive nonblocking once on the verified lock description.
   Busy returns immediately with one bounded failure observation. Verify
   the name still identifies the locked inode and sync new lock and root
   before use. Never unlink, replace, duplicate or inherit the lock.
   Reject calls after fork, close inherited copies without unlocking the
   parent and prevent descriptor inheritance by workers. Recheck lock and
   directory bindings before mutation and publication. A private namespace
   excluding concurrent uncooperative edits is essential. Advisory locking
   cannot fence a hostile same-uid renamer.
3. Use exactly 16 lowercase hex digits of the nonzero u64 ID as a directory
   name. Exclusive mkdirat 0700 reserves it, fsync root before publication.
   Verify directory as above against its pinned parent. Existing directory
   always fences reuse, including an empty interrupted reservation. No
   prune, delete, repair or reuse API. Missing journal under a reservation
   returns Incomplete, never a fresh run. Never hydrate unrelated histories.
   Require a dedicated case-sensitive namespace or verify exact spelling.
4. For append verify live token, cursor and binding, then pin journal once,
   verify identity/header, full chain, seal and exact EOF. Compare expected
   revision and digest with this selected head, rs.head_revision and record.
   Reject wrong identity before stale revision, then frozen/limit, then
   invalid transition. No mutation on mismatch. Rebuild streams the same
   pinned image via rs.rebuild with seal revision, one Next per successor
   and a single End only after chain and EOF verification. Reject Failed,
   missing or extra records. No caller-visible head on any error.
5. Under lock, handle only the fixed staging name pending. An abandoned
   regular private staging file within the cap may be unlinked after
   validation of the selected image and name binding. Never promote it.
   Reject unsafe staging entries. Create pending exclusively, 0600, read/write.
   Copy validated header and frames through pinned descriptors, checking
   the chain again as copied, omit the old seal, and write the validated
   frame and new seal as one adjacent tail of 1168 bytes. Creation writes just header and seal. Loop positioned I/O
   on positive short counts, advance by actual count, cap consecutive EINTR
   at 16 retries, reject zero progress, premature EOF, impossible counts and
   all other errors. Check offsets in u64 before conversion. Read back and
   verify candidate size, bytes against intended digest and seal. fsync
   candidate and require Darwin F_FULLFSYNC for stable media. Check close
   once before publication. Never retry close on a possibly recycled fd.
6. Recheck owner, source and candidate name identities and expected absence
   on create. Same-directory renameat pending to journal selects the change.
   fsync the run directory and complete the volume flush through a retained
   regular file on that volume before acknowledging. Require successful
   barriers also on reopen before exposing an observed but previously
   unacknowledged selection. A failed barrier never silently downgrades.
   Directory operations use pinned parents throughout. No provider call,
   job wait or user callback inside publication.
7. Return Committed only after these barriers. Before rename, a known
   failure is NotWritten for the journal (a reservation may remain).
   Conflict reports stale comparison with no write. From attempted rename
   through lost reply treat any indeterminate result as Unknown. Also
   invalidate on ownership loss or descriptor ambiguity. Poison the owner,
   discard candidate and cursor, drain, close and reacquire. Never retry
   blindly. Resolve against the exact old and proposed revision and chain
   digests, including as prefixes of later history. A different successor
   is a conflict. Missing or damaged committed data blocks use. Never fall
   back to pending, truncate, quarantine on transient I/O or synthesize
   success. After definite success a later close error is a separate
   cleanup failure and cannot undo the commit.

Every inspection, replay, rebuild, resolution and evidence read closes the
image and then the run directory, each once, before it publishes a result,
verdict or cursor. A failed close after a sound read is IO: no head, stamp,
summary or revision, and a resolution stays Unresolved. An earlier failure
keeps its own reason. A definite write is never undone by a close.

Return a closed reason plus phase and bounded revision/offset, no OS text.
Distinguish Invalid, Busy, OwnershipLost, Policy, Unsupported, Missing,
Incomplete, IdentityMismatch, Stale, Frozen, Limit, Corrupt, MissingResult,
BadResult, IO, Cancelled and UnknownCommit. Count contention at the host
even on acquire failure. Check cancellation between frames and before
publication, finish determining commit once publication starts. Blocking
kernel calls have no hard wall-time guarantee. No abandoned helper thread.

Bound one operation to two caller-owned rs.Workspace buffers ≤512 KiB each,
≤64 KiB additional fixed working storage including codec, hashes, rs.Record
and result buffer, ≤5 owned descriptors (root, lock, run directory, selected,
pending). No history-sized allocation. At most 4095 transitions and 256
successful agent result reads per replay. Append uses at most three full
image passes including readback. At most two images per reserved run during
replacement, plus filesystem overhead. Total runs and retention belong to
host quotas. Wipe borrowed-result scratch and failed or retired workspaces
before reuse. The host releases plan and buffers after all borrows end.

## Proof and executable checks required for review

Neon owns proofs/Runstore.lean and independent design review. Define histories
as a header and finite list, a selected option, a private candidate and a
single live owner. Treat canonical decoding, collision resistance, deterministic
rs.apply_record, cooperative locking, rename and barrier semantics as explicit
premises. Separate native checks for those premises from theorems.

* Prove by induction over the prefix that an accepted fold at r contains
  exactly r−1 contiguous identity-matching successors, with unique revisions,
  and equals repeated production transition semantics under the stated
  correspondence. Base case is create. In the step require exact predecessor,
  strict successor and full decision equality. Prove prefix composition,
  deterministic repeated replay, terminal absorption and rejection with no
  published partial head, including missing End and surplus input.
* Prove the CAS preconditions necessary and sufficient for a valid prepared
  extension under ownership. A second append at the old revision cannot win.
  Revocation invalidates old tokens even without a revision change. Prove
  reservation monotonicity and non-reuse. Check unsigned bounds before
  addition, multiplication or subtraction, including revision 4096.
* Prove preservation through arbitrary stage, short write, sync, select,
  acknowledge, crash and reacquire steps. Short writes advance a private
  prefix only. Selection requires completeness. Before durable selection
  crash takes the old or permitted new image, after acknowledgement it
  preserves the extension or a later prefix extension. Unknown gives no
  dispatch permission, replay emits zero launches. No new axioms or admits.
* Model two contenders, no run through at least three successor revisions,
  reservation, dispatch, completion, lost ack, ownership transfer, stale
  replies, terminal and corruption. In Quint record previous state, operation,
  inputs and outcomes, cover before/after cuts and both unknown resolutions.
  Check bounded safety with a stated depth and witnesses, exercise seeded
  Rust Quint traces and replay through public Odin calls comparing every
  observable including owner, head, receipts and effect count. Report actual
  bounds and seeds. Keep generated adapters fresh. Retain minimized failing
  regressions under tests, other artifacts under .raven. Compare independent
  Lean vectors to native decisions. Remove predecessor equality, skip a
  barrier and permit replay launch separately in disposable copies. Require
  the predicted named failure between clean and restored passes. Translators,
  compiler, OS and tools remain trusted. No theorem certifies a filesystem.

### Native integration matrix (all pending)

Use a separate importing consumer, real fr.plan_compile and rs.prepare,
rs.apply_record and rs.rebuild. Check imports with the package dependency
helper requiring runstate and forbidding cmd, flowapi and vendor/raven for
production. Use tracked allocations, debug and speed, isolated local roots,
owned subprocesses, pipe barriers, bounded watchdogs and mandatory reap.
Record exact identity, revision, attempt, ordered receipts, cause, disposition,
launch count and exit at each boundary. A timeout cannot count as a kill test.

| Fixture | Intervention and independent observation |
| --- | --- |
| T1 format | Independent golden header, all event tags, two-slot wave, terminal and seal. Truncate at every byte of a small image, flip every field class, append junk, duplicate, reorder, skip, splice runs, replace with an older sealed image against a checkpoint. Recompute hashes for malformed tags/counts, impossible route, receipt, key or post-terminal change. Assert precise structural or replay failure and no partial head. Test revisions 1, 4095, 4096, 4097, maximum plus one byte and sparse over-limit file before allocation. |
| T2 contention | Two independently exec'd helpers target one root through distinct descriptors, race acquisition then same expected revision. Hold winner through acknowledgement. Observe Busy with one failure count, release then stale conflict. Kill owner and reacquire. Exercise copied, recycled and forked handles, stale token at unchanged revision and late completion after Recover. Exactly one committed successor and no loser launch. |
| T3 storage | Substitute symlink at every component including lock and pending, hard link, FIFO, directory, device, permissive mode, wrong uid, alias and name swap at validation barriers. Assert bounded rejection, no referent modification. Inject transient open/read/close errors, disk full, zero/short I/O and EINTR at every phase. Verify no quarantine, stale descriptors, leaks or spin. Scan image, names and diagnostics for fixture secrets. |
| T4 cuts | Kill a separate writer before and after mkdir, root sync, each frame/seal write, file sync, rename, directory sync, final flush and ack for create, Reserve, Dispatch, Complete and terminal. Reopen independently twice. Assert absent/reserved before initial selection, old before rename, complete new after successful rename on process kill, either whole image for simulated pre-barrier storage loss and new after ack. Inject sync and rename errors and lost reply. No silent fallback or duplicate launch. Distinguish process death from actual power loss. |
| T5 replay | Rebuild after every transition, reverse fanout completions, interrupt after one accepted sibling, renew only reservations, reject prior attempts, verify exact ordered join and single sink. Kill after Dispatch before receipt, assert unresolved effect and zero relaunches. Race cancellation, deadline equality, clock regression and last revision. Corrupt or remove agent blob, change policy or definition, verify metadata availability separately from executable refusal. |
| T6 reservation and projection | Reserve two IDs and an abandoned third, corrupt unrelated history, create a fourth with zero old payload reads. Refuse collisions, malformed target reservation and resurrection. Drop index notification, refresh by ID twice, observe one committed summary and no pending bytes. Fail index update without undoing commit. |

## Migration evidence and outstanding consumers

Start at docs/migration/README.md, runtime.md R2, implementation-order.md
and recovery-cases.md. Archived instructions are historical evidence only.
Map references.tsv paths to .raven/durable/evidence.diar1eba/noko/
(a5e62e1) and riela.tsv paths to .raven/durable/evidence.diar1eba/riela/
(627cecc). Paths in each row below are relative to the indicated tree.

| Tree and indexed documents | Source comparison and decision |
| --- | --- |
| Noko design-docs/specs/{design-workflow-runner,design-node-stall-recovery}.md and impl-plans/active/{p4-session-store,p4b-02-noko-session-contracts,p4b-03-noko-store-sqlite-extensions}.md | crates/core/noko-session/src/{store,claim,publication,inbox,contracts}.rs separates claims and publication. crates/core/noko-runner/src/runner/execution/{claimed_launch,local_fanout_settlement}.rs pins launch and child results. Preserve this through runstate's complete records and attempt fences. No automatic stall nudge or inbox persistence. |
| Noko impl-plans/active/{d39-10-cli-run-session-task-commands,d39-13b-tests-session-task-gc-services,d39-14-d39-e2e-regression-suite}.md | crates/core/noko-store-sqlite/src/{tx,journal,attempt_proof,root_recovery,payload,definition_history,manager_control,backend_events}.rs groups transactions, immutable evidence and reachability. Replace SQL transactions here with sealed publication. Preserve identity independently of payload. Catalog history, manager messages, backend events and family GC remain separate. |
| Riela design-docs/specs/shared-session-store-contention.md and impl-plans/fresh-run-identity-hydration.md | Sources/RielaCLI/CLIWorkflowSessionStore.swift:375–400 reads identities and tombstones. Sources/RielaCLI/BoundedSessionStoreIO.swift bounds caller wait but can abandon a blocked thread. Choose exclusive collision checks, immediate Busy and owned synchronous I/O. T2 and T6 count calls and reads. |
| Riela design-docs/specs/design-work-runtime-consolidation.md:74–86 and impl-plans/completed/ssg2-02-fragment-hydration.md:51–52,86 | Sources/RielaCore/SQLiteWorkflowRuntimePersistenceStore+{SessionFamily,NestedInvocations}.swift groups publication and reservations. DeterministicWorkflowRunner+{Recovery,RerunCarryover}.swift in that directory distinguishes resume and derivation. Keep typed reference verification and all-or-nothing load, with no historical fragment schema or implicit carryover. |

**Recovery cases.** RC1 contributes T6. Catalog pruning, damaged allocator
index refusal and runhost's third launch remain open. RC2 has no waiting
question or answer event in rs.Operation. Reject unsupported plans upstream.
Atomic consumption, superseded answers and duplicate CLI/service replies
across restart await that model and host. RC3 contributes T5 stall and
attempt fencing. Overflow, handover, provider retries and usage accounting
remain consumer work. RC4 contributes T2 and T4 ownership transfer.
Scheduler occurrence deduplication, visible loser and remote lease tests
remain open. RC5 contributes T4 and T5 unknown dispatch and expiry.
Partial provider writes, throttling, elapsed time across reboot, physical
join and reconciliation require runhost and connectors. RC6 contributes T5
provenance and stale delivery. A frozen timeout cannot be resumed as a
fresh attempt in current runstate. Authorized safe read retry, two-artifact
derivation and failed prerequisite checks await the relevant consumers.
RC7 preserves immutable identity only. Source and dependency attestations,
command exits, review convergence and invalidated approval across restart
require a future typed record and publication gate. None of RC1–RC7 closes here.

**Service.** In service.tsv the records gate in Noko
impl-plans/active/p6-plugin-host-catalog.md at 392, 518, 581, 625 and 751
raises revision encoding, descriptor races, hot journals, sync injection
and cross-process interruption. T1–T4 replace Swift encoding and VFS/WAL
experiments with fixed revisions, pinned I/O and explicit crash checks.
issues.tsv GAP-P705C-01, GAP-P705C-03 and GAP-P705C-04 (historical lines
738, 754, 762) require pinned writes, policy versus transient diagnosis
and bounded contention reporting. Dedicated service owner, deletion CAS,
query limits and cache rebuild remain open. Dispatch at
impl-plans/active/p6-server-http-graphql.md:903 precedes owned ingress at
905 and citation corrections at 969–971 covering owner snapshots and rerun
fences. Plugin dispatch at 1162 precedes durable Gather at 1171–1174 and
gate reconciliation at 1221–1223. Preserve the trusted versus uncertain
restart distinction. Catalog selection, authenticated entry, mixed-route
dispatch, replay ancestry, provider and build gates still require independent
service.md checks. Historical passes confer no Odin acceptance.

**Parity.** capabilities.tsv rows `vemna-feature:core-a.md:9. Runtime session model and store`,
`vemna-feature:cli-3.md:S5. Session execution lock, id reservation, retention guards`
and `vemna-feature:cli-4.md:Live session persistence during a run` motivate
T2, T4 and T6. Retention and actual host progress remain pending.
`cli:session list`, `cli:session resume`, `cli:session continue` and
`cli:session rerun` need the live catalog and host. cli-differences.tsv
lists uncatalogued `noko gql` leaves inspect-session, session, session-health,
session-progress and workflow-session. Compare discovery and actual authorized
CLI and GraphQL observations after restart before advertising them.
deferred.tsv keeps `subsystem:RielaApp` and
`vemna-feature:app-web.md:S5. Single-instance lock and local control channel`
in shell and control journeys. A journal lock cannot establish either.

### Replacements and unresolved outcomes

Each applicable exclusion in replacements.tsv is reassessed under
replacements.md. All rows below are open. Fixtures are requirements,
with no passing runstore fixture yet.

| Exact historical ID | Consumer and fixture still required |
| --- | --- |
| subsystem:CRielaSQLite3 | Runstore T4 torn transaction and reopen, no shim dependency. |
| vemna-feature:runtime-libs.md:S3: CRielaSQLite3 system-library shim (not ported) | Runstore T2 and T4 prove one winning owner and durable reopen independently of ABI. |
| vemna-feature:runtime-libs.md:SQLite access: current state and Go driver choice | Runstore T3 and T4, catalog conditional write and interrupted sync. Driver choice retired. |
| vemna-feature:runtime-libs.md:Risks and hard parts: RielaSQLite, RielaMemory, RielaJavaScript, RielaVersion | Runstore T1 and T4 cover version and recovery only. Memory and expression consumers need separate regression fixtures. |
| vemna-feature:runtime-libs.md:RielaSQLite, RielaMemory, RielaJavaScript, RielaVersion | Runstore T1 rejects unknown format, catalog must reload history and separately exercise memory and evaluator behavior. |
| vemna-feature:core-b.md:Detail: persistence, definition store, history coding (components 2-6) | Runstore T5 plus catalog revision restore after interrupted update. |
| subsystem:CRielaXML2 | Storage importer must reject malformed and oversized XML without mutation. Journal accepts no XML. |
| vemna-feature:services.md:Component: CRielaXML2 (libxml2 module map) - dropped | Service importer must repeat malformed and oversized XML fixture across reopen. |
| vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions | Catalog and service publish fanout, edit during execution and compare old and new pinned revisions on reload. |
| vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve | Runhost and CLI validate, inspect and launch the same catalog fanout, then resume after edit. Version and improvement paths remain open. |
| cli:gql | Service discovery and authenticated session queries after restart, including stale revision denial. |
| cli:bot resume | MainBot topic consumer resumes one paused topic after reopen with isolated authority. |

## Stage status

Static documentation checks using pinned Python 3.13.18 exited 0.
Complete log at `.raven/noko-runstore-session-3-design.log`. Checks covered
14 indexed source hashes, 12 replacement IDs including all storage rows,
format arithmetic and presence of RC1–RC7.

Initial design. No prior runstore directory, review, tests or
.raven/noko-runstore-check.log existed on entry. The earlier runstate
review.md approved the kernel. Its .raven/noko-runstate-check.log records
exit 0 for the session-2 checks including proof recheck, dependencies,
native none/speed, Quint, trace coverage, consumer and build. See
odin/runstate/tests.md for scope. Those checks cover in-memory recovery.
They establish no file durability. The interrupted historical repository
suite is incomplete. The current mise test task includes live loopback
in odin/flowapi/check.py, so the no-network design stage excludes that
suite. No gate has been changed. Runstore proof, implementation, T1–T6,
full suite and independent reviews remain pending. Only the designated
command and review gates can accept this package.
