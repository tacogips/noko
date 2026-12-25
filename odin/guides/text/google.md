# noko google

Sign in to Google accounts and keep their tokens in the connector secret store.

## Commands

```text
noko google auth login [--account NAME] [--service SERVICE[:ACCESS]]... [--client-file PATH] [--no-browser] [--timeout SECONDS]
noko google auth accounts
noko google auth status [--account NAME]
noko google auth refresh [--account NAME]
noko google auth logout [--account NAME]
noko google auth revoke --account NAME --confirm-account NAME
```

## Examples

```sh
noko google auth accounts
noko google auth login --account "$ACCOUNT" --service gmail --no-browser
```

## Notes

SERVICE is gmail, docs, sheets, drive or calendar. ACCESS is reader (default), writer, draft,
sender, threads or message-box. `login`, `refresh` and `revoke` use the network. `login` asks a
person to consent, so an agent should not start it unasked. `logout` and `revoke` remove access.
See `noko google --help`. Exit 0 success, 1 failure, 2 usage.
