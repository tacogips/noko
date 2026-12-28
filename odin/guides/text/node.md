# noko node

Search the node catalog, install a plugin node and run one single node.

## Commands

```text
noko node list [QUERY] [--scope auto|user|project] [--registry ID] [--refresh] [--output text|table|json]
noko node search [QUERY] [--scope auto|user|project] [--registry ID] [--refresh] [--output text|table|json]
noko node run NODE_ID [OPTIONS]
noko node install PLUGIN [--scope auto|project|user] [--registry ID] [--source PATH]
```

## Examples

```sh
noko node search "$QUERY" --output json
noko node run "$NODE" --variables "$VARIABLES"
```

## Notes

`list` and `search` use local sources by default. Add `--refresh --registry ID --authorize-registry`
to refresh one configured GitHub registry before the query. Workflow IDs from the returned
index are metadata. `install` writes a plugin. `run` executes a built-in node;
its options are in `noko node run --help` and `noko rrun --help`. `noko node install --help` and `noko node search --help` print
their forms. The bare word `node` has no help form.
Exit 0 success, 1 failure, 2 usage. See `noko help plugin` and `noko help rrun`.
