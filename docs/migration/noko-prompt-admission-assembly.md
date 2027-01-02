# Prompt admission assembly

Design approved by independent Neon review and the gate change below is made.
No check has been run on it by its author. This began as a source review of the
95-path assembly on `8560d038` with the monitored host from `ae110eb`, Miko
`feda833`, route and stress additions. Riela must verify provenance and results.

## Decision

All five items named by the admission refusal have concrete implementations
below. The refusal is replaced with mandatory dependencies.
**The aggregate will still fail.** `verify:prompt-stress` independently ends
in an unconditional diagnostic and `exit 1` after its checks. Preserve both.
Even a complete case summary cannot establish a successful task exit.
Route this blocker to the coordinator before acceptance.

## Contract and source witnesses

One opt-in monitored Claude ticket permits at most one explicit replacement.
Neither a durable observation nor a process restart grants permission to issue.

* **Payload and issue.** In `odin/runhost/prompt_host_darwin.odin`,
  `prompt_measure` measures the original input or the fixed rejection-specific
  handover plus untrimmed replacement. `adapter.claude_frame_bytes` calls
  Miko's `claude.request_bytes` with empty system text, including escaping,
  envelope and final LF. The frame commitment hashes assembled text under
  a separate domain. Exact wire identity therefore depends on the pinned
  encoder and independent stdin comparison. In `prompt_drive_darwin.odin`,
  Dispatch and `prompt_begin` recheck frozen input and size. Issue requires
  the matching key and acknowledged assembly, live owner, grant, policy
  right, valid clock, original deadline and no cancellation or stop. Keep
  session bytes alive through join. Consume the right once.
* **Park and repair.** `verify:prompt-park` covers runstate's inert rejection
  and one successor. Only initial local overflow without launch or a clean,
  joined provider refusal with committed Start can park. Uncertain effects
  cannot authorize repair. A second refusal settles. Explicit CLI repair
  via `prompt_resume` and `prompt_repair_into` requires consent and the
  bound grant including route and effort. For a fresh ID require the current
  parked head, boot and live authority. `prompt_pair.odin` calls
  `runprogress.admit_repair` with parent evidence, changed body, assembly
  and revision, strictly smaller encoded size within the sealed limit,
  allowance, attempt and settlement room. Keep decisions independent of
  host and storage IO.
* **Durability and debit.** `verify:prompt-receipt` exercises paired journal
  and receipt selection, image validation and verified reopen. For scheduler
  use plus previous charges below the limit forbid renewal. At depletion
  require explicit renewal above use and the old limit within the ceiling.
  Select `Prompt_Retry`, original head, ID, intent, same-ticket successor,
  distinct grant and charge references and one debit together. Dispatch
  adds no second debit or scheduler claim. Only the acknowledging live
  owner may continue. Preserve the late cancellation check before selection
  for Reserve, Dispatch and Retry. Unknown commit fences the handle.
  Reopen verifies history and cannot issue a stranded reservation. An
  authenticated identical repeat returns history, changed intent under
  the same ID conflicts and another ID is consumed. None may launch.
* **Processes.** `verify:prompt-turns` drives real local Noko commands against
  the offline fixture in `tests/prompt_turns/check.py`. Require process one
  to park and exit, status and plain resume to preserve the park, then a
  separate explicit repair. Compare captured stdin to `record_bytes` and
  cumulative starts 0→1 locally and 1→2 after refusal. Require no third
  start. `verify:prompt-stress` adds entry markers, fresh reader observations,
  `restart_history`, overlapping callers in both orders, process cuts,
  damage, privacy and native late-cancel and allocation cases.
* **Replay.** `verify:prompt-route` runs `tests/prompt_route/check.py` on
  directed and sampled Quint ITF (seed 12345, 100 samples, 24 steps).
  Require both builds to replay decoded actions through public host create,
  step, repair, close and reopen against real storage. Compare initial and
  subsequent observations separately from inputs. Reject malformed traces,
  missing witnesses and surviving mutants. Keep focused park, receipt and
  turn replays. Lean admission and route theorems cover decisions given
  facts, consumption and non-reissue. Vectors and native checks must
  establish correspondence. Bounded replay with supplied worker observations
  cannot establish live IO behavior or power-loss durability.

## Change boundary

In `mise.toml` retain the admission shell and `noko:raven`, `verify:packages`,
`build:hako-sqlite`. Append exactly once each of `verify:prompt-park`,
`verify:prompt-receipt`, `verify:prompt-turns`, `verify:prompt-route` and
`verify:prompt-stress` as direct dependencies. Update the description and
remove only admission's final incomplete diagnostic and paired exit.
Preserve every preceding executable line in order, including dependency
checks, PromptAdmission Lean proof and counted 8 repair, 3 frame and 3
input tests in both `none` and `speed`. Correct only the stale turns comment.
Keep `test.depends` unchanged with each of the six tasks once. Freeze all
other commands, pins, package boundaries, proof and test controls, executable
files, GraphQL and storage doctor. Limit related prose edits to obsolete
status in the route, stress and retry-admission notes. Preserve historical
results. If any cited implementation is absent or disconnected on inspection,
retain admission's refusal and identify the missing link for repair.

## Limitations

* `verify:prompt-admission` cannot succeed while `verify:prompt-stress` ends in
  `exit 1`, and neither can the `test` aggregate that includes both.
* Presence and wiring of sources were inspected. Nothing was compiled, proved,
  replayed or executed by the author.
* Route replay is bounded and uses supplied worker observations. Process checks
  use an offline fake provider. Neither shows live provider behavior.
* Process cuts do not show durability across power loss.
* Wire identity depends on the pinned Miko encoder and the independent stdin
  comparison.

## Acceptance remains open

The [stress inventory](noko-prompt-stress.md#outstanding-observations)
still requires host sync, staging, acknowledgement and reopen faults,
authority substitutions and worker limits, ambiguous settlement and clock
edges, native renewal and capacity bounds, allocation and cancellation
sweeps, per-record and through-join observations including PATH changes,
and logger, scan and typed-request controls. Do not waive these gaps.

Riela owns the supplied foreground checks with isolated offline fixtures.
Require exact combined inventory, pins and frozen bytes, parsed task and
executable-line equality within the allowed delta, acyclic reachability,
independent route and stress source checks, diff and Odin vet preflight,
Quint typecheck, Lean compilation and vectors, and replay vet. Then require
`mise run --jobs 1 verify:prompt-admission ::: test:agentpolicy ::: verify:run-progress ::: verify:durable-window`.
Record final exits and complete log paths. Missing, skipped, partial or
nonzero evidence leaves acceptance open. Independent Neon reviews the
whole candidate for P0/P1 correctness, maintainability, exposed failures
and hardcoded outcomes. Neither review nor source presence establishes a pass.
