# noko provider

Manage local provider entries of one initialized profile. Listing a model grants nothing.

## Commands

```text
noko provider list [--output text|json] [PROFILE]
noko provider show ID [--output text|json] [PROFILE]
noko provider add --id ID --driver DRIVER [--custom-model MODEL]... [--api-key-env NAME] --expected-revision N
noko provider update ID [--driver DRIVER] [--custom-model MODEL]... [--api-key-env NAME] --expected-revision N
noko provider replace ID --driver DRIVER --expected-revision N [--custom-model MODEL]... [--api-key-env NAME] [PROFILE] [--actor ACTOR]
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

Use `update` to change supplied fields and keep the rest. Use `replace` to rewrite an existing
private registration in one commit. Supply the driver and the current revision from
`noko provider list --output json` for that profile and actor. Omitted custom models and the
environment reference are cleared, along with any label. A changed registration loses its
previous observation. Replacement is silent on success and advances the revision even when
the registration already matches. Use `add` for a new ID.

Replacement is local to this command. The served operation list is the one shown above.
Historical kind and endpoint overrides have no current equivalent. If the command reports
`uncertain_durability`, reopen the same profile and actor with `list` or `show` and inspect the
head and registration before deciding on another write.

Exit 0 success, 1 failure, 2 usage, 3 existing or stale. See `noko help model`.
