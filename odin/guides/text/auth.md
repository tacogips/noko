# noko auth

Invite and revoke users of the local web console. Records live in the passkey store of the
selected local configuration. Nothing is sent anywhere.

## Commands

```text
noko auth invite USER
noko auth users [--output text|json]
noko auth revoke-user USER
noko auth revoke-key CREDENTIAL_ID
```

## Examples

```sh
noko auth users --output json
noko auth invite "$NAME"
```

## Notes

`invite` and both revoke actions change the store; `users` only reads. An operand that starts
with `-` follows `--`. Exit 0 success, 1 refused or failed, 2 usage.
See `noko help serve` for the console.
