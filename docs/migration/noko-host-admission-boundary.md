# Runhost admission boundary

First design for Neon review. At `000df586`, the reported failure was
`deps-runhost-direct`. The [window admission](noko-window-durable.md) and
[typed question](noko-plan-questions.md) contracts remain unchanged.

## Contract

Across every Odin file under `odin/runhost`, the sole direct import of
planhost is `import ph "../planhost"` in `admit.odin`. No direct cmd or
flowapi imports are allowed. Keep `check.py` byte-identical to HEAD.

In `admit.odin`, add one package-private (`@(private)`) helper taking
borrowed `source: []u8`, `agent_cap: bool` and `a: mem.Allocator`. Return
`ph.open_checked(source, nil, ph.local_caps(agent_cap), a)` directly as
`(fpl.Plan, fpl.Diagnostic)`. Preserve both ordinary `ph.local_caps(agent)`
sites at `ph.open` and `local.open_owner`. Expose no new API, copy no
capability constants and keep capability selection inside admission.

In `window_admit.odin`, remove the ph import and replace only the open
expression in `window_pin_open`. An open failure still returns an empty
pin and `window_plan_code(d.code)`. Success transfers the plan to the pin.
Keep shape, owner and projection checks in order with their existing
error codes, including allocation failure. Each later failure releases
the pin once. On success the caller releases it, owner before plan.

Move the external consumer from `odin/runhost/question_replay` to
`odin/verification/question_replay`. Change its runhost import from
`..` to `../../runhost`. Keep the oracle, production `ph.open`, nil
bindings and both `ph.local_caps(true)` calls intact. Update every path
reference, including the dependency entry in `mise.toml` and the shared
build path in `odin/runhost/plan_question_gate.py`. Resolve it under the
supplied tree for pristine, mutated and restored builds. The
`odin/runstate/wait_check.py` mirror includes all of `odin` and excludes
`tests`. Keep other probes and reviewed evidence in place.

## Acceptance after approval

1. Verification runs `git diff --check HEAD`, the supplied byte comparison
   and recursive import and mutation-site assertions, then
   `mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet`
   and `mise run --jobs 1 test:window-quick ::: verify:plan-questions ::: test:runhost`.
   Require the direct audit to pass. Replay must still require runhost,
   flowplan/local and vendor/raven/quint-odin and forbid cmd and flowapi.
2. Keep all proofs, assertions, witnesses, debug and speed suites and real
   CLI checks. Preserve [PlanQuestions.lean](../../odin/runhost/proofs/PlanQuestions.lean),
   its negative control and restoration, and [plan_questions.qnt](../../odin/runhost/plan_questions.qnt).
   Every trace must replay with zero leaks and bad frees. Each of the six
   production mutants must compile, diverge on its existing witness at
   the exact expected action and pass full replay after restoration.
3. Use pinned tools, local synthetic inputs, isolated temporary directories
   and generated material under `.raven`. Record final exit status and
   complete log path for each foreground check. Missing evidence leaves
   acceptance open. The coordinator owns the full `mise run test`.
4. Independent Neon review checks the diff and evidence against every
   constraint, including stale references, audit strength, ownership,
   hardcoding and readability. Limit test edits to necessary path updates.
   Exclude model, grant, vendor, dependency, role, CLI and unrelated changes.
   Report P0/P1 findings and verdict only.
