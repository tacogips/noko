# noko run

Run a registered workflow, a synced package workflow by ID, or a workflow file. A file operand
has a `/` or ends in `.json`.

## Commands

```text
noko run WORKFLOW_ID [--variables JSON|@FILE] [--var KEY=VALUE]... [--allow-dependency ID]... [--max-steps N] [--timeout-ms N] [GRANT]
noko run FILE [--max-steps N] [--timeout-ms N] [GRANT]
noko run FILE --store ROOT --run-id ID [--max-steps N] [--timeout-ms N] [GRANT]
noko run [WORKFLOW_ID] --store ROOT --run-id ID --catalog-snapshot AUTHORITY/ID/SEQ [OPTIONS] [GRANT]
```

## Examples

```sh
noko run "$FILE" --store "$ROOT" --run-id 1
noko run "$WORKFLOW" --var name=value --max-steps 8
```

## Notes

Named runs see user installations and the current project's installation. If an ID is visible
from more than one source, the run is refused. Use `noko workflow list --scope user` or
`noko workflow list --scope project` to inspect each installation scope. A package workflow must
be active and its installation must match the last successful sync.

GRANT is `--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]`. Without it no
agent starts. With it each agent step acts with the access declared in the workflow, which is full
access by default. A run with a store is durable: follow it with `noko help session` and
`noko help workflow`. See `noko run --help`. Exit 0 success, 1 failure, 2 usage.
