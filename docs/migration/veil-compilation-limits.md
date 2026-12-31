# Recovering two Veil searches

## Acceptance invariant

For every state reachable from the original `init` by zero or more original
`step` transitions, require the entire `safe` and Raven's complete definedness
obligation together. Preserve initial checks, all branches, integer values,
assertions, deadlock semantics and unbounded exploration. Only the two exact
`raven quint verify M --invariant safe` requests below are eligible. Both
remain **open**. A counterexample fails the obligation and stops recovery.

## Evidence at hand

The following are observations from `.riela/incoming`, not reusable passes.

| M | Normal search | Private interpreted search |
| --- | --- | --- |
| `tests/watchproof/delivery.qnt` | `veil-watch-delivery6.log` reports instance synthesis, grind and missing `State_._proxyOrdHom` errors | `watch-interpreter13.json` records exit 0, complete cleanup, 420 s limit and no verdict. The matching `stdout.log` reports a warning and 4,427 states. |
| `tests/taskproof/Interrupt.qnt` | `task-Interrupt4-timeout.json` records 180 s timeout and teardown EPERM | `task-interpreter11.log` and JSON record exit 1 despite 451 states. Lean exhausted 6.5 million heartbeats in simp. `task-deep12.json` has the same wrapper and IR hashes and only a launch record for 48 million, 2,100 s. Obtain its terminal evidence before planning further work. |

The six local sibling source digests agree with the supplied records. The
delivery wrapper and stdout also match their recorded SHA-256 values. Those
checks alone cannot authenticate a compilation. The gitlink is
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258`. Here `vendor/raven/formal` is
absent and the only visible child is an external quint-odin symlink. Do not
follow it. Raven generator internals remain unconfirmed. Require the pinned
generator or authenticated coordinator artifacts before execution.

TLC returned 1 in `watch-tlc9.json`. Delivery uses 18446744073709551615
in saturating addition and Interrupt subtracts TTL from 9223372036854775807.
Do not infer backend arithmetic support from Java availability, narrow a
literal, strip declarations or retry through Java.

## What the warning means

For Quint 0.35.0 workspace `1f711585ad60c8a2`, Lean 4.35.0 and Veil
`57447722e7f25f06c75cff8735d10d41697afc14` in its lake manifest,
`Frontend/DSL/Action/Elaborators.lean` builds the proof of
`Next.tr_abstract` by folding per-action abstraction lemmas with `And.intro`.
At configure/publish branch 7 the implication fails to match the expected
`IteratedPred.forallImplies` projection. This is a type mismatch. Extra
heartbeats alone have no demonstrated remedy. `Module/Elaborators/Verification.lean`
catches that exception in `prepareVerification`, warns and continues. The
symbolic abstraction theorem remains unproved.

The concrete path in `Action/Extract.lean` uses the extracted external
initializer and next action over enumerated labels. `Module/Elaborators/Core.lean`
passes the executable system and invariant list to `Concrete.findReachableThen`.
It does not consume that theorem. Keep every diagnostic and all verification
generation enabled, including doesNotThrow. For concrete search alone permit
only the independently reviewed, exact single delivery warning at these
source, engine and IR hashes. Compare the entire diagnostic body bytewise
against the warning in stdout SHA-256
`58d243bf7460b72564828adb6df8c225585c9434a1a6308f4c82b95d7d4762f4`
(exclude location and severity prefix, check those separately against the
generated quint_module site). Require a clean run otherwise. A changed
warning requires review. Never credit a symbolic proof.

## Minimal private run after a documented native no verdict

1. Verify the coordinator signature against an independently pinned key and
   recompute the input key and every file digest. Bind the normal attempt,
   its reason and complete logs to the current request. Reject stale,
   unsigned or self-declared origins. Retain `formal.source_inputs` including
   siblings. Compile only the exact source closure (delivery and prefix,
   Interrupt alone). Require Raven's original wrapper and IR or reproduce
   them with the authenticated pinned formal renderer. As in `watch_ir.py`,
   compile M to flattened JSON with `--invariant safe`, render the wrapper
   for the exact relative import, then compile it to JSON with
   `--flatten=false --main raven_check --init raven_init --step raven_step --invariant raven_inv1,raven_defined`.
   Compare **whole bytes** to the signed references, including helper bodies,
   types and lookup tables. Never accept an arbitrary IR path or execute an
   incoming driver. Expected SHA-256 pairs in wrapper, IR order are

   | Model | Wrapper | IR |
   | --- | --- | --- |
   | delivery | `6570a5922ec4d7ac16cc9c3fefc05901f24c7128ab448cc766cf12a63c6b76be` | `6e43989b90a6c6907409530f27f7609beb49a4eb47467f6f952be9b38efaef96` |
   | Interrupt | `1b19f449aca022ac22607dd8c85e11a08bf5ec4464269b6c073e1c60fd31f52d` | `7e7f7c5a7727e206bd1008bc5d8ad2cbd6dfe53307823370f8f2c8a45541fa41` |

2. Strictly decode compiling-stage JSON with empty errors, unique main,
   correct import and resolved q::init and q::step aliases. Require exactly
   the two named definitions once each after comma splitting. For delivery
   `raven_inv1` guards safe by its definedness and `raven_defined` conjoins
   step and safe definedness. Inspect Interrupt's own generated bodies before
   admission. `Quint/Command.lean` uses filterMap and a set, so missing names
   can vanish. Check the finalized module's actual invariant labels and
   initializer, complete action list and variables against reviewed output
   from `Quint/Embed.lean`. Reject extra assumptions or state constraints.
3. Use a private, fixed, hashed harness with the ready installation read-only.
   Keep `quint_module "spec.json" (declared := false) (variables := "variables.json")`
   and `#model_check interpreted {} {} (sequential := true)` in raven_check.
   Record maxDepth 0, default Nat fingerprints and no handoff. This changes
   execution mode from Quint's compiled harness. Keep Veil's search intact.
   Set maxRecDepth 8192, synthInstance.maxSize 32768, synthInstance.maxHeartbeats
   650000 and maxHeartbeats 6500000 for delivery or 48000000 for Interrupt
   before pre-module derivations. Delegate once to Veil.elabModuleDeclaration
   and immediately reapply only these limits in its scope. Verify effective
   values there since Core.overrideLeanDefaults resets three via Base.lean.
   Pin Lean arguments `-j2 -s65536`, two threads and exact library paths.
   Coordinator owns readiness, private temp cleanup and the two-slot budget.
   Default to 180 s. Longer limits require recorded per-attempt justification
   from prior elaboration costs. Never repeat a timeout at identical limits,
   retry a system kill only once alone. If deep12 exhausted its budget,
   isolate the failing generated simp declaration for upstream repair before
   another search. Leave the gate open.
4. Read Veil's own JSON. In a fresh Lean process bracket the single command
   with observations of Concrete.nextInstanceId. Require exactly one new
   instance, await its snapshot within the deadline and read getProgress
   and getResultJson for that ID (`Concrete/Progress.lean`). Wait for both
   Complete and a present result since finishProgress writes them separately.
   Reject cancellation. Save the untouched JSON including source metadata.
   Require `result = no_violation_found`, a positive integer explored_states
   and exactly `{"kind":"explored_all_reachable_states"}` for termination_reason
   per `ModelChecker/Interface.lean`. TraceDisplay omits termination reason.
   Require one matching display count, never a predetermined count. Drain
   both streams through EOF and require exit 0, unchanged inputs, complete
   teardown and no errors, sorry, panic, unexpected diagnostics or conflicting
   results. A successful snapshot cannot override a later failure.

## Ownership and regression contract

Propose only a sibling `scripts/migration/formal_veil.py` and
`test_formal_veil.py` for separate review. Keep normal dispatch through
`formal.py` and existing `formal_gates.py` ownership. Neither registers
these as a recovery group. Import the existing fingerprint, readiness,
locking, budget and evidence helpers in the sibling. Leave shared files
unchanged because `formal.drivers()` hashes formal.py and formal_group hashes
formal_gates.py. Require explicit owner selection and reason after normal
no verdict. Report both attempts at the watch and task-command-parity
owners. Until reviewed wiring accepts the distinct result, keep it advisory.
Never manufacture `holds safe`, edit a normal index or replace group,
freshness, simulation, refutation, mutation, proof or current replay gates.

Use a separate versioned `veil-interpreted` index keyed by the normal
fingerprint plus authenticated origin, exact generator, closure, wrapper,
IR, harness, parser, policy, engine sources, binaries, loaded libraries,
environment, options, limits and actual argv. Lock by search identity,
consult timeout history across routes, rehash before and after, publish
atomically only after validation. Persist final process statuses and full
paths, lengths and hashes of both logs and all products per stage. On reuse
follow the original attempt, verify signatures, regular confined files,
digests and verdict again. Honor mandatory fresh and reuse-only modes.

Machine-readable test cases below apply one mutation to an otherwise
authenticated success. Only `accept` may populate the private index.

```json
{
  "accept": ["clean", "delivery_exact_reviewed_warning"],
  "failed": ["found_violation_safe", "found_violation_definedness"],
  "no_verdict": [
    "duplicate_json_key", "trailing_json", "missing_signature", "symlink_escape",
    "wrong_import", "swapped_step", "safe_replaced_by_true", "missing_definedness",
    "duplicate_invariant", "unresolved_label", "lost_action", "changed_library",
    "bounded_success", "boolean_state_count", "simulation", "two_results",
    "changed_warning", "stderr_error_exit_zero", "simp_error_then_451_exit_one",
    "launch_only", "timeout", "cancelled", "cleanup_incomplete", "truncated_log"
  ],
  "reuse_miss": ["changed_limit", "changed_driver", "tampered_origin", "mandatory_fresh"]
}
```
