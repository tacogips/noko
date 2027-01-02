# noko workflow-call

Call one registered workflow from another and record the run.

## Commands

```text
noko workflow-call CALLER TARGET --caller-expected AUTHORITY/ID/N --target-expected AUTHORITY/ID/N --store ROOT --run-id ID --timeout-ms N --max-steps N [OPTIONS]
```

## Examples

```sh
noko workflow-call "$CALLER" "$TARGET" --caller-expected "$CALLER_HEAD" --target-expected "$TARGET_HEAD" --store "$ROOT" --run-id 1 --timeout-ms 60000 --max-steps 8
```

## Notes

Options are `--variables JSON|@FILE`, `--message-json JSON|@FILE` or `--message-file FILE`,
`--allow-dependency ID` and the grant `--authorize-launch --claude PATH --workdir DIR --home DIR`.
Both revisions are pinned, so a changed definition is refused. See `noko workflow-call --help`.
Use `--mock-scenario FILE` for a strict script in a project-relative JSON file.
Supply the launch grant and a response queue for every target agent, including
agents on branches the run may skip.

Exit 0 success, 1 failure, 2 usage. See `noko help run`.
