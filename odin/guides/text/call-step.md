# noko call-step

Run one step of a registered workflow and record the result in a durable run store. The workflow
revision is pinned by `--expected`, so a changed definition is refused.

## Commands

```text
noko call-step WORKFLOW STEP_ID --expected AUTHORITY/ID/N --store ROOT --run-id ID --timeout-ms N --max-steps N [OPTIONS]
```

## Examples

```sh
noko call-step "$WORKFLOW" "$STEP" --expected "$HEAD" --store "$ROOT" --run-id 1 --timeout-ms 60000 --max-steps 1
```

## Notes

Options are `--variables JSON|@FILE`, `--message-json JSON|@FILE` or `--message-file FILE`,
`--allow-dependency ID` and the launch grant `--authorize-launch --claude PATH --workdir DIR
--home DIR`. An agent step starts only with that grant and then acts with the access its step
declares. See `noko call-step --help`, `noko help run` and `noko help workflow`.
Exit 0 success, 1 failure, 2 usage.
