# Noko trace contracts at Raven 9fb5bc05

Acceptance requires both the native positive inventory and every existing local
verdict on the same revision. A refused input is evidence for its negative
test only. A valid regression must pass production even when it kills a mutant.
Count neither a configuration exclusion nor a model pass as replay evidence.

## Project routing

Merge these root-relative routes into the coordinator's single version 1
`raven.json`. Use one project group for compatible work. Check the selected
inventory for each build, model, generated replay and saved replay separately,
including exact file membership. Fail on missing, extra, ambiguous, blocked or
unresolved work. Preserve all existing task names, commands and prerequisites.
Use direct checks for obligations the group cannot discharge.

| Model under odin/ | Replay under odin/ | Rust safe samples / steps / saved random traces |
| --- | --- | --- |
| aicli/aicli.qnt | aicli/replay | 1000 / 60 / 100 |
| cliargs/cliargs.qnt | cliargs/replay | 1000 / 60 / 100 |
| flowgraph/flowgraph.qnt | flowgraph/replay | 1000 / 60 / 100 |
| pdfcli/pdfcli.qnt | pdfcli/replay | 1000 / 60 / 100 |
| pdfcli/outline.qnt | pdfcli/outline_replay | 1000 / 3 / directed required |
| planhost/model.qnt | planhost/replay | 1000 / 40 / 100 |

Give each `replays` key its single explicit `models` path. Use `runs: "_run$"`,
seed 12345 and the stated bounds. These main packages use `q.run_cli` and
consume trace paths. Declare `inputs: []` only for trace-only runtime reads.
Keep ordinary outline and seeded defect builds separate. Keep the original
100-sample export as well as the 1000-sample invariant search wherever
required. A combined larger run alone cannot attest to the original export,
ownership, directory announcement or separate batch counts.

At this pin (`verify_config.odin`, `verify_steps.odin` in the reference),
`flags` adds Odin **build** flags including defines and collections.
`inputs` declares runtime dependencies for reuse. Neither supplies runtime
arguments. Raven builds once, passes paths in argv per model (random and
eligible directed traces together, omitting empty-vars runs), then separately
passes the sorted checked-in batch per runner. It cannot request one process
per file, pipe stdin, set arbitrary runtime switches, invoke Odin test mode,
or require a particular nonzero exit, diagnostic or mutant pairing.
A standalone non-test Odin main with explicit discovered models works if it
handles the whole path list and checks every file. An exit reversal wrapper
would incorrectly certify malformed input. Keep test-only hooks, isolated
mutants, coverage, exact counts and stderr/stdout assertions local.

## Seven required refusals

Use the exact seven file keys below in `skip` **only for Raven's positive
inventory**, each with a nonblank reason naming its owning task, checker and
expected failure (as in the altered fixtures in emaki). No directory,
prefix, glob, global exception, positive `traces` entry or changed fixture.
Require each file present, regular and unmodified. Reconcile these seven keys
one-to-one with local evidence. A new file gets no exemption. Indexes include
init at zero.

| File | Required production exit 1 and first fault |
| --- | --- |
| odin/aicli/tests/invalid/marker.itf.json | 0 init, DECODE phase |
| odin/pdfcli/tests/invalid/marker.itf.json | 0 init, DECODE phase |
| odin/flowgraph/tests/invalid/marker.itf.json | 0 init, DECODE phase |
| odin/cliargs/tests/invalid/marker.itf.json | 1 push, DECODE unknown arg |
| odin/cliargs/tests/invalid/argv.itf.json | 0 init, STATE_MISMATCH, field argv_equal (also argv_len) |
| odin/flowgraph/tests/invalid/edges.itf.json | 1 load, STATE_MISMATCH, field edges, missing accepted self-loop |
| odin/planhost/tests/read_dispatch.itf.json | 2 run, ACTION_REJECTED on inspect before dispatch |

For the first six, `test:<package>` runs `scripts/check-noko.sh` then within it
`scripts/check-replay-mutation.py` against that run's own replay. Keep
`reject` unchanged including its 20 s per file, combined streams, exact status,
substring checks and no SYNTHETIC-{CLI,PDF,FLOWGRAPH}-MARKER disclosure.
The argv check currently asks for `field argv_equal` and marker checks for
`DECODE`. Record the stronger location/category independently, using the
input row for decode context when no action could be decoded. Never echo
argument bytes. Add a per-call evidence record at capture time with path,
digest, runner identity, elapsed time, status, redacted fault and complete
safe log reference. Keep the existing success messages. Refusal must be
prompt even in a batch. Timeout, crash, bad memory, wrong field, later
divergence or an accepted invalid trace fails the gate.

Keep the positive directed glob nonempty and replay it before changing any
expected value. Preserve the last-row `success_run` pivot k, publications,
launches and adapter opens changes to zero, plus `terminator_run`
hasTerminator true to false. Require exit 1, STATE_MISMATCH and
`field <name>: expected`. Keep all source preconditions, flowgraph cells[0]
flip and nonpalindromic edge reversal with their own fields, and aicli's
16 independent first-row enum and number DECODE probes (including exitCode
−2 and nested operands). Keep positive top-level test files, exactly 100
owned regular simulation files via `scripts/noko_simulation.py`, and separate
package binaries. Preserve adapter deadline regression and seed 0x99306
1×60, ACP 7 directed and 1000×40, interrupt phase/retrySafe/published/unknown
mismatches, 17 entry traces and offline fixtures. Keep `verify:pdf-outline`
and its 60 s probes. Clean first_page_run passes, OUTLINE_SEED_DEFECT=true
fails with 1 STATE_MISMATCH, clean resolved page 1 changed to 0 fails with
1 STATE_MISMATCH naming rowPage.

For `test:planhost`, retain `odin/planhost/tests/test_build_gate.py` and
`odin/planhost/check.py`. In stage_replay add a direct unchanged-file probe
per selected mode with the table verdict and a 20 s ceiling. The existing
loop rewrites surf before every invocation, so cannot alone prove the
original bytes were rejected. Keep baseline run → validate → inspect →
serve → restored run changing only states[2].surf. Require exactly one
`<path> step 2 action run kind ACTION_REJECTED` line for each refusal and
exit 0 with exactly one `Replayed 1 traces (planhost) leaks=0 bad_frees=0`
line for each run. Preserve the guard before flowrun in replay/main.odin.
Require all declared directed names (at least four), source/status/init
metadata, ≥2 states, all 100 nontrivial random traces, full surf/fix/prof/op
coverage and separate clean count lines per batch and mode.

Keep stage_mutants' unique replacements, truncated prefixes, original and
byte-restored clean passes and mutant exit 1 with exact first line, action,
STATE_MISMATCH, ordered expected/actual field lines and no runtime faults.
Anchors under odin/ are planhost/planhost.odin admission-bypass
(denial_run open 1, all nine fields) and lost-related-location
(rejection_run open 2, hasRelated), planhost/view.odin swapped-wave-endpoint
(wave_run open 1, edges), flowplan/execution.odin wrong-projected-prompt
(run_boundary_run run 6, prompt). Preserve approval hashes, proof audit,
native, dependency, linked-symbol and CLI checks. Loopback exit 3 stays open.

## Task command and custody

Keep `verify:task-command-parity` → `tests/task_command/check.py` authoritative.
TaskCommand.qnt and TaskRun.qnt use replay and run_replay respectively,
one stdin op per state, one fresh process per file. Compare every OBSERVED
or RUN_OBSERVED field in order. Both require directed Rust seed 12345 and
safe 50 samples × 30 steps, 50 traces **each** at 12345 and 5162887.
Keep wrong_fence_run 2 (decide.odin), fence_run 4 (run_decide.odin) and
invalid_config_run 1 (run_data.odin, clean and mutant, production unchanged).
Retain both Lean audits and weakened +2 version/fence failures, named unit
counts, store tests, process, selector and pin-drift probe.

For native custody coverage register `tests/task_command/run_replay` explicitly
with **only** `tests/task_command/RunCustody.qnt`, seed 5162887, safe 50×40,
50 traces. Keep the complete directed name set at 12345 locally since a
project seed also controls directed tests. Map each of the seven exact
`tests/task_command/custody_regressions/<stem>.itf.json` paths marked below
in `traces` to that runner. These are positive inputs. Never register the
current stdin-only main unchanged. Add an argv branch before its stdin read,
using core JSON in the same directory so mutant_tree still copies the whole
runner. Factor custody.odin's initialization, production step and observation
into shared procedures used by both branches. Preserve the no-argument
protocol byte for byte. Reject malformed or empty files, missing rows,
invalid operations, ranges and shapes. Reset both worlds per path, drive
only from inp, compare every row, and fail immediately with path and index.
Never route TaskRun through the custody adapter.

Keep the independent local `custody_replay` comparison for directed, seeded
and minimized witnesses. Send `custody\n` then op slot ticket flag per row
(decimal bigint, booleans 0/1). Require exit **0** within 300 s and exactly
one line per state even for mutants. Compare both slot phase/ticket pairs
and all remaining w fields, then the pipe and all 14 s fields when present.
Only the legacy w-only shape omits the successor comparison. Require no
difference on production and first difference exactly here on each isolated
single-edit build. Restore and replay every directed witness. Require both
outcomes again for every saved file.

| Directed run (append _run) | First index | Saved stem or directed-only mutant |
| --- | ---: | --- |
| early_send | 2 | early-send |
| late_admit | 3 | directed only, late-admit |
| lost_custody | 6 | directed only, lost-custody |
| orphan_absent | 2 | directed only, overbroad-orphan-refusal |
| orphan_live | 2 | directed only, unverified-orphan-release |
| stale_settlement | 3 | directed only, stale-settlement |
| duplicate_report | 3 | directed only, duplicate-report |
| successor_inferred | 1 | successor-inferred-grant |
| successor_race | 4 | successor-double-spend |
| successor_host | 2 | successor-changed-host |
| successor_entry | 5 | successor-entry-zero |
| successor_unknown | 4 | successor-uncertain-reissue |
| successor_expired | 6 | successor-expired-publication |

## Open integration dependencies and evidence

* Under odin/taskcommand the first seven anchors are in run_custody.odin,
  the next five in run_successor.odin. The last anchor is stale.
  `succ-publish` calls settle → settlement_stop in run_decide.odin, now
  `return lease_stop(f.lease)`. Separately repair SUCCESSOR_STALE_MUTANT
  to replace that unique return in the private copy with
  `live := f.lease; live.unexpired = true; return lease_stop(live)`.
  Preserve the running guard, all other lease checks and index 6. A missed
  anchor or build failure kills no mutant. Keep taskcommand → datastep and
  both runner isolation checks, with no host or store import.
* Planhost's mutant copy list omits flowplan's connector imports. Stage
  the actual non-test dependency closure with relative layout and loaded
  assets, including connectors/{resend,googleservice,gcsreader}/spec,
  connectors/documentocr/{operands,spec} with v1.json and v1beta3.json,
  connectors/wrike/{admin,operands,reader,spec,wire,writer} and
  authusers/strictjson under odin/. Keep vendor read-only. Preserve
  flowgraph → planhost → flowplan, local/flowrun in the replay, aicli's
  adapter and cliargs, and pdfcli's isolation from aicli and adapter.
  Both repairs require separate owner integration before acceptance.
* Coordinator only. Preserve formal.py evidence for individual work,
  Rust first, Veil readiness, invariant and required refutation gates.
  Two heavy jobs globally, 180 s per search, long jobs last. Never repeat
  a timed-out search. Retry a system kill once alone. Missing engine or
  no verdict stays open. Java only for one named model after native no
  verdict with recorded justification and teardown on exit.
* Key model evidence by source/import closure, options, tools and Raven pin.
  Separately bind replay to corpus hashes, current consumer closure, flags,
  mode and checker. Require final status and complete retained log paths
  per gate before scratch reclamation. Reuse only intact identical passes.
  Keep generated files and binaries under .raven, private temp roots per
  AGENTS.md, close and reap on every path. Borrow rows only during replay,
  check allocations, release once per owner. Keep check modes, memory-fatal
  tests, safety, package/importer and release gates. Coordinator acceptance
  must exercise mixed valid/invalid batches, wrong failure, missing evidence,
  restored witnesses and unchanged stdin alongside the native group.
