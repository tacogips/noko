# Plugin trust

`noko plugin link <path>` and `noko plugin install <path>` display the declared host scopes and register the plugin with read trust by default. To approve a higher tier, pass `--trust write` or `--trust emit`; confirm interactively, or pass `--yes` for non-interactive use.

To change an existing plugin's tier and re-pin its current executable digests, run `noko plugin trust <id> --tier read|write|emit`. The command displays the declared scopes and required tier and asks for confirmation; pass `--yes` for non-interactive use. Select a project registry with `--scope project` when appropriate.

On macOS, Noko executes a verified copy of the plugin executable from a private staging directory. Scripts that locate resources relative to their own executable path will therefore resolve that staging directory, rather than the original plugin directory.
