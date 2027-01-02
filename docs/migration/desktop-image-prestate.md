# Desktop image pre-state binding

**Invariant.** For every pre-state and every fixed sequence of choices, preserve enabledness and the exact ordered sequence of five-field states, including the initial row, every refusal and every mutant edge. Preserve the truth of every assertion and of `safe` at each corresponding state. The [desktop release invariant and acceptance gates](desktop-release-image.md) remain in force.

## Decision and evidence

Propose one local binding change in the unshipped [model](../../specs/desktopimage.qnt) at `813cd503e8d14040adce0f067ce2ba2eb8e39f2a`. It is exact at the source level. Whether the pinned compiler accepts it and preserves the bindings remains open. This document authorizes no verdict change.

The supplied files under `.riela/incoming/` describe different checks.

* `image-pos1.log` records ordinary `safe step`, 8.902 seconds, exit 3. `image-pos1-safe-step.log` identifies the default exhaustive Veil engine and a build failure at `QuintVerify_74d4af6df0770295.lean:5:0`. The diagnostic says “assignments that read each other through a definition that reads [s] is not supported” and recommends binding old values before `all`. There is no Veil verdict, witness or reachable-state count. The diagnostic does not identify a unique offending call.
* `image2.log` reports exit 0 for check, directed and simulation, 107 directed and 1,107 total traces. `image-mut1.log` reports six exit-0 simulator violations at seed 42. These summaries locate baseline evidence. They do not contain the complete ITFs or certify exhaustive safety.
* `companion-cleanup-counterexample.md` concerns a different model with an actual positive-gate violation. Keep that evidence and gate untouched. Its alias risk applies here even if compilation succeeds.

Pin the original Raven gitlink `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`. No generated checker or raw successor was supplied for this model. No execution was performed for this design.

## Sole proposed edit

Replace only the body of `recordEvent` (lines 185–191). Keep the signature and one simultaneous assignment block. Bind every right-hand value in the invocation's scope before the first write, including the request computed from the proposed state.

```quint
  action recordEvent(name: str, args: Input, state: State, result: str): bool = {
    val eventName = name
    val eventInput = args
    val eventState = state
    val eventReply = result
    val eventRequest = nextEffect(eventState)
    all {
      op' = eventName,
      input' = eventInput,
      s' = eventState,
      reply' = eventReply,
      requested' = eventRequest,
    }
  }
```

This is the only writer. Five fresh locals give each write a bare bound value without changing any caller. In particular `state` is an argument expression for the **successor**, evaluated using old values. Binding old `s` in its place, calling `nextEffect(s)`, moving the request write before the state write or adding a `then` would violate the edit contract. No unconditional read of an uninitialized variable in `init`. No new variable, choice, guard, action, trace field, fixture, compiler option or helper rewrite. If this form is rejected or aliases cannot be resolved, stop and retain the diagnostic for upstream analysis. Do not expand the edit to chase a pass.

## Equivalence argument and source review

Fix the entering valuation and all choices already made by the caller. Write N, I, T, R for the values of its four actual arguments in that valuation. All are deterministic values here. The original block constrains exactly

```text
(op', input', s', reply', requested') = (N, I, T, R, nextEffect(T))
```

The new lexical bindings give these same five values in order. Substituting the fresh names back, including substitution of eventState inside eventRequest, reproduces every original right-hand side. There is one write per variable and no other constraint in either block. Both directions follow for arbitrary typed inputs, even where two choices produce the same row. The last coordinate is T.progress.count + 1 exactly when T is active with custody, otherwise zero. The input retains all six original fields in order (attempt, effect, outcome, observed, binding, explicitKeychain), even on failure. T includes every nested field and all unchanged fields from spreads.

Review all 13 call sites against that tuple.

| Caller | Required values and order |
| --- | --- |
| init | init, emptyInput, initial, ready, zero |
| begin (2) | Record the attempted generation. Idle sets active, attempt and custody and returns started. Otherwise retain s and return refused. |
| complete (4) | Always record complete and the supplied args. Test eligibility first (unchanged s, refused), then non-clean outcome (interrupted with that outcome and true, same reply), then invalid observation (interrupted with refused and true, refused), otherwise successful and accepted. |
| stop (2) | Record the supplied name and emptyInput. Active uses old requested only in the internal location, interrupted with false, then the existing custody rule and result.phase reply. Inactive retains s and refuses. |
| restart (1 direct) | Active delegates to stop(crash), recording crash. Otherwise record restart, emptyInput, custody cleared, observed. |
| contain (2) | Record emptyInput with outcome. Only pending recovery allows clean containment with the existing mount update and contained reply. Other pending outcomes retain s and echo outcome. Outside pending recovery retain s and refuse. |
| observe (1) | observe, emptyInput, unchanged s, observed |

Require an independent diff against the pinned blob. Outside the body require byte identity. Inside require the exact template, fresh names, unchanged target order and capture-free expansion to the original block. Reject any other difference. In particular preserve all type and field orders, constants 0–21, effect IDs and ordering 1–62 from produceGrant through receipt, matchingInput, eligibility, observation, updates, all three audit clauses and safe, every expectation and all 107 named runs. Keep zero-end prefix as init.then(begin(attempt)) and positive prefixes with exactly end repetitions of i + 1. Each real `then` starts a fresh valuation. Induction on the trace now gives equality of initial states, enabled labelled edges and all finite prefixes in both directions, including repeated terminal actions. No sampling assumption enters this argument.

Preserve relation dispatch for step (none) and all six mutants. Idle draws Set(a, b). Active draws route 0 through 7, with route 0 alone drawing liveInput choice 0 through 19, routes 1 and 2 retaining all six probes and the fallback, and 3 through 7 retaining ordinary completion. Preserve every conditional fallback, duplicate weight and draw order. Terminal draws observe, late, restart, contain, cleanupUnknown, cleanupFailed, begin in the original set order. Keep all direct fixture calls, including those outside sampled paths. Neither 80 simulation steps nor receipt 62 limits exhaustive exploration.

## Alias regression before accepting compilation

The companion's first slot held partial scratch before removal. Veil displayed absent as both the new scratch and the event input. The untouched slot was also absent. That row cannot distinguish a post-write read from wrong selection. The Rust removal involved another slot with both old scratches partial. It cannot disambiguate selection either. A local name alone does not establish how a backend lowers a projection.

Here `current` reads old requested, s.attempt and `activeAppId`, which reads old s.appResult.id with fallback a. Also follow direct projections in late, duplicate, foreign, reused-ID and begin calls, the old request in stop, and the shared state/result projections through helpers, spreads and nested updates. A compiler could inline a bound actual after s changes or evaluate the state expression twice against different rows. The audit does not check every event field.

For coordinator review compare the generated assignment expressions after inlining with the five-value equation. Require old reads to refer to the entering row and both uses of T to agree. Compare raw successors, predicate values and rendered rows with independently calculated tuples and Rust on matching edges. In particular check these discriminators.

* After begin A, clean produceGrant must record effect 1, count and last 1, requested 2. A second application would request 3. A failed first grant records effect 1, cut 0, stoppedAt 1 and request 0. A crash at that request records emptyInput.effect 0 but stoppedAt 1.
* Follow attempt A with app ID B and attempt B with ID A using the existing alternate and default choices. Check the app submission against archivedZip and the opposite DMG ID against signedImage. Distinguish attempt, app ID, other ID and absent by comparing across both paths and the absent-ID prefix. Check attach/observe against distinct image and frozen-app classes. On duplicate signOuter retain input 12 and request 13.
* At receipt record input 62, count 62, one move and request 0. After a failed detach, clean containment changes mount status without incrementing detaches or erasing the stop. Compare restart, late completion and refused begin after move including unchanged publication and the attempted foreign generation.

Where existing traces lack a discriminator, require separate coordinator inspection of that reachable edge without changing the model or sampling contract. If lowering remains ambiguous, request the companion's independent upstream fixture with partial, foreign and absent distinct, mirrored slots, reversed write order and an intentionally wrong input control. Never reorder this model as a workaround. Missing evidence or a discrepancy keeps acceptance open.

## Coordinator regression and stop conditions

1. Preserve original logs and both ITF sets. Match source, imports, options, tool versions and Raven pin for reuse of intact passes. Recover missing baseline evidence under the approved procedure. Keep candidate evidence separate, changing only the model body. Use the [formal commands](desktop-release-image.md#formal-work-before-native-changes) through the coordinator's formal wrapper and check engine readiness separately.
2. Require check, Rust simulation with safe, seed 12345, max-samples 1000, max-steps 80 and n-traces 1000, and Rust tests matching `_run$` with seed 12345. Compare the exact trace inventories by sequence and test name, all 1,000 random and 107 directed including 62 individual boundary failures and both receipt runs. Compare decoded ITF variable lists, types, lengths, row order, repetitions, init and every field recursively at every step. Ignore only nonsemantic file metadata such as generation time. No sorting states, deduplication, dropped initial rows or alignment by skipping refusals. Retain the first differing path, row, field, seed and both originals.
3. Require exhaustive Veil verification of unchanged safe on ordinary step. Require six separate Rust-first refutations of safe from the same init. Compare complete witnesses with retained baseline traces at identical options, including seed 42 and the reported state counts below. Inspect the first bad edge and failing clause independently. Counts alone prove nothing.

| Step | Baseline states | Required violation |
| --- | ---: | --- |
| outerFirst | 11 | signOuter after privateCopy breaks last/count |
| skipAppTicket | 20 | createDmg after appZip skips the ticket and breaks the prefix |
| reuseAppAcceptance | 32 | DMG ID equals app ID |
| hashBeforeStaple | 39 | measured signedImage differs from the final image |
| acceptForeignManifest | 51 | approved attempt differs from the manifest |
| publishAfterFailure | 72 | late move advances past the failed cut |

4. Record each final exit, complete log path, engine, options, state counts, bounds, seeds and trace paths. Respect two heavy slots and 180 seconds per search. Never repeat an identical timeout. A missing engine, incomplete log, timeout, missing witness or no verdict leaves the gate open. Preserve and escalate any unexpected verdict or trace difference. A new ordinary violation is a finding to investigate, never grounds to rewrite the model. No backend substitution in this proposal.
5. Keep dependent Odin work blocked pending review and the full model gate. Later replay both retained corpora against the current pure consumer separately, dispatching only decoded operations and inputs and comparing all five coordinates at initialization and every step. Retain failures and minimized regressions. All native, safety, mutation, offline journey, final integration and external release gates remain separate. No exact algorithm or Lean change is proposed.
