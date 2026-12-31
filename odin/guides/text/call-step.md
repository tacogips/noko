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
Use `--prompt-variant NAME` to pick an authored prompt on the selected agent step.
Use `--mock-scenario FILE` for a strict script in a project-relative JSON file. The
script needs a response queue for that agent node. Both options require the same
launch grant as an ordinary agent step.

Use `--save-conversation` to save a successful agent conversation in the private
receipt store. To continue it, use `--resume-step-exec` with the reported
`executionId`, `--continue-session` with `sessionId`, or both to name the same
source. Use the same store, catalog pin, step and launch profile with a fresh run
ID. The execution ID has the form `call-<run>-<ordinal>-<serial>`. A continuation
also saves its successful execution. Scenario mode and continuation are exclusive.

Exit 0 success, 1 failure, 2 usage.
