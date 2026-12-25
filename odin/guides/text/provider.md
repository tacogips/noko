# noko provider

Manage local provider entries of one initialized profile. Listing a model grants nothing.

## Commands

```text
noko provider list [--output text|json] [PROFILE]
noko provider show ID [--output text|json] [PROFILE]
noko provider add --id ID --driver DRIVER [--custom-model MODEL]... [--api-key-env NAME] --expected-revision N
noko provider update ID [--driver DRIVER] [--custom-model MODEL]... [--api-key-env NAME] --expected-revision N
noko provider refresh [ID] --expected-revision N [--output text|json]
noko provider remove ID --expected-revision N [--output text|json]
noko provider serve --once --operation list|show|refresh|add|update|remove [--expected-revision N] PROFILE
```

## Examples

```sh
noko provider list --output json
noko provider add --id "$ID" --driver codex --expected-revision 0
```

## Notes

PROFILE is `--profile-dir ROOT --profile NAME`; without it the default profile under HOME is used
and created by the first change. `--actor ACTOR` selects a namespace. `--api-key-env` stores only the
name of a variable. See `noko provider --help`.
Exit 0 success, 1 failure, 2 usage, 3 existing or stale. See `noko help model`.
