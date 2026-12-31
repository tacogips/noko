# Unbounded loopback safety and finite route verification

## Invariant and evidence boundary

For every finite prefix from `web.init` using exactly `web.step`, the final
pair `(s, inp)` satisfies **all four** clauses of `web.safe`.

1. Stopped or positive port.
2. A 200 with code `empty` implies empty inventory.
3. Published implies record equals generation.
4. In published or replaced, for a recorded request on any of the three root
   paths, the pair 200 and `console_html` holds **iff** the path is exactly
   `/`, method GET, Host port equal to the state port, announced size zero,
   mounted and navigation both true.

Keep [web.qnt](../../odin/localweb/web.qnt) byte for byte at SHA-256
`2579955f8050a55355e1e2445e52a71f935afad19b7db86af73e8dc3cb5d41cd`.
Keep the [entry design](browser-console-entry.md) and every existing gate.
The coordinator reports Rust simulation 1000 × 30 and 13 named runs passed.
The earlier setup error supplies no evidence. The subsequent full Veil search
of `web.safe` timed out with 179 seconds of search budget, **no verdict**.
Retain both records. Never repeat that search, including through aggregate
jobs. Successful bind, publish, stop and exit can repeat from generation 1
forever. Each cycle reaches a distinct stopped state. No finite depth,
generation cutoff, saturation, rollover or fresh replacement assumption
is part of the claim.

The proposed Lean result covers every reachable pair at arbitrary depth.
The additional Veil result covers a finite family of decisions and induction
steps. Record these as two separate obligations. Neither supplies the missing
original engine verdict. Leave that gate open and never mark overall acceptance
green on their strength. No new checks were executed for this design.

## Exact induction

Add `odin/localweb/proofs/WebInduction.lean`, proof only, without an ABI.
Use Lean Int for every Quint integer, String for strings and Bool for flags.
Keep all nine State and fourteen Input fields, including profile, default
values and unused operands. Define PairState, initial, Safe, and a labelled
relation Edge with one constructor per alternative in step. Each constructor
takes the original choices, their exact domain membership, the action guard
and the two exact updates from the old pair. Separate action bodies from
choice restrictions so named runs can use their own arguments. Step is
existential over labels and choices. Reach has only initial and Step closure.
State the following targets before implementing any dependent behavior.

```lean
theorem initial_inv : Inv initial
theorem preserve (x y : PairState) (h : Inv x) (e : Step x y) : Inv y
theorem web_safe (x : PairState) (h : Reach x) : Safe x
```

Inv conjoins Safe with positive generation, inventory in empty, present,
unreadable, port zero when stopped and otherwise in {4100,8787}, and this
phase partition. Published carries g, replaced carries 99, stopped, bound
and stopping carry 0 or 99. Here g denotes the current generation. Permit
99 in stopped or bound even when g is 99. Initial has stopped, requested
and port zero, g=1, record zero, empty inventory, default profile, status
zero, empty code and noInput. Prove each extra fact from initialization
and the same edges. No precondition on Reach, trace length or prior reply.
Induct on Reach, eliminate Step and case split on Edge in preserve.
Project Safe at the end. Use kernel-checked proofs without placeholders,
new axioms, native evaluation shortcuts or assumed correspondence.

Every branch constructs inp anew from noInput, including op, and frames
every unwritten field. Prove the complete transition equalities as well
as preservation. A non-request overwrites the request antecedent. Its
new reply never reports 200/empty. This includes inventory changes.

| Edge | Required split and result |
| --- | --- |
| bind | Stopped, wanted 0 or 8787, assigned 4100, both ok values. Save wanted. Success binds assigned or wanted respectively, failure stays stopped at zero with bind_failed. |
| publish | Bound. Success keeps port and writes g before entering published. Failure stops at zero with publish_failed and retains record. |
| send, send_root | Both serving phases. Record the exact input and change only status and code. Apply the request lemmas below to the unchanged port and inventory. |
| stream | Published, auth/status, accumulated 0, 65535 or 65536 plus incoming 0, 1 or 2. Compare the sum inclusively to 65536. Record incoming as announced. |
| stream_root | Published, GET / with current port, default accumulated zero and incoming 0 or 1. Both streams give zero and empty code on fit, otherwise 413/body_too_large. |
| expire | Published, 0, 14999 or 15000. At or above 15000 give 408/read_timeout, otherwise zero and empty code. |
| change | Any phase, all three inventories, op inventory, replace inventory and reset reply. |
| probe | Any phase. Zero record gives 0/no_state first. Only published with matching nonzero record gives 200/health. Otherwise 0/refused. |
| replace | Published only. Enter replaced with record 99, including when g=99. |
| stop | Either serving phase. Enter stopping with port retained. Clear iff record equals g, otherwise retain it. |
| exit_host | Stopping only. Record op exit, stop at port zero, retain record and increment g exactly once. |

Bind and publish set status zero with empty success code. Replace, stop,
exit and change reset to zero and empty code. Prove by induction on n that
n successful cycles with wanted zero reach stopped at g=1+n with record
zero. Instantiate n=98, bind and publish, replace, probe (refused), stop
(record **0**) and exit (g=100). Also prove replace and stop at 98 retain
99 through exit into 99, where a stopped probe refuses despite equality.
At 100 replacement survives stop again. Keep the generation-one
successorPreservation witness. These are reachable consequences, never
special cases added to step.

### Request lemmas

Prove for every allowed tuple the exact reply equals an independently
written decision table, then derive both reply clauses. Split on the
ordered guards even when two failures have the same status. Host is port
plus offset 0 or 1. Both families first return 403/invalid_host for offset
one. Use these remaining cases in order.

* Ordinary send takes GET or POST, token -1, 1 or 2, announced 0, 1,
  65536, 65537, 2097152 or 2097153, and both flags default false.
  Non-GET healthz or overview returns 405/method_not_allowed. Excess
  above cap returns 413/body_too_large. Caps are zero for those two,
  65536 for auth/status and 2097152 for bootstrap and x under /api/v1.
  POST with nonnegative token unequal to g returns 403/invalid_csrf.
  Absent -1 and matching tokens pass this guard. Health gives 200/health.
  Overview gives 200/empty exactly for empty inventory and 503/unavailable
  for present and unreadable. Auth status gives 503/service_unavailable.
  GET bootstrap gives 200/bootstrap. Remaining bootstrap and x cases give
  404/not_found. None of these paths activates the root implication.
* Root send takes GET, HEAD or POST on /, /?x or /nope, announced 0 or 1,
  token -1 and both independent Boolean choices. POST gives 405/method_not_allowed
  before size. Positive size gives 413/body_too_large before selection.
  Of the rest only GET / with both flags gives 200/console_html. Every
  other case gives 404/not_found. Use membership to prove non-excess
  means zero and offset zero means matching Host. Prove necessity and
  sufficiency separately, also for replaced.

## Correspondence independent of the chosen branch

Add a standalone, read-only `tests/local_web/web_induction.py` gate. Keep
it outside production and outside the solver. No compiler, Raven, pin or
shared tooling edits. Use a small reviewed translation of just this frozen
Quint syntax. Check the whole file digest above and consume the entire token
stream, failing closed on unsupported syntax, shadowing, missing, duplicate
or extra definitions. Preserve strings, signed constants, parentheses,
operator precedence, ordered conditional trees, lexical val bindings,
simultaneous primed assignments and ordered with updates. Include types,
defaults, helpers, init, all guards, domains, argument expressions, step,
safe, up and all 13 run chains and expectations in the source inventory.
Keep run-only calls such as assigned 4101 outside the step domains.

From the source tree mechanically emit canonical Lean declarations for the
types, helpers, initial pair, labelled edges with domains, Step, Reach and
Safe. Compare the entire generated region bytewise with the compiled proof
source. Pin the enclosing namespace, imports and theorem types, require the
checked targets to refer to those declarations, audit dependencies and
reject alternate definitions or bypasses. Independently enumerate every
step alternative and its Cartesian choice tuples **before** guards or
reply selection. Check names, arities, counts and tuple sets against a
separate reviewed inventory. Compare all guard and update trees including
both arms, defaults, frames and both primed values even for unreachable
arms. Never select a comparison by observed status, op alone, successful
trace, or the proof's branch predicate. In particular both request actions
record request and both stream actions record stream.

Use the same source translation for the finite model's concrete action
expressions and Safe, and compare its entire choice relation with the
inventory below. Check the finite relation against the one used in Lean
by canonical emission from the same row definitions. Keep the independent
reply oracle and preservation assertions outside the translated response
logic. Review the translator as a trust boundary. This is a checked source
mapping, not a proof of the Quint compiler. Require negative controls on
private copies after the digest stage so the structural check itself must
fail. Drop a choice, swap refusal precedence, change an unused default,
omit a frame or recorded flag, swap the two sends, change stop equality,
alter +1, weaken either implication direction and delete a finite partition.
Mutate each side separately. Require the intended discrepancy for each,
with a clean baseline. A parse crash or unrelated failure earns no credit.

## Finite single-step model

Add `odin/localweb/web_step.qnt`. Its invariant `preserved` checks the
initial pair and, on every sampled edge, Inv of the pre-state, enabledness,
the actual successor's Inv including the complete Safe, exact recorded
input and frame, and agreement with the independent decision table or
lifecycle result above. Start at an init sentinel. From it choose any
row below, store family, all operands, representative pre-pair and computed
post-pair. Then stutter on that row forever. No recursive exit cycle.
Construct rows directly from the domains, with no filtering on success,
postcondition or the value of preserved. Keep a distinct label for each
family. Check coverage by set equality before verification and require a
witness for every family, refusal priority, collision and noncollision.

Use these disjoint row families to avoid multiplying unrelated choices.

* Lifecycle rows use all five phases with the enabled actions in the table,
  records allowed by Inv, and g representatives 1, 2, 3, 98, 99, 100 for
  classes 1, 2, 3 through 97, 98, 99, and above 99. Deduplicate equal
  records within a phase. Include all bind, publish, change, stream,
  stream_root, expire, probe, replace, stop and exit choices. Use port
  zero when stopped and 4100 otherwise, empty initial inventory, neutral
  previous reply and noInput. Check actual g+1, including 101, without
  projecting the output back into the representatives.
* Ordinary decisions use published at 4100 with record g. Cross all 360
  send choices with g in {1,2,3} and all three inventories for overview
  only, empty elsewhere. This gives 1512 rows. Root decisions use the
  same canonical serving state with g=1 and empty inventory for all 144
  choices. Keep token, offset and both flags explicit. Check the exact
  reply pair as well as Safe. Keep both serving phases in the Lean proof.

Require a Lean coverage theorem for **every** Inv pre-pair and enabled
label with operands. Exhibit a row in the finite relation and prove
equality of all tested guard truth values and reply decisions, together
with the frame and update equations that lift preservation to the original
pair. For state-dependent operands recompute Host from the original port
and offset. Prove the lifted post satisfies Inv given row preservation and
the original frame facts. Prove the initial case separately. The direct
unbounded proof must stand independently of any solver transcript.

In detail, split g by the six classes above and record by phase. Equality
to zero, g and 99, token sign and equality to g for -1, 1 and 2, and
equality of retained 99 to g+1 are preserved where read. At g=2 the next
generation is 3. At 97 the next generation is 98, but exit only adds one
and tests no next-class label. Prove its exact arithmetic and positivity
for arbitrary g. This is a one-step argument, never a claim that projection
commutes with repeated increments. For send, prove by rewriting expected
that only token equality needs classes 1, 2 and other, only overview reads
inventory, and neither record nor serving phase affects the reply. For
send_root prove invariance under every positive g and allowed record by
the absent token and method/path splits. For both, prove the published
record clause directly by framing and the replaced case separately.
For all actions prove previous inp, status and code are overwritten,
profile and unused fields frame, and changing the positive port preserves
all comparisons after offset substitution. Carry unchanged inventory
and record facts symbolically. No equality of token and record is read.
Require these universal equalities for every omitted dimension before
accepting the smaller product. A failed equality reopens the design.

## Ordered gates and ownership

1. Review this design and the source mapping independently. Coordinator
   reads existing evidence first, retaining the original no verdict and
   identical intact passes. The independently proven browser state permits
   client-only work now under the entry design, including private fixtures,
   the shipped reducer, its current ITF replay and both client mutants.
   No listener, route, mount, authority or transport change in that lane.
2. Formal scope is exactly the three additions above. Freeze targets and
   row inventory, check conformance and its negative controls, then prove
   WebInduction including coverage and collision witnesses. Audit theorem
   types and axiom dependencies. Keep Admission, Bootstrap, Graphql and
   webreads proofs and all vectors. No changes to web.qnt or its consumer
   in this stage.
3. Coordinator uses `python3 -B scripts/migration/formal.py` for individual
   formal commands with the source, checker and related files as extra
   inputs where needed. Use `raven lean prove` for the proof, then
   `raven quint check` on web_step, Rust named tests and Rust simulation
   of preserved with seed 12345, 1000 samples and 30 steps. Confirm
   `raven veil install --check` readiness and require full
   `raven quint verify odin/localweb/web_step.qnt --invariant preserved`
   to exhaustion with no depth limit. Keep required Rust-first refutations.
   No Java or installation change. Any missing verdict leaves that check
   open. Record engine, options, bounds, counts, versions, Raven revision,
   transitive inputs, final exit and complete log path per command. Limit
   searches to 180 seconds, never repeat a timeout, retry a system kill
   once alone, at most two heavy jobs machine-wide. Reuse only intact
   identical passes. Review logs and the exact checked revision.
4. Require independent review of both additive results before proposing
   route work. Keep the original engine gap explicit for the coordinator.
   This design grants no waiver or automatic release of a blocked stage.
   When authorized under the entry design, keep route selection in localweb,
   framing and staged sends in webhost, asset and mount in webcli. Extend
   only the previously named localweb replay, check.py and tests/local_web
   harness for that work. Run scoped unoptimized Odin checks, counted tests,
   affected importers, safety and package gates. Keep verify:web-bootstrap,
   its original simulations, bootstrap suite, omission checks, vectors,
   first-divergence mutants and CLI controls. Require exactly all 13 web
   witnesses against the current consumer, plus the two entry mutants
   at rows 3 and 4. Never use the finite model as production replay.
5. Keep native equivalence separate. The current replay token repeats
   modulo 16, so generation 17 can alias token 1. A replacement uses
   different PID and port bytes, so native cleanup preserves it even at
   99 where the model clears it. Record these long-trace discrepancies
   separately. Never force unlink, synthesize observations or claim
   arbitrary-depth native refinement. Keep installed browser, offline
   parity, refusal, ownership, transport, authenticated access, subscription
   and independent bundle gates from the entry design. Coordinator alone
   owns final integration and the full suite once at final readiness.
