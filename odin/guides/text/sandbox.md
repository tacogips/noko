# noko sandbox

Register container profiles for sandboxed work. It records profiles; it does not start a container
by itself.

## Commands

```text
noko sandbox container list [--output text|json]
noko sandbox container register NAME --runtime podman|docker|apple-container --image IMAGE [--runner-path ABS] [--replace]
noko sandbox container show [NAME] [--output text|json]
noko sandbox container show --default [--resolve] [--output text|json]
noko sandbox container default [NAME]
noko sandbox container default --clear
noko sandbox container default --runtime podman|docker|apple-container --image IMAGE [--runner-path ABS]
noko sandbox container remove NAME [--force]
```

## Examples

```sh
noko sandbox container list --output json
noko sandbox container show "$NAME"
```

## Notes

`register`, `default` and `remove` change the registry.
`--runner-path` takes an absolute path. There is no help form.
Exit 0 success, 1 failure, 2 usage. To prepare a runtime see `noko help setup`.
