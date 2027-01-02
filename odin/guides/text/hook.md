# noko hook

Record hook events of a coding agent, and accept one authenticated hook request on loopback.

## Commands

```text
noko hook claude [--dry-run | FILE]
noko hook codex [--dry-run | FILE]
noko hook cursor [--dry-run | FILE]
noko hook gemini [--dry-run | FILE]
noko hook intake --once --store ROOT --instance ID --source ID --scope ID --address 127.0.0.1 --port N --body-limit N --skew S --deadline-ms MS --key-quota N --outcome-quota N
```

## Examples

```sh
noko hook claude --dry-run < "$EVENT"
```

## Notes

The vendor forms read one hook payload from FILE or stdin; payload identifiers are redacted in the result.
`--dry-run` previews without recording. `intake` serves exactly one request and stores it under ROOT.
See `noko hook intake --help`. Exit 0 success, 1 failure, 2 usage.
