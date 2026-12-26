# Restore the denied question permission control

## Reproduction

Clean commit `0e1bb7ab678973dfb08faaa6069db1379ceba574`. The foreground command
`mise exec -- python -B scripts/migration/run_checks.py verify:plan-questions --report .raven/completion/design-gate.json`
exited 1. The report has `finished=true`. Shared builds including
`verify:packages` exited 0 as a group. The only failed gate stage was
`mutant-skip-permission` (exit 1, “edit anchor count differs in runhost/admit.odin”).
The permission mutant never built or ran. Complete logs and witness follow.

- Shared builds — `/Users/taco/.builds/raven/r1-noko-p3-plan-questions-2550aeb831c913da/checks.rxwhgp5f/builds.log`
- Gate — `/Users/taco/.builds/raven/r1-noko-p3-plan-questions-2550aeb831c913da/checks.rxwhgp5f/verify-plan-questions.log`
- Stage exits and logs — `/Users/taco/.builds/raven/r1-noko-p3-plan-questions-2550aeb831c913da/run.8dfa84410747d5c4/wait-check-u8r5d7vu/summary.log`
- Seed 12345 — `/Users/taco/.builds/raven/r1-noko-p3-plan-questions-2550aeb831c913da/run.8dfa84410747d5c4/wait-check-u8r5d7vu/directed/denied_run.itf.json`

Two earlier runner invocations at the same commit exited 1 before the check.
Changing HOME changed the default Raven root (`cli/build_paths.py`), then
the copied vendor links still named the parent checkout's outputs
(`scripts/migration/completion.py:89-94` resets only top-level links).
Their complete build logs are
`/Users/taco/.builds/raven/r1-noko-p3-plan-questions-2550aeb831c913da/checks.ljo2p5lq/builds.log`
and `/Users/taco/.builds/raven/r1-noko-p3-plan-questions-2550aeb831c913da/checks.6450q16c/builds.log`.
These are setup failures. Preserve the checkout's resolved Raven build root
across the HOME change. For this copy I temporarily moved the ignored
`.raven` and `_apalache-out` links in `vendor/hako` and `vendor/odin-http-client`
aside so the resolver could create checkout-specific links, then restored
the originals on exit. No resolver or workflow edit belongs in this slice.

## Contract and diagnosis

The check is wrong. The permission requirement in
`docs/migration/noko-plan-questions.md:38,53,60-62` still holds.
`accepted_typed_question` in `odin/runhost/proofs/PlanQuestions.lean:104-107`
requires `permitted = true` for strict typed acceptance. This theorem covers
the decision model. The diagnostic and unchanged state follow from
`odin/runhost/plan_questions.qnt:27-58,91-105,139` and are tested against Odin.

The retained trace starts empty. At step 1, typed create with agent false
has `acc=false`, reason `denied`, no created or open run, no version and zero
writes, launches and consumes. Step 2 reopens a missing run with reason
`missing` and unchanged counters. Pristine replay exited 0 on all 209 traces
with zero leaks and bad frees. It compares these fields after each action
(`odin/verification/question_replay/main.odin:290-308,319-326`).

1. The typed fixture contains an agent step. Replay passes the decoded bit
   and `.Invalid` to `response_decision` (`main.odin:18-24,70-73,179-193`).
   `odin/runhost/question_decision.odin:25-29` delegates to
   `binding_plan.odin:18-33`, which selects strict `admit_source` for this form.
2. `odin/runhost/admit.odin:95-102` builds one run profile for both open and
   finish. `odin/planhost/planhost.odin:13-28,67-76` preserves the bit and
   calls `fp.admit`. The agent step triggers `.Denied` at
   `odin/flowplan/plan.odin:240-243`. The handle is released and
   `admit.odin:76` maps the code to `denied`. Replay returns before publication
   and detects missing state on reopen (`main.odin:184-188,199,205-207`).
3. `odin/runhost/plan_question_gate.py:42-43` expects three identical
   `ph.local_caps(agent)` expressions. Only line 110 of `admit.odin` has one.
   It belongs to snapshot admission (`execute.odin:553-577`). That path uses
   separate profiles for input validation and owner creation
   (`odin/planhost/inputs.odin:93-96,108-112`, `admit.odin:133-156`,
   `odin/flowplan/local/bridge.odin:18` rechecks admission). Changing only
   the count to one would leave the witnessed run profile untouched.

## Implementation

Change only the edit list for `skip-permission` in
`odin/runhost/plan_question_gate.py:42-43`. Keep one mutant, witness
`denied_run`, action `create`. Apply these literal edits in the same scratch
`runhost/admit.odin`, each with its own expected count of exactly one.

| Line | Match | Replacement |
| --- | --- | --- |
| 97 | `ph.run_caps(agent, command, command || workflow)` | `ph.run_caps(true, command, command || workflow)` |
| 110 | `ph.local_caps(agent)` | `ph.local_caps(true)` |
| 114 | `ph.runtime_caps(agent, in_)` | `ph.runtime_caps(true, in_)` |

This preserves command, workflow and dependency inputs. Leave the call-tree
wrapper at line 59 and checked window at line 89 alone. Only line 97 is
exercised by this witness. The other two edits keep both snapshot checks
consistent and count-guarded. This trace supplies no independent behavioral
coverage of snapshots. Leave product, model, proof, replay and fixtures intact.

## Regression and acceptance

Keep `stage_mutants` at lines 126-154 fail-closed. A missing or duplicate
anchor, failed build, successful mutant replay, or failure without the
specified state mismatch must fail the gate. Require exit 0 from
`mutant-build-skip-permission` with vet and `-o:none`. Replay just the
directed denied trace and require nonzero exit with
`action create kind STATE_MISMATCH`. Inspect the step 1 diff for acceptance
instead of denial and publication of the run with one write. Forcing the
shared run profile true lets both admission checks pass for the same valid
fixture used by `answered_run`. A later reopen failure cannot satisfy this test.

Require pristine and every fresh restored replay to pass all nine directed
and 200 simulated traces with the existing memory oracle. Preserve coverage,
import probes, CLI and unit checks, Lean proof, rejected Lean mutant and
restored proof, Quint checks and the other five mutant observations
(legacy at reopen, required at create, revision and instance at reopen,
stale branch at answer). No expected product result changes.

After implementation run the following in the foreground on the candidate
commit. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use a private `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP,
a private HOME within it, installed offline tools and fixtures, the original
machine slot directory and checkout build roots. Keep release mode unset
and use repository check modes. No live providers, credentials or visible UI.
Restore temporary links and clean only that private run on exit.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:plan-questions verify:durable-plan test:runhost verify:safety verify:packages verify:check-modes --report .raven/completion/plan-questions-after.json
```

Require a finished report, runner exit 0 and all tasks passing. Record the
checked commit, terminal status and complete log path for each task including
the shared build log for packages. Retain the permission build and mismatch
evidence. The repaired mutant and full candidate checks await implementation.
