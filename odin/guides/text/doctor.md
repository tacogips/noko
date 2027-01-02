# noko doctor

Report offline readiness of a profile and its storage. It reads file metadata only, creates
nothing and runs no program.

## Commands

```text
noko doctor [--profile-dir ROOT --profile NAME] [--output text|json]
noko doctor storage [--scope user|project|all] [--working-dir PATH] [--top N] [--output text|json]
```

## Examples

```sh
noko doctor --output json
noko doctor storage --scope user --top 10
```

## Notes

Without the profile pair ROOT is HOME/.noko/nokoapp/profiles and NAME is default.
See `noko doctor --help`. Exit 0 ready, 1 not ready, 2 usage.
To free space see `noko help gc` and `noko help storage`.
