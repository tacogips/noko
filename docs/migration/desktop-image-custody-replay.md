# Offline replay of private image returns

This refines [the production replay boundary](desktop-image-private-custody.md#later-production-replay-boundary)
at Noko d85203e1d0401dda743eff75f761832148d30031. Keep the
[module split](desktop-image-custody-test-module.md), [return contract](desktop-image-private-return.md)
and [evidence scope](desktop-image-custody-observations.md). The invariant for the
consumer is that each claimed comparison has independent evidence from that
invocation at that cut, including unchanged fields. One missing observation
leaves the cut open. A refusal can have effects. A successful pipe return is
provisional. **No delivery credit.**

## Two independent changes

Use sibling Python files under `tests/native_completion/services/`. Preserve
the trusted single import identity of delivery_pipe and its lazy codec import.
No changes to production, callers, gates, workflows or discovery.

1. The reader implementer owns `custody_itf.py`, `custody_inventory.py`,
   `custody_compare.py` and their corresponding `test_*.py` files. Own the
   independent input pins, expected types, schemas, comparison, accounting
   and integration tests. Only this side opens evidence. Follow the held-input
   and missing-field rules of [approval replay](../../tests/desktop_image/approval-replay.md).
2. The endpoint implementer owns `custody_types.py` (shared immutable value
   declarations below only), `custody_session.py`, `custody_fixture.py` and
   `test_custody_session.py`. Deliver the types first. Exercise the session
   independently on explicit stimulus sequences. Use the isolation and
   hand-packed vectors in test_delivery_pipe.py, test_delivery_pipe_transfer.py
   and test_delivery_return.py as precedents. No reverse import of reader,
   inventory, comparator, models or their test modules.

The comparator imports types and the four session operations. Reader tests
can proceed on raw bytes before integration. Fixtures may supply arguments
and environmental faults only. The only implementation oracle is the current
production code under observation. Test doubles for comparator unit tests
can never be registered as evidence producers.

## Frozen input contract

C and T below are `delivery_custody.qnt` and `delivery_custody_cases.qnt`
in that services directory at 335b79525bccba0942424e5908f2afa908463be0.
Require SHA-256 respectively
`460631652d600550df06d7eb9534b0a1200e9c827427415c892ce67792055fd4` and
`d4f0527ca020a38627b988e83c3998cf53d3d03cd84e8ef89dd56bbab29a4085`.
Bind T's sole import to C. Use the coordinator's original evidence indexed
by qv129.json as recorded in the observations. The incoming qsval120.py,
qcmp122.py and quagg121.py describe the formats. Never execute or import
incoming code. Preserve their checks and strengthen these as follows.

* Sampled, Rust seed 12345, init/step/safe, 1000 samples of 96 steps.
  Require qsm121 key `00d8ab1f3f83541a9dfa67bfa7a4a4241d8551b6e840833ded76986bf2e47c62`.
  Bind qscompare122.json SHA-256
  `b625a58756707f4b700ed01226b229a7020d9526233fa06a667541727f95546e`.
  Its rows are index, old digest, **new digest**, states-tail digest, 97.
  Use new raw bytes and manifest lengths. Iterate out_0.itf.json through
  out_999.itf.json numerically, preserving repeats and output indices.
  Require 97,000 states and 1,317,806,817 bytes. Keep the original Result true,
  full numbered transcript and validation provenance.
* Directed, Rust seed 12345. Bind quagg121.json SHA-256
  `67dd49556ac398cdf684b5e92a1a4a7c358adadc148b8c58283f174d8faf6934`.
  Independently enumerate T's local run declarations once in source order.
  Require exact ordinal, name, part, length, digest, rows, terminal and
  recorded step summaries for each `<name>.itf.json`. The 715 ordinary
  `_run` names in their own order partition by offset 0..12 stride 13 into
  part00..part12 of 55 each. The five named controls below form controls.
  Join each part to its distinct manifest, exact selector, passed names,
  original products and directory listing. Require 46,049 states and
  623,411,828 bytes including 176 control states and 2,382,847 control bytes.
  Terminal histogram including controls is 507 refused, 199 unavailable,
  nine match, one legacy, four pending. Preserve every cleanup and idle.
  No 97-state assumption on directed files.
* The coordinator supplies independently authenticated manifests, original
  headers and products under private read-only roots. Check original keys,
  tool and option identities, exit zero, complete cleanup and intact streams.
  No pins learned from the candidate directory. Reject missing or extra
  files, links, aliases, traversal, duplicate identities and name changes.
  Hold roots, open relative to them without following links, require regular
  single-link files. Compare named and held device, inode, mode, links, uid,
  gid, size, birth where available, mtime and ctime before and after, excluding
  access time. Read exactly pinned positive length plus an EOF probe, hash
  the same bytes decoded, recheck listings and close with errors checked.
  Bound each file and state count by its exact independent entry, aggregates
  by totals above. Process one trace at a time. Preflight the whole inventory
  before dispatch, revalidate on consumption, invalidate the report on drift.
  Missing pins or originals leave inventory open. Never rebuild absent rows
  from summaries, scripts, twins, neighboring states or final outcomes.

## Exact decoding

Use strict UTF-8, one complete JSON value, duplicate-key rejection at every
depth before dictionary construction, no floats, nonfinite values, surrogate
escapes yielding unpaired surrogates, trailing content or implicit conversions.
Limit nesting to 32 containers and integers to unsigned 64-bit metadata.
Check exact primitive types including bool versus int. Reject unknown members
at every level. Use explicit errors even with assertions disabled.

Both roots have `#meta, vars, states`, vars exactly `["machine"]`. Only
sampled also requires `params: []` and `loop: null`. Require exact pinned
metadata including format ITF, format-description
`https://apalache-mc.org/docs/adr/015adr-trace.html`, status ok, integer
timestamp, description and source. Sampled source is the original absolute
C argument from qsm121, never today's resolved checkout. Its description
starts with `Created by Quint (Rust version) on `. Bind any serialized empty
variable-type metadata to the exact Rust header key set in the pinned
original. Directed source is `tests/native_completion/services/delivery_custody_cases.qnt`
with `Created by Quint on ` and just the six metadata members above. No pending
diagnostics. States are an ordered list of exact `#meta, machine` records.
Require consecutive integer index from zero. Rust file output also carries
diagnostics string `"[]"` per evaluator/src/itf.rs. Directed CLI re-encoding
uses index alone per quint/src/itf.ts. Never accept arbitrary falsey values.

Machine is exactly `{tag:"Full", value:FullRow}`. Reject Local. FullRow has
only state, last, result, violations, dispatchError. Require literal false
dispatchError. State is a sole `#map` list of exactly 197 two-element arrays
of sole `#tup` wrappers around three strings each. Violations is a sole
`#set` list of sole `#tup` wrappers around two strings each. Reject duplicate
decoded tags or set elements before canonicalization. Ignore map/set order
only. Require the identical exact key set on every row.

### Tag and cell dictionary

Use the following expansion of C's tagSet. Each line groups fields by allowed
first cell atom. Unless specified, add initial `none` to each listed domain.
The last two atoms must both be `none` except for captured firstFailure.
Counts start at string `0`, permit `1` only thereafter or unchanged zero.
C's proof overflow `2` cannot pass. No numeric or boolean substitutes.

| Tag prefix | Fields | Nonempty atoms or exception |
| --- | --- | --- |
| global,none | route | armed legacy uncontrolled |
| | entry60 entry61 | free occupied error |
| | disposition | pending initially, legacy match refused unavailable, no none |
| | containment | pending initially, assured lost, no none |
| | matches | count |
| | approval exportRoots measurement log retained | A |
| | forwarded | A B |
| | manifest after | yes failed skipped |
| | cleanupError exitChecks finishY logDrain outer pins reader receipt removedL removedX retention stack unavailable veto | yes |
| | firstFailure | (failed,site,cause) |
| L/X/Y,none | cancelled dead failed inputs stopping | yes except L.stopping stays none |
| | cut | L starts select, uses launchCuts and terminal without none. X uses exportCuts and done. Y uses deliveryCuts and done |
| E/D,none | setup | free occupied error |
| | creator childBirth popen pipe groupBirth adoptParent waited | A |
| | spawnSample adoptSample | B |
| | writerOrigin parentSample receiveObject receiveSource decodedSource pending joinedSource | A B |
| | spawnPass | sole |
| | childState | registered exited reaped unknown |
| | kernelStatus status | zero nonzero signal |
| | spawnCount sendCount reapCount receiveCount joinCount | count |
| | adopted execProtected onwardAttempt ready fullWrite ioObserved eof streamAccepted decoded readerReleased joined drained drainDebt transferDebt waitDebt stopSent | yes |
| | stray | open gone |
| | stream | one maximum prefix, also foreign-valid on E |
| | streamSource | A, also B on E |
| | readShape | one maximum prefix extra malformed other-kind foreign-valid empty |
| | readProgress | partial complete overflow |
| | frameGate | real, also withoutEOF only on the faulty EOF suffix |
| E/D,R/W/T/C | life | owned released close-uncertain process-lost |
| | number | free initially, original replacement, no none |
| | nonblocking cloexec attempted | yes |
| | closePhase | settled uncertain |
| E/D,R/W only | landing | slot60 slot61 |
| E/D,T only | landing | differentNumber |

That is 29 global, 18 owner, 96 edge and 54 handle tags. C has no
C-handle landing. Pin the three cut lists literally from C. Freeze allowed
first-failure pairs from the markFailure call sites, including guard fallback
checkError, overflow badFrame and group nonzero/signal. Check the first
capture against that site's stimulus and preserve its entire triple across
later failures. Do not accept arbitrary pairs of independently valid strings.

### Labels and controls

Require exactly eleven nonempty string members of last in the Stimulus
declaration below before converting only edge, `none/E/D` to `0/2/1`.
Use literal `none` for unused coordinates. Closed result set is skipped, ok,
absent, refused, unavailable. Validate row zero against initialCell for
every tag, init with all other fields none, skipped and empty violations.
Forbid init later. Independently transcribe C's finite request **input**
templates into checked tuple membership tables, including each literal
fact list and fault pair, actor, site, source, target and defaults. No
offers, votes, branch selection, state updates or execution of Quint.
Reject cross-products of valid atoms. Check pinned ordered labels as well
as membership. For example cut defaults site to op, E parent/child are L/X
and D are X/Y. setupProbe targets slot60/slot61. An ordinary D read is
`(read,D,X,R,A,none,one,read,none,complete,none)`. Its live challenge
changes site to exit, wrongObject changes source to B and cause to
wrongObject. A continuation error uses readContinuation with shape and
progress none. A second successful split read still uses read. Preserve
unwind, terminal, waitGap and publish targets exactly.

All ordinary rows have empty violations. For each control require identical
ordered stimuli to its corresponding lowercase `*_twin_run` through the
challenge and identical Full rows up to but excluding the challenge. Check
the ordinary refusal there, then retain its entire cleanupTail. Control
indices below include init at zero. Require empty before the named index,
exact singleton from there through the last row, result ok on the offending
effect and pending disposition except for veto. Bind all eleven coordinates
to C's named scripts and T's suffix, including all unchanged defaults.

| Control | First index / last index | Challenge and required effect | Singleton |
| --- | --- | --- | --- |
| origin_effect_control | 32 / 32 | D wrongObject read above, receiveObject B and reapCount 1 | D,wrongObjectConsumption |
| cloexec_effect_control | 13 / 13 | E X adopt missingCloexec target verifyCloexec then execCheck C, execProtected yes with C.cloexec none | E,unsafeExec |
| wait_effect_control | 29 / 29 | D live read at exit, receiveCount 1 and reapCount 0 | D,prematureReceive |
| veto_effect_control | 61 / 61 | L cancel at decide, cancelled decision/before, then decide despite veto, match and matches 1 | none,erroneousMatch |
| eof_publication_control | 34 / 36 | D X eof R wouldBlock positiveRead after strayOpen, frameGate withoutEOF, then decode R one and dropR, pending A with eof none | D,publicationWithoutCertificate |

Never dispatch the five faulty traces as production expectations. Their
176 rows are inventory only. Preserve all ten separately keyed random and
constructive violations outside these files.

## Python boundary

Use frozen slotted dataclasses for the following records, with positional
fields in declaration order. Use exact built-in types and immutable owned
tuples throughout. Validate at construction and again at the process boundary.
The shared declarations in custody_types are through Snapshot below.

```python
type Tag = tuple[str, str, str]
type Cell = tuple[str, str, str]
type Store = tuple[tuple[Tag, Cell], ...]  # unique, sorted by tag
type Violations = frozenset[tuple[str, str]]
type Result = Literal["skipped", "ok", "absent", "refused", "unavailable"]

@dataclass(frozen=True, slots=True)
class Stimulus:
    op: str
    edge: Literal[0, 1, 2]
    actor: str
    handle: str
    source: str
    cause: str
    shape: str
    site: str
    selection: str
    progress: str
    target: str

@dataclass(frozen=True, slots=True)
class Observation:
    state: Store
    last: Stimulus
    result: Result
    violations: Violations
    dispatchError: bool

@dataclass(frozen=True, slots=True)
class Event:
    serial: int
    owner: str
    generation: int
    edge: Literal[0, 1, 2]
    operation: str
    handle: str
    fd: int | None
    requested: int | None
    returned: int | None
    error: str | None
    digest: bytes | None

@dataclass(frozen=True, slots=True)
class Partial:
    cells: Store
    result: Result | None
    reason: str

@dataclass(frozen=True, slots=True)
class Snapshot:
    value: Observation | Partial
    events: tuple[Event, ...]

# custody_session, Session is an opaque unique owner
def start() -> Session: ...
def advance(session: Session, stimulus: Stimulus) -> None: ...
def observe(session: Session) -> Observation: ...
def snapshot(session: Session) -> Snapshot: ...
def close(session: Session) -> None: ...

# reader side only
@dataclass(frozen=True, slots=True)
class Entry:
    corpus: Literal["sampled", "directed", "control"]
    ordinal: int
    part: str
    name: str
    size: int
    sha256: bytes
    rows: int
    source: str

@dataclass(frozen=True, slots=True)
class Expected:
    index: int
    state: Store
    last: Stimulus
    result: Result
    violations: Violations
    dispatchError: bool

@dataclass(frozen=True, slots=True)
class Comparison:
    status: Literal["complete", "partial", "unsupported", "mismatch"]
    checked: tuple[Tag, ...]
    differences: tuple[str, ...]

def inventory(root: Path, evidence: Path) -> tuple[Entry, ...]: ...
def read_trace(root: Path, entry: Entry) -> tuple[Expected, ...]: ...
def decode(raw: bytes, entry: Entry) -> tuple[Expected, ...]: ...
def compare(expected: Expected, actual: Snapshot) -> Comparison: ...
def replay(root: Path, entry: Entry) -> tuple[Comparison, ...]: ...
```

Use raw 32-byte SHA-256 values. Entry.name is the exact basename, part is
the validated directory label (use sampled for the sample root). Bind the
inventory once per run to held roots and immutable pins. The runner owns
these until final recheck. Reader exceptions invalidate inventory. For
ordinary entries require one comparison per index. Reject a control at
replay entry. No boolean success via empty reports.

Start from a fresh fixture per trace. Snapshot init before advance. Pass
only the current validated last to advance, once per following index. Never
pass file identity, ordinal, state, expected delta, result, control flag,
future labels or terminal information to the session. Snapshot and observe
are repeatable reads of the same captured cut without advancing or consuming
events. Observe raises `IncompleteObservation` on Partial. Snapshot provides
the explicit partial alternative, including empty cells and absent result
for unsupported work. A reason is mandatory. Missing is distinct from
observed `none`. No default init image, inferred idle, copying previous
expected fields or fabricated dispatch/monitor success. A session fault,
timeout, extra effect, lost event or cleanup failure fails the run.
Close in finally, preserving primary and cleanup failures. Idempotent close
never retries an uncertain descriptor. Reject use after close and copying.

Keep a separate raw ledger per fixture. Serial numbers increase across cuts.
Events identify real process and object generations by session-local tokens
bound at acquisition. Record pass sets, fd identities and flags, syscall
arguments, returned lengths, status, exceptions, deadlines, cancellation
samples, body digests, close attempts and outcomes in order, using separate
events for distinct samples. Keep actual bytes private for comparison.
The session retains strong references to each Popen until final reap and
audit. No PID or descriptor number alone establishes identity. Distinguish
fixture operations, actual endpoint calls and teardown. Do not mix their
counts. Cross-process observations require checked ordered barriers and
a bounded private channel outside the return stream.

Comparison checks every supplied value and exact type, including stable
fields, against the same indexed expectation. For full observations require
all 197 tags, actual last, result, violations and dispatchError and independent
event evidence. For partial observations require exactly the applicable
measured fields below and check every additional claim. Validate event order,
provenance and raw effects independently of normalized cells. A missing
required measurement on a supported path is a mismatch. Never demote a
failed supported attempt to unsupported. Unsupported rows remain in order,
including init, gaps and final probes. Gaps preclude full correspondence
across them. Never start from a projected checkpoint or repair an earlier
gap using a later match.

## First real endpoint observations

Bound the first implementation to the following ordinary input patterns on
**both** edges. Recognize by exact current stimuli and existing real resources.
Use the names below as mandatory integration examples, never dispatch keys.
Process every other trace too, recording unsupported work explicitly.
An isolated edge can start at its actual setupProbe after unsupported outer
work. Its synthetic parent proves no ancestry. Maintain separate fixtures
for E and D. They cannot certify a shared X. After an unsupported operation
that could affect that edge's resources, stop claiming dependent observations
there. Keep the other edge independent. In the clean examples, unrelated
outer cuts merely leave held handles parked. An unsupported execCheck,
freeze, measure, finish, parentCheck, group or join never confers authority.
Use only the fixture's own independent local prerequisites for endpoint tests.

Use a private, fresh isolated interpreter as in test_delivery_pipe_transfer,
empty environment, isolated imports, closed ambient descriptors and checked
stdio. Only synthetic owned pipes, vectors and controlled Python children.
One parent and one active writer child per edge, at most one additional
zero-exit child per edge for wrong-object tests. No shared monkeypatches.
Use bounded request/reply barriers around the actual calls. For example
a worker running prepare reports the completed probe before entering pipe,
then waits for the next stimulus. Pause before the next real operation,
copy observations while valid and resume the same stack. Block the child
before adopt, send and exit as needed. A wrapper may limit a real read or
inject a designated syscall failure. Always record what actually happened.
No replay of an endpoint from scratch to obtain interior cuts, no fake
return values for successful calls, no replacement guards. If an operation
runs ahead, retain every intermediate snapshot in FIFO order and reject
unmatched effects. No lookahead to choose a fault. Bound buffers to 256
events per cut and 64 KiB of private control data per cut per worker, fail
on overflow. Use 45 seconds as the outer fixture watchdog per edge with
bounded teardown on expiry. Keep production's stricter one-second I/O
budget and caller deadline, including waits inside a call. No sleeps to
order races. Always stop, reap, join, restore interpositions and release
owned handles even on cancellation. Check sentinel identity and leaks.

| Input slice | Required actual evidence and comparison |
| --- | --- |
| setupProbe through dropW | Call delivery_pipe.prepare once. Compare setup free and result absent on F_GETFD EBADF. On an owned occupied slot or injected non-EBADF probeError compare occupied/error and refused, verify no allocation and intact sentinel. At allocate sample both R/W life, number, nonblocking and cloexec. At configure verify both flag pairs and R-before-W order. At lift verify F_DUPFD_CLOEXEC from W, exact T number and all four T fields. At dropW check W close and successful publication, singleton pass_fds and retained R/T. Require ok for each successful operation after the free probe. |
| spawn, dropT, adopt | Spawn a real Popen with that singleton and close_fds, check inherited C identity and flags. Record actual spawnCount and spawnPass. Call spawned once, inspect binding before T close, compare transferDebt on binding and discharge, and T close. In the gated child call adopt once, verify FIFO, write access, nonblocking and actual CLOEXEC readback, compare adopted and C life, number and flags. Compare successful dropT and adopt results. Leave the whole caller spawn verdict open. |
| send, dropC | Use independent frame_for-style one or maximum bytes. Call Writer.send once with deadline and cancelled callback. Observe codec validation, actual single os.write, compare sendCount, fullWrite and stream from the bytes and count. Observe C close in finally separately. Require successful send and close outcomes. Keep the child alive at the exit barrier for early receive. |
| exit, wait | Release for zero exit, collect independent child completion and actual Popen.wait, compare observed kernel status where available and reapCount, waited, status and childState at wait. No poll or implicit wait before the live challenge. Never infer group drain or an exit cut from the requested status. |
| read, eof, decode, dropR | Call Pipe.receive once with the registered waited child and real budget. Compare receiveObject, receiveCount and ioObserved at first I/O. Compare readShape and readProgress at each positive read. For split maximum limit the first underlying read to 17 bytes, then use the real remainder. Compare eof from a positive-size zero return, frameGate and streamAccepted at actual passage to validation, decoded on successful production decode, R close, readerReleased and pending only on checked return of the identical fixture bytes. Require ok at successful cuts. |
| wrongObject or read at site exit | Present a distinct actually waited zero Popen or the still-live registered child respectively. Require receive refusal, direct evidence of invalidated registration and retained R, an instrumented read trap and intact payload for owner cleanup. Distinguish attempted call from consuming read. No fabricated status or identity. |

For every measured close compare life, number, nonblocking, cloexec,
attempted and closePhase from ownership, flags, checked close and slot
resampling before reuse. Preserve uncertainty and report it. Compare A/B
only where bound to independent fixture origins. Keep these local comparisons
partial. Observation of a complete call requires its exit as well as interior
effects. Record automatic cleanup even when it has no matching modeled cut.

Use E kind 2 slot 60 cap 5869 and D kind 1 slot 61 cap 4808 inclusive of
header. One nonblocking write, no retry. Read at most cap plus one total,
with a positive one-byte probe at exact cap. Classify progress by cumulative
actual bytes against independently fixed input vectors, verifying content
and prefix, including split reads. The progress request can constrain
syscall size only. Classify the stream by observed bytes, never by copying
shape or progress. A zero-length request, exception, EAGAIN, successful
decode or complete byte count cannot witness EOF. Count effects from real
calls and classify results from actual returns or errors. Silence alone
cannot establish a zero count, untouched field or refusal.

Require both edges of nominal_run, maximum_complete_run and maximum_split_run,
setup60_collision_run, setup61_collision_run, setup60_error_run and
setup61_error_run, E_wrongObject_run, D_wrongObject_run, both
`*_live_wait_challenge_run` cases and applicable origin and wait twin cuts.
The same supported slices apply in sampled traces. Never use a trace name to
predict that a cut will occur. Cover the remaining twin challenges in order
as open where unsupported. For example adopt already refuses failed CLOEXEC
verification, while the model separates the sample and execCheck. Preserve
this difference. A retained-writer EOF fault needs an independently held
duplicate before C closes. Until that ordering is observed it remains open.
Never mimic the later decision veto in Python.

## Acceptance and negative controls

The coordinator runs checks later. Keep inventory, comparator tests,
production measurements, production mutations, model evidence and delivery
as separate results. No new approval step. Use the existing implementation
and independent review roles.

1. Exercise both genuine envelope shapes and corruption below the digest
   check with small independently authored fixtures. Reject missing, extra,
   reordered or replaced products, old hash column, swapped names, duplicate
   run verdicts, modified held files, bad UTF-8, duplicate nested members,
   truncated and appended values, wrong source or metadata, true as index,
   wrong length, missing init, second init, extra variable, Local and dispatch
   errors. Replace one tag while keeping 197, duplicate a tuple, permute
   tuple coordinates, alter padding, inject a C landing, invalid count,
   invalid actor/site/target combination or impossible failure pair.
   Accept harmless map/set permutations in decoder tests only. Raw pins
   remain exact. Reject shifted, missing, duplicated, relabeled or cleared
   violations, shortened EOF extension, altered twin prefix and faulty
   suffix dispatched as ordinary.
2. Run the strict inventory over 1,720 original files and 143,049 states.
   Then require 1,715 fresh ordinary sessions accounting for 142,873 rows
   including init, exactly 141,158 advance calls. Preserve ordinal, index
   and input for every occurrence. Reconcile observed event serials and
   snapshot consumption one for one, including failures and final cleanup.
   Publish separately requested labels, measured operations, measured
   results, effects, checked tags, open fields and reasons, complete cuts
   and complete traces. Count observed coverage only from independently
   evidenced calls and actual snapshots. Expected deltas, pending/terminal
   histograms, label visits and trace lengths are inventory statistics.
   No endpoint-only trace can currently count as complete.
3. Hold stimuli fixed and perturb expected cells, results and unchanged
   fields in comparator tests. The observed calls and values must remain
   independent. Alter actual values, event order, byte counts, origin,
   close history and return status with expectations fixed. Reject missing,
   duplicate, stale, cross-session and surplus events, unsupported-as-success,
   a read labeled complete after 17 bytes, echoing requested progress, a
   second receive count on continuation, or a correct final state hiding
   a wrong intermediate cut. Test missing evidence even when the expected
   value is none. Assert no fixture access to evidence files or expected
   records and no production import of replay helpers.
4. Require real successful and refusing paths above plus independent
   endpoint tests of both caps, cap plus one, short/zero writes, cancellation,
   deadline expiry, EAGAIN with a retained writer, invalid frame, wrong
   kind, duplicate use, failed close and number reuse with sentinels.
   Keep the existing parent, transfer and codec suites unchanged. Separately
   demonstrate sensitivity on isolated single-change production mutants
   that omit slot checks, CLOEXEC verification, object identity, actual
   wait, positive EOF, exact decode or checked close. Require a clean
   baseline and the intended first wrong observable effect for each.
   A fixture failure or timeout cannot kill a mutant. Preserve the later
   exec, joined-origin and final-veto mutation obligations when callers
   exist. No mutation switches in production.
5. Retain the first divergence with corpus identity, full label, index,
   field or event, original pin, seed, complete private logs, minimized
   reproducer and pre/post repair evidence. Never print private frame
   contents. Bind results to the checked consumer commit, all source and
   tool identities, options, limits, final exit, cleanup, complete log paths,
   lengths and digests. Keep generated material under private .raven and
   only minimized regression inputs under tests. Incomplete logs, missing
   inputs, unobserved required effects, hangs or unexplained differences
   keep the corresponding gate open.

The existing 827-state local proof, full-label join review obligations,
ten refutations and batched directed evidence retain their own scope.
Keep the single-batch gate open. This reader, comparison and observation
of existing calls add no independent transition system or exact algorithm.
Only a genuinely new lifecycle requires its own Quint invariant, simulation
and check before implementation. Only a new exact algorithm requires its
own Lean theorem and proof. Neither is proposed here.

Full correspondence still needs real launch, export/run_child, delivery,
shared X, both joins, containment and drains, all cleanup races, log,
retention, independent pins, unchanged reader and sealed decisions. Keep
the original 67,108,864-byte log, 4,194,304-byte line and 16,384-byte
candidate limits, all descriptor and subprocess checks, offline controls,
proofs, replay, importer, package, safety, sanitizer, mode, default and
release gates. The [paired physical rehearsal](desktop-image-offline-observations.md#retention-and-acceptance)
is separate. P1-READBACK-UNOBTAINABLE-REAL-ANCHORS remains open. This
design authorizes no live execution and records no new verification result.
