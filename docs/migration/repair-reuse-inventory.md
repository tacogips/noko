# Count routed builds separately from simulated dispatch

## Baseline and verdict

The clean slice HEAD is `82e4017d45025a4bc17c198ad8b7617e1f681f37`. The matching clean integration report at
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/project/.raven/completion/round-2/integration.7lk53bl3/report.json`
records **exit 1** for `verify:noko-build-reuse`. The complete task log is
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/project/.raven/checks.gr85k4t5/verify-noko-build-reuse.log`.
It reaches `ok   expired_decisions`, then fails with
`routed scripts differ: {'test_completion/check.py'}`. The integration report itself is unfinished.
This is reused failure evidence on identical inputs. No new gate run or integration pass is claimed.

The defect is in the check. At `tests/noko_artifact/check.py:1831–1836`,
either marker anywhere in a file makes the entire script a consumer.
The current search finds 70 matching lines in 70 scripts. The extra line is
`tests/test_completion/check.py:541`, inside the raw Python source assigned to
`SHELL_DOUBLE` at line 490. The double compares incoming argv against an exact
script path and six-token prefix. Line 542 executes the private fake Odin with
the remaining argv. Lines 570–576 validate the output and symlink the double.
Lines 654–672 and 684–697 set up this isolated tree and PATH. The comparison
never starts the artifact helper or consumes a delivered binary.

The actual wrapped invocation remains counted in its mise task, for example
`mise.toml:2275` in `verify:google-auth`. Real script consumers include
`tests/topic_policy/check.py:132` (argv with a helper path),
`tests/graphql_manager/check.py:103` (command factory), and
`tests/workflow_manifest/gate.sh:33` (shell). The reviewed contract in
`docs/migration/noko-speed-build-ownership.md:10–12` pins 69 scripts and 80
wrapped mise lines. Neither list needs changing.

## Invariant and edits

For every candidate, account for every occurrence of both existing markers.
Exactly one occurrence across the tree belongs to the independently checked
mock dispatch. Every remaining occurrence makes its file routed. The sorted
list of routed paths must equal the original sorted `ROLLOUT_SCRIPTS`.
The mock obligation and path equality must both hold. A missing mock must
fail even when the resulting routed list is correct.

1. In `tests/noko_artifact/check.py`, extract the script inventory from
   `wired_sites` into a pure check over relative paths and source texts.
   Preserve the discovery patterns, existing self-exclusion, pilot assertion,
   exact list comparison and difference diagnostic. Read each candidate once.
   Keep both literal markers, including matches in strings and embedded code.
2. Validate the simulation separately in `test_completion/check.py` relative
   to the tests root. Require one top-level assignment of a literal string to
   `SHELL_DOUBLE` using Python's standard `ast`, without importing the test.
   Require its raw source to contain exactly once the complete adjacent lines
   541–542, pinned verbatim including the script comparison, prefix equality,
   and fake exec target and slice. Confirm the embedded Python parses and
   those lines form an actual `if` with that single exec statement as its
   body. Reject absent, ambiguous, malformed or changed dispatch with a
   specific diagnostic. Do not derive the expected guard from the file under test.
3. Credit only that verified path literal. For example, count raw
   `noko_artifact.py` occurrences in the entire outer file and subtract one
   only after validating the unique raw guard there and in the literal.
   Count every `noko_artifact.command(` occurrence unchanged. All other
   candidates retain the original search. Thus an additional hit before,
   after or inside the double still routes the fixture. No file, multiline
   string or generic comparison is exempt. The fixture path identifies where
   to enforce the positive mock obligation. Keep the dispatch itself unchanged.
4. In `tests/test_completion/check.py`, add a paired offline shell test to
   `ShellTaskBodies`. Extract the unique wrapper line from the real
   `verify:google-auth` run body, set `d` to the private `RAVEN_RUN_DIR`,
   use the first checked mode from the existing mode configuration and
   create its output directory. Run just this snippet via `run_shell_case`
   with empty selections and no forced acceptance. Require exit zero, the
   expected check then fake build of `odin/cmd/noko` at the intended output,
   and no unexpected event. In a fresh case change only the separator
   `build -- odin build` to `build --bad odin build` once. Require a changed
   input, nonzero exit, the double's `unexpected` event with the malformed
   argv and its offline diagnostic, and no build. A setup error cannot count
   as rejection. Deriving the command from mise exercises the actual recipe
   without adding another helper literal to the fixture.

Only these two test files and this design are in scope. Preserve all mise
inventory controls at lines 1753–1828, shell verdict cases, proofs, mutation
checks, release selection and final copy failure test. No production,
dependency, ledger or mode changes.

## Regression evidence required

Run the same script inventory function on the actual tree and on independent
in-memory mutations in `wired_sites`. Require each edit to hit its intended
anchor and check the precise extra or missing path or mock diagnostic.

- The unchanged tree fails before this repair and must pass afterward.
- Add a real helper argv call to a new matching `check.py` and a wrapped
  shell line to a new `gate.sh`. Each must fail as an extra path.
- Independently insert a real helper invocation and a command factory call
  into the outer fixture, then insert a helper invocation inside the embedded
  Python away from the guard. Each must add `test_completion/check.py`
  while the guard remains valid. Use representative existing source forms.
- Unwrap a single real site such as the workflow manifest shell line while
  retaining its file. Require that exact missing path. Combine the removal
  with a new route and require both differences even with an unchanged count.
- Delete, duplicate or alter the guard or fake target independently. Each
  must fail the mock obligation. Keep the paired shell refusal test separate
  so the static inventory alone cannot certify runtime dispatch.

## Verification

Leave `ODIN_CHECK_RELEASE` unset. Use the inherited internal roots and the
runner's private scratch and HOME. A focused implementation probe, if needed,
is `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:noko-build-reuse`.
On the sealed commit the verify step runs the full slice once in one batch.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  verify:noko-build-reuse verify:check-modes verify:storage-soko verify:specialist-serve
```

The last two tasks invoke the completion tests at `mise.toml:3362,5680`.
Record the runner exit and each task's final status and complete log path.
Require all four to finish successfully. Preserve the existing release-only
real consumer branch at `tests/noko_artifact/check.py:1905–1910` without
enabling it here. The coordinator owns the final integration run with `--all`.
