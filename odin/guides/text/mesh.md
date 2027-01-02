# noko mesh

Administer the local mesh identity and its peers. Records live in NOKO_MESH_ROOT when set, else
in HOME/.noko/nokoapp.

## Commands

```text
noko mesh init --env-id ID --role main|sub [--listen IP:PORT] --tailscale-socket PATH [--reset]
noko mesh peer add ENV --peer-id ID --role main|sub [--addr IP:PORT]
noko mesh peer remove ENV
noko mesh peer list [--output text|json]
noko mesh serve
noko mesh nodes [--output text|json]
noko mesh telemetry [NODE] [--output text|json]
noko mesh delegate-policy set NODE --allow-tags TAGS
noko mesh delegate-policy show NODE
```

## Examples

```sh
noko mesh peer list --output json
noko mesh nodes
```

## Notes

`init --reset` replaces the identity. `init`, `peer add`, `peer remove` and `delegate-policy set`
write records. This command has no `--help` form. Exit 0 success, 1 failure, 2 usage.
