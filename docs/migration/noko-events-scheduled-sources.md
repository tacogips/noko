# Workflow event schedules

First design against Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
Review is open. Require explicit read-only design approval before edits.
The contract covers only `Cli.events.schedules-list`, `schedules-inspect`
and `schedules-cancel`. These operate on configured sources in `events.json`.
They neither read nor create occurrences, receipts, jobs or bindings.

## Ownership and authority

Keep every line of `main.odin` in order. Its exact events branch already
calls `events_main` in `odin/cmd/noko/events_darwin.odin`. Add one early
exact `args[0] == "schedules"` branch there after the empty check.
Keep parsing, help, path selection, real UTC clock and rendering in a new
host file. Leave occurrence, ledger leaves, list, replies, operator tables
and other registrations alone.

* `odin/eventschedules` owns typed validation, ordered selection, calendar
  masks, candidate search and pure cancel decisions. Pass time and snapshot
  facts as values. No filesystem, environment, CLI, database or provider imports.
* `odin/eventschedulefile` imports that API. It owns bounded lossless JSON
  access, descriptors, lock and replacement. Keep platform helpers private.
  Expose read and cancel operations. Borrow argv and input buffers only
  during calls. Return caller-allocator owned results with one destroy
  operation. Release partial allocations and handles on every exit.
  Replay and tests import production APIs. Production never imports them.

Rust resolves absolute `paths.event_root` or `$HOME/.noko/nokoapp/events`.
Use an existing trusted resolved path when explicitly supplied for this
task. The current events host has no such resolver. For offline use set
`NOKO_EVENTS_OFFLINE_ROOT` to the absolute private directory containing
the active fixture's `events.json`. Require explicit selection. Refuse
missing, ambiguous or invalid authority without fallback. Never discover
home, follow an embedded `event_root`, accept `--event-root` or reuse
`--store`. Ambient Rust config discovery remains a gap. No startup,
plugin loading, hook calls, credential lookup or network access.

## Observable contract

Follow `services/events.rs` and `events/operations.rs` within that subtree.
Require `list` alone or `inspect ID` or `cancel ID`. Match decoded ID
strings exactly without normalization. Parse separated and nonempty
attached values. Reject unknown operations, extra or missing positionals,
invalid options, missing values and duplicate valued options before I/O.
Use the pinned diagnostics including `unknown events operation`,
`invalid event command arguments` and `invalid output format`. Usage exits
2. Parsed `--help` bypasses operation and arity checks and exits 0 without
config access. Keep the existing events help outside this branch.

Only `--output` affects rendering. Rust also accepts scope
(`project/user/all/auto`), status (`dispatched/skipped/failed`), limit
(u32 from 1 through 1000), event-file, file, mock-scenario and
runtime-environment-channel as long valued options. Validate them as in
the shared parser. They never filter, truncate or open files. Rust accepts
`--dry-run` and `--read-only` as flags and does not consult them or
config `read_only` in schedules. Document and test that cancel still
pauses the explicitly selected fixture. Do not widen dispatch to options
before `schedules`.

Validate the entire file before selection. List all and only cron sources,
including paused ones, in source order. Inspect and cancel require one
matching cron. Missing and non-cron IDs both fail with `schedule not found`.
Cancel sets only that source's `paused` to true. Return its post-state.
Repeating cancel succeeds with the same logical result.

Emit compact recursively key-sorted JSON with LF and exit 0.
Each row has exactly `id`, `kind` (`cron`), `next_fire_time`,
`overlap_policy`, `paused` and the original `schedule` string.
Emit UTC whole seconds like `2028-02-29T00:00:00Z` or JSON null.

| Output | List | Inspect or cancel |
| --- | --- | --- |
| omitted, text, table | bare array including `[]` | one bare object |
| json | `{"schedules":[...]}` | one bare object |
| jsonl | one object per line, zero bytes if empty | one bare object |

Failures exit 1 with stderr and no success output. Preserve
`cannot read event configuration` for absent or unreadable files and
`invalid event configuration` for decode errors with a safe reason.
Keep validation messages in source, rule and environment order joined by
`"; "`. Never dump file contents. No file means failure even for list.

## Whole document invariant

Follow `noko-events/contract.rs` and `validate.rs`. Require arrays
`sources` and `rules`. Check optional nullable path `event_root`, boolean
`read_only` default false and string array `env_names` default empty.
Check the selected absolute root in memory. Never persist that substitution.
Reject duplicate JSON keys including escaped equivalents, alias collisions,
wrong types, invalid encoding, trailing data and exceeded resource bounds.
Preserve accepted extra top-level and rule fields and arbitrary template
values losslessly. Never round numbers through floats.

* Require tagged sources with unique string IDs across kinds. Deny unknown
  source fields. Cron requires a valid six-field string even when paused.
  Default paused to false and overlap to `skip`. Accept `overlap_policy`
  or `overlapPolicy` with `skip`, `queue`, `cancel-running` or `concurrent`.
  Reject non-null non-cron overlap. Keep `duplicate source id: ID`,
  `invalid cron schedule` and `overlapPolicy is only valid for cron sources`.
* Validate webhook, webhooky, file-change, discord, slack, telegram,
  matrix, s3-repository and sequential-list against their exact typed
  fields, defaults and optional nulls. Include the three gateway aliases
  for discord, slack and telegram. Require file-change path. Check webhooky
  `fetch_uuid` or `fetchUuid` as 1–64 ASCII alphanumerics or hyphens.
  Optional plugin and hook slugs use lowercase ASCII letters, digits or
  internal hyphens within 1–64 bytes. Allow at most 32 unique valid env
  names there. Reject chat-sdk and custom as `unsupported source kind`.
* Require string rule id, source and workflow plus `input_template`.
  Reject duplicate rule IDs and dangling sources. Scan nested string
  values for closed `{{...}}` references. Trim keys. Allow `event.id`,
  `event.source_id`, `event.occurred_at`, `event.payload` and prefixes
  `event.payload.`, `source.`, `binding.`. Check names against
  `^[A-Z_][A-Z_0-9]*$`. Never resolve references or read named variables.

## Earliest candidate invariant

Split on whitespace into seconds 0–59, minutes 0–59, hours 0–23,
month days 1–31, months 1–12 and weekdays 0–7. Union comma members.
Each accepts star, ASCII u32 or ascending inclusive range with optional
positive u32 slash step. Stepped scalars run to the field maximum.
Fold 7 to Sunday 0 after stepping. Reject empty members, overflow, signs,
names, shorthand and malformed separators. Restriction means incomplete
mask coverage. Require month membership. OR day and weekday when both
restricted. Otherwise enforce the sole restriction or accept either day
when unrestricted.

For each active row let `s = floor(nowUTC)` in Unix seconds and
`H = 316224000`. Return the least matching integer `t` with
`s < t ≤ s + H`. Paused or exhaustive absence yields null.
Use checked i64 bounds and Gregorian UTC day iteration over at most 3661
dates. Skip nonexistent dates. On matching days advance allowed hour,
minute and second in order from the lower bound, resetting smaller fields
on carry. Stop at the first in-range match. Handle negative epochs with
floor division. Fail explicitly on unrepresentable time or arithmetic.
Never invent a fallback date. This replaces Rust's bounded reverse probes
with the same strict future comparison.

## Commit invariant

Use descriptor-relative no-follow traversal. Reject relative paths,
dot traversal, symlinks, wrong owner, shared root or file, nonregular
files and multiple file links before mutation. Require private owner-only
root and file. Reads observe one complete snapshot and create nothing.
Serialize writers with a real exclusive advisory lock on a stable private
directory descriptor or separately validated stable lock inode across
replacement. Never lock only the replaced inode. Hold through directory sync.

Read and validate under lock. Patch the original target boolean token or
insert the absent key. Revalidate and compare the entire result modulo
that single change. Preserve order, aliases, unknown compatible values
and unrelated bytes. Never persist defaults or computed fields. Prepare
output before commit. Write all bytes to an exclusively created private
same-directory temporary file, sync and check close. Immediately recheck
root and file identity, ownership and exact snapshot bytes before atomic
rename. Reject stale snapshots without overwriting the newer file.
Assume cooperating writers in a private directory. Advisory locking cannot
exclude an arbitrary same-owner writer racing the final rename.

Rename is the commit point. Before it, any refusal leaves the current file
intact. Remove only this attempt's temporary entry. After it, sync the
directory before success. Report sync failure as committed with durability
unknown. Report later output failure as committed. Never roll back over
another edit or claim an unchanged file after commit. Reopen on retry and
confirm durability even for an already paused target. Unsupported locking
or durability must fail explicitly. Rust's sorted pretty rewrite and file
sync alone give no writer serialization or directory durability guarantee.

## Acceptance required after approval

1. Prove in owner-local Lean that ordered candidate selection returns the
   least matching strict-future second within the inclusive bound or none
   exactly on pause or absence. Prove the restriction truth table and
   cancel guard, unchanged refusal and unique-target update. Run executable
   boundary vectors against the same comparisons used in Odin. Require
   warning-free proofs without placeholders or extra axioms. State ordered
   complete candidate enumeration as an assumption if unproved. Test the
   actual parser, calendar, arithmetic and filesystem separately.
2. Model ordered mixed sources, validity, owner, lock holder, revision,
   snapshot, pause bits, staged bytes, commit and durability in Quint.
   Witness list, inspect, missing, refusal, contention, intervening edit,
   precommit fault, rename, sync fault, reopen and retry deterministically.
   Record operation and inputs from init onward. Replay through public
   production decisions and compare rows, result, revision, file state
   and durability after every step. Never seed actuals from expectations.
   Require killed mutants for inclusive-now, exclusive horizon, wrong day
   logic, reordered rows, wrong ID, stale acceptance and false sync success.
3. Inject seconds into the public pure API. Compare exact results against
   independent vectors and short-window exhaustive enumeration. For
   `0 * * * * *` test one second before, exactly on and just after a minute.
   At 00:00:00 UTC expect 00:01:00. Check carry across year end, 31 April,
   29 February from 2024-02-29 to 2028-02-29 and across 2100, impossible
   February 30, Sunday 0/7, explicit full ranges, OR, stepped lists,
   malformed steps, extremes and synthetic distances 0, 1, H and H+1.
4. Build real pinned debug and `-o:speed` CLIs. Run the Rust
   `cli_events.rs` timer envelope, cancel, reopen and missing-ID regressions.
   The parity replay fixture exercises emit and receipts only. It supplies
   no schedule clock oracle. Bracket real CLI time and compare against
   independently computed allowed seconds. No clock override in the CLI.
   Compare stdout bytes, stderr and exits for every mode, empty and mixed
   lists, escaped IDs, ignored flags, invalid argv, help, near misses,
   absent file, invalid unrelated sources and rules, duplicates, aliases,
   paused, repeated cancel and non-cron lookup. Vary IDs and times to
   detect constants. Verify unrelated commands still reach their old paths.
5. Reopen independently after each edit. Compare full documents including
   large numbers and sentinel fields. Probe private path violations, wrong
   ownership via production metadata decisions, real lock contention with
   two owned writers, stale swaps, allocation, short write, sync, close,
   rename and postcommit faults. Use a separate fault harness over the
   production adapter. Check unchanged bytes on refusal, visible pause
   after commit, cleanup, lock release and recovery after restoring only
   fixture-owned state. No permission changes or production fault flags.
6. Compile independent public consumers and negative private imports.
   Check transitive boundaries with the package helper and inspect linked
   dependencies. Check leaks, failed allocation and borrowed lifetimes.
   Preserve ODIN flags, Sonnet 5.6, Hako SQLite, gitlinks and existing
   gates. No Turso. Add only `verify:event-schedules` once to
   `tasks.test.depends`. Follow `verify:event-delivery` prerequisites and
   Raven shell conventions with a separate scoped driver.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private launcher scratch and
TMPDIR, TMP and TEMP. Use distinct private checkout Raven run paths for
builds, traces and synthetic fixtures including child HOME, XDG, temp
and databases. No symlink roots, real user data, live services or external
contacts. Run foreground only. Clean only owned entries by exact path.
Retain complete logs, seeds and minimized regression witnesses. Fail closed
on missing pinned tools, missing witnesses, surviving mutants or incomplete
logs. Record each final status and complete log path.

## Implementation limits and integration

An operator selects a root with
`NOKO_EVENTS_OFFLINE_ROOT=/absolute/root noko events schedules list`.
The root needs mode 0700. Its `events.json` needs mode 0600. A file written by
Rust with mode 0644 is refused until the operator restricts it.

The file is bounded to 1 MiB, 65536 values, 4096 sources, 4096 rules and 128
levels. A cron expression is bounded to 1024 bytes. Rust has no such cron bound.
Diagnostic text is bounded to 16 KiB. Ancestors of the root are opened without
following links. Their ownership and mode are not checked. ACLs are not
inspected. The grammar reuses the `odin/occurrence` parser.

Verification node owns the following commands once implementation is ready.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:event-schedules ::: verify:event-delivery
```

The coordinator runs `mise run test` on integrated sources. Merge the
single branch and aggregate entry alongside concurrent lanes without
replacing siblings. Keep unsupported states and any outstanding checks open.
