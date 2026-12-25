# noko gmail

Read mail of a connected account. This build has no account context and no transport, so every
route refuses before any effect. The grammar below is what the command accepts.

## Commands

```text
noko gmail message get --account NAME --id ID
noko gmail messages list --account NAME [--first N] [--after CURSOR]
noko gmail messages search --account NAME --q QUERY [--first N] [--after CURSOR]
noko gmail collect --account NAME
noko gmail resume --account NAME
noko gmail digest --account NAME
noko gmail profile --account NAME
noko gmail labels --account NAME
noko gmail thread get --account NAME --id ID
noko gmail threads list --account NAME [--first N] [--after CURSOR]
noko gmail attachment get --account NAME --message ID --id ID
```

## Examples

```sh
noko gmail labels --account "$ACCOUNT"
```

## Notes

There is no send, draft, delete or modify route: those words are refused as denied. Do not expect
data from any route in this build. To sign in an account see `noko help google`.
Exit 0 success, 1 refused or failed, 2 usage.
