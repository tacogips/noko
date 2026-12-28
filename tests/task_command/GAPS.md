# Known gaps of the local task commands

The approved design is `docs/migration/noko-task-command-parity.md`. These
parts are not implemented or behave more narrowly than the historical command.

## Real run

`noko task run ID` executes registered workflows made of version `"1"` plugin
nodes for `noko/json-compose`, `noko/handover-request`, `noko/array-select`,
`noko/array-batch` and `noko/json-transform`, with local steps, cross-workflow
calls and bounded loops. Everything
else is refused with `task is not runnable`.

* Agent, command and add-on nodes and other plugins are refused. So are
  transition conditions, labels other than `always` or `true`, fanout, dynamic
  workflows, more than one forward transition from a step and members of a
  definition this runner does not read.
* A cycle needs `maxIterations`, `until` or an entry in `loops`. A cycle bounded
  only by `maxLoopIterations` is refused.
* The `until` member and the `loops` entry shape are local to this runner. The
  historical binary expresses convergence with loop metadata that is not read.
* Compose resolves a whole `{{name}}` string against session variables. Dotted
  paths and partial substitution are not evaluated by compose. Select, batch
  and transform use the built-in data-step template and pointer rules.
* A task with a budget, convergence or inactivity guard or a non-local
  placement is refused. `guard.handover` is projected but not acted on.
* A completed attempt of a task with a gate, verification, acceptance rule,
  human acceptance or finding settles as `needsDecision`. Gates are not
  evaluated and `gateResults` is empty.
* A failed or interrupted attempt leaves the task `needsDecision`, or `failed`
  when `director.humanEscalation.escalateOnGuardViolation` is false.
* The lease is renewed before every step. `heartbeatMs` is validated and no
  separate timer runs.
* An owner that lost its lease leaves the attempt for
  `task reconcile --expired-leases`. A dead owner with a pending cancellation
  stays open because reconciliation refuses it.
* Normal root completion or failure commits with settlement. If that
  transaction rolls back, the last verified running checkpoint can be
  fenced after lease expiry. Existing databases can still contain a
  `completed` or `failed` root attached to a `running` task from an older
  split commit. Those rows require separate adjudication.

## Refused inputs

* Answer schemas refuse the regular expression keywords `pattern` and
  `patternProperties`, because no bounded offline matcher is ported. They also
  refuse any other keyword outside the ported subset, number literals beyond
  4096 characters or exponent magnitude, and schemas past the work bound.
* The continuation graph is read from the admitted steps, nodes and
  transitions. The historical materializer's other workflow validation is not
  repeated.

## Not covered by tests

* Command tests use synthetic schemas, workflows and packets. The historical
  fixture is hand written in the serialized shape of the Rust records. No
  database or packet written by the historical binary was read.
* `run --dry-run` rebuilds the typed record, so a historical member missing from
  `odin/taskcommand/record.odin` would be dropped. The older
  `task_projection` in `run_workflow.odin` is now used only by its unit test.
* Lease expiry during a long wait for a busy store has no process case.
* The Lean proofs cover accept, reject, rerun, cancel and answer guards and
  counters, and run start, settlement, cancellation, abort and recovery. They do
  not cover schema matching, completion or guard evaluation or packet
  verification, which are covered by tests only.

## Unfinished integration

* Fenced-owner recovery for `decide --reject` and `--rerun` is done by
  `decide_recovering`, which only the CLI calls. `decide_task` does not recover,
  so `run_store_closes_cancellation_and_recovers_fenced_owners`, which calls it
  on a fenced attempt, is expected to fail until the recovery moves into
  `decide_darwin.odin`. The decision writes are repeated in
  `tasks_darwin.odin` until then.
* `run` settlement uses its own narrower completion rule in
  `tasks_darwin.odin`, not the evidence evaluation of `decide --accept`.
