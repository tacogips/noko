# Native coverage for the six inherited ITF files

Keep all eight paths in `tests/regression` unchanged. Give each path an owner,
a positive execution and a discriminating negative. Count a replay only when
the named implementation consumed every row successfully. Record a killed
mutant, a malformed input and an expected disagreement separately. No archive
result establishes a Noko product property.

## Provenance and limits

Noko commit `fd7752153b53df3c8dc0e35cf6eb846ee6ae0aff` introduced all eight
blobs together, with Raven gitlink `561398ef087c0f6076bf57aaf73889389c5277ab`.
Use that tree's exact paths and blob IDs below as the review baseline. Pin
the full IDs in the test inventory so execution needs no Git history.
The gate source blob `167e7c86756e23d319956b34ce2b665b64fde9c2` is unchanged.
The ITF source strings identify upstream harnesses. Neither harness, the
limiter implementations nor the originating mutation scripts were found in
local Noko history. The old gitlink alone does not identify the producer
revision, command, seed or mutation. Do not infer those from a filename.

HEAD pins `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`. Its Git object and
full vendor sources are unavailable here. The runtime link points outside
this checkout. The coordinator must establish the exact pin, native binary
identity and local runtime before execution. The CLI expectations below come
from the checked-in callers and supplied reference sources. No run is claimed.

| Stem before .itf.json | Git blob prefix | Rows | Required observation, zero-based |
|---|---|---:|---|
| gate_arming_overflow | 168772a0 | 7 | Update(Tick,101) at 6 accepts and advances arm_ticks from 0 to 1 |
| gate_no_fault_latch | 982fa91f | 7 | Sense(65000) at 2 enters Fault once, Update(Tick,0) at 6 rejects and stays Fault |
| gate_open_above_threshold | 7cb14249 | 5 | Update(Tick,101) at 4 accepts, ticks reach 3, mode stays Arming at threshold 100 |
| rate_limiter_lean_mutant | d92e01fd | 14 | Consume(0) at 13 fits exactly, rejected stays 0 |
| rate_limiter_odin_mutant | d92e01fd | 14 | Same bytes, independent path and execution |
| rate_limiter_quint_mutant | 18d021de | 2 | Consume(1) at 1 rejects, recorded consumed is incorrectly 1 |

## One test owner, two execution paths

Add `tests/tracearchive/check.py` as a required offline test invoked by the
coordinator alongside Stage 3. Enumerate the six exact regular files once,
reject symlinks, missing/extra inventory, duplicate paths, digest or row
drift. Account for counter and KV separately below. Never deduplicate by
content. A new fixture needs review. Keep identity checks outside the row
runners so temporary prefixes and altered controls exercise real semantics.
Require exact per-path completion counts in multi-file and individual runs.

**Gate adapter.** Build `tests/tracearchive/gate` as an Odin main importing
the pinned quint-odin decoder and `examples/gate_controller` with
`-custom-attribute:raven_checked,raven_wrap`. Use the strict ITF reader and
field diagnostics as in `examples/kv_lease/main.odin`. Reset state per file.
Require source `specs/gate_controller_spec.qnt`, exact vars and records,
consecutive metadata indices and steps, known tagged sums and empty tuple
units. Decode last independently of st. Start with Init(i32), allow another
Init at row 1 of the arming trace. Dispatch Init, Sense(u16), Step(Event),
Update({ev,pressure}) and Margin to init, sense, step, update and margin.
Map Event_ and Mode_ by exact enum names. Compare NoResult for Init/Sense,
Accepted(bool) for Step/Update (false is a result), Headroom(i32) for Margin.
Compare all of st (mode, pressure, threshold, arm_ticks u8, faults u32),
prev_mode and prev_faults from the pre-state (Closed/0 initially), and
faulted=false on these checked operations. Guard arithmetic before execution.
Fault mode is distinct from arithmetic failure. The third file says
`status=violation` but records a safe state. Require all three clean runs
to exit 0. No overflow or unsafe opening is visible in the clean rows.

In private copies of the example build three independent test variants.
Change the tick increment to 2, make Fault+Tick leave Fault for Closed
while returning false, or remove only the Arming tick pressure guard.
Require exactly one intended edit per variant. Expect first STATE_MISMATCH
at the table's final Update with respectively arm_ticks 1 vs 2, mode Fault
vs Closed, Arming vs Open (expected vs actual). These new sensitivity tests
make no claim about the original edits or checked overflow detection.

**Limiter archive.** No Noko limiter program matches `specs/rate_limiter.qnt`.
Use a separate test-only Odin executable in `tests/tracearchive/rate` with
the same strict decoder. Implement only the witnessed zero-capacity domain,
reject anything outside it. Validate all eleven vars, row indices and
u32 values before narrowing. Init(0) starts all four fields at zero.
Refill(1 or 4294967295) leaves tokens capped at zero. Consume(0, 1 or
4294967295 as a single argument) fits iff the argument is zero. On fit add
the amount to consumed, otherwise increment rejected, saturating counters.
Reset(()) clears tokens and counters. Keep capacity zero throughout.
Compare tokens, capacity, consumed and rejected after every operation.
Check last_kind and last_arg against the tag and payload (reset uses 0),
prev_tokens, prev_consumed and prev_rejected against pre-state, and
budget_used starting at 0, resetting to 0 on Reset and incrementing otherwise.
Run both long files clean. For each, change the fit predicate from <= to <
in a test build and require only rejected 0 vs 1 at step 13 Consume.
This measures the same boundary twice and supplies no independent Lean oracle.

For the short file require structural equality with the first two rows and
envelope of the long trace after accounting for **only** states[1].consumed
changing from {"#bigint":"0"} to JSON integer 1. Replay that unmodified
long prefix successfully. Require the original short file to exit 1 with
only consumed expected 1 actual 0 at step 1 Consume, rejected=1 on both
sides. Keep that exit visible. Never route it as a passing replay.

The original contract is stronger. See `fd775215:quint-odin/contract.odin`
and the transition contract in `.riela/reference/raven.md`. To claim it,
require authenticated matching upstream specs, `examples/rate_limiter`,
`proofs/RateLimiter.lean`, compiled bindings, clean and separate mutant
builds and the original driver. Decode once, evolve both states independently,
require exact CONTRACT_DIVERGENCE pairs and pair-tagged field diffs.
Odin-only requires ODIN != QUINT and ODIN != LEAN, Lean-only requires
LEAN != QUINT and ODIN != LEAN, the short file requires ODIN != QUINT
and LEAN != QUINT only. Keep original proof, reachability and mutation
claims open until reproduced. Never substitute two copies of the test oracle.

## Raw Raven integration

Use one project verification group for compatible parts. Keep exact file
routes to `examples/counter_declarative` and `examples/kv_lease` for their
own positive regressions. Probe the gate adapter with the raw pinned
`raven verify --list` in an isolated project preserving relative paths,
then select its three exact files together with `verify --fresh --jobs 1`
if the plan resolves them. Require one real build, sorted checked-in argv,
no unrelated generated model, no skipped, blocked or unresolved selection,
and fail propagation on a corrupted field. Reuse the grouped clean execution
when equivalent. Otherwise run the built adapter directly and report the
discovery gap. Direct `RAVEN_RUNNER=tests/tracearchive/gate raven quint replay`
also requires the correct build attributes. Prefer the explicit binary when
the default build lacks them. Root `replay/main.odin` handles counter op,
amount and value only.

Emaki demonstrates exact traces keys, Gekko replay inputs. Declare
`inputs: []` only for pure argv readers. In the supplied verify_config and
verify_steps sources, traces maps a path to a replay directory and a saved
replay invokes that binary with part.files. There is no expected-failure
field. A custom non-importing main needs real discovered models. Import
discovery alone does not establish model-free registration. Do not attach a
dummy model, rely on an empty target or map the directory wholesale.

Keep the limiter checks direct and isolated. For raw discovery, inventory
the full project as well as the selected group. If the CLI cannot represent
standalone tests or expected failures, leave those exact paths unresolved
and full-project acceptance open. Require upstream support for standalone
test selection and exact negative expectations before moving those cases
into project mode. Recheck raw listing, actual argv, altered input, missing
runner and nonzero child propagation on upgrade. A filtered run cannot
certify the unfiltered command. Never skip files or rewrite CLI results.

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
  retry of a system kill. Only one named native no-verdict model may use
  justified Java with teardown. Missing engines leave gates open. Record
  reviewed commit, exact argv, inputs and transitive hashes, options, tools,
  Raven pin, per-path verdicts, final statuses and complete log paths.
  Reuse only identical passing evidence with intact logs. Track current
  consumer replay separately. No execution or acceptance in this design.
