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
noko google auth login --account cloud-read --service google-service:reader --no-browser --timeout 300
noko google auth login --account cloud-write --service google-service:writer --no-browser --timeout 300
```

## Notes

For gmail, docs, sheets, drive and calendar, ACCESS is reader (default), writer, draft,
sender, threads or message-box. `login`, `refresh` and `revoke` use the network. `login` asks a
person to consent, so an agent should not start it unasked. `logout` and `revoke` remove access.
See `noko google --help`. Exit 0 success, 1 failure, 2 usage.

Google Service setup needs an explicit account, one role, and `--no-browser`.
Use `google-service:reader` for discovery and `google-service:writer` for service enablement.
Use `google-service:deleter` for deletion and restoration, and `google-service:admin` for billing.
See `noko help connector` for the operations available to each role.
The default deadline is 300 seconds. Set `--timeout` to 1 through 600 seconds.
Finish in the same running command. If it expires, rerun login and use the fresh link.
Never paste a callback URL.
