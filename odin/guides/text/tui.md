# noko tui

View and control a saved run in the terminal.

## Commands

```text
noko tui --store ROOT --run-id ID
noko tui --control --profile-dir DIR --profile NAME --run-id ID
```

## Examples

```sh
noko tui --store "$ROOT" --run-id 1 > "$OUT"
```

## Notes

On a terminal it is interactive (j and k move, r refreshes, q quits), so an agent should redirect
the output to get a plain snapshot. `--control` needs a terminal and can act on the run.
See `noko tui --help`. Exit 0 success, 1 failure, 2 usage. See `noko help session`.
