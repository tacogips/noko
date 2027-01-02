# Odin development

Use the odin-coding skill for package changes, raven-quint for state machines
and raven-lean for verified algorithms. Work from a reviewed invariant or theorem,
implement the smallest change that satisfies it, then follow the stages below.
Keep generated traces and binaries in the directory that `bin/raven home`
prints. Check in a minimized failing trace under tests when it becomes a
regression test.

Use the homebrew-release skill for Odin CLI archives, GitHub Releases for
Homebrew, tap formula updates and installation checks.

Threads, `defer` cleanup, allocations and foreign callbacks follow the memory
safety rules of the odin-coding skill, with details in `.agents/odin-safety/GUIDE.md`.
Run `mise run verify:safety` after changing Odin code.

For Odin package boundaries and dependency checks, use the
[odin-package-design skill](.agents/skills/odin-package-design/SKILL.md).

Use `odin check` alone whenever a build is unnecessary. Use it for type checking and vetting. Build only for required artifacts, execution, linking or compiler output unavailable from check (such as `-export-dependencies` in the pinned toolchain). Keep required runtime tests, proofs, mutation controls and acceptance gates intact. Reuse existing evidence for unchanged inputs during exploration.

Checks compile with `-o:none`. Only `ODIN_CHECK_RELEASE=1` (`mise run test:release`) adds `-o:speed`.
Take modes from `scripts/check_modes.py` or `scripts/check-modes.sh`. `mise run verify:check-modes` enforces this.

Injected faults prove that a check can fail. An ordinary run leaves them out and says so. Run the
task with `ODIN_CHECK_CONTROLS=1` when you changed that check, its model or a line that its
controls replace. Run `mise run test:controls` (or `test:release`, which includes it) before a
release. Never delete a control. Gate them with `scripts/fault_controls.py`. Tests that refuse bad
input always run. `mise run verify:check-modes` enforces this.

## When to verify

Check the idea early and the whole project once. Do not run the complete
`mise run test` after every change.

1. **Design.** For a new or changed state machine, write the Quint model and its
   invariant, simulate it, then model check it. For a verified algorithm, write
   the Lean theorem to be proved. Do this before writing the Odin code: a wrong
   model costs minutes here and a rewrite later.
2. **While coding.** Run `odin check` on the changed package, its own tests, and
   the safety or package check named below when it applies.
3. **When a part is finished.** Run only the models and proofs of that part, for
   example `raven verify specs/NAME.qnt`, and replay its traces against the real
   Odin code. `raven verify` without a file belongs to stage 4.
4. **Final version, before a merge or release.** Run the complete `mise run test`
   once. Repeat it if anything it checks changes afterwards; a change to prose
   alone needs no repeat.

An intermediate review runs the checks of the change, not the complete test. Name
the checks left for stage 4 in the report. If a change reaches shared code, also
run the tests of the packages that import it.

Use models and proofs where they pay off: several states, concurrency, recovery
after a crash, and calculations that must be exact. Plain commands, formatting
and configuration need ordinary tests only.

### Noko verification evidence

Use `python3 -B scripts/migration/formal.py` for individual Lean and Quint
commands. Keep a model, its transitive imports, the options, tool versions and
Raven commit together in the evidence key. Cite the result and log. Reuse a
pass with identical inputs and an intact log. Raven shares eligible passes
between linked worktrees. An individual Lean proof that can read its
surroundings keeps its evidence key local. Recheck missing or failed evidence,
or evidence made stale by a change to covered files. Keep the replay against
the current Odin consumer separate from model checks.

Use `raven quint verify` for invariants and `raven quint refute` for required
violations (Rust first). Check `raven veil install --check` for ready. Do not
clean or reinstall the shared installation. Change `vendor/raven` only in a
slice that names it. Prepare Raven updates in a separate worktree.
Keep the gitlink, exact bootstrap pin, compiler input
list and pin tests in one reviewed change. Only use a revision on Raven's
main branch. Compare old and new verdicts with the same obligations. Report
any difference and retain the original evidence. A missing engine leaves
the gate open. Only after no verdict may a single named model use Java with
a recorded reason and teardown on exit. Keep every existing invariant, bound,
negative control and replay.

Limit each search to 180 seconds unless a longer limit is justified and
recorded. A timeout is no verdict. Never repeat it with the same limits or
count it as passed. Retry a system kill once in isolation. Run independent
checks in parallel with at most two heavy jobs across checkouts, long jobs
last. Reviews read implementation logs first. Do not run a complete test in
review. Defer the full suite to final integration and cite the deferred gates.

## Time budget

A slow check is a defect of the check. On an otherwise idle machine the complete
test takes at most 30 minutes, at most 10 when nothing changed, and one task at
most 5. When a check exceeds this, measure what its time is spent on and remove
work before running more of it in parallel. State the cause in the report.
Noko does not meet this yet. `docs/migration/raven-owner-plan.md` has the order of repair.

- After a failure repeat only the checks that failed or whose inputs changed. A
  script or agent workflow that retries follows the same rule.
- Run new models and proofs through one `raven verify`, never one after another
  in a list of commands, and never again in a second task. The owner plan lists
  the direct calls that remain.
- Compile a package once for each set of compile-time flags and select its tests
  at run time.
- Injected faults prove that a check can fail. Run them when that check changed,
  on request, and before a release. Keep the full suite's required fault
  controls, including `verify:known-faults-runtime` and
  `verify:known-faults-tools`. Before the whole test, look for fault controls
  whose text the change removed.
- Count whole test runs, builds and agents across all checkouts when choosing
  concurrency. A large Odin build can use every core and several gigabytes.
  Include shared builds in the machine-wide limit of two heavy jobs and run
  long jobs last.
- Run one whole test of the repository at a time on a machine. An agent never
  starts one to prove its own change, and it leaves no process behind.
- Derive test names and counts from source. Avoid fixed counts that need
  updating whenever a test is added.
- Run the complete test of a joined branch before the next branch is joined. A
  running test is not clean because its log shows no failure yet.
- Report whole-test failures as they happen. A clean verdict requires a
  successful exit and a complete log. Keep the actual exit status and complete
  log with the evidence. Count `exited with status` lines in the final mise
  summary after the run ends.
- The commit message of a repair has lines `Problem:`, `Cause:`, `Fix:` and
  `Checked:`, with numbers before and after and with what was not checked.
- Read configured tool versions from `mise.toml` in checks. Keep exact pin
  tests and record tool versions in verification evidence.

## Temporary files

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
This creates `$ODIN_BUILD_ROOT/<checkout>-<hash>`, where ODIN_BUILD_ROOT
defaults to `$HOME/.builds/odin`. The hash is the first 12 hexadecimal digits
of SHA-256 of the canonical absolute checkout path. Never hardcode a checkout
name in the build root. For isolated runs use `mktemp -d "$root/run.XXXXXXXX"`.
Point TMPDIR, TMP and TEMP at that private run directory and clean up only
that run on exit. Raven traces and verification binaries go in the directory
that `bin/raven home` prints.

Use `python3 -B scripts/odin_paths.py --logical` to display paths through
the configured root, including `~/.builds` symlinks. The default form returns
the same directory with links resolved for tools that require it. Always
quote the result. Run checks directly in the current background job without
opening a terminal window or creating a `.command` launcher.

## Noko migration retries

For flowplan, agentpolicy and runstate, read
[the implementation order](docs/migration/implementation-order.md).
Continue from the first missing production operation or test in your assigned
role. Create missing files inside the package. Preserve working increments
when a later check fails. An incomplete contract stays open for the next
attempt. Keep the reviewed design, proofs and independent gates intact.

## Workflow roles

Use only Codex and Antigravity for migration work. Never launch Claude Code,
including when retrying or resuming a job. Start a fresh step if its saved
session used a retired backend.

All migration agents use medium effort and exactly one provider argument
vector for their own backend (`codexAdditionalArgs` or `antigravityAdditionalArgs`),
empty unless a reviewed policy says otherwise.
Never carry another provider's flags, speed modes or high/fast overrides.

| Role | Backend | Model |
| --- | --- | --- |
| First design only | codex-agent | gpt-6.3-astra |
| design-review and independent final review (P0/P1 only) | antigravity-agent | gemini-4-neon |
| design-revision and its design proof repairs (editor, never approver) | antigravity-agent | gemini-4-neon |
| implement, test and any other edit | codex-agent | gpt-6.2-sol |

design-revision edits with workspace-write and never approves its own work;
a separate review-only step judges it. Reviewers that write a report use
workspace-write and freshly generated feature gates stay read-only.

Reviewers write their report and verdict only. They never edit work, repair
proofs, waive a gate or authorize their own acceptance, and an unavailable
reviewer leaves the stage open with no silent fallback. Keep the proof and
verification commands in the workflow. `scripts/check-workflow-roles.py`
checks the seven migration bundles, the two completion bundles and every generated job.

## Completion workflows

The bundles `noko-completion-plan` and `noko-completion-slice` finish the
migration and use the roles below. All use medium effort. Disable both Fast
and Ultrafast for every Codex step, including resumed work.

| Completion role | Agent | Model name |
| --- | --- | --- |
| plan and gap judgement, design | codex-agent | gpt-6.3-astra |
| design-review, implementation-review | antigravity-agent | gemini-4-neon |
| implement | codex-agent | gpt-6.2-sol |

Run `mise exec -- python -B scripts/migration/completion.py` from a clean checkout.
Run it again to continue a stopped run. State and logs are under `.raven/completion`.
Reviewers never edit. A gate accepts only the commit that was checked and reviewed.
Run checks with `scripts/migration/run_checks.py`, which limits all checkouts of a
machine to two heavy checks at once, including shared builds.
