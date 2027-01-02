# noko task

Answer, run and hand over runtime tasks of a private run store and work board.

## Commands

```text
noko task list [--output text|json] [--limit N] [--state S] [--intent ID] [--workflow NAME]
noko task show ID
noko task run ID [--dry-run]
noko task answer ID --question Q [--answer-json JSON | --answer-file PATH | --text S | --option S | --use-default]
noko task decide ID --accept|--reject|--rerun|--cancel --expected-version V
noko task reconcile --expired-leases [--dry-run]
noko task bind --store ROOT --topic topic:SLUG TASK --run-id ID --question-id Q --if-revision N EDIT
noko task handover --store ROOT --topic topic:SLUG TASK --reason manual EDIT
noko task seal --store ROOT --topic topic:SLUG TASK --request-id ID EDIT
noko task handovers --store ROOT --topic topic:SLUG TASK [--handover-id ID]
noko task awaiting --store ROOT --topic topic:SLUG [--trait NAME]...
noko task serve --store ROOT --topic topic:SLUG --profile request --task TASK --generation G --allow handover --once
noko task serve --store ROOT --topic topic:SLUG --profile packet --task TASK --once
noko task serve --store ROOT --topic topic:SLUG --profile awaiting --once
noko task head --store ROOT --topic topic:SLUG TASK
noko task takeover ID --handover-id HID --endpoint http://127.0.0.1:PORT/graphql
```

## Examples

```sh
noko task list --output json
noko task reconcile --expired-leases --dry-run
```

## Notes

EDIT is `--profile local --target local --operation noko.task.VERB --write --expected V`. The list,
show, run, answer and decide forms accept `--local-root BASE`. `run` executes work; `decide` is the
owner's judgement, so do not accept your own result. See `noko task takeover --help` and
`noko task serve --attempts --help`. Exit 0 success, 1 failure, 2 usage.

## Local Start and guard limits

`noko task run ID --dry-run` reads the typed stored task. Start rechecks the stored
workflow, guard, dependencies and lease before admitting work. A full rerun needs
`noko task decide ID --rerun --expected-version V` and must pass Start again.

| Stored guard field | When it binds |
| --- | --- |
| `budget.maxAttempts` | Start refuses when prior attempts reach the limit. A successful run can use the last attempt. A retryable terminal failure can spend it. |
| `budget.maxTotalTokens` | Reaching the limit exhausts it. Count costs once per execution within an attempt. Metered local data steps record zero tokens. |
| `budget.maxWallClockMs` | Reaching the limit exhausts it. Elapsed time starts at admission and includes queue time and nested calls. |
| `budget.maxProposals` | Reaching the limit exhausts it. Count recorded workflow-change proposals. |
| `convergence.maxGateVisits` | A gate exceeds the limit when its visits go above it. Each judgment is a visit, including a rejudgment of the same execution. |
| `convergence.maxRepeatedFindingRounds` | Identical consecutive blocking-finding rounds reach the limit at equality. An accepted judgment resets that gate's rounds. |
| `inactivity.stallTimeoutMs`, `monitorIntervalMs`, `heartbeatBackends` | Include `"local"` to monitor local work. The positive interval must be at most the timeout. Committed progress resets the timer, which trips at the timeout. |

Absent or null limits are inactive. An empty budget or convergence object, a field
such as `maxTokens`, or an invalid limit or monitor interval can produce
`unsupported task guard`. `task guard exhausted` means the stored facts establish
a limit was spent. `task guard evidence unavailable` means Start lacks requested
facts, such as a cost or a valid prior history. Both leave the store unchanged.
Generation one can start with zero prior visits. A convergence-guarded rerun
requires valid prior outcomes with visits.

## Gate evidence and receipts

A required gate needs an independently recorded judgment for the task and session.
The latest judgment for each gate must bind to the latest completed execution of
its declared step. A declared acceptance clause also requires the matching saved
acceptance output. Verification uses recorded results. Successful step output
alone grants no approval. The attempt outcome preserves each sound judgment in
recorded order. When only human consent remains, use
`noko task decide ID --accept --expected-version V` with the current task version.

Read both `status` and `taskState` in the JSON receipt. A completed session exits
0, including when report policy leaves the task in `needsDecision` or `failed`.
A live guard stop returns a failed session receipt and exits 1. Hard limits stop
under every action. Monitored inactivity under `fail` stops the task. Under
`warn`, progress can continue and the retained violation blocks acceptance.
Under `askDirector`, live inactivity leaves the task in `needsDecision` for an
operator. A configured director reference supplies no authority to launch a child
workflow or apply an operator decision.

For an expired lease, inspect with `noko task reconcile --expired-leases --dry-run`.
Apply with `noko task reconcile --expired-leases` when custody can be verified.
After an uncertain publication or a lost reply, inspect the task and attempt
before taking further action.
