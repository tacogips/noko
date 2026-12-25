# noko plugin

Install, trust, configure and run plugins. The registry is local and owned by you.

## Commands

```text
noko plugin list [--output text|json]
noko plugin enable ID
noko plugin disable ID
noko plugin log ID
noko plugin install DIR
noko plugin link DIR
noko plugin unlink ID
noko plugin uninstall ID
noko plugin update ID DIR
noko plugin trust ID --tier read|write|emit
noko plugin search [QUERY]
noko plugin download PLUGIN [--dry-run]
noko plugin action PLUGIN ACTION [--offline] [-- ARGS]
noko plugin exec [--list|COMMAND] [--offline] [--sandbox auto] [--grant-cwd read|write] [-- ARGS]
noko plugin config-dir ID
noko plugin config show
noko plugin config deny RULE
noko plugin config allow RULE
noko plugin config set-auto-install on|off
noko plugin config set-sandbox false
noko plugin config set-sandbox true --release ID
noko plugin config set-egress --release ID (--clear | --allow-host HOST [--allow-host HOST]...)
```

## Examples

```sh
noko plugin list --output json
noko plugin log "$ID"
```

## Notes

Registry actions accept `[--scope user|project] [--working-dir DIR]`; changes may need
`--trust write|emit` and `--yes`. `action` and `exec` run plugin code and `download` uses the
network. `trust` and `config allow` widen what a plugin may do: ask the owner first.
There is no help form. Exit 0 success, 1 failure, 2 usage. See `noko help node`.
