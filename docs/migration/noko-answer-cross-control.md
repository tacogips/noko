# RC2 cross-channel answer and join recovery

First design only. Keep this stage open until independent read-only design
review explicitly approves it. No checks have run. This covers the operator
part of [RC2](recovery-cases.md). Retain the [wait](noko-run-wait.md) and
[control](noko-graphql-control.md) contracts. Typed plan compilation stays
in its own lane.

## Checked contract

Scope each history to one store, run, pinned definition and policy, wave
and questioned ticket. Let K be the full parked key including attempt.
Let N be the park revision. Q is the lowercase hex encoding of the canonical
K bytes followed by little-endian u64 N. Save all three before sending.
The answer identity is the original K, N and exact Boolean value.

* Under exclusive ownership compare the verified head, live pending key,
  revision, Q, pinned Boolean contract and matching launch consent.
  Control also requires its live authenticated generation, allowed operation
  and exact launch tuple. Neither Q nor a bearer supplies launch consent.
* The durable Answer_True or Answer_False append is the consume point.
  It clears pending and makes that same reservation eligible atomically.
  No new attempt, Reserve, budget charge or launch right comes from answering.
  Pending work cannot dispatch. Both values continue with the committed
  lowercase literal as input.
* Count journal events for this ticket across both channels and all owners.
  Require `0 <= joins <= successful completions <= Dispatch claims <= consumes <= 1`.
  Only acknowledged Dispatch gives one local launch right. Require at most
  one observed worker start and a prior matching claim. A clean valid answer
  with available budget and successful fake must reach one of each, including
  one start. Preserve the original sibling receipt, key, output and slot.
  Publish the wave once in item order. Closure spends the answer permanently.
* Keep cancellation, clock, budget and safety precedence. A lost reply
  proves nothing about commit. Reopen verified history before acting.
  Never infer an unused right from an empty launch log. Refuse invalid
  history or uncertain ownership before effects. No automatic reconciliation
  or renewed permission is introduced.

## Owners and observation

Keep process fixtures, independent journal assertions and external replay
in `tests/answer_cross`. Use the existing CLI and control composition in
`odin/cmd/noko`. Controlsession owns one-shot authority. Runhost owns
grant checks, question matching, answer_one and dispatch. Runstore owns
exclusive append and verified reopen. Runstate owns prepare, wait and
recovery decisions. Flowrun owns ordered results. Only repair a demonstrated
defect at its owner. Keep private helpers private. Preserve wire tags,
reserved gaps, unrelated operations, grants, dependencies and existing gates.

For each case park one real serial two-item run with `workflow run`.
Reuse the fixtures in `odin/runhost/tests/wait_check.py` and
`tests/graphql_control/check.py`. Complete left first and park right.
Both processes must use that same absolute store and run ID throughout.
Bind the actual per-store fake, workdir and home with the full resume grant.
Use `workflow continue` with Q, N and literal answer. Launch a fresh
`workflow serve --control ID --store ROOT --once --allow continue --if-revision N --question-id Q GRANT`
for each mutation. Use its announced ephemeral IPv4 loopback URL, exact Host,
synthetic stdin bearer and authenticated `workflowContinue` with typed variables.
Use the corresponding resume scope and `workflowResume` for empty requests.

Read fresh `workflow status` and JSON `session status` after each settled
step. Compare the decimal revision with the verified journal sequence and
any confirmed mutation result. Decode complete records independently.
Reject missing, partial, unknown or unexpected records. Check the unchanged
prefix and exact expected suffix per path, including version deltas, keys,
attempts, answer tag, receipt outputs and join position. Reconstruct Q from
Park. Compare the full pending view and fake launch log. Require prompts
`left` then exactly `true` or `false`. Check terminal sink size and SHA-256
against independently encoded compact JSON `["left-out","false-out"]` or
its true counterpart. Count claims separately from launches and replies.

## Required regressions

Run the public matrix for both values in debug and `-o:speed`. Use fresh
cases for each order. Never substitute two equivalent stores.

1. Resume empty from both channels in both orders. Require CLI redisplay
   and service confirmation at N with the identical pending view on reread.
   Require byte-stable journal and no additional launch.
2. Try invalid literal and non-Boolean variable, stale supplied revision,
   request versus launch mismatch, wrong key at current revision and a
   foreign grant. Require usage exit 2 for malformed CLI, exit 1 with
   stale_question or denied as appropriate for owner refusal, and the
   documented control error with no confirmation. Check unchanged history,
   receipts, markers and launches. Follow each refusal with valid progress.
3. Reach a real later park in the same run through a subsequent wave.
   Save the earlier Q and N. Try both the old pair and old Q with current
   N through each channel against the replacement. Match service launch
   to supplied operands so owner checks run. Only the new pair may win.
   A fabricated ID or a cut before the first Park cannot cover this case.
4. Win first by CLI then retry by service and reverse the order. Repeat
   identical submissions on both sides and try the opposite value.
   Require one confirmed winner and stale refusals with no further writes.
   Race identical inputs in independent CLI and server processes. Wait for
   listener readiness, synchronize request send and CLI start with a bounded
   barrier and hold the winning fake at a recorded start until the contender
   has entered the race. Release under deadline. Accept either winner.
   Allow only documented busy or stale refusal for the loser. Reject two
   successes, two refusals, transport failures and timeouts. Retry after exit.
5. Pair each public build with its matching RUNHOST_DRIVER fixture.
   Retain after_reserve before Park and after_park coverage. Cut immediately
   before the answer append after validation and immediately after commit
   via after_answer. Add only a driver-only precommit point if needed.
   Require the expected cut exit 42 and zero continuation starts. Before
   commit require unchanged Park and a successful public retry. After commit
   require one exact answer, no pending question and stale resubmission.
   Recover by granted public resume, covering each channel. Only verified
   takeover of unissued work may rotate the attempt under existing recovery
   rules. Check the precise recovery successor, unchanged ticket and original
   answer identity. Reject old worker keys. Never rotate on normal delivery,
   redisplay or duplicate. Keep all fault controls out of public builds.
6. Cut after continuation Dispatch before worker start. Separately lose
   the owner after observed start before trusted receipt. Reopen from each
   channel with valid consent. Require ambiguous safety termination before
   any further side effect, zero new claims, attempts, launches or joins.
   Check zero and one prior continuation starts respectively. Retry again
   against the settled head. Contrast a trusted completed receipt recovered
   through ordinary replay with no redispatch.

## Proof and release gate

Compile and run a Lean proof by induction over guarded history prefixes.
For a fixed park, prove the count inequality, immutable consumed identity
and sibling preservation through opposite-channel replay, loss and takeover.
Include concrete successful traces for both values and rejection of a
second consume. No admits or new axioms. Assume serialized durable append
and faithful keys. Native tests must establish those assumptions and progress.

Model both contenders, owner order, stale inputs, replacement, loss cuts,
receipt state and ordered closure in Quint. Record operation and all inputs
from init onward. Require deterministic witnesses for each branch and
winner plus seeded invariant checks. Replay through public production
runstate decisions from an external Odin consumer using decoded inputs
only. Compare decisions and every projected observable at init and each
step. Check transport and grants separately with the real processes.
Require compiling mutants to diverge at intended witnesses for double
consume, reject-all, fresh attempt, swapped Boolean, lost sibling, reversed
join and ambiguous redispatch. Exercise the process oracle with corresponding
bad histories. Compilation failure or missing witnesses cannot count.

Use pinned mise tools and existing Raven checks. Check public imports with
the package design dependency helper and a private-access negative probe.
Require the CLI to reach controlsession and runhost. Keep GraphQL and
controlsession out of runhost and host imports out of runstate. Run affected
native tests in both modes with bad-memory failure enabled. Copy retained
borrowed trace data, release owned buffers on all exits and test allocation
failure. Bound every wait, drain pipes and reap children even on failure.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` and point TMPDIR, TMP and TEMP there.
Use private synthetic homes, stores and fake-only environments. No live
providers, credentials, external network, user data or UI. Separate build
outputs and traces under unique `.raven` paths from scratch data. Clean only
owned paths. Preserve failing seed and trace. Check in minimized regressions
under tests. Fail closed on absent tools, platform support or incomplete logs.

After approval add `verify:answer-cross` in `mise.toml` and include it in
the test aggregate without replacing wait or control checks. Verification
owns `git diff --check HEAD` and `mise run --jobs 1 verify:answer-cross`.
Record final exit codes and complete log paths. The coordinator runs
`mise run test` on integrated sources. Keep RC2 open through independent
review and report compiler coverage separately.
