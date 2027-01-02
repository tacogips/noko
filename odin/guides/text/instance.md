# noko instance

Author named workflow instances in one private store and run selected local compute and assistant plans.
ROOT is an explicit absolute 0700 directory of yours and is never inferred.

## Commands

```text
noko instance create --store ROOT --profile P --scope user|project --identity I --workflow W --definition FILE --display-name N --if-revision R
noko instance show --store ROOT --profile P --scope user|project --identity I
noko instance list --store ROOT --profile P --scope user|project [--workflow W] [--after I] [--limit L]
noko instance update --store ROOT --profile P --scope user|project --identity I --display-name N --if-revision R
noko instance remove --store ROOT --profile P --scope user|project --identity I --if-revision R
noko instance serve --store ROOT --profile P --scope user|project --once --allow read|write [--definition FILE] [--historical]
noko instance reload --store ROOT --profile P --scope user|project --identity I --if-revision R --definition FILE
noko instance run --store ROOT --profile P --scope user|project --identity I --if-revision R [--wait] [[--max-steps N] [--deadline-ms N] GRANT]
noko instance executions --store ROOT --profile P --scope user|project --identity I [--limit N]
noko instance cancel --store ROOT --profile P --scope user|project --identity I --if-revision R --session S [--reason LABEL]
```

## Examples

```sh
noko instance list --store "$ROOT" --profile local --scope user
noko instance run --store "$ROOT" --profile local --scope user --identity nightly --if-revision 1 --wait
```

## Notes

Only `run` executes. Compute plans need no grant. An assistant plan needs an
explicit executable, workspace, private home and an authorized launch grant.
Use `noko instance run --help` for the legacy Claude and profile grant forms.
Agent nodes default to full access when the workflow or node settings omit a
level. Inspect the effective access before authorization. Instance plans
refuse catalog dependencies, questions and advisory steps.

In the native Instances window, choose the active local profile and an
instance in the user or project scope. The desktop store is
`~/.noko/nokoapp/instances`. Local jobs require the installed companion CLI.
**Reload for future runs** reviews a private definition and selects it for
later invocations. **Run** admits one active execution. **Run concurrently**
requires a separate review and admits at most three active sessions for that
binding. CLI and web admission remain single-flight.

Each session retains its original plan and row revision across reloads.
Select that session to open its Timeline or request a stop. A requested stop
is provisional until the committed terminal result is visible. Use
`noko instance executions` to list retained sessions and
`noko workflow status --store ROOT/run-S --run-id S` to inspect one.
Recovery retains indeterminate reservations when the supervisor cannot prove
ownership and journal absence.

R is the current revision, or 0 for a new identity. Each verb has help, for example
`noko instance create --help`, and `noko instance --help` lists all.
Exit 0 success, 1 failure, 2 usage.

See [Noko on macOS](../../../docs/native-desktop.md) for the matching
companion installation, the Settings review and recovery after interruption.
