# noko gc

Report which expired local storage a sweep would take, and delete it when asked. Without
`--yes` nothing is deleted: the run is a preview. With `--yes`, and a readable runtime
configuration, the selected data is deleted and cannot be recovered. `--dry-run` always
keeps the run a preview, also together with `--yes`.

## What can be deleted

* Results: whole expired, finished session families, with their artifact directories.
* Messages: together with their session, or by their own age and size policy.
* Logs: expired log files.

Running, pinned, leased, kept and otherwise protected families stay. Tasks, intents,
decisions, definitions and memory are never deleted. Generated entries are only listed.

A configuration that cannot be read leaves the run a preview even with `--yes`. An invalid
retention policy stops the command with exit 2.

## Scope and report

`--scope user|project|all` selects the targets; the default is all. The session store is
shared and belongs to the first selected target. The report (JSON by default, or text) lists
what was selected, protected, skipped and, after `--yes`, removed.

## Commands

```text
noko gc [--scope user|project|all] [--working-dir PATH] [--yes] [--dry-run] [--output text|json]
noko gc [--results-max-age-days N] [--results-max-total-bytes N] [--messages-max-age-days N] [--messages-max-total-bytes N] [--logs-max-age-days N] [--logs-max-total-bytes N]
```

## Examples

```sh
noko gc --dry-run --output json
noko gc --scope user --logs-max-age-days 30
noko gc --yes
```

## Notes

See `noko gc --help`. Exit 0 when every target completed, 1 for a failed target or output, 2
for usage or invalid policy. To compact stores see `noko help storage`.
