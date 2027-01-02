# noko config

Read and change configuration and profile settings. Without the profile pair it works on
config.toml below XDG_CONFIG_HOME or HOME. With `--profile-dir ROOT --profile NAME` it works on
one private profile and reads nothing from HOME.

## Commands

```text
noko config path [--output text|json]
noko config show [--effective] [--output toml|json]
noko config init [--force] [--output text|json]
noko config validate [--output text|json]
noko config set KEY VALUE [--output text|json]
noko config set KEY VALUE --expected-revision R --profile-dir ROOT --profile NAME [--output text|json]
```

## Examples

```sh
noko config path
noko config init --profile-dir "$ROOT" --profile default
noko config show --effective --profile-dir "$ROOT" --profile default --output json
```

## Notes

ROOT is an existing absolute private (0700) directory and NAME is [a-z][a-z0-9_-]{0,31}.
`init` and `set` write a 0600 file. In a profile `set` changes `run_store` or `artifact_root`
only when R is current. See `noko config --help`.
Exit 0 success, 1 invalid or refused, 2 usage, 3 stale or existing.
