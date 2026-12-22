# R5 one-shot routine occurrences

Design reviewed and approved with no P0 or P1 findings. Implementation follows the notes at the end. Extend [R5](runtime.md) and [local event delivery](noko-event-delivery.md). Preserve handover, existing proofs, dependency pins and unrelated commands.

## Operator contract

One foreground call evaluates one authorized active routine. The caller supplies the instance, routine, next event position, observation and overlap snapshot. These inputs confer no run authority. No clock reads, polling, timers, jobs, host actions, dispatch, workflow starts or cancellations. No future work is installed.

Add the public operator leaf `noko.events.occurrence` to discovery, help and the exact Darwin CLI route. Put this inspect-first example in the README after implementation. Assume an initialized private absolute store and an unused routine source.

```sh
noko events occurrence --store "$store" --instance demo --routine report --cursor 1 \
  --at 2024-02-29T12:00:01Z --zone UTC --every 5m --active 0 --queued 0
```

Default to read-only inspection. Show the selected UTC second `2024-02-29T12:00:00Z`, source, event, cursor, policy origin, limits, decision and ledger verdict. Inspect these before repeating the same arguments with `--accept`. Recheck everything under lock. A preview reserves nothing. Show the ledger snapshot on acceptance or duplicate. Explain how to use existing `events replay` with the returned identity. Only separate authorized `deliver` and `ack` calls publish and settle.

Require each example value once. Allow exactly one of `--cron` and `--every`. Accept optional `--binding-policy`, `--binding-max-queued`, `--binding-max-concurrent` and matching `--workflow-*` flags. Reject extra, repeated, malformed or oversized input before opening the store. Bound expressions to 1024 bytes and zones to 255. Use ledger IDs and canonical positive signed 64-bit positions. Counts are canonical unsigned 32-bit decimals. Emit one bounded JSON success line. Exit 0 includes no match, stale, skipped and duplicate. Exit 2 covers usage and invalid values. Exit 1 covers full queue, conflicts, ledger refusals and operational failures. Use distinct bounded error slugs without input bytes. Help performs no store access.

## Calendar contract

Follow `noko-cron` at `a5e62e1`. Split six whitespace fields into second, minute, hour, month day, month and weekday. Bounds are 0–59, 0–59, 0–23, 1–31, 1–12 and 0–7. Union comma items. Allow star, single value or inclusive ascending range with optional positive step. A stepped single extends to the field maximum. Use checked ASCII u32 numbers and overflow-safe iteration. Reject empty parts, signs, names, reversed ranges and repeated separators. Fold Sunday 7 onto 0 after stepping. Determine restriction by mask coverage. Require month and time matches. OR two restricted day masks. Otherwise enforce only the restricted one.

`expression_every` trims outer whitespace. Require a positive divisor of 60 for seconds or minutes and 24 for hours. Use lowercase s, m or h. Bare numbers mean minutes. Emit star for one and `*/n` otherwise. Fix smaller units to zero and leave larger units wild. Parse the result normally.

Require real Gregorian UTC `YYYY-MM-DDTHH:MM:SS[.fffffffff]Z` with 1–9 digits when fractional. Reject normalization, offsets, leap seconds, trailing bytes and unrepresentable bounds. Require exact UTC or a case-sensitive identifier from the Darwin platform time zone list. Use established platform calendar and zone APIs with explicit Gregorian calendar and zone. Reject unknown names, paths, dot segments, NUL and fallback to local time. Never open caller zone paths or change process TZ. Fail closed if zone support or transition coverage is unavailable.

Select the greatest matching whole UTC second strictly before observation. A positive fraction includes its floored second. Include the lower bound nine local calendar years earlier at the same wall time. Clamp a missing February 29 to February 28. Choose the earlier fold there or the first valid wall second after a gap, preserving fractions. Round that bound upward to whole seconds. Keep fractions as integers.

Walk bounded constant-offset UTC intervals backwards. Intersect with the search window and skip disallowed dates and clock fields by mask. Round-trip candidates through the zone. Gaps supply none and both fold instants compete in UTC order. Bound transition work explicitly and refuse nonprogress or exhausted safety limits. Never scan nine years second by second. Return no match on complete empty search. For this lane admit only the latest match with age at most 3600 seconds inclusive. Older matches are stale. Never drain a backlog.

## Routine decision

Follow `noko-routine` at the same revision. An explicit binding policy replaces the entire workflow layer. Otherwise inherit workflow policy or default skip and override supplied limits individually. Report binding, workflow or default origin. Validate every effective limit in 1 through u32 maximum even when unused. Reject unknown effective policies. Retain only the applicable cap.

| Policy | Decision and projected counts |
| --- | --- |
| skip | Idle starts with one active. Busy skips. |
| cancelRunning | Idle starts. Busy reports cancel and start. Set active to one. |
| queue | Idle starts with one active. Busy enqueues one below the queue cap, default one. Otherwise reject full. |
| concurrent | Skip at or above a supplied active cap. Otherwise start and saturate the active increment. Default uncapped. |

Other counts stay unchanged. Projections are informational. Start, cancel and start, and enqueue permit a pending event only. Skip and full consume nothing. No persistent run counters, completion updates or queue worker.

## Ledger invariant and ownership

* `odin/occurrence` owns masks, calendar search over supplied offset intervals, overlap and pure eligibility. Keep SQL, platform handles, CLI and I/O out of replay. Keep platform zone conversion private in Darwin eventstore files. The CLI parses flags and calls the public store operation.
* `odin/eventstore` owns inspection and acceptance. Share the locked receive core after inbox validation with the new in-memory envelope path. Keep ordinary receive validation intact. Reuse `policy.receive_decide`, pinned Hako SQLite, store identity, private path checks, lock, transaction, token and fixed sink. No temporary inbox write or second database.
* Borrow inputs through return. Use checked fixed-width conversions. Copy retained columns and zone data before release. Return caller-allocated snapshots with `snapshot_destroy`. Defer cleanup of scratch, statements, handles and platform objects on every path. Keep SQL and mutation helpers private.

Derive source `routine.<id>` with at most 56 routine bytes. Never accept a source override. Key events by `at.YYYYMMDDTHHMMSSZ` from the selected UTC second. Scope both by store and instance. Bind the source to the routine on first insertion in the same transaction. Use an additive binding table with a unique source and unique routine. Refuse adoption of preexisting ordinary rows. Prevent ordinary receive from inserting into bound sources under the same lock. Preserve existing ordinary sources, replay, delivery and ack. Support existing ledgers without reinitialization. Inspection never creates schema or repairs a hot journal.

Encode bounded versioned payload bytes in fixed field order with length framing. Include routine, normalized masks, zone ID, occurrence, resolved settings and origin, input counts, decision and projections. Exclude observation time. Compare exact stored bytes, position and sink before new admission. A matching retry returns the same token and current phase even after ack. A changed request for that key conflicts even if the new decision would skip. An occupied position conflicts. For fresh eligible keys refuse unsettled overlap before gap checks. Require the next position without wrap. Require a strictly later UTC second than the last accepted row even after clock rollback. Reject malformed history. Never use cursor as time. No match or stale evaluation writes nothing. Retry a lost reply with the original fixed inputs.

Recheck authority, root identity and cancellation before effects. Commit binding and pending row together or neither. Only evidence-backed ack advances the contiguous cursor. Preserve issued and uncertain fences. On busy, unsafe store, wrong instance, corruption, allocation or storage failure refuse without fallback. Roll back before commit. Resolve ambiguous commits by reopening and checking exact state or report uncertainty. Output failure cannot undo a commit. Assume cooperating local writers and honest locking and sync.

## Required evidence

1. Native tables cover full masks spelled as ranges, Sunday aliases, both day rules, stepped singles, u32 overflow, `1s`, bare `5`, `24h`, invalid `7m`, bad dates and unsafe zones. At exact midnight exclude that second and at one nanosecond past include it. Check age 3600 and one nanosecond beyond. Find February 29 of 2096 before March 2100. Exhaust February 31 with bounded work counters. Check lower-bound clamping, gaps and folds. In America/New_York skip 02:30 on March 10 2024 and select 05:30Z then 06:30Z for repeated 01:30 on November 3. Check a non-hour transition and independence from ambient TZ.
2. Exercise every policy, layer replacement, inherited overrides, ignored invalid limits, queue boundaries and saturation. Track leaks, failed allocations and descriptor release. Use an external public consumer and compiler import reports to require the production paths and forbid SQL, CLI and platform dependencies in pure decisions. Check private access fails and exclude system SQLite linkage.
3. Drive real debug and `-o:speed` CLI binaries. Check discovery both ways, help, exits, JSON and reopened rows. Compare files before and after preview. Race two owned children with barriers. Retry after lost reply, changed payload, occupied position, later tick while pending, ack then rollback to an unseen older tick, and exact retry after ack. Try ordinary source collision in both orders. Check a second routine, wrong instance and separate second instance with identical IDs. Assert distinct payload markers, tokens and sink contents. Preserve handover fixtures.
4. Stop fault-enabled children after binding write, before commit and after commit before reply. Reopen independently and retry through real journal recovery. Inject busy, cancellation, disk full and broken output. Check zero partial bindings and no publication from occurrence. Interrupt separate delivery after issue and after publication. Retry occurrence and ack across restarts. Require blocked reissue, matching evidence for settlement, at most one sink frame and one receipt. Keep fault controls absent from shipped behavior.
5. Run Lean beside the decision owner. Prove by induction over atomic per-source histories that accepted seconds strictly increase, each second has at most one position and token, and exact retry leaves history and cursor unchanged. Include ack and rollback observations, zero and maximum position examples. Reject holes and added axioms. Calendar conversion and SQLite atomicity remain native obligations.
6. Check Quint with deterministic witnesses and seeded simulation for two routines, competing attempts, overlap, rollback, crash, ack and retry. Record init and each operation with inputs. Replay inputs alone through production occurrence and ledger decisions. Compare verdict, projections, bindings, rows, token identity, phase, effects and cursor after every step. Require passing originals, specific witness mismatches for inclusive upper bound, reset queue cap, split source per tick, accepted rollback, duplicate insert and early cursor advance, then restored success. Keep minimized genuine regressions under tests.

## Integration and verification

Add `verify:event-occurrence` to `mise.toml` and the test aggregate following event delivery dependencies and Raven runner conventions. Keep separate test markers and output directories. Require pinned tools, package checks, native and process suites, Lean, Quint witnesses and mutant evidence. Missing prerequisites or incomplete logs fail closed.

Use synthetic private fixtures only. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` and isolate HOME, TMPDIR, TMP and TEMP there. Clean only that run. Keep binaries and traces in separate scoped directories under `.raven`. No user data, secrets, providers, network, UI, external services or detached processes.

Verification owns these foreground checks after implementation.

```sh
git diff --check HEAD
mise run --jobs 1 verify:event-occurrence ::: verify:event-delivery ::: verify:discovery
```

Record the final exit status and complete log path for each command. The coordinator owns `mise run test` on integrated sources. No checks or approval are claimed here.

## Implementation notes

Packages. `odin/occurrence` holds the pure calendar, overlap, key, payload and ledger decision code. It imports only base and the pure `odin/eventstore/policy`. `odin/eventstore/occurrence_darwin.odin` and `zone_darwin.odin` hold the store operation and the private Darwin zone access. `odin/cmd/noko/events_occurrence_darwin.odin` parses flags. The gate is `odin/occurrence/check.py`.

Decisions that refine the design text.

* The store opens read only for a preview and for every call that cannot insert. It opens for writing only when `--accept` meets an eligible occurrence whose decision permits an event. A skipped or full decision and a duplicate therefore never take the write lock.
* The additive table is `source_bindings`. It is created in the first accepted transaction. Every open validates its exact schema when present. Ledgers without it keep opening.
* The zone list is `/usr/share/zoneinfo/tzdata.zi`. A caller zone must pass a syntax check and appear there as a zone or link name before any file is opened. UTC is exact and needs no list. The eventstore reads the listed TZif file under the fixed zoneinfo directory and answers offsets from its transition table. Times past the last stored transition use the last stored offset. A missing list fails closed as unsupported.
* Transition discovery probes the offset once per day backwards and bisects a changed day to the second. Work is bounded by `SAMPLE_LIMIT`, `DAY_LIMIT` and `INTERVAL_LIMIT`. Two transitions inside one day are not separated. No real zone does this.
* The new error slug `clock_rollback` covers a fresh second that is not strictly later than the newest accepted second. Exit 1.
* Fault points are `occurrence-write`, `occurrence-binding`, `occurrence-commit` and `occurrence-committed`. They exist only in builds with `EVENTSTORE_FAULTS`.
* The Quint model abstracts ordinary receive as an ownership flag and delivery as an ack of the one unsettled row. The ordinary guard and delivery are covered by native and process tests.
* The Lean model treats time as natural numbers. Calendar conversion and SQLite atomicity stay native obligations.

Nothing in this change was run by its author. The verification node owns every command listed above.
