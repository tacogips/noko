# Running a configured local task

Use `noko task show ID` and `noko task run ID --dry-run` to inspect the stored task before starting. The preview reads the stored definition. `noko task run ID` checks the current definition, dependencies, placement, lease and guard evidence when it tries to reserve the task.

| Field in the stored guard | When the limit binds |
| --- | --- |
| `budget.maxAttempts` | Start refuses once the number of prior attempts reaches the limit, including failed attempts. A successful run may use the last attempt. At report, attempt exhaustion stops a failed run only for a failure covered by an enabled deterministic retry flag. |
| `budget.maxTotalTokens` | The budget is exhausted at equality. Costs are counted once per execution within an attempt. Verified local in-process work records measured zero tokens when metering is requested. |
| `budget.maxWallClockMs` | The budget is exhausted at equality. Time starts at admission and includes queueing, nested calls and retry time. |
| `budget.maxProposals` | The budget is exhausted at equality. Only recorded workflow-change proposals count. |
| `convergence.maxGateVisits` | A gate exceeds the limit after more visits than allowed. Rejudging the same execution counts as another visit. |
| `convergence.maxRepeatedFindingRounds` | Identical consecutive blocking-finding identities reach the limit at equality. An accepted judgment resets that gate's rounds. |
| `inactivity.stallTimeoutMs`, `monitorIntervalMs`, `heartbeatBackends` | To watch the local executor, include `"local"` in the backend list. The interval must be positive and at most the stall timeout. Stall time reaches its limit at equality and resets on committed progress. |

Absent or null limits are inactive. A zero budget is a real limit. An empty active budget or convergence object, an unknown limit such as `maxTokens`, and an invalid number yield `unsupported task guard`. Start reports `task guard exhausted` for a proven violation and `task guard evidence unavailable` when it lacks the requested facts. Either refusal leaves the task available for inspection without starting a new attempt. A first Start can have zero prior gate visits. A rerun with convergence requires valid outcomes with recorded visits.

Required gate decisions come from independent judgments recorded for the task and session. The last judgment for each gate must match the latest completed execution of its step. A declared acceptance criterion also needs the saved acceptance result from that execution. A passing-looking step output or a verification command in the declaration cannot issue a judgment. The terminal outcome preserves the order of sound judgments, including successive judgments of the same execution.

Read both `status` and `taskState` in the JSON receipt. A completed session exits 0 and can leave the task in `needsDecision`. A live guard interruption settles a failed session and exits 1. Hard limits stop under every action. Monitored inactivity under `fail` stops the task. Under `warn` it allows bounded progress and records a violation that blocks clearance. Under `askDirector` a live inactivity interruption leaves `needsDecision` for an operator. A configured director workflow supplies no launch grant.

Use `noko task decide ID --accept --expected-version V` to supply human consent when the recorded conditions are clear. Use `--rerun` with the current version to authorize a full rerun. Start still checks the prior attempt and budget. If ownership expires during a run, inspect with `noko task reconcile --expired-leases --dry-run` before applying the existing expired-lease reconciliation rules. After an uncertain result, inspect the task and attempt before taking another action.

The Local Work host checks guard measurements against the current lease and
committed progress in the store. It checks a pending execution result in the
same transaction that would save it. A late guarded result leaves the committed
prefix and its witness intact. Lease renewal does not reset inactivity.
When a configured guard needs clock evidence, an unavailable measurement
prevents completion clearance even if the workflow returns a completed session.

The offline CLI acceptance can hold a completed second step before its result
is saved. Run the existing policy cases with the durability-probe CLI to check
hard wall exhaustion under `warn` and monitored inactivity under `fail` and
`askDirector`.

```sh
python3 -B odin/taskcommand/tests/enforcement_cli.py "$CLI" "$FRESH_EVIDENCE_DIR" --probe "$CLI_PROBE"
```
