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

## Automatic retention on workflow completion

Standing consent is available on macOS. Arm a scope explicitly, then run workflows
as usual.

```sh
noko gc --scope user --arm-automatic --yes
noko gc --scope project --arm-automatic --yes --dry-run
noko gc --scope user --disarm-automatic
```

Use `user` for your shared SQLite session store and user logs. Use `project`
for the logs in the current project's `.noko/logs`. Arm each scope separately.
Your HOME is always the user scope when it is also the current directory. Both
actions report the target, whether its policy is enabled, the interval and
whether standing consent matches. Add `--dry-run` to either action to inspect
the current state. An ordinary `noko gc --yes` grants permission for that
invocation only.

For example, set the following in `$HOME/.noko/config.json`:

```json
{"retention":{"automatic":true,"minIntervalMinutes":60}}
```

Automatic retention defaults to enabled with a 60-minute minimum interval once
you grant consent. The valid interval is 1 to 10,080 minutes. A project inherits
the home settings and can supply its own retention settings. A configured
`automatic: false` or `NOKO_RETENTION_AUTOMATIC=false` disables automatic
retention for the affected target. Environment overrides can further protect
data and extend the interval. A changed database, artifact root or saved
retention limits require consent for the new binding. Run the arm command again
after reviewing the change. With a custom database path, its parent directory
must already exist and be private.

A newly finished workflow can trigger a due sweep after its normal report.
Succeeded runs and terminal failures qualify. A parked run, a cancellation or a
reopened terminal result leaves the attempt time alone. The attempt is recorded
before removal, so a failed or interrupted attempt can consume an interval.
Disarming clears consent and preserves the last attempt for the same target.
Manual GC can still run during the interval. Automatic retention uses the same
family and log protections as manual GC. A bounded status line goes to stderr
when an armed target is considered. The workflow's output and exit code keep
their usual meaning.
