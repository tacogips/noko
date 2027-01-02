# noko session

Inspect, continue and maintain saved runs. Forms without `--store` read the default runs folder.

## Commands

```text
noko session list [--store ROOT] [--workflow ID] [--status STATE] [--limit N] [--after N] [--scope local] [--output json|table]
noko session latest [--store ROOT] [--workflow ID] [--scope local] [--output json|table]
noko session show N [--scope local] [--output json|table]
noko session status N --store ROOT [--output json]
noko session logs N --store ROOT [--output json]
noko session export N --store ROOT [--output json]
noko session monitor --store ROOT [--workflow ID] [--max-output-age-seconds S] [--timeout-seconds T] [--output json|text]
noko session events N --store ROOT [--after N] [--limit N]
noko session diff LEFT RIGHT --store ROOT [--output json]
noko session family N --store ROOT [--output json]
noko session lineage N --store ROOT [--output json]
noko session result N --store ROOT
noko session health N --store ROOT [--output json|text]
noko session handover SESSION [--task ID] [--reason TEXT] [--sink command|file|git-ref|store]... [--output json|text] --store DIR --topic TOPIC --run-store DIR EDIT
noko session continue N [OPTIONS]
noko session progress N [OPTIONS]
noko session rerun N STEP [OPTIONS]
noko session resume N [GRANT]
noko session resume N --store ROOT [OPTIONS]
noko session step-runs N [OPTIONS]
noko session reconcile --profile-dir ROOT --profile NAME [--session ID]... [--abandoned-after-hours H] [--apply] [--output json|text]
noko session prune --profile-dir ROOT --profile NAME [--dry-run] [--retention-hours H] [--max-families N] [--workflow-id ID]... [--output json]
```

## Examples

```sh
noko session list
noko session status 1 --store "$ROOT" --output json
noko session events 1 --store "$ROOT" --after 0 --limit 50
noko session result 1 --store "$ROOT" > result.txt
```

## Notes

`session result` writes the exact confirmed root output, including any trailing
whitespace. It adds no newline. For a native catalog run that ends at a literal
step, it verifies the saved definition, instance, journal and recorded results.
The catalog may have advanced or become unavailable. The read requires no
connector grant and runs no steps. If the result cannot be confirmed, the
command exits 1 with empty stdout.

N is a positive decimal run id. With `--store`, `--store ROOT` comes first and STATE is
nonterminal, completed, cancelled or failed; the default store also knows not_recorded, running,
waiting and unreadable. `resume`, `continue` and `rerun` can execute steps. Only `resume N` of
the default store takes GRANT, the launch grant; `continue`, `rerun` and the `--store` or profile
`resume` have no grant option. `reconcile` writes only with `--apply`. `prune` removes only artifact
directories and keeps the run history; use `--dry-run` first. EDIT of `handover` is
`--profile local --target local --write --operation noko.session.handover --expected VERSION --request HEX --signature HEX`,
signed offline. The options of the other forms are printed by `noko session continue --help`,
`noko session progress --help`, `noko session rerun --help`, `noko session resume --help` and
`noko session step-runs --help`. See also `noko session handover --help` and
`noko session reconcile --help`.
Exit 0 success, 1 failure, 2 usage. See `noko help workflow`.
