# Compiling the two open Veil checks

## Acceptance invariant

From every original initial state, after zero or more original steps, require
both the entire `safe` property and Raven's definedness obligation. Preserve
every branch, guard, assertion, integer, input domain, deadlock rule and the
unbounded reachable-state search. Both obligations remain **open**.

| Owner | Model M | Next useful work |
| --- | --- | --- |
| watch | `tests/watchproof/delivery.qnt` | Resolve wide-record instance synthesis in the compiled checker. Check invariant selection against the standard invocation. |
| task-command-parity | `tests/taskproof/Interrupt.qnt` | Isolate the expensive generated simplifications without repeating the completed traversal. |

This is a research plan only. Keep one acceptance route through
`python3 -B scripts/migration/formal.py` for
`raven quint verify M --invariant safe`. No private verifier, extra search,
evidence index, wrapper executable or new gate is required. No changes to
the models, proofs, programs, dependencies or shared installation are
authorized here.

## What the standard route can establish

In the supplied Raven sources, `cli/check.odin` takes the automatic Veil
path through readiness, a source snapshot and `veil_automatic`. It compiles
the model to JSON with `--invariant safe`. In `formal/defined.odin`,
`wrapper` checks the selected definitions and action coverage, walks init,
step and the property for partial operations and renders the checks.
Raven then calls Quint on that wrapper with

```text
verify WRAPPER --backend veil --main raven_check --init raven_init --step raven_step --out OUT --invariants raven_inv1 raven_defined
```

The last two names are separate arguments. Keep the automatic route.
Passing an explicit backend to Raven can take the as-given path and bypass
wrapper generation. There is no private-IR import or Lean budget switch in
this automatic command.

For a successful non-simulation result, `formal/verdict.odin:quint_verdict`
requires readable error-free Quint output, exit 0, status `ok`, no reported
violations (absent or empty array) and positive integer `exploredStates`.
Raven maps that to `holds safe: veil, N states` with singular as appropriate.
A valid safety violation maps back to `safe` and fails verification.
Definedness alone violated yields undefined/no verdict, exit 3. Preserve
the trace and investigate either case. A build error, contradictory result
or missing count cannot pass. Raven's parser does not independently prove
which predicates Lean elaborated or inspect a depth termination reason.
The fixed invocation, compiler and exhaustive engine defaults matter.

Noko requires the actual successful Raven execution and intact evidence.
`formal.verdict` checks the exact requested name multiset on well-formed
`holds` lines, rejecting a contrary verdict or `raven: no verdict`.
Never synthesize this line from Lean output. A standard pass can satisfy
the individual check. Neither `formal_gates.py` nor the task command's
check/simulation calls supply owner verification for these two requests.
Each owner still needs separately reviewed wiring to consume its standard
evidence before closing its gate. No manual result is promotable here.
Retain all existing proof, mutation, Rust-first refutation, simulation,
freshness, current Odin replay and final integration gates independently.

## Reconstructing the inputs for diagnosis

Treat everything in `.riela/incoming` as comparison data. The authority is
the reviewed Noko gitlink and matching `scripts/raven-setup.py` pin
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258`. For reproduction the
coordinator uses the existing authenticated checkout and bootstrap receipt.
Require the existing `exact_index`, `check_source` and `inputs` checks
(clean independent checkout at the pin, matching compiler input lists and
file contents against tracked blobs, compiler identity and build mode).
Compare the supplied cli and formal sources to those tracked files by
relative path and bytes. Missing checkout, mismatches or unverified
binaries leave reproduction unconfirmed. No incoming digest, script,
binary, or new signing authority supplies provenance.

Prefer already retained products from that same standard invocation.
Compare current source bytes including imports, sibling evidence inputs,
tool identities and options first. The snapshot uses delivery plus prefix
or Interrupt alone, with `./delivery` or `./Interrupt` respectively
(`cli/veil_source.odin`). If a comparison is needed and products are missing,
only reproduce the relevant compilation stage privately, without BFS.

* Match `quint_compile_args` on the snapshot, using the same pinned Quint,
  JSON target and single invariant. Compare the flattened product where
  available. Reproduce the wrapper through the pinned `formal.wrapper`
  call with the same request and relative import. The supplied `main.odin`
  illustrates this call with `Request{invariants = {"safe"}}`, guard and
  set-fold outputs. It is a diagnostic adapter, outside Raven's CLI.
  Review its entire source against the call before any independent use
  with the authenticated package. Never run an incoming tool. Reject
  renderer errors, opaque guards or unexplained differences in uses or fold.
* Compare complete wrapper bytes, then full compiler JSON bytes including
  declarations, table, types and effects for the **same recipe**. For the
  delivery exhibit only, `compile.json` and `watch_ir.py` describe
  `compile sources/raven_check.qnt --target json --flatten=false --main raven_check --init raven_init --step raven_step --invariant raven_inv1,raven_defined`
  with an output path. Interrupt's driver consumes existing IR. Compare
  that exhibit with the corresponding retained verify-stage input. Do
  not presume the delivery compile recipe reproduces either standard IR.
  Retain differences and stop claims of identity on any mismatch.
  This comparison is diagnostic and never a prerequisite second run.

### What the supplied files contain

Direct inspection of each directory's `raven_check.qnt` and `spec.json`
shows stage `compiling`, empty errors, main `raven_check`, and
`q::init` and `q::step` selecting `raven_init` and `raven_step`, which
reference `raven_m0::init` and `raven_m0::step`. In both wrappers
`raven_inv1 = eq(implies(S, raven_m0::safe), true)` and
`raven_defined = eq(and(T, S), true)`. The init condition simplifies
away here. Keeping both checks enforces T, S and safe together.

| Exhibit | T | S | IR structure |
| --- | --- | --- | --- |
| `watch-interpreter13` | `raven_474_ok_step` | `raven_596_ok_safe` | prefix, delivery, raven_check. Table entry 5 resolves to step 17046 with 11 top-level alternatives. |
| `task-interpreter11`, `task-deep12` | `raven_172_ok_step` | `raven_174_ok_safe` | Only raven_check in modules. Table entry 4 resolves to imported step 5514 with 19 top-level alternatives. The two copies of each input match by SHA-256. |

**Delivery has a selection hazard.** Its metadata is
`["raven_inv1,raven_defined"]` even though `q::inv` conjoins two references.
Interrupt has `["raven_inv1","raven_defined"]` and a nested conjunction.
The reviewed `Quint/Command.lean:189–195` uses lookup with `filterMap`
and a set for output names. A literal comma name can disappear and
duplicates can collapse. Splitting in a Python assertion cannot establish
what Lean looked up. Never infer coverage from the conjunction, a count
or absence of errors. Preserve the two separate selectors on the standard
path. If its actual input loses either name, stop and repair the producer
or require total, unique resolution upstream before trusting that build.

For an optional compiler inspection, use the existing elaboration only.
Immediately after `quint_module`, before checking or closing the namespace,
inspect `let mod ← Veil.getCurrentModule` in command elaboration. Compare
`mod.invariants` by resolved declaration identity and body to exactly one
each of the two predicates above, tracing any generated labels through
`Quint/Embed.lean`. Compare `mod.mutableComponents` by name and type to
delivery's `s: State, inp: Input` or Interrupt's `input: Input, state: World,
reply: Reply, before: Before` after import qualification. Compare
`mod.procedures` and `mod.actions` against the initializer and full ordered
expansion of step from the pinned embedder, including parameters, guards,
updates and nested choices. Top-level counts are not generated action
counts. Require empty `mod.assumptions` and `mod.stateConstraints`.
Missing mappings, extra entries or any discrepancy leave coverage unknown.
Neither supplied harness performs this inspection. It creates no verdict.

## Smallest compilation repairs to investigate

**Delivery.** `veil-watch-delivery6.log` reports instance synthesis failure,
failed `grind` and missing `raven_check.State_._proxyOrdHom` at the same
module command. The 67-field State contains nested records including
25-field Slot values. First inspect the earliest failed instance in the
generated ordering derivation. A large proxy order instance could exceed
`synthInstance.maxSize` before module entry, leaving later proof and proxy
errors as consequences. The shortened log does not establish causality.
Try a local increase of that option around the original pre-module
derivations in the compiled template, retaining the same generated
instances and proofs. The private value 32768 is a diagnostic reference,
not an established minimum. Inspect synthesis work and recursion separately
if the first failure persists. Increasing search time cannot fix a missing
instance.

`watch-interpreter13.json` records exit 0 and cleanup at a 420 s limit.
`stdout.log` reports 4,427 states and a `Next.tr_abstract` type mismatch
at configure/publish branch 7. The reviewed Veil revision
`57447722e7f25f06c75cff8735d10d41697afc14` with Quint 0.35.0 and
Lean 4.35.0 catches this failure in `prepareVerification`. The symbolic
implication proof remains unresolved. For that issue compare the folded
per-action proof's projection with the expected `IteratedPred.forallImplies`
at that branch. More heartbeats do not repair a type mismatch.
`Action/Extract.lean` builds the concrete enumerable system from the
external initializer, NextAct and label enumeration. Its call path to
`Concrete.findReachableThen` does not use that symbolic theorem. This
explains why BFS can run. It grants no warning waiver or proof credit.

**Interrupt.** `task-Interrupt4-timeout.json` records a 180 s timeout
and teardown EPERM. It does not identify a tactic. In contrast,
`task-interpreter11/stdout.log` contains six deterministic `simp` failures
at `Verify.lean:23:0` under 6.5 million heartbeats, then displays 451
states. The recorded exit is 1. The location is the whole module command.
Six reports need not mean six different declarations. The private run
`task-deep12.json` used 48 million heartbeats and a 2,100 s deadline.
Its retained output reports 5,165 states. The driver tried to hash the
transient input after its removal and failed before persisting the exit
status. The result is **no verdict**. Keep that run closed. Do not
repeat it with the same limits or accept the state count as a proof.

The separate receipt `task-deep12-supplement.json` records the retained
inputs and streams for key
`d33e30e7b09c495b356f90efb327800dd564d4fbe4a535288d881cef3a60153f`.
The saved model inputs, Raven wrapper, IR and Lean program match their
pre-run hashes. The missing status and the unavailable transient file
remain explicit. These files carry no successful Raven verdict.

The remaining compiler investigation should rank declarations by work
and inspect the first failing goal. Candidates include generated action
abstraction or doesNotThrow proofs simplifying repeated record projections
and conditionals in `checkBoundary` and its callers. The wrapper's
`raven_114_ok_checkBoundary` shares many local values across sample,
pollDue and floorMs checks. Expanding these repeatedly over World and
Reply may dominate simplification. Check also generated record instance
proofs before attributing failures to any action. If needed, profile only
the offending elaboration with full names and Lean diagnostics, without
another traversal. If the proof finishes with a measured finite increase,
scope that increase to the expensive generated declaration. If repeated
unfolding dominates, reuse proved projection lemmas or split the generated
proof into checked intermediate equalities and use targeted `simp only`
for the same goal. Preserve executable definitions and all generated VCs.
No skipped proof, axiom, disabled tactic obligation or suppressed error.

For both models, distinguish options before record derivation from options
inside the module. Veil's `overrideLeanDefaults` resets `maxRecDepth`,
`maxHeartbeats` and `synthInstance.maxSize` on entry. Apply only measured
limits at the affected scope after any reset and confirm effective values.
Keep the compiled checker and its search configuration. If the pinned
generator cannot express a local fix, propose it upstream for independent
review and pin validation. A private command elaborator or edited shared
workspace cannot fix the standard invocation. Compare old and candidate
evidence on identical obligations and retain both.

## Scheduling and evidence boundary

The coordinator alone owns execution. Before considering work, read the
normal history for each relevant seconds limit L using the existing
`formal.search_arguments("verify", ["--invariant", "safe"])` and
`formal.search_identity(M, "verify", arguments, L)`. Consult
`formal.history_status` on `checks.slot_directory().resolve() / "formal-search" / ("search-" + identity + ".json")`.
Only normal dispatch manages its locks and writes. Running, interrupted
or malformed history blocks scheduling. Exit 3 or 124 blocks that identity.
Honor `retryUsed` (legacy `retry`) for -9 or 137, with at most one isolated
retry. Reconcile private logs and pending work separately even if history
is absent. Never use a route, path, new pin or cache change to repeat a
timeout at identical limits. No private history writes or new schema.

Reuse intact passes only for matching sources and imports, options, tools,
pin and logs under existing policy. Check readiness through the existing
`raven veil install --check` prerequisite. Keep at most two heavy jobs
machine-wide, long work last, 180 seconds per search unless a longer
limit has prior recorded justification. Retain the reason, input identity,
actual command, limits, final exit, complete stdout and stderr paths and
digests, and teardown outcome. Incomplete evidence stays open.

The private displays omit termination reason. Even an advisory claim of
exhaustion needs an error-free terminal run, both predicates intact,
unchanged default Nat fingerprinting, maxDepth 0 and the engine's
`explored_all_reachable_states` result. A depth bound, partial log or
display count alone cannot establish it. Do not rerun to collect a private
verdict. TLC already exited 1 for delivery (`watch-tlc9.json`). Preserve
18446744073709551615 in delivery and 9223372036854775807 in Interrupt.
No Java retry or narrowed arithmetic is proposed.
