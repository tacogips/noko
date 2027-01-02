# Native replay of inherited ITF regressions

Keep all eight Noko files unchanged. Acceptance requires the clean controls
and the specific faults below. A successful clean replay alone cannot kill a
mutant. The deliberately corrupted recording must fail even on clean code.
These checks establish regression sensitivity only. They establish no Noko
product property, proof, extraction correctness or model coverage.

## Provenance and ownership

Noko commit `fd7752153b53df3c8dc0e35cf6eb846ee6ae0aff` introduced all eight
with Raven gitlink `561398ef087c0f6076bf57aaf73889389c5277ab`. The gate source
blob was `167e7c86756e23d319956b34ce2b665b64fde9c2`. The coordinator confirmed
byte equality at every corresponding path in **current** Raven
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258`. This identifies a matching
replay contract without asserting the historical generation command or seed.
Use that pin's `tests/stage7_extract_quint.py` (GATE_MUTATIONS,
REPLAY_MUTATIONS, native_mutant) and `tests/stage5_contract.py` (lean_env,
shrink_and_check and the three oracle controls) as the specifications.

Require a small offline Noko test `python3 -B tests/tracearchive/check.py`
alongside the unchanged Stage 3 gate. Run all six targets below every time.
Target IDs are local to this check. Each row defines the **only** permitted
positive-only Raven exclusion for that exact file. Join the ID and fault
column with one ASCII space for its exact `raven.json` skip reason. Require the check
to validate this mapping and emit exactly one completed verdict per ID.

| Exact Noko path | Blob prefix | Rows | Target ID | Required fault |
|---|---|---:|---|---|
| tests/regression/gate_arming_overflow.itf.json | 168772a0 | 7 | gate.arming_overflow | native +255 tick |
| tests/regression/gate_no_fault_latch.itf.json | 982fa91f | 7 | gate.no_fault_latch | Tick clears Fault |
| tests/regression/gate_open_above_threshold.itf.json | 7cb14249 | 5 | gate.open_above_threshold | missing pressure guard |
| tests/regression/rate_limiter_odin_mutant.itf.json | d92e01fd | 14 | rate_limiter.odin | strict Odin fit |
| tests/regression/rate_limiter_lean_mutant.itf.json | d92e01fd | 14 | rate_limiter.lean | strict compiled Lean fit |
| tests/regression/rate_limiter_quint_mutant.itf.json | 18d021de | 2 | rate_limiter.quint | corrupt Quint consumed |

Keep two exact positive `traces` routes, with Stage 3 still mandatory.

| Exact Noko path | Blob prefix | Replay directory | Stage 3 target |
|---|---|---|---|
| tests/regression/counter_cap_mutant.itf.json | 3df214a2 | examples/counter_declarative | counter_cap |
| tests/regression/kv_keep_expired_mutant.itf.json | c2cff70d | examples/kv_lease | kv_keep_expired |

Pin full blob IDs from the introduction tree in the inventory. Compare
regular file bytes to the pin and run on the Noko inputs. Reject symlinks,
missing, extra or duplicate Noko entries, digest or row drift and content
deduplication. Preserve metadata including gate_open_above_threshold's
`status=violation`. Validate envelope, source, vars, indices, tags, units,
ranges and bookkeeping separately from driver comparisons. Keep the limiter
last_kind/last_arg, previous counters and tokens, and budget/reset checks.
Apply identity checks outside the runner so prefixes and tampering reach it.

## Isolated builds

Use only authenticated local inputs from the pin. The review snapshot under
`.riela/reference/upstream` is data. Never execute it or import stage modules.
Copy only needed regular sources into a private run preserving relative
paths, including quint-odin, both example trees, specs and transitive imports
(including specs/extracted/gate_controller.qnt), bindings, proof and mutation
helper. Require the actual pinned `tests/rl_mutate.py` referenced by Stage 5,
which is absent from the review subset. Verify tool and runtime identity.
Missing inputs or link failures leave the check open. Disable update modes,
use trusted absolute tools and separate output/library directories. Never
write through links, edit upstream, regenerate fixtures or change runtime
scripts. Do not invoke whole stages or append unrelated tests.

For each clean replay directory below require
`raven quint check-codegen DIR/raven.model.json` to exit 0. Run each binary
directly as `BIN ABSOLUTE_NOKO_ITF`, one file per process. Require all setup
commands and clean controls to exit 0. Record each child's raw stdout,
stderr, argv and exit before evaluating it. Require exit **1** and exactly
the first mismatch below for each negative, including path, zero-based step,
action, kind and full field differences. A wrong pair, extra diff, earlier
failure, parse error, initialization exit 4, signal, timeout or unexpected
success fails the parent. Only the complete matrix returns 0.

### Stage 7 gate_controller

Use `DIR=examples/gate_controller/replay` and
`ATTR=-custom-attribute:raven_checked,raven_wrap`. Run
`odin check DIR -vet ATTR` and `odin build DIR -out:BIN -o:none ATTR`
with substitutions for clean and each private variant. Use the pinned
generated decoder and main, comparing all five state fields, result,
prev_mode, prev_faults and faulted on every step. Allow the second Init.
Clean must pass all three files individually and together. For each ID
apply exactly one Stage 7 substitution in its own gate_controller.odin,
verify the complete diff and require `kind STATE_MISMATCH` on Update.

* `arming_overflow` changes `min(ticks + 1, ARM_TICKS)` to
  `min(ticks + 255, ARM_TICKS)`. Step 6 Tick at 101 gives
  `field st.arm_ticks: expected 1 actual 3`. From zero the mutant clamps
  to three. This observation does not prove arithmetic overflow.
* `no_fault_latch` extends `if ev == .Reset {` with `|| ev == .Tick`.
  After Sense(65000), step 6 Tick at 0 gives
  `field st.mode: expected Fault actual Closed` and
  `field result: expected Accepted(false) actual Accepted(true)`.
* `open_above_threshold` removes only
  `&& safe_to_open(s.pressure, s.threshold)` from the ARM_TICKS guard.
  Step 4 Tick at 101 with threshold 100 gives
  `field st.mode: expected Arming actual Open`.

### Stage 5 rate_limiter

Use `DIR=examples/rate_limiter`. For each Lean build set
`RAVEN_LEAN_OUT=OUT`, `RAVEN_LEAN_LIB=raven_rl`, `RAVEN_LEAN_PACKAGE=main`,
`RAVEN_LEAN_BINDINGS=examples/rate_limiter/lean_bindings.gen.odin` and
`RAVEN_LEAN_BIN=OUT/verify`. Use dot-free relative module directories
inside the private tree. Build clean with
`raven lean build proofs/RateLimiter.lean examples/rate_limiter`.
Require clean verify to pass both long files separately and together.
The pinned contract decodes once, advances independent Odin and compiled
Lean states and compares tokens, capacity, consumed and rejected.

* For Odin only, build against the clean library with
  `odin build examples/rate_limiter -o:none -out:BAD -define:RAVEN_RL_MUTANT=true`
  plus the single argument `-extra-linker-flags:-L"ABS" -Wl,-rpath,"ABS"`
  where ABS is the absolute clean output directory.
* For Lean only, use `python3 -B tests/rl_mutate.py lean-semantics rl/MutantSemantics.lean`
  and `raven lean build rl/MutantSemantics.lean examples/rate_limiter`
  with a separate OUT and ordinary Odin. Check the semantics-only change
  from ≤ to < and the linked library identity. Keep the independent
  lean-full proof rejection separate from this executable control.
* For Quint only use **clean** verify on the original short file. Require
  equality to the long trace's two-state prefix except states[1].consumed
  changing from `{"#bigint":"0"}` to integer 1. Run that intact prefix
  successfully first. Stage 5's fresh `rl_mutate.py quint` boundary case
  is distinct from this saved input. Never repair the saved recording.

Require `kind CONTRACT_DIVERGENCE` and the exact line suffix following
`oracles diverged: ` below. Forbid the third pair anywhere. Require the
single field per listed pair in order, with expected → actual values
(Lean supplies expected against Odin).

| Target | Step | Exact pairs | Pair-tagged differences |
|---|---|---|---|
| rate_limiter.odin | 13 Consume(0) | ODIN != QUINT, ODIN != LEAN | rejected 0→1, 0→1 |
| rate_limiter.lean | 13 Consume(0) | LEAN != QUINT, ODIN != LEAN | rejected 0→1, 1→0 |
| rate_limiter.quint | 1 Consume(1) | ODIN != QUINT, LEAN != QUINT | consumed 1→0, 1→0, rejected stays 1 |

## Raw Raven integration

Saved replay passes files to a positive-only runner. It cannot assert a
specific mutant or expected failure. Never invert its status or use an
always-success wrapper.

### Prerequisites for root integration

The coordinator assembles one `raven.json` at the Noko checkout root.
`.riela/reference/incoming-raven.json` is a staging draft only. Preserve
its two exact positive routes above and the other reviewed project entries.
Merge the six exact `skip` keys above with tracecontracts' seven exact
invalid or negative fixture keys. Require all thirteen path/reason pairs
and their mandatory checks together. Reject directory skips, globs,
duplicate keys, overlapping ownership, stale reasons and extra exclusions.
The six archive paths must map one-to-one to the six IDs and completed
verdicts even where bytes coincide. Keep the seven independent negative
controls, route stdin consumers through the argv-to-stdin adapter and
include the single staged runstore target in the positive inventory.
Neither the adapter nor runstore adds a skip.

The coordinator owns the positive inventory test and required mise wiring.
Land the combined manifest with those gates, including the archive matrix
and tracecontracts checks. In `mise.toml` preserve the first `tasks.test`
call's four starter steps and serial execution by making starter mode
explicit (`bin/raven verify --starter --jobs 1`, per proofreuse). A bare
call with the manifest present would select the whole project. Keep all
subsequent commands and existing dependencies.

Keep `verify:native-raven-bootstrap` intact. In `tests/native_raven/bootstrap.py`,
`test_noko_project_inventory_refuses_unresolved_sources` checks absence of
`raven.json` in its isolated Git project (`self.project`). There, require
`verify --list` exit 1 and all four diagnostics for the eventquery invariant,
catalog replay, agentquota traces and misplaced Admission import root.
Keep the configured cold and reused plans too. No root manifest removal
is needed. Until the combined root and its required gates are present,
leave integration open and retain discovery failures.

### Acceptance on the combined commit

Use the coordinator's positive inventory test at the real Noko root.
Require `bin/raven verify --list` to exit 0 with complete project ownership,
exactly the reviewed exclusions and zero unresolved paths. Compare
`bin/raven verify --list tests/regression` against the eight rows above.
Require exit 0, both saved replay routes, the six exact exclusions and
only necessary dependencies. Reject unrelated model or proof selection.

Exercise both positives together with
`bin/raven verify --jobs 1 tests/regression`. Require exit 0 and evidence
of both real builds and successful replays with sorted file argv, each
runner receiving only its own recording. Share the coordinator's matching
run and intact logs. Record executed and reused parts separately. A reuse
summary alone cannot establish runner behavior. Use normal reuse without
forcing `--fresh` or repeating proofs or model searches. Preserve any
independently required fresh gates.

Check corrupted fields, missing runner and nonzero propagation in isolation.
Keep raw failures including unsupported selection and child logs. A draft,
temporary project or filtered pass cannot certify root inventory. Require
that inventory, positive execution evidence and all independent controls
on the combined inputs before acceptance.

## Acceptance and custody

* For each new mismatch run raw `raven quint shrink INPUT NEW --runner BIN`
  with a fresh destination and a deterministic prefix-capable binary.
  Require exit 0 from shrink, identical original prefix through k inclusive,
  previous prefix passing, same exit 1 and exact path-adjusted step, action,
  kind and complete field differences on replay. Check all shorter nonempty
  prefixes. Clean builds accept valid witnesses. The corrupt short file
  still fails clean. Reject duplicate keys, bad tags, out-of-range values,
  altered auxiliary fields, empty states and truncated input distinctly.
  A parse error, crash, missing diagnostic or unexpected success fails the
  mismatch check.
* Preserve `tests/stage2_itf.py` (Rust bounded, step_, 8/5/11 traces,
  steps, seed and all malformed/tamper checks), `tests/stage3_quint_connect.py`
  (both safe checks, Rust 30/20/7 and 60/14/7 with equal sample and trace
  counts, codegen freshness, restoration, schema negatives, CAP=11 and
  KEEP_EXPIRED=true, exact counter 10 vs 11 and KV store/active diagnostics,
  all driver negatives, prefix and physical output checks, passing and
  exit-7 shrink refusals with no output). Keep `tests/negative.py` including
  step 3 add, four-state shrink, unknown action, oversized integer, empty
  trace, sorry and false invariant 1/2/42. Preserve bootstrap, extraction,
  fixed arrays, production replays and all existing tasks and bounds.
* No product imports test code. Borrow rows only during replay, check
  allocations, own and release buffers once, close files and reap children
  on every exit. Resolve the Odin root before HOME changes, isolate TMPDIR,
  TMP and TEMP per AGENTS.md, keep binaries and generated traces in private
  .raven runs, retain failures and logs, clean only owned scratch on success.
  Use check_modes, -o:none except release, package and importer checks,
  safety and stage-four full suite under coordinator control.
* Coordinator owns execution, two heavy jobs globally, long jobs last.
  Require Veil ready, Rust first, formal.py for individual verify/refute
  and proofs, 180 seconds per search, no repeat of a timeout, one isolated
  retry of a system kill. No Java fallback for this work. Missing engines
  leave gates open. Record
  reviewed commit, exact argv, inputs and transitive hashes, options, tools,
  Raven pin, per-path verdicts, final statuses and complete log paths.
  Reuse only identical passing evidence with intact logs. Track current
  consumer replay separately. No execution or acceptance in this design.
