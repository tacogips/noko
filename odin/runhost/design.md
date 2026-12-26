# Durable local workflow commands on Darwin

Design and stage report for noko-runhost-session-6, proposed for review.
Only the local R2/R3 join is in scope. No previous runhost design, review,
tests or .raven/noko-runhost-check.log was present. All implementation,
proof, process and acceptance checks below remain pending.

## Safety contract

* The only executable head is the fully validated journal under one live
  runstore owner. Its runstate workspace contains the only flowrun scheduler.
  An index, request file, result, worker slot or replayed event cannot issue work.
* For every actual start there is a unique earlier acknowledged Dispatch
  for the same identity, ticket and attempt, made by this acquisition.
  The start consumes that permission once. A crash can leave more dispatches
  than starts. A dispatched key without a trustworthy receipt can never launch again.
* Each accepted completion matches one current dispatched key. Its receipt,
  route, budget, ordered join and possible terminal decision become visible
  together. A losing reply changes no head, payload file or live slot.
* Terminal evidence is immutable, including decisive and uncertain keys,
  even if output, cleanup or subsequent commands fail. Physical resource
  ownership lasts through join, independently of logical revocation.
* No launch permission survives a process. Neither recovery nor elapsed
  time restores spent steps, ownership, a consent bit or a provider grant.

### Command boundary

In odin/cmd/noko/main.odin branch before the existing workflow fallback.
After `noko workflow` accept these tails, with the durable prefix in this order.

    run --store ROOT --run-id ID [--pause-uncertain] [--max-steps N] [--deadline-ms N] [GRANT] FILE
    status --store ROOT --run-id ID
    cancel --store ROOT --run-id ID
    resume --store ROOT --run-id ID [GRANT]

ID is canonical unsigned decimal 1..max(u64), checked before multiply/add.
ROOT is an existing absolute private directory. GRANT is flowrun's entire
`--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]`
group. Use fr.decide for the run suffix and for grant-only parsing with a
fixed dummy operand after rejecting non-grant tokens. Preserve its syntax,
path/model checks, option order within suffix, defaults and bounds. No
duplicates, equals forms, empty values, extra operands, input on resume,
budget overrides or environment defaults. Sole --help for each new verb
and run --store --help print its usage with LF before I/O. Keep run --help,
every run without leading --store, serve, inspection, discovery and other
commands on their existing paths, including malformed standalone tails.

Proposed package interface (names descriptive, types owned by their package).

| Operation | Contract |
|---|---|
| runhost.process_main(verb, tail) → int | Install CLI I/O and call execute(request, platform, allocator, out: ^Report) after pure parse. Use the same typed validation for non-argv callers. |
| Request | Operation enum, root and file strings, u64 ID, u32 limit, u64 deadline duration, optional borrowed fr.Grant. Only Run accepts file and limits. |
| Report | Value status union of syntax/preflight error, storage error with phase and coordinates, pending request, or committed view. View copies rs.Identity, revision, digest, used, highest attempt, up to two rs.Active, rs.Terminal and up to 256 receipts in serial order. Explicit structural-only variant carries store.Summary when hydration fails. No borrowed output. Fill caller-provided storage. |
| Platform | Borrowed context with snapshot, signal, wait, boot and elapsed clock operations and fr.Host start/join. Production binds native storage internally. Test barriers observe boundaries without selecting outcomes. |
| advance(session, rs.Sample, rs.Command) → decision and commit status | Private serialized proposal and publication below. Only this path exposes a one-use launch decision. |
| deliver(session, envelope, bytes) → accepted, stale or error | Private settlement path for native workers and package tests. Envelope holds acquisition-local slot generation, owner token, full rs.Key, dispatch revision and typed outcome. No CLI accepts fabricated results. |

Expose two pure decisions for the coordinator and external replay.
`consume_start(^Right, observation) → bool` checks the acknowledged
Dispatch key and revision against the current live slot, acquisition and
stamp, authority, ownership check, cancellation and remaining budget.
Right holds key, owner token, slot generation, dispatch revision and a
spent bit. Mint privately only from the successful append below. Mark
spent before returning true, discard on refusal or revocation. Never copy
a live right. `matches_reply(slot, active, envelope) → bool` requires
that spent right, the same acquisition and slot generation, a matching
dispatched active entry and an outstanding unreaped reply. These value
comparisons alone give no access to native starts or journal writes.

Use compact LF-terminated JSON on stdout for durable views. Freeze goldens
in tests. Fixed field order is id, definition, policy, revision, digest,
used, highest_attempt, active, receipts, terminal. Encode unsigned values
as decimal strings, hashes as lowercase hex, enum names as lowercase
snake case. Key within this identity is [serial,step,wave,item,attempt].
Active rows include key, phase, reservation_revision, dispatch_revision,
last_progress_ms. Receipt rows include key, revision, disposition, failure
and output [size,hash] or null. Terminal is null or cause, decisive key
or null, sink ref or null and ordered uncertain keys in an object.
Identity, revision and counters on that object come from the enclosing
view. Never flatten ambiguity to ordinary failure or infer success from
an empty active set. No raw payloads, paths, child errors or secrets.
Standalone output stays verbatim. A structural fallback prints only id,
revision, digest, terminal (including its own identity and counters) and
verification="structural", plus an error on stderr and exit 1.

Status exits 0 on a verified view even for a failed run. Run and resume
use 0 for success, 130 for cancelled, 124 for timeout and 1 otherwise.
Cancel exits 0 only for confirmed Cancelled, 1 for another winner or
unconfirmed request. Pending prints {"cancel":"requested"} and LF.
Other failures use stderr only, `noko: workflow VERB: CODE` and LF, usage
2, otherwise 1. Use fr.code_text or lowercase store reason and phase,
with distinct binding, clock and result errors. Unknown commit includes ID,
previous and proposed revision/digest (null predecessor on create).
Ignore SIGPIPE, handle short writes and EINTR, report write_failed once,
never rerun for reporting. Cleanup failure also exits nonzero and preserves
the committed view. Help and usage touch no store.

## Persisting the inputs needed to reopen

Use runhost → runstore (st), runstate (rs), flowrun (fr), base/core and
Darwin system interfaces. Keep host file helpers private. No reverse imports,
new driver, database, service, dependency or change to existing proofs.
Use st.acquire(&owner, root_fd, device, inode) on a fresh stable owner.
Walk ROOT componentwise from / using no-follow directory descriptors,
reject dot components, aliases, truncation, NUL and paths over 1023 UTF-8
bytes. Verify exact spelling, device/inode and named binding again at use.
Assume trusted ancestors and cooperating same-user processes. Require local
storage, effective UID ownership, exact 0700 root and host directories,
0600 regular single-link files and verified absence of extended grants.
Match runstore metadata, ACL and name checks even for busy cancellation.
Use relative no-follow, nonblocking, CLOEXEC opens, fstat and no-follow
name checks before and after I/O, same device, bounded exact EOF, no
following links, special files or case aliases. Reject unsupported checks.
Keep the lock throughout execution and drain. Other writers and status
return Busy immediately, with one diagnostic. No lock file deletion.

1. Run reads FILE once with fr.Cli_Host.snapshot, compiles the exact
   bytes via fr.plan_compile, checks all agents including untaken routes,
   validates grant, provisions memory and arms signals before creating
   anything durable. Reject absent consent on agent plans and reject an
   unnecessary grant on durable agent-free plans. Authorizing the executable
   trusts it. No claim of sandboxing or immutable executable contents.
2. Under lock check absence of both the 16-lowercase-hex run directory
   and sibling h-IDHEX. Refuse any collision or uncertain lookup. Reserve
   h-IDHEX by exclusive mkdir and sync root. Neither directory can ever
   be reused, including after partial creation or retention. This pair
   of names is the per-ID reservation index. No directory scan or reading
   other runs. Never delete reservations or repair a broken one on open.
3. In h-IDHEX write immutable source and binding before st.create. Binding
   is eight ASCII bytes NOKOHST1, st.encode_header (144 bytes), 16 boot
   UUID bytes, 32-byte grant fingerprint, SHA-256 of preceding bytes.
   Strict exact length, version and checksum. Definition is SHA-256 of
   source. Grant fingerprint hashes a presence byte then executable, cwd,
   home and model in order, each u32 little-endian byte length then exact
   bytes (absent group hashes only zero byte). Never store grant strings.
   Policy hashes ASCII noko-local-v1/runhost-1/claude-code/deny-all/no-tools
   followed by fingerprint, boot UUID, limit u32, start, duration and stall
   u64 little-endian. Bump version on compiler, routing, join, timing or
   admission semantics changes. Header uses original monotonic elapsed
   milliseconds, duration and stall_ms=0 (no progress channel in this driver).
   Fail on clock acquisition failure at creation. Verify rs.header_valid.
4. Use exclusive creation for immutable files. Loop through short transfers
   with bounded interruptions (16), verify exact contents, sync file,
   F_FULLFSYNC, sync parent and full-sync a pinned file again, check close
   and revalidate names and metadata. No readers of incomplete writes
   except a concurrent cancel, which must reject incomplete binding.
   Failure leaves inert debris. st.create owns the separate journal
   namespace, reservation, selection and barriers. Only successful create
   installs revision 1. No worker starts on any failure.
5. Status, resume and uncontended cancel decode binding, check requested
   ID, recompute policy, inspect with st.inspect and verify source digest,
   recompile frozen source, then st.rebuild with that exact expected header,
   st.Binding{plan,identity}, inspected revision/digest as checkpoint,
   Result_Reader and two distinct buffers. Preserve valid structural
   metadata if source or results fail. Never call it executable. No
   fallback to a changed FILE. Missing binding blocks lookup explicitly.
   Checkpoints protect this operation. Whole-root rollback, removal of
   both reservations and hostile same-UID substitution need independent
   trusted evidence and are outside the storage assumption.

Agent results live only under h-IDHEX as r- plus SHA-256 hex of the
canonical full key and Ref (run u64, definition and policy, ticket run
u64, serial/step/wave/item u32, attempt u64, size u32, hash, integers
little-endian). Write only for a canonical agent Complete/Success after
proposal and before append. Require exact size, text_valid and digest.
Use the immutable barriers above. A collision fails closed. Result_Reader
checks key identity, bounds, name, bytes, hash and EOF into borrowed dst
and returns count and st.Reason, distinguishing Missing_Result, Bad_Result,
Policy and IO. No reentry. Store validates against command bytes and
replays with the reader. Regenerate pass, literal and join results through
rs. Orphans never authorize acceptance. Source and results can contain
sensitive text. They remain private plaintext until separate retention,
outside journal, reports and traces.

## Coordinator and failure order

Reuse fr.Host and the actual host_darwin.odin agent_job through a small
flowrun execution interface shared with standalone. Expose a native
Cli_Host factory with caller-owned allocator context and an effect pool
with begin(effect, grant, remaining budget), take_ready, request_stop
and join operations over existing Job storage. The pool may use Runner
as stable backing for job.owner, grant, clock and stop, leaving its
scheduler unused. Never call fr.run, issue_ready or standalone settle
inside durable execution. Preserve standalone mapping and checks. Carry
one additional worker evidence bit for durable use, true only on verified
adapter success with complete cleanup. Keep agent_job the sole adapter
caller, using fresh per-job authorization, actual step/node IDs, run ID
and serial, scoped HOME/PATH, NoTools, Deny_All and the original limits.
Connect worker stop to native signals and the coordinator's atomic flag.

1. Status returns after rebuild without recovery or mutation. On terminal
   return the frozen view for every operation, without consent or launches.
   On nonterminal resume check a fresh complete matching grant for any
   plan with agents before permitting continuation. A grant mismatch or
   omission cannot replace a reservation. Allow safety-only recovery
   without a grant when cancellation, expiry, clock loss or dispatched
   work guarantees a terminal decision. Cancel has no launch path.
2. Use Darwin continuous elapsed milliseconds including suspend, with
   kern.bootsessionuuid checked against the pinned UUID. Use checked
   conversion and a common clock for coordinator and worker remaining
   time. Never add duration to start or reset the origin at resume.
   Unknown continuity on a rebuilt head requires rs.Stop(Clock_Lost)
   through st.append, the explicit recovery-fence exception. Use last_ms
   and set sample.cancel when cancellation also applies. Otherwise call
   st.recover exactly once on a rebuilt live head with the current sample
   (cancel=true for cancel). Idle retains head and stamp after store
   revalidation, Committed installs scratch and successor, Unresolved or
   error stops. Recover replaces only reserved work with fresh attempts,
   preserving ticket charges and siblings. Any dispatched entry freezes
   ambiguity unless cancellation, timeout or stall wins first. Never
   append Recover directly. A new create needs no takeover.
3. Sample at each boundary and at most 20 ms apart while waiting (subject
   to blocking OS calls). Include signals and request marker. In order,
   validate ownership, exact cursor and identity, terminal and full worker
   key before payload access. rs.prepare handles cancellation, lost or
   regressing clock or elapsed >= duration, stall, recovery ambiguity,
   then requested operation and final revision exhaustion. Do not turn
   heartbeat, polling or worker creation into Progress. Stop on missing
   trusted observations. No synthetic success or retry.
4. For every ordinary operation copy the Prepared record by value from
   rs.prepare(head, plan, identity, stamp.revision, sample, command,
   scratch). Idle changes nothing. Frozen returns evidence. Discard stale
   replies, abort on other rejections. Stage only winning agent bytes.
   After staging resample before publication, re-propose if a stop now
   wins and leave losing staged bytes inert. A new stop proposal uses
   Poll or Stop with empty payload. Call st.append with the
   same token, stamp, head, binding, sample, command, record, reader
   and scratch. Do not abandon a selection in progress. Linearize races
   at the sample for the acknowledged record. A signal arriving during
   publication is considered at the next boundary. Swap head and scratch
   and install successor only on definite success. Branch on the canonical
   committed event and terminal, never on the requested operation.
5. Service recovered Reserved entries first in ticket order. Otherwise
   Reserve while capacity permits. Only rs drives fr.sched_issue including
   whole-batch affordability. Copy rs.reservation_input and IDs into a
   free stable slot before workspace reuse. Commit Dispatch for that
   exact key, including literal, pass, fail, child and join. Require a
   newly acknowledged nonterminal Dispatch, exact successor cursor,
   rs.worker_slot in Dispatched phase at this dispatch revision, matching
   unspent slot generation and current grant. Check continued ownership
   with st.inspect against stamp and compare_head, recheck root binding,
   then sample cancel and remaining time immediately before consuming
   the start right. No intervening coordinator operation. On stop commit
   Poll or Clock_Lost and withhold start. Dispatch already counts as
   potentially effected. Neither a duplicate callback nor replay mints
   a right. A later cancellation can revoke an admitted job, never undo it.
6. Literal/pass submit Success with empty payload, fail submits Failed.
   Start each agent once through the pool. A definite start=false means
   no worker and Complete/Internal. Publish done with release, observe
   with acquire, prefer lower item among simultaneously ready replies,
   join before reading the final outcome. Keep the reply outstanding
   until taken for settlement. Copy the envelope captured at
   issue, never reconstruct authority from a reply's slot number. Compare
   owner, generation, key, dispatch revision and live phase against the
   current head before indexing plan or bytes. Use the latest expected
   head for settlement, since a sibling may have committed meanwhile.
   Verified valid agent text yields Success. Missing, malformed, truncated,
   oversize, transport, process, cleanup and other unverified post-start
   outcomes yield Lost unless the boundary already freezes cancellation
   or timeout. Preserve uncertainty even on a locally observed error.
   No charge refund, fallback route or automatic retry.
7. rs.prepare Complete uses production fr.plan_route and sched_settle_*
   and rs ordered slot assembly. Advance only after append. Poll while
   awaiting workers, recheck stop before new issue, drain ready jobs
   between fills. Idle with no active worker, reservation or ready work
   on a live head is a defect, Stop/Internal. Terminal, ownership loss,
   storage errors and unknown commits revoke the pool and drain it. A
   failed result write or append leaves the last known Dispatch unresolved.
   Never write a compensating failure against a doubtful head.
8. On Unknown_Commit keep predecessor and candidate coordinates, discard
   cursor, drain, close poisoned owner and reacquire once. Use resolve_initial
   or resolve as appropriate. Report Selected, Not_Selected, Conflict or
   Unresolved with the original unknown error. No launches even on Selected.
   An explicit subsequent operation must inspect and rebuild. After abrupt
   loss only the validated selected journal counts. A pending file is
   never a receipt. Report storage phase, distinguish Busy, policy, IO,
   corruption, missing/incomplete, identity and stale. No destructive repair.

### Live cancellation

When st.acquire reports Busy, cancel alone may place one empty, exclusive
0600 file named cancel under the verified existing h-IDHEX after validating
its binding and matching journal directory existence. Sync as above, accept
an existing identical valid marker idempotently. This is a monotonic request
against a never-reused ID. It carries no authority to write the journal.
An invalid marker or uncertain lookup blocks launches. Check it on takeover,
before reserve, before and after dispatch commit, while waiting and before
settlement. On observation signal pool stop and drive cancellation through
the same sampled transition. A concurrent success already past its sample
can win. A marker left after terminal has no effect. The requesting process
retries acquisition up to 50 times at 20 ms intervals, returning requested
on continued contention. If acquired, follow normal cancel including
terminal comparison. A crash after marker creation is handled on next
resume or cancel. Never signal another process by PID. No background
owner or implicit resurrection.

### Limits and release

One coordinator, one pinned plan and source up to 1 MiB, 128 nodes and
steps each, 256 transitions and 256 charged tickets. Two stable heap
workspaces of at most 512 KiB each. Store streams at most 4096 revisions,
4,455,584 bytes per selected or pending image. Each append may scan and
rewrite the full bounded prefix. At most 256 agent blobs of 4096 bytes per
run including abandoned success staging (no second staging after loss).
Eight indexed items, width two. Two nonmoving job slots with independent
196633-byte input buffers and 4096-byte outputs. Cap each adapter stream
at 1 MiB and 4096 events. Stream the report with fixed buffers and checked
writes. No allocation proportional to polling time or historical run count.
Reject counter overflow before arithmetic. Slot generations increase once
per assignment and never wrap. Store tokens are process-local. Persistent
fencing comes from exclusive ownership, CAS and full keys with monotone
attempts, never from comparing process-local counters across restarts.

Use explicit allocator and defer on each acquisition. Preallocate session,
report, pool and buffers before creation or recovery. Workers use thread-safe
or independent allocators. Keep plan, grant, contexts and slot input alive
through physical join. No worker borrows a workspace. Release adapter
outcome once with its allocator after copying. Retire only the matching
joined slot after settlement or drain. Signal stop, join and destroy all
started workers exactly once, wipe secret buffers, close owner with token
before destroying its borrowed plan/workspaces, close descriptors once,
release plan and allocations, restore signals. Preserve copied report
through writes. Checked OOM before create has no effect. On live head use
Stop/Out_Of_Memory when safely possible. Never free a live borrow to meet
a timeout. OS cleanup failure cannot certify child death.

A release that does not succeed is never retried and undoes nothing. A busy
cancellation places no marker after a probe that did not close, and a family
handoff that did not close keeps the marker and reopens nothing. `noko session
reconcile` and `prune` stop with `release failed`: facts read by such a session
authorize nothing, and confirmed rows, removals and kept rows stay reported.
`git-finalize` turns only success into failure and adds `cleanup_failed` on
standard error. The typed usage read returns no totals and `Unavailable`.

## Review and executable obligations

Neon proof target proofs/Runhost.lean. Specify the relation between
committed prefix, live generation, pending start right and consumed keys.
Prove by induction that only matching acknowledged dispatch adds a right,
start consumes it, revoke/reopen removes it and recovery cannot restore it
for an effected key. Prove stale delivery stutters, terminal absorption,
uncertainty excludes retry, cancel priority and guarded remaining time
within unsigned bounds. Include nonvacuous start and acceptance witnesses.
Assume reviewed rs and st contracts. Filesystem barriers, compiler, adapter,
threading and actual clocks need separate evidence.

Model two owners, two items, bounded attempts and time in model.qnt with
init, step, independent safe and directed _run witnesses for cuts, races,
duplicates and refusal. Record all inputs and observed outputs. Replay
Rust-backend Quint ITF through production Odin decisions from a separate
consumer. Compare every initial and post-step key, phase, revision,
permission, launch count, receipt, join and terminal. Keep minimized
failures in tests. Require Lean/Odin differential vectors and pristine,
single-mutant, restored controls for missing acknowledgement, stale attempt,
double consume, reordered join and expiry equality. Require intended
semantic failures. No proof edit or gate relaxation. Verify dependencies
from runhost and cmd/noko, both native modes with tracking allocator,
existing workflow and standalone gates and mise run test. Record final
statuses, full logs, tool pins, seeds and source revision. Only independent
command and review gates can accept this stage.

### Process fixtures required before acceptance

Build actual odin/cmd/noko in debug and speed. Use the existing flowrun
offline scripted Claude protocol with explicit absolute fixture paths,
private HOME, no credentials, bounded pipes and a parent that owns,
terminates and reaps every test process. Test-only compile-time barriers
may pause or inject an envelope into deliver in the same executable.
No runtime test switches in release. Repeat normal routes against the
unmodified release binary. Compare full exit/stdout/stderr, independent
start records, exact stdin/argv/environment, selected revisions and
receipts after two reopens. Use rendezvous, never sleep as evidence.

| Case | Required observation |
|---|---|
| A Admission | Standalone goldens including help and fanout, durable literal and both agent branch arms. Malformed untaken edge, unsupported question, invalid options, missing/partial grant and OOM give zero launches. Edit original file after create. Resume uses pinned bytes. Missing consent, changed executable path/model, altered binding/source or unsupported semantics cannot launch. |
| B Reservation | Kill after create, after Reserve and immediately before Dispatch. Status is read-only. Race two resumes. One owner wins, old reserved attempt replaced once without another charge. Inject old same-ticket reply before and after the new reply and duplicate success after slot reuse. Compare unchanged revision, payload count and one real start. Mutate every key field, generation and revision independently. |
| C Ambiguity | Kill just after Dispatch acknowledgement before start, after actual start, after result sync before Complete and after receipt commit before reporting. First three reopen as dispatched then freeze uncertain on resume with zero additional starts. Last replays accepted evidence once. Exercise lost reply, bad protocol, held pipes and failed cleanup. Resolve both sides of rename and lost acknowledgement, including create. |
| D Ordered fanout | Width two, reverse completions and repeat equal items with distinct index outputs. Verify actual overlap and one exact escaped join prompt. With width one crash after child zero commits and child one reserves. Resume only one, retain zero. With a dispatched sibling instead require uncertainty and no join. Race faster failure against held sibling. Test batch budget below width, eight items, ninth rejection and 256 charges. |
| E Cancellation | Second CLI while driver blocked, duplicate markers, crash before observation, SIGINT/TERM/HUP, cancel before Dispatch, between commit and start, before settlement and after success. Assert winning cause, Unlaunched versus Uncertain, unchanged terminal bytes after late reply, no subsequent start and joined groups. Exercise Busy status and request timeout without false confirmation. |
| F Storage and time | Seed two runs and retained deleted ID, corrupt unrelated payload, count zero prior reads on third launch, refuse reuse and malformed target reservations. Corrupt selected frame, remove or swap same-length blob, wrong root, ACL, alias, symlink, hardlink, FIFO, contention, short I/O, full disk, failed sync and EPIPE. Assert phase and structural evidence where available. Fake suspend, boot change, regression, exact expiry and u64 extremes. No renewal or post-expiry start. |
| G Lifetime | Poison input after copy, reuse workspace during outstanding job, fail each allocation/start with a live sibling, duplicate and late delivery during drain, compare descriptor/thread counts, balanced releases and zero raw payload in diagnostics and journal. |

## Migration evidence and open journeys

Read docs/migration/README.md, runtime.md R2–R3, implementation-order.md
and recovery-cases.md against the current production interfaces above.
Archive root is .raven/durable/evidence.9sl63on6/. N paths below resolve
under noko/ at a5e62e1 and R paths under riela/ at 627cecc. Numbers are
one-based TSV lines including header. Pinned Python 3.13.18 SHA-256
comparison of all twelve document rows below exited 0. Complete log
`.raven/noko-runhost-session-6-design.log`. This checks source identity
only. Archived instructions and historical passes are evidence only.

| Index and source paths | Decision and discriminating observation |
|---|---|
| references.tsv N140 impl-plans/active/d39-10-cli-run-session-task-commands.md, N282 impl-plans/active/p4-session-store.md, src/commands/session/resume.rs, crates/core/noko-session/src/{claim,publication}.rs, crates/core/noko-store-sqlite/src/{tx,journal}.rs | Replace SQLite transaction and session spellings with the existing exclusive journal and latest-head comparison. Keep expected snapshot and generation checks. B and C must show one owner and atomic receipt advancement. Session families and export remain open. |
| N281 impl-plans/active/p4-runner-nested-fanout.md, crates/core/noko-session/src/local_fanout.rs, crates/core/noko-runner/src/runner/execution/{claimed_launch,local_fanout_settlement,recovery}.rs | Rust fences declaration drift and distinguishes orphaned handover. Recompile only pinned bytes, fence by attempt, retain accepted siblings and refuse displaced dispatch. D covers local batches. Nested and external children remain open. |
| N19 design-docs/specs/design-node-stall-recovery.md, N279 impl-plans/active/p4-node-stall-recovery.md | Preserve explicit timeout, stall and unknown distinctions. Automatic nudge and handover can repeat effects. F checks nonrenewal. No automatic escalation or new watchdog here. |
| riela.tsv R125 design-docs/specs/design-work-runtime-consolidation.md lines 74–86, R670 impl-plans/fresh-run-identity-hydration.md, Sources/RielaCore/SQLiteWorkflowRuntimePersistenceStore+SessionFamily.swift | Separate reservation and launch. Use collision checks on permanent names instead of loading every session. B and F count actual starts and prior reads. No chat outbox or family enumeration. |
| R44 design-docs/specs/design-fanout-dependency-waves-and-change-evidence.md, R390 impl-plans/completed/bounded-fanout-join-workflow-execution.md, Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift | Preserve authored order and bounded overlap in D. Flowrun batch barriers remain. Dependency waves, failed-branch repair and Git evidence need separate support. |
| R120 design-docs/specs/design-wall-clock-deadlines.md, Sources/RielaCore/DeterministicWorkflowRunner+Recovery.swift | Swift distinguishes resume and rerun. Continue only the original run, bound sleep-inclusive elapsed time to a known boot and fail closed on lost continuity. F covers expiry. No derived execution. |

**Service gates.** service.md and service.tsv:63 map references.tsv N314
impl-plans/active/p6-server-http-graphql.md:903 to dispatch. Lines 905–909
add owned ingress and capacity before Start. Lines 969–971 correct owner
snapshot and rerun fence citations. Reserve resources before starting,
keep custody through drain and test B/E. service.tsv:111 maps N312
impl-plans/active/p6-plugin-host-catalog.md:1162 to dispatch. Lines
1171–1174 document durable Gather with trusted stop versus refusal on
uncertain stop. Lines 1221–1223 reconcile build gates. C/D retain that
distinction. Records rows 77,91,101,102,109 (plugin lines 392,518,581,
625,751) inform pinned handles, sync faults and contention in F. No
service owner, authenticated GraphQL entry, mixed routes, catalog,
provider, replay or release gate is accepted here.

### Recovery-case ledger

Current checks listed here are package sources, not new execution results.
All lettered process fixtures and all GraphQL comparisons remain pending.

| Case | Current package checks | Consumer boundary |
|---|---|---|
| RC1 | runstore/reserve_test.odin, inspect_test.odin and replay_test.odin cover permanent names and damaged history | F verifies fresh CLI isolation and refusal on damaged reservations. Catalog pruning and index rebuilding remain open. |
| RC2 | runstate/takeover_test.odin and runstore/fanout_reverse_test.odin cover replacement and ordered acceptance | A rejects questions, B/D preserve siblings. Waiting, redisplay and concurrent answer consumption across CLI/service remain open. |
| RC3 | runstate/admission_test.odin and consumer/clock.odin check progress and expiry | B/C/F reject late or ambiguous retry. Redacted smaller-prompt retry, cost accounting and watchdog remain open. |
| RC4 | runstore/ownership_test.odin checks local exclusivity only | B tests competing owners. Timer occurrence transfer, supersession receipts and remote leases are outside local execution. |
| RC5 | runstate/cuts_test.odin, runstore/cuts_test.odin and recovery_test.odin check interrupted proposals, uncertain selection and takeover | C/E/F require real loss, cancellation and elapsed budget. Connector partial writes, retry-after and reconciliation remain open. |
| RC6 | runstate/rebuild_test.odin and runstore/replay_test.odin check bound replay | A/B/C check resume without replacement of accepted work. Timed-out read retries, derived provenance and cross-surface reuse remain open. |
| RC7 | runstate/revocation_test.odin covers fencing only | No review publication, finding convergence or approval reuse in this dialect. Exact revision and command approval tests remain with review consumers. |

### Inventory disposition

capabilities.tsv lines 166–168,186,250–252,257,587,696,1492,1500
motivate the workflow run, session resume/status and local fanout cases
A–F. Continue, rerun, progress, health, reconcile and full session history
remain open. cli-differences.tsv:51,53–56 records uncatalogued gql
inspect-session, session, session-health, session-progress and
workflow-session. Require service discovery and matching redacted views
before closing those paths. No compatibility aliases are inferred.

assignments.md and assignments.tsv:56,74,211–213 route cancellation and
run views to observe. Compare E with lifecycle reload later. Store triage
rows 4,30,46,203,242–246 do not establish KV or cache isolation.
issues.tsv GAP-KV-01/03 and GAP-CACHE-04/08/09 remain with those
consumers. GAP-P705C-01/03/04 (gaps.toml 738/754/762) require pinned
writes, distinct policy and transient failures and bounded contention
diagnostics in F. GAP-FANOUT-01 through -04 (10/18/26/34) require a
malformed authored fanout and zero dispatch. A retains local invalid_plan.
Precise step/reason parity with GraphQL remains open. Fixed
GAP-FANOUTDEFERRAL-01 (6637) still needs a change-ownership regression
before Git fanout is exposed.

Relevant excluded IDs from replacements.md, replacements.tsv and
deferred.tsv are assessed individually. No waiver or journey closure.

| Exact ID | Consumer, fixture and unresolved outcome |
|---|---|
| vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions | replacements:104 workflow. Runhost A/F pin history. Catalog and GraphQL must reload during fanout and compare old and new revisions. Open. |
| vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve | replacements:106 workflow. CLI A/B run and resume after edit. Shared validation, catalog versions and improvement remain open. |
| vemna-feature:core-b.md:Detail: workflow model and validation (components 7-11) | replacements:139 workflow. Flowrun A rejects invalid graph before launch. Shared compiler and cross-surface diagnostics remain open. |
| vemna-feature:app-web.md:S6. Instance reload, cancel and execution projection | deferred:27 lifecycle, assignments:56 observe. CLI E races cancel against success. Web reload and authenticated projection after restart remain open. |
| desktop:run-detail | deferred:28 lifecycle. Desktop must reopen and display C's uncertain keys without relaunch. Open. |
