# noko setup

Prepare a container runtime for sandboxed work.

## Commands

```text
noko setup container [--dry-run | --print-script | --yes | --open-installer] [--output text|json]
```

## Examples

```sh
noko setup container --dry-run
noko setup container --print-script
```

## Notes

`--yes` and `--open-installer` change the machine: ask the owner first. `--dry-run` only reports.
`noko setup container --help` prints the form. Exit 0 success, 1 failure, 2 usage. See `noko help sandbox`.
