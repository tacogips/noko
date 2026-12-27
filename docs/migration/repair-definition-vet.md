# Definition edits debug compiler stability

Base `3f4e35a31321fd5a882f379bbbca42edde16b1b5`. The only implementation file is `tests/definition_edits/check.py`.

## Failure and attribution

Historical evidence under `/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-final-verdict-shell-67982b21e7db73fa/`:

- `checks.so_vlr4w/verify-definition-edits.log` records build-noko-debug exit 0 in 3.9 seconds and completion through retention.
- `checks.4a9xrrnk/verify-definition-edits.log` records failure after the double-publication control. `run.b746297320e9fd4a/definition-edits._1rl0zpg/31-build-noko-debug.log` contains the full command and exit -11 (SIGSEGV) in the build step. The task log reports 0.2 seconds. There is no stack trace in the compiler log. These observations establish intermittency across runs, with no claim of identical revisions.

At `tests/definition_edits/check.py:893–896`, the check leaves Odin's worker count at its default for the full vetted debug CLI. The signal precedes both consumer compilation and the scenario at 897–900. This is a compiler invocation failure in verification. The check correctly rejects it. There is no evidence against product behavior, a pinned dependency or any expected result.

`scripts/noko_artifact.py:267–287,731–739,775–784,798–804` accepts only a plain vetted speed recipe for sharing. Debug already falls outside that grammar. Without a session or on recipe fallback the wrapper replaces itself with the original command. The thread option is also deliberately unsupported for sharing (`tests/noko_artifact/check.py:214`). Keep this exact behavior.

The staged HTTP builds at `tests/http_models/check.py:168–173` give a precedent for reducing compiler concurrency. Commit `ce4ad259` preserved an existing staged-only limit while expressing the complete vetted argv in one list. The parser evidence in `docs/migration/repair-http-models.md` belongs to that case. A scheduling-sensitive compiler fault is plausible here, but the failing compiler frame and causality are unconfirmed. Runner job limits do not set the compiler worker count.

## Implementation and invariant

Inside `processes()` immediately after line 893 compute `thread_flags = ["-thread-count:1"] if mode == "debug" else []`. Explain the intermittent vetted debug compiler signal in a short comment. Expand `*thread_flags` immediately after `"odin/cmd/noko"` in the wrapped build list at 895. Keep the wrapper prefix, `-vet -vet-packages:main,definitionapi,definitionedit`, selected flags and output exactly as written. Leave the mode table and shared `flags` untouched so neither the consumer nor a future release recipe changes. Leave the durability probe and retention gate alone.

Each selected mode gets exactly one CLI build attempt. Only debug constrains compiler threads. The executable must still come from the requested sources with debug symbols and the same vet coverage. Compiler scheduling is independent of runtime concurrency. Keep `run` at 51–54 and `tests/workflow_process.py:27–36` unchanged. Only completed exit 0 permits the consumer and scenario to proceed. A signal, timeout, missing terminal status or build error fails immediately. No retry, substitute binary, artifact matcher change, product edit or ledger update.

## Current evidence and regression test

Paths below are relative to this checkout. With `ODIN_CHECK_RELEASE` unset, the clean baseline command
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/design-baseline.json verify:definition-edits`
exited 0. Complete runner log `.raven/design-baseline.log`, build and package log `.raven/checks.ryxik9jt/builds.log` (0), task log `.raven/checks.ryxik9jt/verify-definition-edits.log` (0). The debug build exited 0 in 5.7 seconds. The crash did not recur and no unrelated baseline failure appeared.

Use a deterministic command comparison as the regression test. In private scratch, load the original and proposed check with the checkout source path for import resolution, capture `run(label, cmd)` from `processes()` with scenario and interruption calls stubbed only for capture, and normalize the random RUN directory. Require one `build-noko-debug` whose argv equals the baseline with exactly one `-thread-count:1` inserted after the target. Compare all other commands byte for byte. The original fails the single-thread criterion (zero occurrences), the scratch proposal satisfies it (one). The comparison and the following single compiler probe exited 0, complete log `.raven/design-argv.log`:

```sh
mise exec -- odin check odin/cmd/noko -thread-count:1 -vet -vet-packages:main,definitionapi,definitionedit -debug
```

This proves argument isolation and compiler acceptance only. It neither proves the compiler race nor exercises linking or runtime behavior with the proposal.

## Acceptance

On the sealed implementation commit, run once with the inherited internal roots, isolated runner homes, offline fixtures and release variable unset:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:definition-edits verify:check-modes
```

Inspect the real debug command in the task evidence against the criterion above. Require exit 0 and complete logs for both gates and dependencies. Keep every test name, count, proof, mutation control, process scenario, interrupted publication and retention check in `mise.toml:4813–4825` and its scripts. Preserve all mode controls. Report any further compiler signal as a failure and reopen attribution. No duplicate full precommit run. The coordinator owns integration `--all`.
