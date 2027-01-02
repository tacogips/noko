# Local task guard and report storage

The local task writer checks policy against the task revision pinned at Start.
Use `noko task show ID` or `noko task run ID --dry-run` to inspect the stored
policy. A Start that refuses for policy leaves the task, attempt count and lease
unchanged. Use `noko task run ID` with the ordinary local workflow entry point.
Topics → Local Work reads the same admission facts before enabling Start.

| Policy | Fields | Boundary |
| --- | --- | --- |
| `guard.budget` | `maxAttempts`, `maxTotalTokens`, `maxWallClockMs`, `maxProposals` | Exhausted at equality. The last admitted attempt can still complete successfully. |
| `guard.convergence` | `maxGateVisits`, `maxRepeatedFindingRounds` | Visits exceed the cap. Repeated blocking rounds reach the cap. A first Start has zero earlier visits. A rerun needs sound predecessor outcomes. |
| `guard.inactivity` | `stallTimeoutMs`, `monitorIntervalMs`, `heartbeatBackends` | The local backend is monitored when the list includes `local`. Only committed execution progress resets the idle interval. |

An absent or null optional section is inactive. An empty budget or convergence
object and unknown limit names, including `maxTokens`, are unsupported. Start
distinguishes `unsupported task guard`, `task guard exhausted` and
`task guard evidence unavailable`. A local token-metered execution records zero
provider tokens. Wall time starts at admission and includes the queue, retries
and nested local work.

A completed session may have task state `needsDecision` or `failed` and still
exit 0. A live guard interruption settles a failed session and exits 1. Hard
limits record a `budgetExceeded` failure and a system stop. Monitored inactivity
with `fail` records `stalled` and a system stop. With `askDirector`, inactivity
leaves `needsDecision` for the operator. A `warn` checkpoint is kept with its
progress ordinal and can prevent clearance after further progress. Unavailable
required facts keep completion unresolved unless a proven stop takes priority.
The receipt reports both the session status and the task state.

Required gates consume the independent gate judgments saved for the run.
Reports preserve the judgments in SQLite insertion order, including multiple
gates on one execution and rejudgments of the same gate. The latest judgment
must match the latest completed execution for its step. Verification,
acceptance clauses and open blocking findings can also affect clearance.
Compose output alone supplies no judgment. A human acceptance can provide
required consent when the other facts clear.

Use `noko task decide ID --rerun --expected-version VERSION` for a human full
rerun of the matching reconciled attempt. The next Start checks the current
policy again. An `askDirector` disposition grants neither dispatch nor a rerun.
For interrupted or uncertain publication, reopen the store and inspect the
task and attempt before acting. Existing expired-lease reconciliation covers
the cases with proven stop or owner loss. A live guard stop releases the
matching lease through ordinary settlement.

## Host interface

- `run_admit_registered` returns `Run_Owner.policy`, `prior_usage` and `created`
  on confirmed admission. These are values. The task contract is pinned
  separately by the registration.
- After `run_deliver`, call `run_guard_checkpoint` for guarded jobs with the
  committed execution ordinal and the job's monotonic wall and idle estimates.
  Start with ordinal zero. Advance once per confirmed nonempty execution
  payload across the root and children. Use the optional `record` argument for
  a checkpoint and an ordinary progress write in one transaction.
- When a checkpoint returns `interrupt=true`, unwind the executor, join its
  activity and call `run_mark_stopped`. Pass the observation to `run_settle` as
  `guard = &observation`, with an optional matching `unwind_sample` for the
  elapsed time during that unwind. The writer checks the stored observation,
  progress, attempt, lease and cancellation. An interrupt recorded before the
  first entry uses a running root with zero executions.
- Use `final_record` for the staged root result. Guard publication,
  final-result publication and the existing suspension operation are distinct
  calls. On uncertain writer cleanup, inspect the store before proceeding.
  The workhost owns measurement cadence, physical unwind and exit rendering.
