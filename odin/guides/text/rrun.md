# noko rrun

Run one built-in node. It is the short name of `noko node run`.

## Commands

```text
noko rrun NODE_ID [--variables JSON|@FILE] [--config JSON] [--env JSON] [--output json|text] [OPTIONS]
```

## Examples

```sh
noko rrun "$NODE" --variables "$VARIABLES" --output json
```

## Notes

The sandbox options `--sandbox`, `--sandbox-options`, `--sandbox-allow-plugin-bin`,
`--sandbox-deny-plugin-bin` and `--sandbox-plugin-max-tier` bound what a node may start.
See `noko rrun --help`. Exit 0 success, 1 failure, 2 usage. See `noko help node`.
