# noko service

Discover the services of this build and issue short access keys for managed loopback hosts.

## Commands

```text
noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]
noko service serve --once --root DIR --profile inspect|reader
noko service key issue --keys DIR --instance I --generation G --scope S ... --ttl T --out FILE
noko service key inspect --keys DIR --id ID
noko service key revoke --keys DIR --id ID
```

## Examples

```sh
noko service discover --profile reader
noko service key inspect --keys "$KEYS" --id "$ID"
```

## Notes

`key issue` writes a secret token to FILE: keep it private and never print it. `revoke` is final.
See `noko service key --help`. Exit 0 success, 1 refused or failed, 2 usage.
