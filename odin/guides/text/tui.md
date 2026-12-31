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

## Inspect local state

```text
noko tui --inspect [--profile-dir ROOT] [--board DIR --topic topic:SLUG [--topics DIR --bot B]]
                   [--quota-fd 3 --route ROUTE --source SOURCE]
noko tui --inspect --help
```

Inspection requires terminal input and output. Use Up/Down or j/k to move,
Enter to open, b or Esc to go back, and q or Ctrl-C to quit. Press /, type or
paste a filter, then press Enter. Confirm an empty filter to clear it. Press r
to refresh or retry a disconnected reader. More rows open the next page.

- **Agents and mesh** reads mesh peers and telemetry from a private
  `NOKO_MESH_ROOT` when supplied, or from HOME. Local drone sessions show
  their recorded state. Quota is optional and uses the same route and source
  pairs as `noko ai quota`.
- **Activity** reads HOME drone status and HOME run steps separately. A
  standalone drone has no workflow step journal. Run steps use the run's
  frozen plan and committed journal. Missing plan data leaves dependencies
  unavailable. To see board drones, supply all of `--board`, `--topic`,
  `--topics` and `--bot` for the same bound bot and topic.
- **Plugins** separates HOME and project registrations. It shows declared
  actions and trusted tier from the pinned registration. Effective plugin
  configuration shows the source of restrictions. Logs are capped at 50
  scrubbed lines and withheld if unsafe.
- **Settings** reads the HOME profile catalog or the absolute
  `--profile-dir` you supply. It shows member, selection and settings
  revisions and configured values. Observed service status and monitor
  cadence are shown as unavailable when there is no owner observation.
- **Tasks and knowledge** reads the board and topic you select with
  `--board` and `--topic`. Notes use separate local-user HOME scopes. The
  selected note revision opens as scrubbed text.
- **Workflows** lists visible HOME user and package workflows plus project
  packages. A complete `NOKO_CATALOG_CONFIG` / `NOKO_CATALOG_STORE` pair, or a
  complete pair of their `_FD` forms, selects an explicit user catalog. Open a
  user workflow to list retained versions, see the current mark or compare
  two versions. An ambiguous ID, partial override or changed selection
  clears the detail. Reload the pane and select the workflow again.

Use absolute private paths. A profile directory applies only to Settings.
An omitted board or quota remains unconfigured. Inspection grants local read
access through the selected readers. It has no commands for sending messages,
answering questions, changing a profile, restoring a version or launching a run.

For example, inspect a private board and its delegated drones with:

```sh
noko tui --inspect --board "$BOARD" --topic topic:demo --topics "$TOPICS" --bot 1
```

For an offline quota sample, arrange for descriptor 3 to be the read end of a
separate pipe while stdin and stdout remain on the terminal. For example, in
zsh or bash:

```sh
noko tui --inspect --quota-fd 3 --route claude --source oauth \
  3< <(printf '%s\n' '{"five_hour":{"utilization":0}}')
```

Opening Quota consumes the pipe once, to EOF, with a 65,536-byte limit and a
10-second deadline. Refresh re-evaluates the age of that sample. To supply a
new sample or recover from a cancelled acquisition, start a new inspection
with a fresh pipe. Unsafe roots, stale leases, invalid receipts and incomplete
catalogs can refuse a read. Busy sources can be refreshed after the other
operation finishes. Help exits 0, terminal or setup failure exits 1, and
invalid options exit 2.
