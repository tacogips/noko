# Pin Raven project verification

## Current checkout

Noko pins Raven `9fb5bc05` and supplies the project routes in
[`raven.json`](../../raven.json). Use `bin/raven verify --list .` to inspect
the planned operations and reuse estimates. A listed model with a simulation
still needs its separate invariant or refutation gate where one is specified.
Run `bin/raven veil install --check` before those gates. Keep the machine's
shared installation intact. The starter examples use `bin/raven verify --starter`.

The project inventory test checks every tracked Quint and Lean source,
including the local import roots, plus the replay routes for saved traces.
The remaining special inputs have mandatory owners in
[`formal_gates.py`](../../scripts/migration/formal_gates.py).

| Inputs | Required check |
| --- | --- |
| Seven malformed or divergent traces | The five owning package tests require each exact first refusal. |
| Six historical mutant traces | `verify:trace-archive` checks oracle disagreement, shrinking, and the Lean and native controls. |
| Runstore | `test:runstore` stages release-fault instrumentation and tests both refusals on the normal binary. |
| Container registry and GraphQL document | Their verification tasks create per-trace fixtures and exercise the mutant programs. |
| Local configuration | `verify:localconfig` selects the normal or fault-enabled binary and checks the rejected mutants. |
| Two launch profile readers | `verify:cli-matrix` stages the earlier reader and resets private profile and history fixtures. |
| HTTP grant and usage route libraries | `verify:http-models` and `test:usage-route` run the package tests. Their proofs and models remain in the inventory. |

Programs with private filesystem activity retain Raven's native runtime
classification. Fourteen use a private directory under `TMPDIR` in project
mode because Raven clears `RAVEN_RUN_DIR`. Ordinary invocations still use the
named run directory. Only trace-only consumers declare empty runtime inputs.
Keep replay artifacts and logs under the configured Raven output root.

The final `mise run test` uses the formal dispatcher to bind reuse to an
intact execution log. During development select the changed package and the
owning model, proof and replay. Reviewers use the logs before running anything.

## Historical investigation

Design for Noko `73ce3cfb1b9b70fc855fb9cbf534ad400d215d3c`. No previous design or review findings were present.

## What failed

The product integration predates project mode. The mode-160000 entry at
`vendor/raven` and `scripts/raven-setup.py:21` select
`e76cd54ea06e16ae5833a13e4af3f0ca466cb51a` (old). In that tree
`cli/main.odin:403–404` discards every verify argument and lines 106–117
always start Quint. The existing checks correctly describe that release but
cannot detect this missing capability. The requested published commit
`2b50b167e45c360f27a203ec8fd33de72ce8ee74` (target) is the locally fetched
`origin/main` in this submodule, with old as its parent. Its
`cli/main.odin:391–392` forwards arguments to `cli/verify.odin:290–363`.

A focused offline probe on this base finished with driver exit 0. Complete
transcript in [design-probe.log](../../.raven/completion/design-probe.log).
Index query and current `bin/raven help` exited 0, with no project usage.
Running that absolute executable with `verify --list` in an empty private
directory with an empty tool search path exited **127** looking for Quint.
The restricted PATH exposes dispatch without launching starter tools. Listing
requires no Quint. Local git archive of the target, extraction and the one
required CLI build with `check_modes.tool()` all exited 0. Its Noko
`verify --list` exited **1** with a complete inventory below. Scratch sources,
private HOME and probe executable were temporary. No acceptance gate ran.

A second integration gap is visible by comparing the two manifests.
`mise.toml:104–115` lacks exactly `vendor/raven/formal/*.odin` relative to
target `mise.toml:148`. Target `cli/verify.odin:10` imports that package.
Changing only the gitlink fails the exact index check at
`scripts/raven-setup.py:63–66`. Changing both revision pins alone would
then fail ordered source equality at lines 156–163 before compilation.
These are correct refusals. The receipt must cover every input even on
incremental reuse (lines 164–187, 326–351).

## Change and regression contract

1. In this checkout only, confirm a clean submodule including untracked files,
   detach `vendor/raven` at the full target object already present and stage
   its gitlink before setup. Change `INITIAL_REVISION` at line 21 to that
   same literal. No upstream edits, fetch, branch tracking, URL change or
   developer override. In Noko `mise.toml` insert the prefixed formal glob
   immediately after support, before ir. Leave the build recipe, locks,
   validation and publication unchanged. A receipt is reusable exactly when
   the validated layout, recipe including pin and input hashes, and executable
   digest agree. An old receipt must therefore miss even with future mtimes.
2. Update the independent `PIN` literals in `tests/build_paths.py:14`,
   `tests/native_raven/bootstrap.py:17` and `tests/native_raven/dependency.py:14`.
   Otherwise the first two reject the requested gitlink and the third tests
   the previous release. Keep bootstrap `OLD` (line 18) for the legacy Python
   links and dependency `REFERENCE` (line 15) for parity. Keep all original
   assertions. Strengthen `test_cli_build_tracks_upstream_sources` (lines
   80–88) with ordered list equality and explicit formal glob membership.
   In bootstrap `assert_pinned` (lines 123–136) require a nonempty set of
   tracked formal Odin files and equality of their relative paths and SHA-256
   digests with the formal subset of receipt sources. The old declaration and
   receipt fail these tests. In disposable setup also remove only this glob
   from the fixture manifest after a successful build, require the source
   mismatch diagnostic and unchanged publication without compilation, then
   restore it and prove reuse. Keep the compile counts, concurrent clean
   install, stale rebuild, upgrade refusal, worker pair, alias, override,
   fault and binding byte comparisons intact. No binding generator output
   change is indicated by the upstream diff.
3. Add a bootstrap test beside `tests/native_raven/bootstrap.py:699` using
   the private environment and bounded command helper at lines 49–77.
   With the override unset, require the real checkout's `bin/raven` and
   `.raven/raven` digests to equal the checked receipt executable. Check
   both absolute commands' `verify --help` for list, jobs, path and starter
   usage. Require no root `raven.json` entry, including dangling links.
   In a separate empty private project (initialize local Git there to bound
   discovery), write only `Good.lean` containing
   `theorem t : True := trivial`. Use the real pinned Lean. From that cwd
   run `bin/raven verify --list` by absolute path. Require exit 0, the
   proof row, one part, zero skipped and unresolved, no run output created.
   Execute the active absolute `.raven/raven verify --jobs 1 Good.lean`.
   Require exit 0, an ok proof row and final counts of one passed, zero
   failed, blocked, unresolved and skipped. This exercises real proof and
   audit dispatch (`cli/verify_steps.odin:99–103`), beyond help or listing.
   Add `Lost.lean` importing `Nowhere` with a trivial theorem. Require
   whole-fixture listing exit 1 with one part and one unresolved, the file
   and import-root reason. Selected listing of Good must still succeed.
   Require execution selecting Lost alone to exit 1 with its unresolved
   row and nothing to verify. The old CLI ignores these selectors.
   Capture stdout, stderr and status in the gate log. Keep fixture output
   inside the existing private test layout.
4. In that gate also list Noko once using the active absolute verifier,
   cwd Noko, with the runner's checkout placement and private HOME.
   Log the full output and status. Require the expected refusal, nonempty
   inventory and representative unresolved diagnostics below. Review totals
   for this snapshot without freezing evolving repository counts as an API.
   Never accept an arbitrary nonzero exit. Keep dependency staging at
   `tests/native_raven/dependency.py:31–89` on the exact target with all
   native helper, cross-target, parity, mutation, path, edge and FIFO controls.
   In that isolated prepared tree also run the target's formal unit tests
   before the FIFO source combination using `odin test formal -vet`,
   `check_modes.tool()`, `-out:.raven/formal-unit` and
   `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (target manifest's
   `test:project-verify` unit command). No change to downstream Odin packages.

These six implementation paths and this document are the full change set.

## What the inventory means

At this base, 870 parts comprise 2 bindings, 2 code generators, 255 proofs,
7 definitions, 173 builds, 243 models and 188 replays. Raven reports 237
simulation-only models. Listing ran none of them. Ten vendor gitlinks are
reported separately as not searched. Two non-program imports of quint-odin
are skipped by `formal/replay.odin:120`. Their checks remain
`verify:workflow-http` via `tests/httpgrant/host_check.py` and
`test:usage-route` via `tests/usage_route/replay/check.py` and Odin tests
(`mise.toml:3918,894–900`).

All 97 unresolved entries are correct discovery refusals. No evidence here
establishes a failing proof or authorizes guessing a mapping.

| Count | Target source and reason | Existing explicit route in Noko |
| ---: | --- | --- |
| 37 | `formal/discover.odin:394–399` finds init and step without the default safe invariant | `verify:graphql-events`, `mise.toml:467–469`, selects inv for `odin/eventquery/graphql_events.qnt` |
| 34 | `formal/replay.odin:64–94` cannot select one machine from named candidates (24) or nearby models (10) | `test:catalog`, `mise.toml:773–777`, pairs the catalog model and `odin/catalog/replay` explicitly |
| 16 | `formal/replay.odin:178` cannot assign trace directories to runners | `test:agentquota`, `odin/agentquota/check.py:78` invokes `tests/replay_controls.py:44–55` relative to that package |
| 10 | `formal/discover.odin:493–510` cannot resolve Lean imports from ancestor roots | `test:agentquota`, `odin/agentquota/check.py:30–46` compiles Agentquota, sets LEAN_PATH for Admission and compares oracle rows |

Project mode on POSIX fails for unresolved or empty selections
(`cli/verify.odin:236–241,282,352–362`). Keep that rule. No root config,
generated skips, mass renewal or whole-project execution. With no arguments
and no config, lines 330–334 and 38–49 preserve Quint check, TLC counter
safe, Quint test and Lean run. Leave `mise.toml:49–67` intact, including
the explicit gate_controller and advanced fixed_arrays extraction and
Quint/Lean checks. Discovery cannot replace Odin tests, oracle comparisons,
mutation controls, or independently configured model checking.

## Verification on the sealed commit

Use the inherited internal tool and build roots, offline local sources,
private runner scratch and HOME, with ODIN_CHECK_RELEASE and NOKO_RAVEN_DIR
unset. Run the slice once in the foreground.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  verify:native-raven-bootstrap verify:native-raven-paths \
  verify:native-raven-dependency verify:packages verify:check-modes \
  verify:safety verify:migration-ledger
```

Record commit, clean gitlink and submodule HEAD/status, runner exit and
complete per-task log paths under the emitted `.raven/checks.*` directory.
Require runner and every gate to finish with exit 0. Expected nested refusals
must match their diagnostics. No duplicate full precommit run. Only the
coordinator runs `--all` at integration.
