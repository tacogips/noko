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
