# Exhaustive safety for X submission

**Invariant.** For every finite execution from the exact `init` through zero
or more exact `step` transitions, the last pair `(state,input)` satisfies
`defined and custody and acquisition and authority and evidence`. Check the
actual post-event, including initialization. Keep all five definitions and
their dependencies in [the source](../../tests/socialproof/xlock/x_submission.qnt).
No depth, fairness, successful completion or healthy environment assumption.

## Counterexample review first

I found no reachable violation by inspection. This is undecided. In particular,
try to falsify the following arguments before spending time on larger checks.

* A denied or stale send goes to afterWire rather than release. If sender
  already equalled the actor, the event clause in authority could fail.
  But reaching send requires this invocation to have won a missing slot 0,
  and no prior attempt may coexist with that missing row. A stale Missing
  reader can acquire later, even with the same role after restart, but its
  full write sees exists. No fresh path from there to send.
* A nested apply could break custody by creating or acquiring. Its parent
  already holds inode 1 at beforeConsume. Neither cut nor crash can move
  that parent while 3 is active. Disappearance requires zero fds. A child
  reaching flock thus conflicts even if the other process finishes. Do
  **not** assume the parent saw a still-missing row. It may have lost the
  publication race before acquiring. Child 3 can redirect through a verified
  readApply to statusPreview and eventually return Complete without selection.
* Try changing reply under a pending or returned reader. Receipt bytes need
  a settled reply, and only the single passage through send and possibly
  observe can settle it. A verified read can promote full bytes even before
  writer sync, including when that sync later fails. Neither failure nor
  crash rolls back the promotion. An unrelated read cannot promote.
* Busy need only have a live opponent at the flock event. That opponent
  can disappear by crash before closeRejected. Conversely ioUncertain can
  leave a done caller with an fd, block a new lock and subsequently crash.
  Host can remain true after the selected caller re-enters. Requiring a
  current winner in that state would reject legal histories.

A failed inductive case is initially just a predecessor satisfying the proposed
strengthening. Retain the exact valuation and source branch. Seek an init
prefix using the unchanged guards, then check every original transition and
the first false original conjunct. Only such a chain refutes safety. Preserve
and minimize a real witness with the coordinator, stop acceptance and review
the model or contract separately. Refine spurious predecessors by proving a
new reachable fact from init and all steps. Never filter the offending row.

## Evidence boundary

The [witness supplement](socialnative-x-submission-witness.md) and supplied
`.riela/incoming/` records identify source SHA-256
`579ff9fb13d56b0bb446d62220c496de4549a25e278c88bf6cc5904d52165bb4`.

* `xveil1-step-timeout.json`, key
  `d47ea6caafa9542ab0965c66eec7a2ae7499c9a691e4fdec3267a4c60c8dacce`,
  reports interrupted at 180.009 s, teardown EPERM, owned processes gone,
  no normal exit or verdict. Retain the referenced original xveil1-step.log.
* `xsubmission-tlc4.json` and `xsubmission-tlc4.log`, key
  `b51a08c7d1909865ac78720c65c70c3c70a75b3f380803ade593f6bed990c88c`,
  report staged translation, exit −15 at the 180 s limit, cleanup complete,
  JVM closed. Last Progress(22) has 6,770,522 generated, 212,683 distinct,
  63,973 queued. It gives no closure. Preserve the translation record too.

Neither search may be repeated at those limits. The proposal below uses new
finite proof obligations. No check was run for this design. Keep the original
positive obligation open until the whole certificate is checked and accepted
as a proof of that very statement. Keep both historical results unchanged.

## The theorem and the source boundary

Use induction on the source relation. In schematic Lean notation let Q be
the checked syntax of the pinned module, S the entire state and E the entire
Input. Define Reach by the initial and successor rules only.

```
base     : Init Q x → J x.1 ∧ Safe Q x
preserve : J x.1 → Step Q x y → J y.1 ∧ Safe Q y
positive : ∀ x, Reach Q x → Safe Q x
```

Require total evaluation separately, including guards and selected indices.
Old input is arbitrary in preserve. Prove by dependency traversal that it
is never read by step. Do not carry acquisition or clock-event implications
forward as timeless facts. Prove them anew on every edge. The final theorem
has no coverage, correctness-of-generator or verifier-success hypotheses.

Use new test-only sources under `tests/socialproof/xlock/positive/` for the
proposed Lean checker, partition emitter and controls, with a checked theorem
entry in `proofs/Verified.lean` if required by the proof gate. Keep generated
instances and evidence in the coordinator's private .raven run. No change to
the original module, tooling, production, replay or existing gate is needed
in this design. The following bridge is required work, not an existing API.

1. Embed the complete source bytes as data. Compare byte for byte with the
   checkout at evidence creation and consumption. Have Lean check a lexical
   and parsing derivation against those bytes, through EOF. Use a small
   reviewed grammar for this file with exact token boundaries, comments,
   strings, signed literals, precedence, associativity, scopes, explicit
   and inferred types, record spread and overrides. Reject unknown syntax,
   ambiguity, shadowing mistakes, duplicate definitions, unresolved names,
   cycles and unexpected imports. Preserve all declarations including
   directed chains and mutants. Compute the actual transitive closure of
   init, step and safe by resolved declaration identity. Prove that excluded
   declarations cannot affect those roots. A line cutoff or regex inventory
   cannot establish this.
2. Give the used Quint fragment a reviewed relational semantics in Lean.
   Use mathematical integers, structural equality, lexical let binding,
   ordered lists, finite extensional sets, lambda binding, filter/size,
   contains, exists and forall. Check nth and replaceAt bounds at evaluation,
   including fallback caller and row branches. Model any by union, all by
   simultaneous constraints, oneOf by membership at its lexical scope,
   and record by equality of **both** primed variables with evaluated values.
   Respect conditional evaluation and check definedness even for eager
   local definitions. Reject unhandled effects or partial assignments.
   Review this semantics against pinned Quint, including the distinction
   between action choice and boolean disjunction. This language interpretation
   and the binding of external bytes are explicit trust boundaries.
3. Prove by syntax recursion that expansion to guarded leaves is equivalent
   in both directions to those roots. A leaf has declaration/call-site path,
   bound choices, guard, complete successor expression and seven event
   expressions. Preserve correlations of repeated uses of a choice. Retain
   a mapping even for unused choices and duplicate successors. Prove the
   unions equal before sharing identical subexpressions. Separately lower
   safe from its own syntax tree, without reusing inferred action guarantees.
   Check equality to the complete conjunction, including all quantifiers.
   Produce a ledger from the checked trees keyed by source span, path,
   choice, target conjunct and actor indices. Every cell needs a proof,
   including impossible guards and unchanged fields. Compare exact key sets
   and multiplicities, rejecting gaps, extras and duplicates.
4. Prove the lowering and projection lemmas in Lean. A generated second
   implementation, source digest, matching list of action names or agreement
   on traces alone supplies none of these proofs. Use kernel-checked proofs
   without sorry, admits, new axioms or external verdicts as axioms. Audit
   theorem dependencies. If the source bridge cannot be completed, report
   only partial lemmas, even if all finite models pass.

## Candidate strengthening J

Use the conjunction below together with the state-only parts of safe. Split
universal clauses into indexed obligations. These are proof targets, never
new step guards. Prove domain closure before using finite encodings. Derive
the finite string sets from source literals and data flow, retaining the
empty string, all causes and every Result component. Include initial values,
copies and computed outcomes. Prove all bounds on arithmetic before encoding,
including the possible failing successor attempts = 2.

**Custody.** Before fixture the state equals initial. Thereafter leaf is one
of the five fixtures or vanished. A nonzero creator is a role and implies
safe leaf. Track the following local classes for each of 1, 2 and 3.

| Stage | dir, fd, hold and further facts |
| --- | --- |
| exclusive, lookup | 1, 0, none |
| validate, cleanup | 1, 1, none on safe, disposable or unsafe |
| flock | 1, 1, none on safe or disposable |
| every protectedStage, including release | 1, 1, live on safe or disposable, process role only |
| done with uncertain | 1, 1, uncertain on safe or disposable, process role, releaseIO and u0 |
| all remaining cases | 0, 0, none |

At most one live or uncertain holder combined. A zero nestedParent implies
idle child. An active child implies a process parent at beforeConsume.
Keep the parent ID after child return. The parent blocks a child acquisition
via the actual opposing predicate. Preserve again exactly through updates,
including crash. No child enter or crash. Do not deduce that done implies
zero fd. For cleanup restrict causes to metadataIO, unsafe, EIO,
EWOULDBLOCK and unprovedConflict. This excludes a preexisting Busy cause
when proving the close biconditional.

**Journal and exchange.** Keep the evidence prefix implications, consumer
domain and equivalence, sender and attempt constraints. Allow each slot
missing, partial, full or durable. Prove a frame relation on every edge
from missing to any value, partial to itself, full to full or durable,
durable to itself. Once set, consumer and sender persist. Use this exchange
table, with blank meaning the empty string.

| attempts | sender | peer | reply |
| --- | --- | --- | --- |
| 0 | 0 | blank | blank |
| 0 | 0 | noEntry | Unsent |
| 1 | consumer in roles | blank | blank |
| 1 | consumer in roles | matched | Complete |
| 1 | consumer in roles | lost or ambiguous | Unknown |

Any noninitial exchange row requires durable Claim. Any nonmissing Receipt
requires a settled row (nonblank reply). Prove settled rows stable, including
sender and attempts, and nonzero attempts persistent. A blank reply with
one attempt can persist after crash. Keep host and hostPublished equal,
with the full host implication. Never require every settled row to have
a receipt.

**Writer progress.** For each actor use the following additional implications.
D means durable, B means full or durable, M means missing, * means unconstrained.
From syncConsumed through returnAuth in this table require consumer = actor.
The first two groups after the unrestricted row include all pre-send stages
listed there, with no restriction on a stale contender before its write.

| Stage | Slots 0–3 | Exchange |
| --- | --- | --- |
| files, fresh, beforeConsume, consume, release | **** | any |
| syncConsumed | BMMM | initial |
| afterConsume, actionAuth, resource, writeAction | DMMM | initial |
| syncAction | DBMM | initial |
| resourceClose, afterAction, phaseAuth, wireAuth, writeClaim | DDMM | initial |
| syncClaim | DDBM | initial |
| afterClaim, beforeWire, send | DDDM | initial |
| awaitReply | DDDM | one attempt, blank reply, sender = actor |
| afterWire, publishAuth, beforeReceipt, writeReceipt | DDDM | settled |
| syncReceipt | DDDB | settled |
| afterReceipt, returnAuth | DDDD | settled |

Use mutual exclusion to frame these rows against another writer, and
readSynced to allow B to become D. A partial slot 0 also sets consumer.
No inference of lock ownership from consumer, creator or sender alone.

**Results.** Apply the exact body of terminalEvidence with the done guard
removed also to readReturn and release. Require no selection in readReturn,
and selected implies stage release or done. Prove individual implications
for every cause and result, including unrelated Claim/Receipt, staleMissing,
both close failures and durable Unknown or Unsent. Prove preservation for
untouched callers with the slot and settled exchange frame lemmas. A newly
selected return needs matched reply and sender = current consumer. A
verified Receipt read needs the current reply but never selects. Check
statusRight overwrites both cause and result. Other active stages and
idle/crashed carry u0. These clauses make pending success, successful
release, failed release and later host publication separate cases.

## Exhaustive partitions

Use one-step verification conditions, not independent runs that start at
fixture and forbid crossing a partition. For each guarded leaf L and each
indexed postcondition C, substitute the actual simultaneous assignments into
C. The bad case is J(s) ∧ guard(L,s) ∧ ¬C(post(L,s)). Include domain, frame,
definedness and strengthening obligations alongside the five original ones.
Check init separately. A frame proof needs the old clause and equality of
**all** its dependencies, including globals and event-dependent indices.
Prove the frame and exchange lemmas from old J and the step first, then use
them in preservation. No circular reliance on new J.

For a fixed actor a and target caller b, start with the following field
projections. Retain exact equality tests on strings, integers and results.
Expand computed indices and all quantifiers over the original finite sets.

| Family | Coordinates to retain when read |
| --- | --- |
| Shape and invocation | list lengths, stage, again, hold, leaf, nestedParent, child activity, actor, kind, age, input actor and slot |
| Lock and scheduling | leaf, creator, nestedParent, slot 0, each caller's stage, dir, fd, hold and cleanup cause, active and scheduled tests, both distinct opponent identities, fd equalities and live and uncertain tests |
| Writer and authority | a's stage and hold, parent and child schedule, four slots, consumer, sender, attempts, peer, reply, site, mode, allowed, wall and tick |
| Reader and terminal | actual read index and row, probe, stage, cause and full result of affected and observed caller, four slots as used by evidence, reply, peer, attempts, sender, consumer, return or release choice |
| Host and interference | host, hostPublished, selected actor's stage and result, Receipt and exchange, b's stage, cause, result and any changed global used by b |

These are starting sets. Mechanically compute the exact support by following
the substituted expression DAG down to pre-fields and choice variables.
Take the union with support of the guard and the old lemmas used. Split
compound goals and simplify constant tests first. Always include the actual
event fields read by the goal. Retain a source proof for every simplification.
For omitted J clauses use only the implication from full J to the retained
clauses. This can add spurious predecessors. It cannot lose a concrete one.
Prove in Lean for each cell that every guarded concrete predecessor maps
to an enumerated valuation and evaluation of the projected goal equals
evaluation of the concrete goal there. Include equality of projected
successors where used, with exact indexing and all redirected writes.
Never assume independent projections can be stitched into a reachable trace.

For example, specialize flock by actor and io. For each of the other two
indices keep the bits fd-equal, live and uncertain. There are at most 64
opponent valuations per fixed actor/io for the conflict function. The
live disjunction wins before the uncertain one when io is false. For
the EWOULDBLOCK postcondition prove the acting fd survives cleanup and
each opposing record is unchanged. For child exclusion add the two parent
cases and link parent stage to live and equal fd. For exclusivity include
the holder count and the invariant tying all holders to fd 1. The six
bits alone do not prove that part. Similarly the four-slot alphabet has
256 tuples before prefix filtering. A fixed slot read has 4 × 3 row/probe
pairs before its guard. The clock family has 6 + 3 × 7 = 27 actual samples
per actor before stage and scheduling guards. Use the exact ordered pairs,
including negative offsets. These are local sizes, not measured runtimes.

### Delivering a finite cell

Encode residual predicates as a shared Boolean expression DAG over indexed
tests on the retained data. Prove the interpretation of every test on the
source values. For example use a single test for each occurrence of the
same equality, and prove needed disjointness or exhaustiveness for distinct
literal tests. Expand finite enums by cases when cheaper. Prove integer
comparisons directly before projecting their truth values. Free bits may
overapproximate correlations only in the safe direction. Restore proved
relations if they produce spurious bad rows.

Use a checked binary split tree on residual bit tests. Both children must
occur and the root must be the original condition. Share identical residuals
only with checked equality and a reverse index to every covered cell.
Discharge definitional identities and impossible guards in Lean. Start with
at most 10 free bits per remaining leaf, hence at most 1,024 assignments.
Split on stage, alias, selected branch or row first. Avoid enumerating the
Cartesian product of callers' causes, restart flags and journal histories.
Track unique residuals, total cases, timings and memory in the pilot. The
number of distinct leaves and Lean reduction cost are unknown. Split a
slow leaf into genuinely different proved subcases. Do not just rename it.

Emit a small Quint module per residual or small tagged batch. Use a scalar
cursor from 0 to N−1 over the complete assignment layout, init at 0, step
incrementing and wrapping to 0, invariant the negation of the residual bad
expression evaluated on the decoded cursor. Use N = 1 for a constant.
Use only total bounded arithmetic and Boolean operations, with explicit
offsets for batches. Keep the formula in the invariant, never an array of
precomputed pass flags. Prove cursor reachability for every index, layout
bijection, wrap and decode, and interpretation of the emitted init, step
and invariant by checking the actual generated bytes against the same
semantics. These are exhaustive truth tables for induction, with no bound
on original trace length.

Require both a complete Raven Veil invariant verdict on each such module
and a Lean kernel proof of the same universal residual by checked finite
recursion or a checked decision DAG with both children at every split.
Do not import a log as a Lean theorem. Check Raven's reported coverage
against the cursor layout where available, investigate any disagreement
and require exhaustive mode. Lean composes the leaves, projection lemmas,
guarded expansion and induction into positive. Keep the checked target and
the Raven instance linked by exact bytes, formula ID and coverage ledger.
The only generalization needed is universal implication over all predecessors.

## Concrete step inventory for review

Generate the authoritative ledger from syntax. Cross-check it against this
inventory. For each outer choice retain all three a and five fixture leaves,
even where irrelevant, and both callStep ok values with their exact polarity.
Do not silently impose roles or scheduled on all operations.

* fixture writes the chosen leaf and labels actor 0. enter and enterAt cover
  apply and status at 299 and 301 with the exact vanished, hold, stage and
  again guards. nest labels the parent, sets nestedParent and advances **3**.
  crash uses roles, scheduled and nonzero fd, resets only that caller while
  copying again. hostCommit(true) tests done, selected and host, then writes
  both host flags. Keep the false argument in its separate control.
* Both preview kinds, wrongConfirmation (op preview), all six reads sites
  and three probes, scanLive and statusReturn. Derive slot 0 for readApply
  and readStatus, 1 for readUnusedAction and readAction, 2 for readClaim,
  3 for readReceipt. Include unrelated's full/durable guard, read faults,
  partial invalid, verified promotion, Missing then later Action present,
  and status delegation with a second independent Consumed read. No
  snapshot or forced direct path to receipt.
* directory, exclusive(created, EEXIST, ENOENT, EIO) with false fallback,
  disappear with the full all-caller isolation test, lookup, validate and
  flock with inverted ok, closeRejected with false forceBusy. Include
  creation by one role and acquisition by the other, preexisting disposable
  and vanished outcomes, delayed validation, uncertain conflict and crash
  between contention and close. Compare post-input.value to the saved
  cleanup cause and input.ok to the actual close choice.
* filesReady (op files), sample at fresh, phaseAuth, wireAuth and send,
  all eight cuts with stop and continue, authorize at actionAuth, publishAuth
  and returnAuth, resource and resourceClose, observe matched, lost and
  ambiguous. Sample allowed is encoded in value, not event.ok. Include
  noEntry, outstanding exchange, response and every stopped phase.
* publications computes i by the actual stage expression with default 3.
  Keep its four nondeterministic modes even on write paths. Cover full,
  partial and openIO writes, exists redirection, durable, payloadSyncIO,
  recordCloseIO and directorySyncIO sync, with actual writeStage and
  syncStage guards. release covers ok, ioClosed and ioUncertain. Include
  every other caller's possible step between any two operations, by the
  same universal preservation theorem. No atomic grouping of callback,
  acquisition, publication, send, reader or release sequences.

## First delivery and rejection tests

First deliver a vertical slice from the **whole** parsed module. Check root
closure and complete step expansion, prove base, and prove just the original
acquisition conjunct after every step under the proposed local J facts.
Include all actors and all non-lock leaves. Discharge unrelated event labels
by substitution. Check actual exclusive fallback, flock opposition and
closeRejected equivalence with finite cells. Also prove preservation of
the cleanup cause restriction and zero fd at exclusive from the relevant
local classes, recording all remaining dependencies explicitly. Pilot the
cursor and full proof-to-bytes join on the flock branch. Require a nonempty
enabled case with real contention and another without it. Record per-cell
sizes and exits before scaling. This slice alone proves no reachable-state
verdict while its premises remain open.

Then close custody and scheduling, journal and writer progress together,
exchange and authority, pending results, terminal interference and host,
and finally all domain and induction obligations. Check both orientations
and child index explicitly. Each phase must expose unresolved premises.
Reject an empty proof family, skipped branch, missing conjunct, unchecked
frame, unreachable cursor index, wrong module, stale evidence or partial
aggregate. On disposable copies require detection of a dropped actor,
nested write to parent, missing 301 entry, changed read redirection,
omitted sync error, disabled crash of uncertain fd, swapped clock values,
mutated event only, shortened cursor cycle, omitted split sibling and
substituted proof or log. Test semantic sensitivity with the changed
expression actually reaching the checker beyond the digest check.

Retain all 33 directed runs, simulation and all 20 original refutations
in `.riela/incoming/xmut1.log` and `xmut2.log`. Keep stepSplitOwnership
against exclusiveOwners and stepCleanBusy against universalDeniedOrComplete,
the other 18 against safe. In particular require the acquisition pilot to
expose stepArbitraryFallback, stepIOAsBusy and stepBusyCloseIO on their
ordinary prefixes. Check the exceptional transition against the original
predicate, without assuming the mutant preserves J. Keep the original
Rust-first refutations independent of proof diagnostics.

Coordinator only, through the existing formal wrapper, check readiness,
simulate new modules before exhaustive raven quint verify, and retain
raven quint refute for violations. Use foreground runs, at most two heavy
jobs machine-wide, 180 s per search. A timeout has no verdict and no
same-limit repeat. Retry a system kill only once alone. Preserve the
existing named-model fallback and teardown restrictions. Key each result
by exact source and import bytes, options, tool versions, Raven revision,
checker, generated instance, layout and proof inputs. Record checked
revision, command, final exit, complete log path and digest, counts,
coverage and teardown. Reuse only intact identical passes. Missing engine,
incomplete log, mismatch or unfinished proof leaves the gate open.

This certificate concerns only the original model. Preserve the independent
current Odin replay, physical evidence, historical failures, native X and
other migration gates, safety and full final integration suite described
in the witness supplement. None is discharged by this design.
