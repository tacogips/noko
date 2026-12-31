# Decision on source encoding for Delivery and Interrupt

**Invariant.** At initialization and after every finite prefix of the original
ordered transition system, require the whole original `safe` and Raven
definedness. Preserve each labeled choice and input, disabledness, every
partial evaluation and its guard, every successor and observable, stuttering
and deadlock. Preserve every required violation and directed assertion too.

**Decision.** Keep both sources. Neither blocker has a demonstrated local
fix compatible with the standard compiled checker and original native replay.
Send Delivery to compiler diagnosis first. For Interrupt reserve one
schema-preserving projection simplification for consideration only if a
profile identifies the relevant work. Do not start a model fork, trace
converter or second verification path. Both exhaustive verdicts and full
current replay remain open. This is a source review only.

## Evidence and alternatives

The [compilation investigation](veil-compilation-limits.md) governs provenance,
selection and scheduling. The incoming files are diagnostic exhibits. In this
checkout they include the two private wrappers and Lean drivers, but neither
driver's spec.json nor the earlier task-interpreter11 directory. The six
simp failures are reported in the investigation. The 180 s Interrupt timeout
with teardown EPERM does not locate them. The private deep run displayed
5,165 states, then the driver lost the transient source and persisted no
exit status (task-deep12.log and supplement). Delivery's standard
veil-watch-delivery6.log reports failed instance synthesis, grind and missing
`State_._proxyOrdHom`. The private interpreter's 4,427 states and exit 0
come with a `Next.tr_abstract` type mismatch at configure/publish branch 7.
Neither display establishes a standard verdict, proof completion or exhaustion.

### Delivery

In `tests/watchproof/delivery.qnt`, the 67 fields of State include
`slots: List[Slot]`, `oldA` and `replacedAttempt` with 25 fields per Slot,
as well as ordered journal and suffix data. Shortening a pure update leaves
the record type to derive unchanged. The missing proxy is consistent with
an ordering derivation failure, but the log lacks the first failed goal.
Changing field order speculatively also risks changing generated comparisons.

Consider the smallest structural example. Pack the contiguous fields
`now, nextTick, delay, runEnd, stepEnd, clipped` into a fresh clock record
in their place. Copy every other field once by name and unpack by splicing
those six projections back. Field extensionality gives both inverse equations
on arbitrary records, including inconsistent clocks. Leave inp and every
choice path and argument identical. This explains the product isomorphism
only. It gives no evidence that reducing width by five suffices, that every
spread, read and update commutes, or that the checker generates equivalent
labels. In particular `sample` updates now and remaining times while retaining
the deadlines. Rebuilding clocks from derived values loses information.
Replacing slots by two fields cannot even invert arbitrary lists.

More decisively, packing moves `s.now` and `s.nextTick`.
`tests/watchproof/witness/input.odin:decode_action` requires exactly inp and
s and an exact input record. `tests/watchproof/replay/main.odin:check_state`
reads those times directly on s and compares nested slots separately.
Splitting mutable variables also changes the row. A derived flat view does
not restore the mutable ITF schema. Keeping an extra flat variable retains
the wide type and introduces inconsistent pairs. A converted trace or
separate flat simulation cannot certify the actual verified source. Reject
packing even with the elementary inverse above.

Preserve the 11 ordered step alternatives through the lane-guarded idle
which publishes Stutter, and every nested choice. For example the incoming
`raven_87_ok_reserveAgent` demands an in-range index after the term and
source guards, before testing phase. Its replaceAt check then depends on
phase and issue count. Hoisting the read can make a disabled call undefined.
Defaulting a missing slot can hide undefinedness. Preserve prefix imports,
fold order, limit 6, cap 1, maxMs 18446744073709551615 and all other
constants and domains.

### Interrupt

In `tests/taskproof/Interrupt.qnt` retain the 19 ordered step alternatives,
including the nested writer, force, selector order in unrenewedBoundary.
Timed, regress and pollBoundary also reach checkBoundary. Six reports do
not identify six calls. Splitting the action into multiple steps exposes
intermediate replies and changes snapshot, enabledness and history.
Distributing conditions into new choices changes labels even if final
World values coincide. Preserve apply's entire input, World, Reply and
Before, including whole-record equality in sameImage and the noBefore cases.

The one candidate is to read `state.anchorWall` in place of
`base.anchorWall` at the refusal, idle and known expressions inside
checkBoundary. Keep base itself and every conditional in place. For any
World w, Boolean b and integers e,t, the projection of
`if b then { ...w, expiry: e, renewedTick: t } else w` at anchorWall
equals w.anchorWall by the two cases. This requires no TTL, clock or
reachability assumption. In the incoming deep wrapper the conditional
`raven_49_base` reaches both the idle value and its floorMs check
(`raven_86_idle`, `raven_87_ok`). The substitution might save repeated
projection reduction. It leaves the larger sample, pollDue and snapshot
work, and simp may already do it cheaply. Reject it absent measured
attribution and improvement. Do not replace the renewed base wholesale,
move sampling across a guard or fold away the division check. Keep negative
deltas, ns = 1000000, the 9223372036854775807 deadline bound, both clock
axes, all cut and refusal priorities and every directed-only call.

## Conditions for reopening, in order

1. **Localize without another traversal.** The coordinator first reconciles
   retained evidence, standard history and pin as in the compilation
   investigation. Inspect only authenticated compilation products or the
   relevant elaboration stage. Identify the first failed instance and its
   effective synthesis limits, or the named expensive declaration, goal
   and work per simplification. Distinguish record derivation from action
   abstraction and doesNotThrow. Check the actual standard selectors.
   The reported comma-joined Delivery exhibit can lose both names at lookup.
   Require separate `raven_inv1` and `raven_defined`, each resolved once
   to the intended body. A conjunction in metadata alone is insufficient.

2. **Prove before editing.** A future independently reviewed proposal must
   freeze the original source closure and exact proposed expression diff.
   First machine-check the following theorem in Lean against faithful typed
   old and proposed terms, including evaluation and definedness rules.
   For the projection candidate E on entire valuations, L on ordered branch
   paths including nested choice occurrence, and I on all parameter tuples
   and recorded inputs are identities. For any other proposal require
   explicit total forward and inverse functions and both inverse laws for
   each type. Quantify over all well-typed values, including unreachable
   states, disabled paths and arguments outside directed fixtures.

   * Initial evaluations correspond in both directions. For every x,l,i,
     evaluating the candidate at E(x),L(l),I(i) equals mapping E and I
     over the original ordered results at x,l,i. Preserve multiplicity,
     short-circuit order, guard outcomes, disabled versus refused versus
     undefined, assertion failures and each demanded partial operation with
     its operands. Include the definedness of unsuccessful alternatives.
   * Prove equality of step and property definedness separately, all safe
     conjuncts, negative predicates, run expectations and complete ITF rows
     under the mapping. Induct on prefixes both ways for reachability,
     deadlocks and witnesses. For the candidate lift the projection lemma
     through all three contexts, apply, snapshot, callers and the unchanged
     remainder by congruence. Preserve the exact `delta < 0` guard and
     nonzero-divisor obligation on the other arm.
   * Require independent review of the correspondence to actual syntax,
     imports, types and Raven guards. A theorem about an unrelated hand
     model or just the projection equality is insufficient. Require a
     complete coordinator proof receipt without admits or new axioms
     before changing Quint. Afterward match the actual diff and generated
     terms to the proved substitution, rejecting any unexplained change.
     No proof or implementation is supplied here.

3. **Check the standard path.** Require unchanged original mutable schema,
   ordered action expansion, init, guard coverage and no added assumptions
   or constraints. In both incoming wrappers the selected predicates mean
   `S implies safe` and `T and S`, with T step definedness and S safe
   definedness. Check init definedness too. Compare resolved bodies against
   the originals even if generated identifiers change. Require clean
   compilation at standard settings and resolution of the abstraction
   warning. Stop if the localized work persists or selection is uncertain.

   Follow [watch commands](watchproof.md#coordinator-acceptance) and
   [task commands](taskproof.md#phase-1-commands) through
   `python3 -B scripts/migration/formal.py` for the original paths above.
   Check `raven veil install --check`, then `raven quint check M`, Rust
   directed tests matching `_run$` and safe simulation at seed 12345
   (Delivery 80 traces × 24, Interrupt 1000 × 60), then automatic
   `raven quint verify M --invariant safe`. Require unchanged exhaustive
   defaults, both predicates, no depth cutoff, exit 0, error-free ok,
   positive explored count, no violations and exactly the Raven holds
   verdict for safe. No private output, explicit backend or replay can
   supply it. Require separate Rust-first `raven quint refute M P`
   with exit 0, violated P and intended witness for every P below.

   * Delivery retains neverEpoch, neverAnswer, neverUncertain, neverSelect,
     neverReplace and neverFreeze.
   * Interrupt retains noLast, noIdle, noLate, noAction, noCut,
     noFixedRenewal, noDeliveryRefresh, noSkippedPoll, noDuePoll,
     noStoredDominance, noLiveLateRefusal, noStoppedLateRefusal,
     noUnverifiedRefusal, noCancelledRefusal, noStoppedFence and noAbsentFence.

4. **Independently require native replay.** Keep original unconverted
   corpora, regressions and fresh candidate ITF separately. Compare ordered
   inputs and every row from init, including exact witness inventory,
   against the corresponding baseline. Investigate any drift. Drive the
   current production consumers only from decoded inputs, comparing actual
   results, durable images and effects independently. No skipped fields,
   regenerated expectations or credit for unsupported operations.

   * [Watch repair](watchproof-repair.md#coordinator-acceptance-on-the-reviewed-revision)
     requires the original 65 directed plus 80 seeded Delivery traces and
     all additions (104 directed declarations in the current source).
     Keep public replay, physical take and full mixed runhost witnesses,
     cuts and all eight mutations. The take witness alone does not cover
     the mixed visitor. The required full delivery witness is absent here.
   * [Task repair](taskproof-repair.md#mandatory-phase-2-interrupt-protocol)
     retains the original 34 directed Interrupt cases plus additions
     (55 directed declarations here), paired workhost emission before
     each one or traces invocation, independent preflight, transcript and
     store comparisons, and paired mutation controls. The current
     `tests/taskproof/replay/schema_darwin.odin` row lacks before and its
     reply has only disposition and refusal. `interrupt/trace_darwin.odin`
     likewise lacks the expanded host and writer observations. The paired
     emitter is absent here. Keep these owner repairs open independently
     of compiler work.

5. **Accept only complete evidence.** Preserve both histories and compare
   every prior verdict on identical obligations. Missing or contrary
   results block acceptance. Reuse only intact successful logs for matching
   inputs, imports, options, tools and pin. Record revision, digests, argv,
   limits, engine, seed, count, final numeric exit, complete log paths and
   teardown. Respect the two shared slots and 180 s limit unless a longer
   limit is justified in advance. Never repeat a timeout at identical
   limits or infer success from missing status. Retry a system kill once
   alone. Keep owner wiring, all sibling proofs, refutations, mutations,
   native and safety gates and independent review. Only final integration
   runs the full suite once.

## Upstream disposition

If localization confirms a compiler limit, submit the unchanged reproducer
and first failing goal upstream. Seek scoped instance synthesis resources
at the actual derivation, repair the branch projection proof separately,
and use checked intermediate projection lemmas or targeted simplification
for measured expensive proofs. Require total unique selector resolution
if the standard producer loses a predicate. Preserve every generated proof
and executable definition. Any eventual adoption requires separate review
of a mainline Raven revision with gitlink, bootstrap pin, compiler inputs
and pin tests together, followed by the same acceptance checks. Keep the
current pin, shared installation and prior evidence untouched. No local
compiler patch, budget override or alternative pass route is authorized.
