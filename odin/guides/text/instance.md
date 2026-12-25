# noko instance

Author named workflow instances in one private store and run literal local plans from them.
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
noko instance run --store ROOT --profile P --scope user|project --identity I --if-revision R [--wait]
noko instance executions --store ROOT --profile P --scope user|project --identity I [--limit N]
noko instance cancel --store ROOT --profile P --scope user|project --identity I --if-revision R --session S [--reason LABEL]
```

## Examples

```sh
noko instance list --store "$ROOT" --profile local --scope user
noko instance run --store "$ROOT" --profile local --scope user --identity nightly --if-revision 1 --wait
```

## Notes

Only `run` executes, and only a literal compute plan without agents or dependencies. R is the
current revision, or 0 for a new identity. Each verb has help, for example
`noko instance create --help`, and `noko instance --help` lists all.
Exit 0 success, 1 failure, 2 usage.
