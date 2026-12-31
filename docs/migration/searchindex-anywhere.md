# Search-index induction from arbitrary integer tuples

## Invariant and first counterexample

At every checked state require `inductive = safe and framedState(cur)`.
In particular, a live head, nonzero pin and active shadow each name a
retained generation. An active shadow differs from the pin and from any
existing head. A rejected publication can therefore discard the shadow
generation without deleting either protected generation.

There is a real one-step violation **in the required weak control**.
Use the tuple order in [model.qnt](../../odin/searchindex/model.qnt),
`headOf` and `anywhere`. Take every integer component zero and every
Boolean false except for the following assignments, which replace the
indicated tuples or components.

| Choice | Value |
| --- | --- |
| hb._1, tb._1 | true |
| hn._1, tn._1 | 1 |
| flags | (true, false, false, false) |
| nums | (0, 1, 0, 0, 2) |
| kept | {1} |

Thus both head and target exist at generation 1, the shadow is on,
both builds are unfinished, the pin is zero and recovery is idle.
The world is inactive, both sources unavailable. All lists have the
constructor lengths. Initially `cur = prev = s`, `inp = mk("init",0,0)`,
`status = "Ok"`, visibility is empty and the harness counter is 0.
Every weak frame clause and every initial safety clause holds. Only
the deleted head inequality excludes this assignment from the strong frame.

Choose `(k,a,b) = (12,0,0)`. The second row has counter 1, `prev = s`,
`inp = mk("publish",0,0)` and status `Incomplete`. The first branch of
`pubVerdict` wins even with other failing checks. In `cur` replace
`sh` with the entire `noshadow` record and `gens` with the empty list.
Keep every other field, including the existing head and empty visibility.
Now both `safe` and the weak frame fail head membership. This is a
mathematical witness for the mutated initializer, with no claim of
reachability from blank. Source inspection found no strong counterexample.
The proof obligations below remain open.

## What the attempts establish

The supplied [.riela/incoming](../../.riela/incoming/) records identify
checkout 201781471a30363212cffc7cf148c5414c255c79 and Raven
9fb5bc05a5e8e5299daec843e15e59b1f72c0258. Paths in this table are relative
to that incoming directory. These are historical reports, not new receipts.

| Row in [prove_model](../../tests/searchindex/check.py) | Original request and reported outcome | Supplied logs |
| --- | --- | --- |
| quint-induction-base | model, init, step, depth 0, holds inductive, exit 0 accepted separately after earlier input drift | bounded-index3.log |
| quint-induction-control | weak, anywhere, step, depth 1, require violation of inductive, exit 3 failed | bounded-index3.log and quint-induction-control-attempt1.log |
| quint-induction-step | model, anywhere, step, depth 1, require holds inductive, exit 3 failed | bounded-indexstep1.log and quint-induction-step-attempt1.log |

The step was isolated after the control stopped the suite. Neither
failure is a timeout. The summaries alone cannot authenticate reuse,
including the base. Preserve the drift failure separately.

* In the supplied producer snapshot, `pinned/cli/check.odin:cmd_refute`
  starts Rust with seed 42, 20000 samples, one step and four threads.
  QNT501 at weak.qnt:295 rejects enumeration of Int. The simulator
  returned a runtime error before a witness or a clean miss. Only a
  simulator `.Holds` leads to the miss message and Veil dispatch.
* `veil_automatic` compiled the source and announced the uses from
  `pinned/formal/defined.odin:wrapper`. Veil then rejected infinite Int
  outside membership while building the checker and reported a further
  parser error. The announcement establishes neither definedness nor
  exploration. `pinned/formal/verdict.odin:quint_verdict` needs matching
  exit and error-free result, including a positive explored count for
  Veil success or a valid named trace for Veil violation.
* Under [the transcript contract](veilnative-transcripts.md) and
  `scripts/local_quint_native.py:decode_native_transcript`, neither
  diagnostic sequence qualifies for continuation. The terminal TLC hint
  adds no authority. Keep both failures and the missing final result.
  No Java, alternative mode, artifact retry, diagnostic exception or
  change to the judge follows from these attempts.

## Exact theorem to establish before implementation

Use mathematical Int throughout. Let F be the original frame and W the
frame obtained by deleting exactly the unique substring
` and (s.head.exists implies s.head.gen != s.sh.gen)`. The deletion
affects both the initializer and the predicate. For either frame G let
I(G) be the conjunction of the unchanged safety clauses and G on cur.
Let A(G,t) construct the initial row above from arbitrary choices t,
enabled exactly when G holds on the constructed state. Let T apply
`act(choose(k,a,b))` with the full `advance` and increment the bounded
counter once. Specify these Lean statements first.

1. For every t the constructor and guard are defined. For every enabled
   A(G,t), I(G) holds initially. For every such t and every raw choice
   in [0,21] × [0,2] × [0,2], T is defined and both rows satisfy all
   corresponding wrapper definedness obligations. For G = F, I(F)
   holds on the successor. Include the depth-zero prefix. Require no
   enabled transition beyond the bound.
2. For G = W the displayed t and choice construct a defined enabled
   pair satisfying I(W) then violating I(W). Prove the same t disabled
   by F. Prove the two directions between legal bounded traces and these
   constructions, including the counter and all four original variables.
3. Separately derive safety through eight transitions from the original
   base and the strong step by the projection below. Keep the independent
   base verdict. Do not claim safety at arbitrary depth.

### Finite proof with symbolic data

Use finite case analysis on control flow, leaving data universally
quantified. This avoids enumerating a Cartesian product of records or
choosing integer representatives. A leaf denotes **all** assignments
satisfying its path conditions. Prove every split exhaustive by a
proposition and its negation, keep all operands as exact terms and
discharge impossible leaves by proof. No assumption of feasibility or
independence of comparison results is needed. The identity valuation
maps any concrete execution to its path and evaluates that path back to
the identical records. Prove this by induction over expression evaluation,
including short-circuit branches, list operations and simultaneous writes.
This handles increments, rollback, equality of whole records and arbitrary
gaps between integers without a saturation rule.

* Keep 56 independent Int coordinates (sv 4, wn 7, hn/pn/tn/rn 10 each,
  nums 5), 40 Boolean coordinates (here, hb, pb, tb, rb, built each 6
  and flags 4) and nine independent membership bits. Prove conversion
  both ways for the powerset and ascending selection. Only retained IDs
  are restricted to 1 through 9. In particular nextgen has no upper
  bound. Absent heads, inactive shadows, unused snapshots, versions,
  permissions, modes and content retain all values allowed by the source.
  Do not assume reachable correlations. The successor may append a tenth
  element or an ID above 9.
* Factor through a lemma for any shape-correct framed state and arbitrary
  generation list. Use membership lemmas for append and stable filter,
  plus structural equality for unchanged lists. Fixed shapes are two
  sources and permissions, three keys, contents and build entries.
  Split on 22 operation selectors and prove the 198 raw triples covered
  by `choose`, including modulo aliases, both publish faults, all recovery
  choices and query scopes. Do not use the smaller reachStep.
* Prove safe indexing and replacement before simplifying branch results.
  Cover framedState and has via indices, advance and bump via the choice
  ranges and srcOf, syncVerdict and readVerdict via the two source slots,
  eligible and doQuery via keys 0 through 2, and safe via visibility
  derived from those keys plus one. Preserve lengths, bounds on fold and
  select accesses, nonzero modulo divisor and complete action assignments.
  Check the actual generated init, step and invariant guards of
  `raven_defined` and guarded `raven_inv1` on both rows, including any
  obligations outside the branch selected for the property.
* Split pending first. Only recovery can succeed there. Reopening retains
  the head and pin, restart refusal retains pending and prior, and accepted
  restart clears the pin and selects either prior or current head. Prior
  membership is conditional on existence. Outside pending, recovery is
  unavailable. Establish the pending, head-change and pin-history clauses
  against the actual previous state in each case.
* Freshness follows from every retained ID being below nextgen. Capture
  appends a fresh unpinned non-head target on success. Rival appends and
  installs a fresh head even with an open shadow. Building preserves IDs,
  interruption clears only the shadow apart from visibility. Pin copies
  the existing head, release clears the pin, cleanup with no shadow
  preserves the head and pin by its filter.
* Prove allowed installation equivalent to the successful guard under
  nonpending active shadow. Split refusals, ordinary success and uncertain
  installation. Refusal uses **both** shadow inequalities when filtering.
  Success installs the retained target. Uncertainty also records the old
  head, preserves gens and sets pending. Check both status biconditionals,
  all head and history equalities and the unavailable branches.
* World updates preserve the frame and clear visibility via keep. Only
  successful query can emit IDs. Prove each selected ID eligible in the
  unchanged world, and emptiness on every denial including revoked and
  stale. Retain precise verdicts and complete output records even when
  only membership matters to one clause.

For the projection, at depth d from blank, nextgen is one plus the number
of allocations, at most d+1. Prove by induction that gens is a strictly
increasing subsequence of the allocated prefix. Allocation appends once,
removals preserve order and recovery never restores removed lists. For
d ≤ 7 encode gens by kept, invert every world, head and shadow constructor
field, clear visible and reset prev, inp and status as in anywhere.
F ignores visibility. Advance reads none of the reset history and either
clears or reconstructs visibility. The actual successor prev can differ
from the projected one in visibility only, which no safety clause reads
from prev. Prove equality of the successor observations used by I(F),
including installAllowed. This lifts each of the eight steps without
requiring the final state to be an anywhere predecessor.

## Checked correspondence and acceptance boundary

A future supporting proof belongs beside
`odin/searchindex/proofs/Searchindex.lean` in a separate proof module.
Keep the existing proof and mutation anchors intact. Use a small reviewed
semantics for the selected Quint fragment. Bind the actual typed source
closure, exact mutation, bounded harness and generated wrapper to the
theorem. For example, reify the selected definitions from the pinned
compiler IR into typed syntax, check declaration references, field and
tuple order, literals, binders, operators, guards and assignments against
that syntax by structural equality, and prove the evaluation lemmas for
that same syntax in Lean. Treat oneOf relationally as domain membership.
Reject unsupported nodes, missing definitions, unbound choices, extra
constraints or drift. Keep the compiler as an explicit trust boundary
and independently review the elaborated source correspondence. Hashing
a hand translation alone does not prove equivalence. Require kernel
checking without admits, sorry or new axioms.

For the constructive example prove exact decoding of both complete rows
and the inverse projection to `cur, prev, inp, status` with lossless ITF
integers. Bind the decoded pair to the actual W constructor and T relation,
counter 0 then 1, and the failing endpoint. For an engine-selected pair
allow any genuine witness satisfying the same contract. Recover tuple
choices by inverse construction, check the ascending subset, and demonstrate
a raw triple producing every second-row field. Reject missing fields,
duplicate keys, changes to inactive data, false statuses, broken prev,
wrong counters and endpoints still satisfying I(W). Strip only the
harness counter and round-trip both states. Keep the example as a proof
object only. Never manufacture `induction-control.itf.json` from it.

**Open upstream dependency.** The pinned producer cannot complete either
original anywhere request on the supplied evidence. A local proof can
settle the mathematics but cannot supply the required native results.
Under [the existing contract](veilnative.md) production needs upstream
support on the unchanged automatic paths. A sufficient implementation
would let Rust instantiate a legal concrete tuple and evaluate the real
weak step, or report a genuine clean miss followed by a Veil witness.
Veil needs exhaustive symbolic coverage of the strong arbitrary tuples,
including definedness, with a truthful supported exploration count.
A symbolic producer must establish what it counted under the existing
wire contract. Never substitute a proof leaf count for explored states.
If that contract cannot be met, the gate stays open. Require a genuine
lossless engine trace, or the already permitted separate Rust artifact
only following a qualifying decisive projected violation. Keep
`project_control`, the driver checks and exact three accepted labels.
No local tooling, pin, vendor, production or model change is authorized.

After separately reviewed upstream availability, the coordinator owns
preflight, original bounded requests, proof execution and comparison
with retained evidence. Preserve the 180-second search limit, two global
slots, timeout history and single isolated system-kill retry. Reuse only
identical authenticated inputs with intact logs and artifacts. Bind
source and import bytes, mutation, harness, proof and mapping inputs,
options, tool identities and Raven revision. Retain closed streams,
complete log paths, final statuses, cleanup and artifact hashes for every
attempt. A contrary result blocks acceptance. Keep all 18 obligations,
independent overlap, existing Lean controls, directed and seeded traces,
eight reach goals, current Odin replay, mutants, safety and final
integration gates. No proof, engine run, replay or test was performed
for this design.
