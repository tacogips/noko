# noko environment

Report and reload the settings a process uses. The profile forms act on this process only and
contact no daemon. The instance forms ask a running `noko serve` of the same profile.

## Commands

```text
noko environment status --profile-dir ROOT --profile NAME [--output text|json]
noko environment reload --profile-dir ROOT --profile NAME [--output text|json]
noko environment session ID --profile-dir ROOT --profile NAME [--output text|json]
noko environment status --instance ID [--profile NAME] [--output text|json]
noko environment reload --instance ID [--profile NAME] [--output text|json]
```

## Examples

```sh
noko environment status --profile-dir "$ROOT" --profile default --output json
```

## Notes

Output prints the identity, variable names and generation, never values. There is no remote
control: `--server` and `--auth-token-file` are refused. See `noko environment --help`.
Exit 0 success, 1 app_not_running or refused, 2 usage.
