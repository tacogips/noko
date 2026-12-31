# Taskproof join v1

## Invariant and scope

For each selected Interrupt product, including init, exactly one observation
from the matching workhost test must meet exactly one independently driven
writer row at the same input position. No host fixture starts until its
entire selection passes preflight. No replay fixture starts until its
entire selection **and** join pass preflight and the reader wins exclusive
consumption. No expected field, prior expected state, host output or
transcript identity is an operand of the independent writer. Only actual
observations enter the actual side of a comparison.

This freezes the interface requested by [the approved repair design](taskproof-repair.md#mandatory-phase-2-interrupt-protocol)
on top of [the parent contract](taskproof.md). Both remain cumulative,
including original hashes, commands, controls, bounds and gates. The repair
design and its reviewed additions do not constitute a Veil verdict.
**Veil remains open.** This document records no execution, approval of
implementation, new theorem, model change or permission to start dependent
Odin work. Require independent interface review and coordinator acceptance
of current scoped formal results first. Missing observations fail the
affected obligation. No production edits, exported hooks or alternate
policy are authorized.

T = `tests/taskproof`, R = `T/replay`, W = `odin/workhost`,
L = `odin/taskreconcile/local`, C = `odin/taskcommand`. Names below are
case sensitive. Paths in the text use these abbreviations only.

## Ownership and call boundary

* **2a shared replay** exclusively owns R/main.odin,
  R/{corpus,inputs,schema,preflight}_darwin.odin, R/main_darwin_test.odin
  and R/guardtrace including its own tests. Put shared Interrupt inventory,
  byte retention, strict ITF reader, input projection, join types, validation,
  publishing and consumption in guardtrace. Main delegates both Interrupt
  forms to it. Keep one definition of each Interrupt rule. Move common
  validation primitives down as needed and retain the other models' tables
  and callers in main. No import back into main. Guardtrace depends only on
  standard libraries and the existing Quint Odin reader. No native fixture,
  SQLite, policy, host, consumer, expected-value comparator or process launch.
* **2b host** exclusively owns W/taskproof_darwin_test.odin, including
  private synchronous Interrupt sampling, emitter test, approval and
  dispatch observations. Import `../../tests/taskproof/replay/guardtrace`
  only from test code. **2b guard** owns R/interrupt only, including its
  tests, local fixture, typed row decode, join comparison and reconciliation.
  Import `../guardtrace`. **2b signed** owns R/authority only, including
  probes, dispatch, fresh projections and comparisons. **2b vectors** owns
  R/accounting only. No edits to R/history, models, proof, exporter,
  regression archives, dependencies or production. No cross-owner helpers
  in W or changes to another owner's tests.
* Only the coordinator owns build receipts, selection manifests and
  Phase 2 pairing. Stage 3 owns T/controls.py after separate review.
  Stage 4 discovery remains separate. Preserve the parent package,
  safety, importer, native test, catalog, process and final integration gates.

The following are interface declarations, with `g` denoting guardtrace,
`q` the existing Quint reader and `a` a caller-owned invocation arena.
Record specifications below give exact exported field names and types.
The two opaque handles are zero-initialized caller storage. No global
current transcript, optional host argument or unpaired Interrupt dispatch.

```odin
// g, Darwin, public within the test support package
Input_Trace :: struct { inputs: []Input }
Product :: struct { path: string, data: []byte, rows: []Host_Row }
begin_emit :: proc(e: ^Emission, a: mem.Allocator) -> ([]Input_Trace, bool)
publish :: proc(e: ^Emission, rows: [][]Host_Row) -> bool
end_emit :: proc(e: ^Emission) -> bool
consume :: proc(j: ^Join, argv: []string, a: mem.Allocator) -> ([]Product, bool)
end_join :: proc(j: ^Join) -> bool

// W, test-private
taskproof_emit_interrupt :: proc(t: ^testing.T)
taskproof_observe_interrupt :: proc(t: ^testing.T, inputs: []g.Input, a: mem.Allocator) -> ([]g.Host_Row, bool)

// R/interrupt
check_trace :: proc(path: string, trace: ^q.Trace, rows: []g.Host_Row, allocator: mem.Allocator) -> bool
// R/authority and R/history, unchanged in each
check_trace :: proc(path: string, trace: ^q.Trace, allocator: mem.Allocator) -> bool
// R/accounting, unchanged
run :: proc(path: string, allocator: mem.Allocator) -> int
```

`begin_emit` reads the scoped request and preflights all products, keeping
identities and bytes private. Return only ordered inputs. W calls the
observer once per trace with fresh storage, copies escaping data into a,
closes each fixture, then calls publish once with the same outer and inner
lengths. Supply index and op from input position. Guardtrace owns envelopes,
hashing and file closure. `consume` includes the exclusive marker and returns
products in execution order with **original diagnostic** path, retained ITF
and matched rows. Main parses only retained data, destroys each q.Trace
after synchronous comparison and retains stream summaries. Keep
`run_cli(args: []string) -> int` and its original usage.

### Phase 2 handoff (P1-2)

At reviewed revision 4a551820, R/main.odin:47–51 stores an integer row
count, and :94–117 calls the three-argument Interrupt consumer.
R/interrupt/trace_darwin.odin:119–139 opens a writer fixture without
host rows. Neither a count nor a successful legacy replay proves a join.
Keep the repair's exclusive owners and use these successive source states.

1. **2a shared replay.** Put the five g procedures, both handle types,
   Input_Trace, Product and all exposed record types in ordinary Darwin
   sources under R/guardtrace. Export them to importing tests and replay
   packages. A declaration confined to a test file or marked private
   cannot serve those callers. Keep handle internals encapsulated by the
   procedures. Exercise publication and exclusive consumption directly
   with typed test rows. Remove main's interrupt import and three-argument
   call together. Reject both Interrupt CLI forms with status 2 before
   consumption or fixture setup while the comparator is unavailable.
   Also reject .Interrupt in the old count-only dispatch permanently.
   Keep History, Authority and vectors wired. No success summary for a
   blocked invocation.
2. **2b guard.** Replace the public check_trace signature and body together
   inside R/interrupt. Require nonempty states, exactly one row per state
   and matching indices and operations before opening a fixture. Exercise
   the mandatory four-argument entry directly. Keep main disconnected
   throughout the parallel 2b edits. No overload, default slice, fabricated
   host, registration callback or build flag to bypass pairing.
3. **Phase 2 integration after 2b, before paired acceptance or Stage 3.**
   The same shared replay owner alone finishes R/main.odin and its tests.
   Restore the import and replace both temporary CLI refusals with the
   g.consume path. For each g.Product parse product.data and call
   `interrupt.check_trace(product.path, &trace, product.rows, context.allocator)`.
   Never route through the count-only Product. Preserve cleanup, stream
   summaries and failure order. Require the coordinator's scoped package
   and importer checks at each handoff and actual paired one and traces
   at integration. Interim rejection proves no replay or mutation result.

Each begin/consume failure returns nil,false and releases partial resources.
Call the matching end even on failure. It checks remaining closes, clears
the handle and tolerates zero. No fallible close left after publication or
before dispatch. Borrowed slices live through the corresponding end at
most, arena freed last. No retained q values, temporary strings, SQLite
views or scratch-backed observations. Check allocations, growth, sizes,
arithmetic and narrowing before use. Keep callback storage pinned through
last use, synchronize fixture clocks, drain and join before release, wipe
grants and close every statement, connection and descriptor on all paths.

## Selection and ITF barrier

Use `scripts/check-modes.sh` and `scripts/check_modes.py` in their existing
order, none by default, none then speed only for ODIN_CHECK_RELEASE=1.
Reject other nonempty settings and out-of-selection modes. Keep model loop
History, Interrupt, Authority. `one MODEL FILE` admits one finite 1–61 row
product, with exact named length and digest also enforced by the coordinator
for selected witnesses. `traces MODEL DIRECTED_DIR RANDOM_DIR` first loads
both complete inventories. Directed names are NAME-SEQUENCE.itf.json,
sequence from declaration starting at zero. Random names are run-0.itf.json
through run-999.itf.json, exactly 61 rows each, seed 12345, 60 steps.
Sort each stream independently by full filename in bytewise ascending
order as in stream_entries (10 precedes 2). Directed first, random second.
No numeric sort, combined sort, glob admission or renumbering. Keep one
and separately inventoried positive regressions outside directory counts.

Keep every existing R/corpus_darwin.odin pair unchanged. Append only these
pairs, shown as sequence, stem including _run, rows including init.

```text
Authority
25 stale_recovery_run 5
26 recovery_boundary_run 19
27 raw_prefix_run 10
28 publication_cut_run 12
29 publication_retry_run 11
30 generation_reread_run 12
31 short_lease_run 9
32 retained_run113_run 61

Interrupt
34 queued_refresh_run 8
35 renewed_equal_run 6
36 delivery_refresh_run 6
37 poll_skip_run 8
38 poll_due_run 8
39 tick_poll_due_run 8
40 poll_expired_run 8
41 forced_expired_run 7
42 selector_signal_run 5
43 selector_heartbeat_run 6
44 smaller_stored_run 8
45 hard_unknown_run 8
46 unmonitored_idle_run 6
47 stopped_late_run 7
48 late_precedence_run 9
49 queued_recovery_run 5
50 latched_recovery_run 7
51 present_prefix_run 7
52 stopped_fence_run 10
53 absent_fence_run 9
54 absent_empty_recovery_run 7
```

Inventory targets are History 33/185, Interrupt 55/403 and Authority
33/367 directed products/rows, plus 1000/61000 random **each**. Interrupt
traces therefore joins 1055 products and 61403 rows. Preserve all hashes
and pairing maps in T/regressions/{Authority/inventory.json,Interrupt/inventory-v1.json},
including the original 25 and 34 product digests. Historical run-113
`f48c94aac36b6c7a9445c7593542250eed8c32b5b76627e5a2587e95669fc7b6`
and idle_run-2
`5c6ce2fa85901d37f073bdc4f8492a096c2e8cf904705f0e25c575cb2d04c811`
remain original-schema negatives with the original binary/interface.
Retain row 10 and row 4 first differences, the 61-row and six-row input
correspondences and separate minimized pair obligations. The five-row
Authority candidate maps 0,1,2,5,10. The recorded Interrupt random run-0
and run-1 digests alone cannot supply the missing old streams. No seed
substitution, patched expectations or promotion of historical bytes.
Current positive byte digests come exclusively from accepted producer
receipts. Keep all original logs, alignment reports and provenance gaps.

The inventories above define three separate limits. Count init as row 0.

* **Positive.** A generic one has indices 0 through length minus one,
  at most 60. A named witness requires its entire declared length even
  when a difference is predicted early. For traces the exact totals
  including random are History 1033/61185, Interrupt 1055/61403 and
  Authority 1033/61367. Only Interrupt consumes host rows, one per state.
* **Historical.** Authority inventory baseline.firstDifference and
  regressions.full bind run-113 indices 0–60 to retained_run113_run-32.
  Reproduce row 10 reply.disposition Observed versus Refused before
  shrinking. The five mapped inputs above target stale_recovery_run-25
  row 4, still unconfirmed. Interrupt inventory historical.idleInputPairing
  and recordedFirstDifference require idle_run-2 indices 0–5, row 4
  state.expiry 100000000 versus 99000000 ns and retention of row 5.
  No minimized Interrupt length is established. Recover both original
  executions and check the shortest legal subsequences against both
  oracles independently. The two digest-only Interrupt streams each need
  all 61 inputs including run-0 row 6 and run-1 row 17. Retain the full
  old stream obligations. Missing numeric exits and identities remain
  **no verdict**.
* **Diagnostic.** R/corpus_darwin.odin:60,65,108 fixes late_run-8 at
  18 rows, idle_fail_true_run-13 at 7 and lost_ack_run-19 at 10.
  The respective first differences below at 5, 6 and 8 limit reporting
  only. Preflight the entire selection and emit the entire required host
  stream before comparison. A malformed suffix cannot earn a kill.

For each child independently, preserve descriptor-relative inventory,
no-follow directory and nonblocking regular-file reads, 1..1048576 bytes
per ITF, exact length and EOF, iteration errors and checked closes. Reject
empty or NUL paths, unexpected entries including hidden files, aliases
substituting for products, missing, duplicate, truncated or extra products.
Validate through the last random row before opening any fixture. Retain
the bytes read and hashed. Require successful strict JSON and q.Trace
decoding with identical row inventory before releasing the barrier. No
reopening by path for dispatch.

Preserve R/preflight_darwin.odin's closed finite envelope (#meta, vars,
states), metadata format ITF, exact format-description URL, status ok,
source `tests/taskproof/MODEL.qnt`, producer description prefix, positive
integer timestamp and optional matching 12345 seed in the three existing
forms. Missing seed requires manifest provenance. Each state has exactly
the variables and #meta with sole consecutive native integer index.
Reject duplicate decoded keys at every depth, extra/missing fields, null,
wrong type/width, malformed lists, loop, invalid op or operand and init
anywhere except mandatory row zero. Require vars in exact sorted order.

### Closed model records

Notation S = string, B = bool, N = nonnegative i64, I = signed i64,
U = u64, [] = ordered list preserving repeats. ITF integers use the
single-key #bigint canonical decimal string wrapper except native metadata
as above. Never convert via floating point. Each line groups fields of
one type within the named record. All fields mandatory. The skeletons
are independent of object member order. Preserve existing field names,
widths and nested comparisons. Expected values are checked by replay,
never used to accept a transition during preflight.

```text
Interrupt vars [before,input,reply,state]
Input S op mode actionName binding cut | B escalation localBackend | N actor wall tick stored
Pin S cause | N ordinal wall idle at
Outcome S status state failure | N exitCode stops
Host B called sampled due selector signalStopped heartbeat ownershipChecked | S status heartbeatRefusal
Writer B requested completed committedPin committedWarning known effectiveKnown
       N calls committedProgress elapsed idle effectiveElapsed effectiveIdle | S disposition refusal
Scan N at count | B completed exactOwner unchanged
ApplyResult B invoked leaseFenced claimReleased | S disposition refusal | N fenceDelta
Reply S disposition refusal | scan Scan | applyResult ApplyResult | host Host | writer Writer | S writerRefusal
World S mode actionName stage guardFailure guardStop
      B escalation localBackend pending cancelled lost polled wallSound tickSound known
        guardInterrupted confirmedKnown warning stopped ownerLoss processAbsent
      N owner attempts entries version fence ordinal expiry ttl wall tick anchorWall anchorTick
        pollWall pollTick elapsed idle rawElapsed renewedTick confirmedElapsed confirmedIdle accepted publications
      pin Pin | outcome Outcome
Before S stage | N expiry ordinal anchorWall anchorTick pollWall pollTick wall tick elapsed idle
                   version fence confirmedElapsed confirmedIdle
       B polled wallSound tickSound cancelled lost sameImage confirmedKnown
state World | before Before | input Input | reply Reply

Authority vars [before,db,host,input,reply]
Input S op mode binding cut stepName | B signature approved compose | I elapsed
      N actor wall finalWall ttl approvalEnd ordinal prefixVisits suffixVisits planLength
Proposal N store host sourceId answer manifest destination issuer instance ticket slot generation
           commitment nonce lease prefixVisits suffixVisits | []S suffix
Slot B approval token | frozen Proposal | N expiresAt leaseTtl
Host S mode | B closed uncertain expired signed queuedPending validPending humanAuthority usedHuman
     a Slot | b Slot | N entries sinks effect restored
Durable S phase registration rawRegistration cursorStep destinationLease durableStatus
        N version fence generation winner cursor registeredExpiry receipt reports humanResult
        B release reservation sourceSpent nonceSpent claim | []S accepted
Reply S disposition refusal decision | N exitCode | B consumed
Before S rawRegistration | B sameDurable sameExceptRaw sameSinks
db Durable | before Before | host Host | input Input | reply Reply

History vars [baseline,durable,fixture,input,phase,result,rows]
Judgment S gate execution stepId verdict finding
Input S op fixture kind edge | row Judgment
Output []Judgment rows | U visitsG visitsH roundsG roundsH | []S violations missing
       B clear stop | S state refusal
Snapshot S phase | N version fence | output Output
baseline Snapshot | durable Snapshot | S fixture phase | input Input | result Output | []Judgment rows
```

Inactive operands are recursively false, zero and empty string. No omitted
fields. Inactive result subrecords use the same zeros (lists empty) except
the explicit model initializations below. Interrupt noHost, noWriter,
noScan, noApply, noPin and noOutcome are all zero. No scan/apply outside
reconcile. Interrupt Before is the actual pre-row snapshot for deliver,
renew, sample, progress, nested, force, selector, writer, late, reconcile
and reopen. elapsed there is **rawElapsed**. sameImage compares the whole
actual World before and after, independently of durable equality. Else
use snapshot(initial,initial), stage init, version 1, wallSound, tickSound
and sameImage true, all else zero. Initial World also has known true,
confirmedKnown false. Authority Before defaults all zero. Capture it for
recover, confirm_stop, reopen, failed_report or actually refused save,
the three source rereads and owner_generation delivery. Compare prior
rawRegistration, full Durable equality, equality excluding exactly that
marker **and including Host equality**, and unchanged successful sends,
respectively. Keep stricter full SQL comparisons separately. Initial
Authority db is init 2/1 generation 1. Cleared slots retain their fixture
proposal identities, with approval/token false and expiresAt/leaseTtl zero.
History keeps initial ready 1/0 snapshots and empty outputs.

### Operand inventory

Retain the existing R/inputs_darwin.odin operation tables, active booleans,
ranges, inactive checks, judgment constraints, fixture names and scalar
kind/edge matrix. Below is the cumulative Interrupt table and the exact
Authority extensions. Times are ns on the wire. Here m = 1000000,
s = 1000000000. Added tuples are local to the named operations. Do not
take a Cartesian product of new clock labels, allow new bindings globally,
or restrict adverse inputs by predicted reachability.

* Interrupt init, reopen, cancel_pending, lose, process_absent and reconcile
  have no operands. configure takes mode clock/hard/idle/overtaken/report/
  nested/race, actionName fail/warn/askDirector and both booleans
  escalation/localBackend. Keep the reviewed boot combinations and all
  directed cases including hard/warn, both flags and unmonitored clock.
  admit takes actor 1 or 2. deliver takes that actor and wall. For deliver,
  stop and cancel retain wall in {0,48m,49m,49999999,50m,51m}. Stop and
  cancel take nothing else. renew takes wall 49m,50m or 99m with empty
  binding, or 49m with binding ttl51. late takes only wall 51m.
* sample retains wall and tick independently in {48m,49m,49999999,50m,51m}
  with stored 0 or 50 ms. Add (48m,49999999,48) and (x,49m,0) or
  (49m,x,0) for x in {58999999,59000000}. Preserve (48m,50m,0),
  both regressions with stored 50 and (51m,51m,50). progress retains
  wall and tick in {49m,51m}, nested both 49m. force takes both 50m
  and binding entry or return. selector takes both 49m with signal or
  empty binding, or both 50m with empty binding. writer takes both 50m
  with empty binding. Only sample activates stored. settle retains wall
  49m/50m/51m, binding none/current/ordinal/session/attempt/fence/pin/prefix
  and cut commit/rollback/lost_reply/report.
* Authority keeps 18 inputs including signed elapsed and transfer-only
  finalWall. Add short_lease to recovery/gate/transfer/single/budget/human.
  Write V = 100s+1, E = 130s, H = 110s. recover retains signature and
  V or E, adds signed E−1 and E+1, and signed V with report_binding or
  task_payload. Otherwise its binding is empty. confirm_stop takes actor 1
  and wall V. deliver retains actors 0..2 at V with empty binding and adds
  (1,V,owner_generation) and (1,H,empty).
* Keep prompt/transfer current and all 17 substitutions. Only transfer
  adds source_version, source_generation_column, source_generation_both,
  each actor 1, signed, wall=finalWall=V, elapsed 1, ttl 40s, approvalEnd E,
  commit. Keep issue−1, issue, V, E−1, E, final regression/expiry,
  elapsed −1,0,1,10s,30s−1,30s and both old TTL/deadline probes.
  For short_lease, actor 1 signed current, ttl 10s, approvalEnd H,
  prompt approved at (wall,elapsed) = (100s,10s), (H,0), (100s,10s−1),
  (H−1,10s−1). Transfer commit at (V,10s) or (H−1,10s−1) with finalWall
  equal to wall. Keep 256/257, 8191/8192, all visit, human, cursor and
  uncertainty cases. Check mode-specific extensions using prior configure
  **input** only. Unsupported extensions are input errors.

## Interrupt transport

Only Interrupt uses this channel. One pair per mode, variant and command,
including each named case, regression, clean control and mutant. Use the
parent private Darwin scratch, isolated HOME and TMPDIR/TMP/TEMP, offline
synthetic stores and umask 077. Coordinator creates fresh absolute private
0700 D under owned .raven evidence, outside stores, corpora and logs. No
inherited join setting. Add exactly `TASKPROOF_JOIN_DIR=D` to each child
of this pair. Resolve both from the same checkout root. Keep credentials,
grants, policy, expected values, store contents, payloads and test output
out of all envelopes.

### Encoding and identity

Use strict UTF-8 JSON without BOM. Each json file is one compact object
and LF. JSONL is exactly one compact object plus LF per trace, including
the last, no blanks, CR, comments, trailing values or partial lines.
Emit fields in the order below, compare object keys by exact decoded name
and arrays by position. Reject duplicate keys even through escapes,
unknown or missing members, invalid Unicode, embedded NUL, null and
coercions. Use JSON booleans, strings with JSON escaping, and bare canonical
decimal integers (zero or nonzero leading digit then digits, optional
minus only for negative I). No bigint wrappers, floats, exponents, plus,
negative zero or strings for numbers here. D64 is a string of 64 lowercase
hex digits, SHA-256 of exact bytes including framing where present.
Never hash a parse/reserialization. All count sums and offsets checked.
Use stream-sized storage or checked bounds from selected paths, rows and
field widths. The ITF file limit is per product, never a JSONL-wide cap.

```text
request.json
  version N (=1)
  invocation S (fresh unique basename of D)
  revision S (full checked commit, 40 lowercase hex for this repository)
  mode S (none or speed, selected)
  variant S (clean or D64 of the sole reviewed mutation diff bytes)
  emitterSha256 D64
  replaySha256 D64
  argv []S (exact arguments following replay executable)

host.jsonl per line
  requestSha256 D64
  stream S (one, directed or random)
  index N (zero-based within sorted stream, one always 0)
  path S (absolute ITF path)
  itfSha256 D64
  rows []Host_Row

complete.json
  requestSha256 D64
  hostSha256 D64
  traces N
  rows N
```

Use absolute path from checkout root plus original path, collapsing
lexical dot components and redundant separators consistently, verifying
it identifies the opened product. Keep original argv spelling and original
joined diagnostic paths separately. Neither normalization nor symlink
resolution permits identity substitution. argv is exactly
`["one","Interrupt",FILE]` or
`["traces","Interrupt",DIRECTED_DIR,RANDOM_DIR]`. Counts are actual line
count and sum of row lengths, both checked against preflight. No sidecar
index, stream summary line, expected digest inside its own bytes or
optional records. The fourth file after consumption, `consumed`, is exactly
the 64 ASCII digits of requestSha256 with no newline.

Coordinator independently binds revision, mode, variant, both executable
paths and actual file hashes to successful current build receipts under
out, unique reviewed diff and accepted Phase 1 selection by input digest
(model, source, ordered product identities, lengths, hashes and seed).
Record exact request bytes and hash before launch. Check again between
children and at completion against its independent records including
actual host bytes, both completion hashes, ordered identities and counts,
and final marker. Rehash binaries before use. Each child checks its own
running executable identity against its named digest, D basename, request
shape and role. Replay also checks actual argv byte-for-byte. A child
cannot authenticate a rewritten pair of hashes just by reading D. The
coordinator's independent binding is mandatory and cannot be replaced by
matching self-reported strings.

### Closed observation records

These are g types. S/B/N/I/U have the same Odin widths as above. g.Input
and g.Host have exactly the Interrupt fields above. Arrays use Odin slices.
There is no serialized ITF state, Before, writer oracle or reconciliation
result in the host stream.

```text
Host_Row
  index N
  op S
  host Host
  call Call
  guard Guard
  confirmation Confirmation
  lease Lease
  delta Delta

Call
  returned B
  signalChecks N
  signalTrue N
  wallReads []I
  tickReads []I
  ownerReads []I
  checkpointReads []I
  callsKnown B
  calls N
  retries N
  heartbeatCalls N
  selectorStopped B
  elapsedObserved B
  elapsedLow I
  elapsedHigh I

Fact
  value U
  known B

Guard
  active B
  createdWall I
  createdTick I
  wall I
  tick I
  wallSound B
  tickSound B
  ordinal U
  anchorWall I
  anchorTick I
  measurementOrdinal U
  elapsed Fact
  idle Fact
  polled B
  pollWall I
  pollTick I
  interrupted B
  failure S
  stop S

Confirmation
  present B
  ordinal U
  elapsed Fact
  idle Fact
  pinPresent B
  pinOwnerMatches B
  pinOrdinal U
  pinAt I
  pinElapsed Fact
  pinIdle Fact
  pinMissing B

Lease
  present B
  actor N
  ttl N
  expiry I
  renewedKnown B
  renewedTick I
  renewalChanged B

Delta
  observed B
  unchanged B
  ordinalBefore U
  ordinalAfter U
  executionsBefore N
  executionsAfter N
  payloadsBefore N
  payloadsAfter N
  warningsBefore N
  warningsAfter N
  pinBefore B
  pinAfter B
  expiryBefore I
  expiryAfter I
```

All groups appear in every row. Zero means false, 0, "", [] recursively
for **inactive** members. Missing measurements on an active path cannot
be encoded as successful zero. The following rules separate event fields
from snapshots.

1. index and op identify every input starting at 0/init. Host is the
   actual per-event projection of the private boundary. Call and Delta
   describe that same invocation. All three are zero on rows without a
   host boundary call, including init, setup, explicit writer-only probes,
   stop, settlement and recovery. Setup may still change Lease or Guard.
   Guard, Confirmation and Lease are post-row snapshots, inactive before
   their corresponding actual initialization. Retain real values across
   skipped, blocked and unrelated operations, even after stop. Preserve
   the last captured snapshot if the object ends. No simulated host
   restart on reopen. Empty readings and false returned are valid for a
   called, blocked guard. A no-call row has no reads or delta. For input
   checks require canonical inactive encodings, never validate a claimed
   success, refusal, cadence or state equality against the spec in g.
2. Host.called records entry into the selected outer probe. sampled
   records actual guard sampling, including on writer refusal. due records
   reaching checkpoint dispatch through the host, independently corroborated
   by call evidence. status is Checked for continuation, Interrupted for
   a latched guard, Refused for other blocked or failed checks, "" inactive.
   selector marks the selector path. signalStopped records a positive
   signal causing stop, heartbeat the actual renewal attempt,
   heartbeatRefusal the measured typed reason or "" on success/no attempt.
   ownershipChecked records observed renewal or checkpoint ownership
   probing, never a conclusion from a skipped check. Record the raw bool
   return in Call.returned (true means **stop** for selector, success for
   normal checks/record). Preserve selector_stopped separately from return
   and run.stop. signalChecks and signalTrue count actual callback calls
   and positives. heartbeatCalls counts renewal invocations, not clock reads.
3. All wall/tick instants are exact relative ns, wall relative to the
   fixture origin (R/interrupt BASE_NS = 1700000000000000000), scripted
   monotonic relative to the admission anchor. Duration facts are u64 ms.
   wallReads and tickReads preserve all actual run.clock callback values
   in order per clock, including renewal wall calls. ownerReads lists all
   owner.clock returns during the boundary, checkpointReads the ordered
   subset attributable solely to checkpoint attempts, including entry and
   final validation separately. No padding or coalescing equal reads.
   calls counts actual checkpoint invocations across attempts, retries
   counts busy retries. callsKnown means the attribution is established,
   including observed zero. If unproved, callsKnown=false and calls=0
   as unavailable, retaining the raw reads. Require evidence for retries
   and heartbeat separation or fail that coverage. No retry field may
   silently represent an ambiguous path as a confirmed single attempt.
4. elapsedObserved indicates a valid real tick bracket for the selector's
   time since run.renewed. elapsedLow/High are signed ns from that same
   pre-call tick using time readings immediately before and after, zero
   when absent. Preserve negative elapsed. Lease.present records successful
   registration, actor maps the bound attempt to 1 or 2. Read ttl from
   bound owner and registration, expiry from the corresponding lease.
   renewalChanged compares real renewal markers across the event including
   delivery and explicit refresh. renewedKnown and renewedTick identify
   a demonstrable logical timestamp of the latest successful refresh,
   zero/false if unavailable. Keep the real bracket distinct from the
   logical coordinate. No copying input.tick as proof of time.tick_now().
5. Guard.active marks a started active guard. Read progress.created,
   created_tick, last_wall/last_tick, wall_valid/tick_valid, progress.ordinal,
   last_progress/progress_tick, measurement.ordinal and each Count_Fact
   independently. Read polled and poll_wall/poll_tick only as stored
   (zero times before first poll), interrupted, exact guard.failure and
   run.stop enum spelling ("" for None). Never replace a reset idle fact's
   false known bit with wall validity. Confirmation.present means a prior
   confirmed checkpoint. Preserve its **pre-progress** ordinal and both
   independent raw facts, zero before the first. Capture from the actual
   sampled guard at writer entry, corroborated by successful poll and SQL.
   Only an interrupt retains guard.observation in W. pinPresent marks
   that capture, pinOwnerMatches checks session, attempt, fence, creation
   and prefix against admitted custody, pinOrdinal, pinAt, pinElapsed,
   pinIdle and pinMissing come from that observation, all zero without it.
   Check exact SQL pin bytes, ordinal and both known bits independently.
6. Delta.observed marks paired fresh SQL reads around the host event.
   unchanged compares full durable images, independent of selected
   counters. Each Before/After pair reads root progress ordinal, tree
   execution rows, stored payload rows, bound inactivity warning rows,
   policyInterrupt presence and lease expiry respectively. Require real
   reads even for no-write events, preserving the difference between an
   unchanged image and absent evidence. Neither a reported count nor a
   host latch establishes writer acceptance.

### Publication and failure order

1. Create request.json exclusively in empty D. Check directory identity,
   ownership, permissions and exact entries via pinned directory handles.
   Use descriptor-relative no-follow opens and exclusive creates, private
   regular files with one link, reject aliases, special files and changed
   identities. Handle EINTR, partial reads/writes, EOF, growth, short files,
   allocation, sync, close and iteration errors on every path. Sync and
   close each produced file before its successor. No truncation or repair.
2. Keep the original workhost binary and exact count-one
   workhost.taskproof_expired_slot_consumed plus unfiltered complete suite
   with join environment unset. Build the additional emitter once per
   selected mode with the exact repair flags and paths. Only
   `#config(TASKPROOF_EMITTER, false)` enables the additional test.
   Invoke `"$emitter" -tests:workhost.taskproof_emit_interrupt` once.
   Emitter requires only request.json initially. After full input preflight
   and real observations, write host.jsonl exclusively, sync and close,
   then complete.json exclusively last. Any setup, decoding, observation
   infrastructure, fixture cleanup or publication failure fails the test.
   Ordinary native refusals are data. Never judge model agreement here.
3. Require exit 0 and tests/native_tests.py exact on just that name and
   complete merged output. No replay on failure or coordinator identity
   error. Otherwise run exactly `"$bin" one Interrupt "$trace"` or
   `"$bin" traces Interrupt "$directed" "$random"` for that request.
   Logs stay outside D. Replay requires exactly request.json, host.jsonl
   and complete.json. Independently validate the whole selection and
   completion, and match every line and row position including stream,
   index, absolute path, exact byte hashes, lengths and op. Reject trailing
   data and never sort received records to make them match.
4. After validation before opening a writer fixture, exclusively create,
   write, sync and close consumed. Even concurrent preflight winners must
   contend on this same create. Only the successful creator dispatches,
   once, from retained bytes. Preserve marker on mismatch or failure.
   Never unlink to retry. A replay protocol error returns 2 without
   dispatch. No fallback, scan for a sibling D or reuse of an old pair.
5. In both required mode configurations cover absent/empty/relative or
   stale environment, wrong directory/mode/permissions, links and races,
   missing/extra files, premature completion, incomplete logs, bad JSON,
   wrong field sets/types/widths/inactive forms, wrong source/vars/input,
   late malformed product, wrong invocation/revision/build/variant/argv,
   altered request/ITF/host bytes, wrong hashes/counts, stale or swapped
   products, missing/duplicate/reordered/extra streams, traces or rows,
   wrong op/index, truncation, failed close/sync, marker collision, second
   reader and cross-pair reuse. Exercise failures at the responsible layer
   including coordinator-only receipt checks. Require zero fixture calls
   before its barrier. A well-formed, correctly paired semantic disagreement
   reaches replay and returns 1. A failed fixture, absent required native
   proof or cleanup failure cannot pass or qualify as a mutation kill.
   Keep existing consumer failure diagnostics and nonzero propagation.
   Return 0 only for complete comparison and successful cleanup.

## Native observations and comparison

### Interrupt

Use W/host_darwin.odin's admission anchor and task_run_guard_start on
committed registration. Use actual registered admission, delivery and
refresh on each side. Initialize the private guard at admission, exercise
the selected host boundaries only on delivered custody (retain the latch
for late after stop). Distinguish this scoped probe from full host delivery,
which also samples queue time. Retain full integration tests separately.
Keep synchronous scratch live, copy observations before arena reset. Use
only decoded inputs and prior native facts to select calls.

* I1 keeps clock TTL 50 ms and every other TTL 100 ms, heartbeat 10 ms,
  stall 50 ms, monitor 10 ms, hard 50 ms for hard/report, 51 for overtaken
  and 100 otherwise. Register once. Read actual expiry after every
  run_renew and run_deliver. Check supplied wall plus registered TTL on
  success, full preservation on refusal, including ttl51 and equality.
  Queued refresh at 49 gives 99, delivery at 0 gives 50 and delivery at
  49 gives 99. Do not advance progress. Observe committed attempts,
  entries, active pending result and pre-entry overtaken separately.
* **Record probe (P1-1).** At 4a551820 W/service_darwin.odin:167–180,194–200
  makes task_run_record and task_run_child file-private. W's sibling
  test calls neither. For progress, nested and late require an active
  guard, selector false and a nonempty .Running record. These exclude
  selector, root terminal staging and unguarded writes. Use the exact
  active branch at :176–178 in one private synchronous test helper.
  Copy the record to local pending and return
  `task_run_check_signal(run) && task_run_guard_check(run, record = &pending)`.
  The signal helper at :144–148 is visible, the guard at
  W/guard_darwin.odin:122–158 is package-private. Preserve short circuit,
  default polling false and the real latch check before sampling.
  Count entry once even if blocked. Keep pending and its backing bytes
  alive through return. No new production visibility or claim of wrapper
  coverage.
  Match R/interrupt/drive_darwin.odin:27–30,71–73,204–218 on each side
  independently. Use root session and PROGRESS for progress, root and
  LATE for late. For nested first require successful public L.run_child
  (L/task_run_darwin.odin:297) with prefix-child, root parent, workflow w
  and the modeled instant, then target prefix-child with PROGRESS.
  Preserve any child failure and never issue a record on failed setup.
  Keep child creation separate from guard checkpoint counts.
* I2–I3 use W/guard_darwin.odin task_run_guard_check(polling=true) for
  sample, real task_run_checkpoint (:160–165) for forced entry/return,
  the record probe above for progress and nested, and
  W/data_darwin.odin:7–20 task_run_selector_stop for selector.
  Keep signal, TTL, heartbeat, ownership and sampler results separate.
  Use independent scripted wall and tick callbacks. Selector uses
  time.tick_since(run.renewed), renewal uses time.tick_now(), neither
  supplied by the guard tick callback. Controlled backdating and brackets
  must establish the actual branch, including 10/50 ms boundaries.
  A straddling bracket or unobservable exact renewal remains open. Do not
  sleep, replace the selector, or claim an exact clock from a branch.
* Record polling even when identical readings repeat. Validate first
  sample, unsound clocks and max floored delta at 58999999/59000000 ns
  from 49 ms against the actual call evidence. Retain default interval
  and hard cap probes. A skip advances raw readings only. A failed writer
  cannot confirm a poll. Preserve sticky clock validity, failure and stop
  through later calls. Compare rawElapsed and idle from Guard, known from
  both actual clock validity bits, confirmedElapsed/Idle/Known from the
  last confirmed raw facts (both known bits), elapsed separately against
  retained measured and established effective bounds. Validate progress
  reset only after committed payload. Check 50/1 after progress and
  51/2 after nested, ordinal 1 and poll 49, plus the unrenewed skip at
  50, selector expiry and distinct forced Lease_Lost.
* L/task_guard_darwin.odin guard_checkpoint_in_tx reads owner.clock after
  writer_begin and again at final lease validation. In isolated nonbusy
  paths zero reads can mean skip **or failure before entry**, one can be
  early refusal, two can still fail final validation or commit. Correlate
  sampled callbacks, guard return, failure/stop, poll, SQL and retry path.
  Separate heartbeat reads (L/task_run_darwin.odin run_renew) and setup
  reads. Require reviewed attribution per path before using counts.
  No division of reads by two, inference from expected due, or treating
  a retry as an extra modeled event. Ambiguity keeps coverage open.
* R/interrupt drives its own L calls from inputs, actual local custody
  and fresh SQL. Keep direct run_guard_checkpoint on queued, lost-writing,
  forced, expired and writer probes. Distinguish the independent adverse
  probe from a host skip. Never commit a speculative probe into the
  continuing fixture. Use isolated sibling storage for extra probes.
  No passing Host_Row, expected sample or projected World into drive,
  checkpoint, settle or local.apply. For coincident sound clocks retain
  the existing independent exact elapsed and persisted anchor witness.
  Where the public writer needs an unavailable independent sample, keep
  that comparison open. Never implement a second monitor in replay.
* For sample/progress/nested/force/selector/writer, Writer.requested
  records the boundary request even on a skip. Use actual host dispatch
  evidence for internal calls and actual direct invocation counts for
  writer-only paths. Compare each applicable direct result independently.
  With zero calls keep other writer members inactive. Preserve exact
  disposition and typed refusal of the selected writer, also in
  writerRefusal. completed means successful checkpoint including interrupt.
  committedProgress is the committed ordinal delta corroborated by
  payload and execution, committedPin and committedWarning are newly
  persisted pin and first warning respectively. No fabricated delta from
  a return code. On completion compare elapsed/idle/known with the
  pre-progress returned measurement and effectiveElapsed/Idle/Known with
  independently evidenced assessment inputs. On refusal those measurement
  members are inactive. Keep warning across later success. Compare owner,
  attempt, fence, creation, prior progress, observed instant, exact pin
  and missing separately. Check every available host fact against its
  own native evidence even when it has no separate ITF field.
* The writer merges each Count_Fact with elapsed from its own persisted
  creation or progress anchor. Its public return carries the raw sample.
  C/run_policy.odin assess_run and C/run_decide.odin settle_live_guard
  consume actual live facts. A raw pin cannot identify the effective cause.
  Preserve stored 48/50, both 49/49 unknown regressions with effective
  50/49, later larger bound, hard equality despite unknown and existing
  blocked clearance. Require the repair's reviewed real source or exact
  composition proof and owning-package observations before credit. No
  substituting terminal policyWallUsage, changing writer time to raise
  elapsed alone, recomputing a cause from raw facts or zeroing stored.
  This join authorizes none of that outstanding work.
* I4 late invokes the same record probe on the retained latch and independently
  L.run_record with LATE on the same input. Host.status stays Interrupted
  on a latch. Writer requested, calls, disposition and refusal describe
  the direct attempt, other Writer fields inactive for the refused record.
  Compare reply.disposition from that writer **first**. Preserve legacy
  reply.refusal from the live latch (Interrupted unless lease/cancellation
  intervenes), direct refusal after stop, and writerRefusal separately.
  Require Guard_Evidence_Unavailable on live delivered, Lease_Lost after
  stop or lost custody, Cancellation_Pending with still-owned cancellation.
  Check actual guarded_begin registration and C.lease_stop order, including
  ownership before cancellation. Preserve any discrepancy. Require no
  accepted output and byte-identical full image. Preserve Not_Terminal,
  Registration_Unverified, six substitutions, backwards time, unwind
  hard precedence, report-only completion, all actions and flags, rollback,
  lost reply and repeated reopen. Use the captured native observation
  through stopped settlement and verify actual receipts and stop bindings.
* I5 process_absent requires observed absence of an owned reaped process.
  Withdrawal alone proves nothing. For reconcile compute checked last
  actual expiry + 2000000 ns. Capture image, call local.scan once, reread
  image. Scan.at is that instant, completed actual success, count actual
  IDs, exactOwner exactly the sole admitted session, unchanged full image
  equality. Fail before apply on error, wrong set, change or unreadable
  evidence. Pass exactly those IDs and instant once to local.apply in the
  same modeled row. ApplyResult.invoked records the call, disposition and
  refusal its typed result (also both top-level reply fields), fenceDelta
  from fresh SQL, leaseFenced and claimReleased from their own rows.
  Require exact binding and strictly expired verified unsuspended running
  root, no outcome, uncertainty, successor or cancellation, and stopped
  custody or delivered foreground with verified absence, tree and prefix.
  Retain separate expiry equality and each missing prerequisite probe.
  Registration_Unverified and Cancellation_Pending preserve the entire
  image. Check loss_before_progress row 6 and owner_loss row 9 plus
  reopen, retained random run-1 row 17 and both fencing siblings. Only
  success advances version/fence once to 3/2 with ownerLoss, no guard
  outcome or stops. No extra operation, row or assumed joint transaction.

Keep R/interrupt/trace_darwin.odin first difference order. Decode and
validate input, drive independently, compare reply.disposition, refusal,
then scan, applyResult, host, writer, writerRefusal in Quint declaration
order within each appended record. Compare existing State members in
their current Odin declaration order including pin and outcome, then
ttl, rawElapsed, guardFailure, guardStop, guardInterrupted, renewedTick,
confirmedElapsed, confirmedIdle, confirmedKnown, processAbsent, then
before in model declaration order. Keep full durable image checks and
additional native cross-checks, without preempting an earlier comparable
field. Preserve exact diagnostic
`PATH row=N field=FIELD expected=VALUE actual=VALUE` plus LF, then the
existing main context. Never classify a valid unexpected native result
as a malformed join. Keep direct package tests of drive separate from the
paired consumer, including the direct late refusal.

### Authority, History and vectors

R/authority/trace_darwin.odin now needs five top-level records. Preserve
18-field input decode, apply, reply, db, durable comparison and host order,
recursive ITF field/list order and `PATH row N field FIELD expected VALUE actual VALUE`
plus LF. Compare before additionally. Validate exact physical registration
before excluding only that marker on the proven publication cut. Derive
cursorStep from the bound header, destinationLease and registeredExpiry
from the exact destination lease and retained registration evidence,
rawRegistration from the workflow row independently of execution count.
Keep registration as the older abstract milestone. Capture ordered rows,
witness, active claim, counters and receipt separately. Prefix [next] is
cursor 4/last with raw delivered, then confirmed stopped, then publishing
on failed final receipt. Only the marker may persist across that rollback.
Check expiry/reopen on both branches and live retry to [next,last], one
receipt, releases and 6/4. Keep adapter ordinal refusal distinct from
writer rejection.

Preserve signed recovery at waiting 3/2, sealed binding and task payload
checks, pending publication once, predecessor 90+40 s independent of
approval 100+30 s, scheduled 4/2 after answer and stale refusal without
resend. Check original actor orders, closed and uncertain cuts, both
spent predicates, all substitutions and actual frozen identities before
symbolic projection. Keep source version, column-only generation, both
copies wrong and delivered generation 3 distinct from a proposal generation
change. Require genuine generation 2 once. Keep independent generation
binding open until discharged. W exercises real preparation, explicit
decider, slot, lock, token wipe, rollback retry and reapproval, 10/40 s
registered TTL separately from 10/30 s approval, prompt/commit boundaries
and final wall cuts. Preserve human rerun and stale version tests.

Pair real task_run_host_dispatch, task_run_job_wait, execution observer
and invocation callbacks by case, actor, attempt, ticket and ordinal
with direct probes. Require measured entries, successful sends, failed
callbacks, receipt reads and durable receipts separately. Live effect 7
and one send, lost acknowledgement one receipt and zero sends through
both observations. No replay-local increments as proof. Keep catalog
barriers and process cuts independent. Authority uses no Interrupt D.

History keeps R/history's seven-variable decode and comparison of fixture,
phase, ordered rows, result, baseline and fresh durable snapshot. Retain
scalar_visits_run-22, scalar_rounds_run-23, scalar_rounds_maximum.itf.json,
all u64 maxima and ordered duplicate judgments. Keep accounting's LF
JSONL id/input/output with canonical u64 decimal string arrays, closed
coverage before comparison, original tags 0..6 and file-order diagnostics.
Mirror the entire T/vectors.py CASE_IDS including its ten appended tag 3
history_ suffixes in order.

```text
first_candidate_round_zero
other_gate_accepted_round_zero
accepted_round_zero
unknown_round_zero
other_gate_unknown_round_zero
unknown_then_exact_rounds
accept_clears_incomplete
empty_rerun_round_zero
empty_report_round_zero
empty_human_round_zero
```

Keep phase, prior count, soundness, target gate, two present/value limit
pairs, then counted prior and current five-word judgments in order. Keep
visits, rounds, last finding, incomplete, visits exceeded, rounds exceeded,
missing and the entire ordered judgment output. Compare gate-local flags
with isolated evidence and explicit empty projection on available history.
Independently check global missing on the full assessment, especially
unknown h with absent g. Preserve unavailable rerun, Report and Human,
reset, disabled visit and zero thresholds. No History or policy change.

## Controls and handoff

Keep both parent controls subcommands. In Stage 3 require_clean and
run_mutation pair **every** Interrupt witness as above, clean first.
Confirm the unique production diff, copied relative Odin hierarchy,
guardtrace and loaded schemas. Build both tree/mutant and tree/emitter
successfully in the same mode from the same tree, with the repair flags.
Use a new D under that case's evidence on identical witness bytes.
run_child scopes only the pair variable, captures merged emitter output
for exact and separate replay stdout/stderr. Keep independent build,
emission and replay receipts, hashes and final statuses. No clean host
or transcript reuse. Keep these first differences verbatim in meaning
and exact Witness.diagnostic formatting.

```text
late_run-8.itf.json row=5 field=reply.disposition expected=Refused actual=Checked
idle_fail_true_run-13.itf.json row=6 field=state.outcome.state expected=failed actual=needsDecision
lost_ack_run-19.itf.json row 8 field host.sinks expected 0 actual 1
```

There is an open diagnostic conflict at 4a551820. T/controls.py:50–53,
227–229,322–324 requires empty stdout and exactly one UTF-8 diagnostic
line with the original path and final LF for mutant one. R/main.odin:113–116
adds a replay-failed context line after a false comparator return.
Preserve both requirements pending separate Stage 3 review. Capture
complete streams and fail that control on any extra byte. Never strip
context, accept a prefix or count an interim rejection as the prediction.

Require clean 0, builds 0 and mutant 1 with the exact first difference
and required native effect. Earlier differences, a second late refusal,
store error, failed emitter, invalid pair, crash, timeout or survival
kill nothing. Preserve accept-late-output and RESEND_BLOCKER as open,
including actual late execution/payload and a real resend boundary.
Preserve all other mutants, both judgment-order witnesses independently
of collapse and suffix reversal, changed digit 1 and missing ID 2.
Continue the full inventory and fail on any unmet obligation.

The coordinator retains separate complete log paths and numeric terminal
statuses per child, exact redacted argv, revision, inputs/imports, options,
tools, Raven pin, engine, bounds, counts, seed, mode, hashes and cleanup.
Keep identical-input reuse and search limits from the repair, simulation,
exhaustive safe with definedness, each individual denial and proof,
current native replay, both required mode configurations, safety and
discovery distinct. Unavailable evidence, including Veil, keeps the gate
open. Full project testing remains a final integration responsibility.
