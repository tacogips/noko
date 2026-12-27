# Raven path queries in Noko coordinators

Design for Noko `13aa839b9a406b308f782f8afa7c5d92c0a32a41`. Keep
`vendor/raven` at `15dfed5a8bc4a1f932357a1de2b3c5ca445a7133`.
This is a Noko tooling and test migration. No Raven defect, dependency
edit, Odin change, theorem change or replay edit is required.

## Baseline and contract

The foreground probe
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:native-raven-paths`
exited 2 with unknown task. Complete log in
`.raven/completion/native-paths-baseline.log`. The current tasks at
`mise.toml:234–237,847–857` exercise different gates. In particular,
parallel check scheduling does not exercise migration snapshot admission.

The source probe (HEADs, Raven diff, scoped git grep, then
`git -C vendor/raven cat-file -e e76cd54:cli/build_paths.py`) ended
128, complete log in `.raven/completion/native-paths-source.log`.
The diff records deletion and the grep identifies all five Python consumers
and both mocks. The deletion is at
`e76cd54ea06e16ae5833a13e4af3f0ca466cb51a`. The current pin still
ships the file. These are reproducible interface dependencies, not five
observed failing runtime suites. The new regression cases below must expose
them with the loose helper absent. No acceptance result is claimed.

**Invariant.** The trusted checkout supplies the program. The target
checkout and its environment determine placement. A read cannot attach an
output, allocate a run or make an old completion marker admissible.
Only successful setup followed by identity validation permits new writes.
Existing valid output retains its identity. A failed resolution grants
no permission to create local storage.

At this pin `vendor/raven/cli/main.odin:375–387` dispatches `home`,
`builds path` and `builds prepare`. `cli/run_dir.odin:33–50` embeds
the resolver and supplies dot as project. Thus the following argv with
`cwd=target` select exactly the project previously passed to Python.
Never pass `--project` here. In `cli/build_paths.py:218–268,308–355`
the configured destination comes from policy, active home follows existing
output, and prepare enforces placement and paired output. With no local
entry home predicts the destination. With a local entry the two answers
can legitimately differ. A successful active lookup alone cannot prove
configured ownership of a snapshot.

## Program selection and errors

Use the absolute `bin/raven` under the resolved source of the running
module, independent of chdir. In completion use its current `ROOT` at
call time. Require a physical bin directory and regular executable with
no link traversal at those two components. Never search PATH for Raven,
use a target-provided tool for a foreign target, or resolve a missing
binary through `.raven`. Keep path calls synchronous, argv lists, stdin
closed, stdout and stderr captured separately. Preserve environment and
diagnostics, including action, target, failed status and child message.
Reject launch errors, nonzero status even with plausible stdout, blank,
relative, NUL or multiple-line path replies. Remove only the line ending
so spaces survive. Check the original absolute path before resolving it.
Use directory identity, allowing aliases where the caller accepts them.

`mise.toml:97–136,153–162` has two products. `build:cli` installs
`bin/raven` and already runs `builds:prepare`. `noko:raven-bootstrap`
produces the separate proof executable. For a genuinely fresh trusted
source needing setup, obtain a missing CLI once with
`mise run build:cli` in **source**, capture output, recheck the file and
continue with the explicit CLI operations. For same-root setup this is
allowed only when preparation is intended. Refuse suspicious bin entries,
unvalidated output links (including the paired slot), or obstructions
before bootstrap. Never rebuild to mask a failed invocation. A copied
fixture lacking build inputs must fail a required lookup cleanly.
Keep bootstrap out of read-only routines. For completion ensure availability
once on fresh coordinator startup before WORK creation and parallel
dispatch, outside candidate setup. A source already prepared with a
missing CLI and unverifiable links needs the explicit trusted build
prerequisite, never a speculative write. Leave general runner startup,
new pin installation and stale artifact provenance to the pin slice.

## Changes and discriminating tests

Paths below are under `scripts/migration/` unless qualified.

### Workflow and feature preparation

* `run_workflow.py:52–74,298–302` currently tries a second helper from
  cwd, so a missing source helper can select target code. Keep the
  procedure self-contained with standard-library functions for source
  CLI selection and path invocation. Preserve the existing directory
  fast path including helper-free preprepared fixtures, reject dangling
  links and non-directories. This branch executes no resolver through
  the output. For missing output use source CLI `builds prepare`, require
  a directory, then `home` and require an existing directory samefile
  with target/.raven. On failure raise ValueError or OSError before
  workflow-runs or Riela. Never mkdir a substitute or remove partial
  managed output.
* `features.py:239–261` currently converts helper failure to empty
  output. Use the already imported rw functions for `home` with the
  requested root as cwd. Retain preparation, cwd restoration and the
  independent samestat check on every linked feature output before
  locking, materializing or launching. Preserve the valid active link
  even when policy differs. Never use that link to locate the resolver.
  Keep proof commands and their preceding build at lines 71–79 intact.
* `test_proof_session.py:371–402` currently recognizes a Python flag
  and requires the obsolete filename. Replace that implementation
  expectation with the two exact argv in order and both cwd values,
  retaining the count, link, conflict and no-fallback assertions.
  Use a source bin fixture, separate bare target with spaces, decoy
  target helper and executable, no source helper. Test fresh build in
  source only, failed build, absent or non-executable result, failed
  prepare, absent output, failing home, malformed and different existing
  home. Verify no second action after failure of the first, no workflow
  launch and no decoy execution. Exercise local reuse without any tool.
* In `test_features.py:716–750,805–822` retain the successful linked
  scratch case and both rejection cases. Add real source CLI home
  lookup on a separate fixture, different configured and active homes,
  wrong-identity reply, resolver failure and a sentinel executable below
  the linked output. Assert no feature evidence on refusal. The old
  helper argv fails the source-only fixture even when home is valid.

### Snapshot admission

`completion.py:263–281` directly executes the disappearing script.
Replace just the query with source `bin/raven builds path` in target,
checked and read-only. Require absolute output, reject even a dangling
final symlink before canonicalizing, reject an existing non-directory
and allow a missing leaf. Preserve overlap and completion occupancy
checks. Keep `copy_checkout:285–349` ordering and lock boundaries.
Reserve, copy, verify independent clean Git state and HEAD, detach copied
root and vendor output links, strip session data, establish branch,
then query before target trust or build. Recheck reservation, branch,
source, clean state and isolated output against that same configured
answer before exclusive marker publication. Retain physical local output
and paired-link rules at lines 164–188. Resume linked output via a fresh
read-only configured lookup. Neither active home nor a candidate CLI
can authenticate its own link. Never prepare or repair on resume.

In `test_run_checks.py:640–649` replace the flag-only matcher (it even
ignores argv[2]) with exact source executable plus action and required
target cwd. Retain deterministic private destination simulation and
setup callbacks across spawned processes. Stage a physical fixture bin
and executable in SnapshotTests setup if checked before subprocess,
ignored locally in the fixture Git repo. At 1070–1072 allow only Git
and that exact read on resume, preserving the ban on setup. Reject
unexpected Raven actions before passing through to real commands.

Add a private Git source and copies path containing spaces. Stage the
real built bin executable without a loose helper, with private
RAVEN_BUILD_ROOT. Use real path queries and Git, simulate target mise
locally, using trusted source prepare only at the simulated build step.
Record that path lookup leaves both slots and configured destination
unchanged before setup. Check source marker and external sentinels,
exact base, distinct new marker, no copied marker during setup, reuse
without build or marker rewrite, and refusal of wrong links on resume.
Cover missing and failing source executable, relative or symlink reply,
occupied output and setup failure with no new marker or agent launch.
Keep all cases at 801–1120. Add a second same-name copy while the first
is stopped at the existing build barrier outside the mutation lock
(681–696). It must refuse the unmarked reservation without replacing
it or building. Release and join both workers, verify one publication
and subsequent reuse. Use pipe events and bounded waits.

### Proof fixtures and staging

* `test_proof_real.py:28–58,84–91` bypasses the CLI during initial
  setup. Invoke absolute source bin `builds prepare` in the private work
  tree with self.env. Check private placement under configured builds
  and samefile with source CLI `home` before copying the real source
  `.raven/raven` from the explicit bootstrap dependency. Keep the digest,
  repeat prepare, interpreter shims, RAVEN_LEAN_SRC, old Lean support
  link, real audit and all immutable proof and negative cases. Exercise
  a work directory named `checkout with spaces` with no target vendor
  helper. Keep base.name (the session ID) free of spaces.
* `test_proof_linear_runtime.py:32–71,106–138` dynamically loads the
  coordinator with a Riela-only mock and separately copies just the
  coordinator and gate with local output. `test_proof_riela_recovery.py:119–163`
  reuses real fixture setup and copies the coordinator with managed
  output. Preserve both no-bootstrap paths. Run both suites in full,
  including rejected review, contradictory verdict and fresh-session
  recovery. Do not introduce a sibling import or stage a resolver in
  either copy. No edit needed in these two files if fixtures remain
  self-contained.
* `parallel.py:32–46,116–123,158–182,270–304` clones committed files
  and gitlinks. It misses the ignored template used by
  `durable.py:189–220` through `features.py:133–169,482`.
  The stub at `test_parallel.py:24–56,154–160` hides this failure.
  Include durable.py and scripts/check-workflow-roles.py in TOOLING
  alongside the existing entries and track equivalent fixture files.
  Stage only the required source noko-flowrun workflow.json, node JSON,
  two review prompts and handoff.py into the fresh candidate's ignored
  template location before PREPARE_CODE. Require physical source inputs
  and unused destination, reject links or missing inputs. Never copy
  sessions, output or generated jobs. Use the candidate's own committed
  tooling and fresh build path for preparation. Preserve tagged stdout,
  isolation checks and validation before launch. Add an offline
  real-module PREPARE_CODE test with the staged template, trusted bin
  and actual generated bundle validation, plus missing template refusal.
  Keep stub concurrency and dirty tooling controls. Retain the checker
  for every generated job at scripts/check-workflow-roles.py:140–163
  and the separate feature validation and command-only runtime. No
  generated files enter Git.

### Standalone retrieval

`tests/retrieval/test_parallel_quint.py:446–464,609–624` conflates a
failed helper with intentional absence and can execute through an
unchecked output link. Keep the planning API and three modes. Check
RAVEN_RUN_DIR first without inspecting executables. For built checkout
reexecution use trusted absolute source bin `builds run --` with the
same Python, -B, script, forwarded arguments, cwd and returned status.
Preserve detection of a built .raven/raven, validating the slot before
using anything there. For a managed link require trusted bin lookup
and directory identity with configured path before reexecution, refuse
mismatch or missing resolver. Never execute the linked candidate. A
physical local built checkout can use its regular local executable
when bin is absent. Keep active-home lookup separate from this check.

For standalone allocation with bin available and no built verifier,
run source bin `home` in root. Propagate errors before mkdir. Only an
intentionally tool-free local checkout with no managed link can supply
the existing None fallback. An invalid present binary, failed query,
empty reply or broken link is an error. Preserve unique 16-hex names,
0700 mode, environment export and finally cleanup of only the owned
run. Extend RunDirectoryResolution at 467–490 through the actual lookup
and main dispatch with private roots, deliberately failing resolver,
decoy linked verifier, malformed replies, inherited run, exact reexec
argv/status and distinct private runs. Keep the original None tests and
cheap suite registration at 592–605. The current implementation creates
a local directory on failed resolution, so assert absence after failure.

## Evidence required

Add only `verify:native-raven-paths` in mise.toml with direct
`depends = ["build:cli", "noko:raven-bootstrap"]`. Use runner scratch,
resolve Odin storage before private HOME, set TMPDIR/TMP/TEMP to the
same private physical run, retain inherited internal tool roots and
use offline command fixtures only. From checkout root use unittest
discovery inside the task so sibling imports work without leaking a
source PYTHONPATH to the copied coordinator processes. A plain script
invocation of test_run_checks.py would execute no tests.

```sh
set -eu
for module in test_proof_session test_proof_real test_proof_linear_runtime test_proof_riela_recovery test_features test_parallel test_run_checks
do
  python -B -m unittest discover -v -s scripts/migration -p "$module.py"
done
```

Require actual test counts including SnapshotTests and all failure
controls. The retrieval regressions run via `tests/retrieval/check.py:276`
in verify:retrieval. Retain the existing real proof, role, generated
job, mutation, retrieval, search and parallel gates unchanged. No
optimized builds, live agents, credentials or UI. Leave ODIN_CHECK_RELEASE
unset and take any compile modes from scripts/check_modes.py.

For focused implementation feedback use the baseline command again on
changed inputs. Verification on the sealed implementation commit batches
the slice once in the foreground, with no concurrent runner here.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/native-paths-report.json verify:check-modes test:design-gate verify:retrieval verify:search-index verify:parallel-checks verify:native-raven-paths
```

Retain final exit, complete runner and per-task log paths, finished
report and checked HEAD. An incomplete run or failed dependency stays
open. Independent design and implementation review apply to their exact
commits. Integration owns the full suite and the later pin slice reruns
the new gate. No exploratory full suite or ledger reconciliation here.
