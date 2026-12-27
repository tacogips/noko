# Reliable staged HTTP model builds

Base `1e932ed3452683af3857d388ec77dfc99b11dfe5`. Only the implementation of
`tests/http_models/check.py` needs to change. This document is the only design edit.

## Failure and attribution

The coordinator reports that on `b9ae98de` at 11:02:35 the compiler building
the no-enter CLI returned -11 (SIGSEGV) after the model and native tests passed.
The diagnostic stopped in `ast_file_vet_flags` while parsing a block, the same
top frame as three other crashes. The coordinator's serial check of the retained
tree exited 0. Historical logs as identified by the slice are
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/stable-55544010bb535ace/checks.davqm09j/verify-http-models.log`
and `/Users/taco/noko-recovery-20261227-0838.1rUWluyB/project/.raven/completion/http-models-check.log`.
These are reported observations only. CLI sources have changed since that revision.

The failure is in the check's build step. No product process had run for this
control. At `tests/http_models/check.py:168–170`, the full vetted CLI build
leaves compiler parallelism at its default. Both staged callers go through
line 180, from the edited case at 638 and the clean case at 1827.
The two-worker pool at 651–660 can overlap other builds, but each job has
its own tree and output. Neither runner job limits nor the test runtime
define at 65 controls Odin's compiler threads. A compiler concurrency defect
is plausible. The precise compiler fault and its dependence on scheduling
are unproven. There is no evidence warranting a product, submodule, fixture
or verdict change.

## Focused reproduction on this base

I captured the actual commands at `must` before execution, using
`staged_noko` and `no_enter_case` in separate temporary directories, compared
relative paths and file bytes with the checkout and ran the compiler's
check subcommand in each captured working directory. Logs below are complete
paths relative to the checkout. Scratch and HOME were private.

* `.raven/completion/http-stage-design.log` records probe exit 2, compiler
  exit 1. The initial probe incorrectly passed the build-only `-o:none` to
  `odin check`. Drop build mode and output only for type checking.
* `.raven/completion/http-stage-checked.log` records probe exit 2, compiler
  exit 1. Before preparation, `vendor/odin-http-client/odin/http/tls_gate.odin:5`
  could not import `../../.raven/tls`. This is a missing generated input to
  the standalone probe. The gate already declares its preparation at
  `mise.toml:2337–2340`. Running
  `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:http-tls build:hako-sqlite --report .raven/completion/http-prep.json`
  exited 0, builds only, zero checks. Complete build log
  `.raven/checks.x_wovano/builds.log`.
* `.raven/completion/http-stage-ready.log` records the deterministic regression
  probe exiting 1. Both captured build commands lacked the required single
  `-thread-count:1`. For each tree,
  `odin check odin/cmd/noko -vet -vet-packages:main,flowrun,flowgraph,aicli,pdfcli,flowapi -thread-count:1`
  exited 0 after preparation.
* `.raven/completion/http-stage-default.log` records exit 0 for one no-enter
  check with the same vet options and default threading. The intermittent
  signal did not recur. These probes do not establish linking or runtime success.

The copy at lines 133–141 includes the entire Odin tree. There were no
symlinks within the source Odin directory or broken top-level staged links.
Both copies had 3,851 files versus 3,856 originally. The only omissions were
seven providertransport test files removed by the existing loopback patch
(152–165). Both harness files were added, and only fd_darwin, resolve_darwin
and trust_child_darwin changed in that package. Only the faulty copy also
changed `cmd/noko/main.odin:270` via the single-match edit at 634–636.
The import at main line 35 remains used. The CLI still composes publicturns
and workflowhttp. Publicturns imports httpturns and providertransport
(`odin/publicturns/publicturns.odin:9–10`). Preserve the independent
transitive and direct import checks at `mise.toml:2346–2415`, including
the workflowhttp exclusions. No package boundary moves.

## Change and regression criterion

Give `build_noko` a keyword-only `staged=False` and pass `staged=True`
at line 180. Insert exactly one `-thread-count:1` after the target only
when staged, following `tests/graphql_public_sessions/check.py:27–29,176–180`.
Explain the intermittent parser crash there. Leave the ordinary call at
1825, package test builds, worker counts, timeouts and shared tooling alone.
Keep the same cwd, output, log, job recording, `-vet`, full `NOKO_VET`
and `check_modes.plain()`. Use one invocation per build. No retry or fallback.

The invariant is that each staged control compiles its own complete source
once with the same vet coverage and one compiler thread. A build error,
signal, timeout or absent marker must stop execution. Only a successful
marked executable can supply behavioral evidence. Preserve `must`
(107–122), the marker checks (181–183, 1826), and the runtime oracle
(639–642). Removing the entry call must yield exit 3 **and** zero connections.
The matching clean AI case must still succeed with one loopback connection
and all request and response checks at 1563 onward.

For a deterministic before/after test, capture the real argv at the
`must` boundary as above with a temporary recording double that stops
before reading or running a binary. Exercise both staged paths and the
ordinary call. Compare against the original command with only the specified
insertion for both staged paths. Require one invocation, the correct cwd,
output and log, and no thread override for ordinary. Both staged assertions
fail before and must pass after. Also inject a failed compiler return (-11)
at the subprocess boundary and require propagation with no second invocation
or client launch. Keep these as focused implementation probes. The existing
real controls remain the acceptance tests.

## Sealed verification

Leave ODIN_CHECK_RELEASE unset. Run once on the sealed revision in the
inherited recovery environment with private HOME for program runs, synthetic
credentials and loopback only.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:http-models verify:check-modes
```

Require runner and task exits 0 and complete logs for that revision. Retain
build commands and exits from the jobs records, the clean and edited runtime
results, all package checks, six native suites, Quint witnesses, replay,
defect switches, mutation controls and process cases. Any failure leaves
the slice open. No duplicate full run before sealing. The coordinator owns
the complete integration suite.
