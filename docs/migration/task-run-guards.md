# Guarded local task runs

Use `noko task run ID --dry-run` to inspect the typed task, or `noko task run ID` to request an attempt. Topics → Local Work → Start requests the same admission checks. The writer checks the current task, plan and history before reserving an attempt. A refused Start reports `unsupported task guard`, `task guard exhausted` or `task guard evidence unavailable` when the guard prevents admission.

A task can set `guard.budget.maxAttempts`, `maxTotalTokens`, `maxWallClockMs` and `maxProposals`. Admission and live budget checks treat equality as exhaustion. A successful run can use the last allowed attempt. Wall time includes time queued for execution and time spent in called workflows. The in-process steps provide measured zero token usage for token-metered tasks.

Set `guard.inactivity` with `stallTimeoutMs`, `monitorIntervalMs` and `heartbeatBackends`. Include `local` to monitor these workflows. The stall threshold includes equality. A saved step result advances progress across the root run and its callees. A lease renewal keeps custody current while the executor waits. For convergence, `guard.convergence.maxGateVisits` allows the configured number of recorded visits and `maxRepeatedFindingRounds` is exhausted at equality.

| Live observation | Session receipt | Task state |
| --- | --- | --- |
| Hard budget reaches its limit | `failed` with `budgetExceeded` in the saved outcome | `failed` |
| Inactivity with `onViolation: "fail"` | `failed` with `stalled` in the saved outcome | `failed` |
| Inactivity with `onViolation: "askDirector"` | `failed` with `stalled` in the saved outcome | `needsDecision` |
| Inactivity with `onViolation: "warn"` | Execution continues with the warning saved | Clearance is withheld while the violation remains |

A confirmed live interruption saves the committed prefix, settles the attempt and releases custody. The CLI writes the ordinary JSON receipt and exits 1. If a guard is reached during report for a completed session, the receipt can show `status: "completed"` and a task state that still needs attention. The CLI exits 0 for that completed session.

Required gate judgments come from independently recorded, execution-bound evidence. A Compose result can provide a declared criterion value. The recorded judgment and verification still determine whether the gate is clear. Unknown history or measurements can leave the task in `needsDecision`. `noko task decide ID --accept --expected-version V` requires the current version and clear evidence. `askDirector` leaves unresolved work for a decision, and a full rerun requires an authorized human decision and fresh admission.

If a run loses its lease before settlement, inspect the task and use `noko task reconcile --expired-leases --dry-run` to preview eligible recovery. Use `noko task reconcile --expired-leases` to apply it. A pending cancellation is handled before guard publication.
