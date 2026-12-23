# Local routine registry

First design only. Implementation requires explicit approval from independent read-only design review. No gate has run for this plan.

## Checked scope

At `a5e62e1`, the registry compared the old record and coordinated cron source and binding files. SQLite preserved owner and filtered before ordering by ID and limiting. GraphQL generated the ID and mapped two reads and five mutations. CLI enable and disable shared the status mutation. The old registry could reactivate a completed row and clear its note. This migration makes completion terminal and replaces enable with `set-status active`.

Only registry intent is durable. Active means eligible for simulation. Never create event files, register schedules or services, start or cancel work, send messages or change catalog activation. Instruction, time zone and bot ID are stored and reported but never interpreted. Reject deactivation, remote stores, working directory overrides and unsupported schedules or policies. No machine transport, workflow policy inheritance, run accounting or background delivery is wired. Never report a simulated decision as an effect.

## Ownership and authority

* `odin/routine` owns pure validation, transitions and overlap decisions. Replay imports this API. Keep clocks, SQL, transport, providers and command parsing out.
* `odin/routine/store` holds the package `routinestore`. The name is unique in the combined CLI because `odin/workboard/store` already declares `store`. It owns one synchronous operator API for both surfaces. Follow `odin/eventstore` for private Darwin handles and Hako's pinned SQLite archive. Keep SQL, schema and transaction helpers private. Borrow inputs through return. Copy columns before stepping or finalizing. Return caller-allocated snapshots with one destroy operation. Unwind partial allocations, statements, transactions and descriptors on every exit.
* `odin/cmd/noko` composes the clock, catalog reader, CLI and shared one-shot host. Keep schema and typed admission with the existing flowapi conventions. Borrow request storage only during admission. Copy bounded inputs before arena release. Keep `odin/operator` value-only.
* Require an absolute private `--routine-store ROOT`. Pin a no-follow directory walk and bind the store to its device, inode and effective owner. Require owner-only directory and files with modes 0700 and 0600. Check database and sidecar identities, types and link counts. Reject unsafe ancestors, replacement, shared files, corrupt schema and unsupported platforms. Only create may initialize an empty prepared directory. Never repair on read. Assume cooperating local owners and working SQLite locks and sync.
* For create require `--workflow ID` and a CLI-granted catalog snapshot token. Use `catalog_read_root`, the existing config and store pair, `catalog.open` in Existing mode and `catalog.select_head_plan_inputs` with local read authority and empty inputs. Match ID, authority and live sequence. Persist the snapshot and both selected digests. Require the same selection on reactivation and before returning eligible. Refuse missing, deleted, damaged, stale or unapproved definitions and unmet inputs. Hold the catalog owner through the dependent decision and commit. Acquire catalog before routine writer. Close the owner and finish each selection once. Never grant run rights. Inspect, disable, complete and delete remain possible after head loss.

## Operations

Use `noko routine ACTION`. Require a generated ID as target after creation except on list. Return the committed record and decimal revision on success. Delete returns the removed record and deletion revision. Both adapters use the same fields and failure classes.

| CLI action | GraphQL root | Decision |
| --- | --- | --- |
| create | createRoutine | Require nonblank name and task, approved workflow and exactly one schedule form. Accept optional completion criteria and overlap. Start active at revision 1. |
| inspect | routine | Return one owned live record. |
| list | routines | Read one snapshot. Filter by owner, optional exact status and workflow. Order by binary ID ascending then limit to 1 through 1000, default 1000. |
| disable | setRoutineStatus | Change active to disabled. |
| set-status | setRoutineStatus | Allow active to disabled or disabled to active only. Reject completed as a target. |
| set-overlap-policy | setRoutineOverlapPolicy | Replace policy and caps together or explicitly clear both. Allow active and disabled only. |
| complete | completeRoutine | From active or disabled, freeze optional note and completion time. Criteria are descriptive. |
| delete | deleteRoutine | Tombstone any live status. Hide it from both reads. Never reuse the ID. |

Persist immutable owner, opaque unique ID, name, task, normalized schedule, workflow link, criteria and creation time. Persist status, nullable override and caps, update time, completion time and note, and revision. Reject blank required text, invalid UTF-8, embedded NUL, overlong fields and malformed IDs. Bound name to 256 bytes and task, criteria and note to 4096 bytes each. Use catalog ID rules for workflows. Validate stored rows before projection. Never expose owner or filesystem details. Foreign and absent targets look identical.

### Time and overlap

Use one host UTC sample per new decision. Inject an explicit instant in tests only. No SQL clock, client clock or environment override. Use checked Unix milliseconds from 1970 through year 9999. Accept only canonical UTC dates with millisecond precision at text boundaries. Reject invalid calendar days, leap seconds, trailing bytes, backward updates and overflow. Creation sets both times equal. Every edit sets updated time. Only completed rows have completion time, equal to updated time. Only those rows may have a note.

No public cron evaluator was found in this checkout. Use the shared checked schedule domain when integrated. Limit this lane to UTC minute steps that divide 60, including `--every 30m` and equivalent `--schedule "*/30 * * * *"`. Normalize both to the same step. Reject zero, signs, fractions, unsupported zones and other expressions. For period P milliseconds the first due instant strictly after anchor A is `(A div P + 1) * P`. Anchor at creation or reactivation. Preserve that anchor across policy edits. Simulate due only at or beyond that boundary for active, approved rows. Check all products and additions. Do not implement a tick loop or advance a cursor.

Persist the anchor. Offer simulation as an optional inspect projection with explicit unsigned 32-bit active and queued counts. Return ineligible with unchanged counts before due or outside active status. Fail closed on catalog error. Return decision and next counts without writing. A cleared override defaults to skip. Accept exactly `skip`, `cancelRunning`, `queue` and `concurrent`. Require positive u32 caps only on the matching policy. Reject caps alone, conflicting clear, unknown policies and irrelevant caps. This tightens historical cap handling.

* Skip starts one when idle and skips when busy. CancelRunning starts one when idle and proposes replacement with one when busy.
* Queue starts one when idle. When busy, enqueue below the cap, otherwise reject full without change. Default cap is one.
* Concurrent starts below its optional cap and skips at or above it. Preserve historical saturating increment when uncapped at u32 maximum.
* Simulated finish at zero does nothing. Otherwise promote one queued item without changing active count, or decrement active when empty. This never completes the routine.

### Commit and retry

Require a CLI-supplied request ID on every write and `--expected-revision` on existing targets. Create expects absence. Bind a durable receipt to owner and request ID. Compare the entire normalized command including target, grants, expected revision and optional values. Exclude generated ID and sampled time. An exact authorized retry returns the original result even after restart or deletion. Changed reuse conflicts. Check receipts before stale state or live head checks. Recheck under the writer after any preliminary lookup.

Use one immediate SQLite transaction. Check owner and expected revision, apply the pure decision, guard the affected row count and insert the receipt atomically. Generate a fresh ID under a unique constraint. Never upsert on collision. Increment signed 64-bit revision exactly once per accepted change. Reject exhaustion. Fresh repeats of completion, same-state edits and stale writes fail without changing any field. Completed rows permit only deletion. Roll back on validation, allocation, contention or write failure. On uncertain commit reopen and reconcile by receipt. Report unknown if unresolved. Lost output never reverses a commit.

## Local transport

Use `routine serve --routine-store ROOT --once` with exactly one of `--read` or `--mutate ACTION`. Freeze the target, write request ID, expected revision and catalog token where applicable at launch. Read permits inspect and list only. Mutation permits only the selected edit. Bind disable to disabled. No request can supply roots, owner, grants, time, snapshot or revision. Match target and workflow against launch scope. Reject missing, duplicate, unknown or misplaced flags before stdin, bind or store access. Help exits 0 offline. Usage exits 2. Operational errors exit 1 with bounded redacted diagnostics.

Reuse `oneshot_darwin.odin`, runtimesession and pinned odin-graphql. Require a fresh bearer of 64 lowercase hex digits plus LF and EOF on noninteractive stdin. Use only synthetic tokens in tests. Bind ephemeral IPv4 loopback. Announce only the GraphQL URL. Require one exact Host and one matching Authorization header. Bind the principal to the private launch owner. Reserve one attempt before transport. Denial, malformed framing and disconnect consume it. Preserve the 60 second deadline and 61 second hard stop.

Follow control admission with a side-effect-free typed probe. Enforce 32 KiB body, 8 KiB document and 64 KiB encoded response limits. Require one operation and one included root after expansion. Reject aliases, merged duplicates, skipped siblings, batches and subscriptions. Validate all coercions and authority before dispatch. Dispatch once. Prepare the complete bounded result before commit. Reject oversized projections without partial data. Return 401 on failed identity and sanitized GraphQL errors with no data on refusal. Release both success and failure buffers exactly once.

### Wire shape

This section replaces the flat draft arguments and string caps. See [noko-routine-owner-payload.md](noko-routine-owner-payload.md).

* Queries are `routine(routineId, routineStoreRoot, active, queued)` and `routines(filter)`. The filter has `status`, `workflowName`, `limit` and `routineStoreRoot`.
* Each mutation takes one `input` object named after its root, such as `CreateRoutineInput`.
* A query answers `routine` or `routines` with `errors`. A mutation answers `accepted`, `routine`, `diagnostics` and `errors`.
* A record uses `routineId`, `workflowName`, `maxQueuedRuns` and `maxConcurrentRuns`. Status values are `ACTIVE`, `DISABLED` and `COMPLETED`. Caps are GraphQL integers. A stored cap above that range is refused and never truncated.
* `routineStoreRoot` and `eventRoot` are accepted by the schema and refused. The launch line owns the store.
* A refusal carries `extensions.code` and `extensions.reason` with a fixed message.
* Stdin carries the bare token line for the local owner at Operate scope. The other form is four lines holding `noko-routine-credential-v1`, the token, the owner ID and `read`, `operate` or `admin`.
* Read allows queries. Operate also allows writes to owned rows. Admin also crosses owners and keeps the stored owner.

## Acceptance and integration

1. Add `verify:routines` to `mise.toml` and append it to the test aggregate. Retain `noko:raven`, `verify:packages`, `build:hako-sqlite` and `verify:discovery`. Use pinned tools and Raven builds run. Fail closed on missing prerequisites. Separate binaries and ITF traces under `.raven`. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"`. Isolate HOME, TMPDIR, TMP and TEMP there. Clean only that run. Use synthetic fixtures and foreground children with bounded waits and reaping. Only ephemeral local test requests may use sockets. No personal data, live credentials, providers, UI or outside services.
2. Build and run real debug and `-o:speed` binaries in both suites. Import a synthetic `example` workflow through catalog CLI. Create `--name parity --task "synthetic task" --workflow example --every 30m` with private store and grants. Capture ID. Compare every field through reopen, filtered list, disable, reactivate, set and clear queue, complete with note, inspect and delete. Exercise all seven roots over actual HTTP in each build. Cross-read CLI and GraphQL writes. Verify unchanged catalog and zero event or launch effects.
3. Cover unknown attached arguments without echo, conflicting schedules, invalid leap days, leap centuries, month rollover, exact due and one millisecond before, maximum timestamps, all cap edges and promotion. Check limit 0, 1, 1000 and 1001 with mixed owners before limiting. Test wrong catalog authority, changed head, duplicate ID, terminal edits, root replacement, bad bearer, wrong grant, request overrides, duplicate roots and response overflow. Assert zero dispatch on admission failure.
4. For GAP-STATE-03 verify update and deletion after reopen. For GAP-P711G-01 prove a failing insert trigger was reached and its detail stayed private. Fail receipt insertion after row change and verify neither survives. Race barrier-synchronized separate processes on one revision and on one request ID. Require one committed change, stale conflict for distinct contenders and identical receipts for duplicates. Stop before and after commit, lose replies, restart and retry altered and exact requests. Compare durable rows and receipts independently.
5. Run vetted Odin tests with bad-memory failure enabled. Exercise allocator failure, cancellation, descriptor balance and output failure. Build a separate public consumer. Use `deps.py` to require the pure package in replay and exclude store, cmd, flowapi, Hako, GraphQL and providers there. Check private helpers are inaccessible and verify pinned SQLite linkage in each binary.
6. Run Raven Lean prove on a package-local theorem over reachable histories. Prove completion fixes time and note until deletion, tombstones never revive, and refusal or replay leaves state and revision unchanged. Prove accepted edits advance once under the checked bound. No holes or new axioms. Atomic storage and truthful grants are native assumptions.
7. Check an independent Quint model with seeded runs and named deterministic ITF witnesses for each transition, refusal, retry, restart, rollback, due boundary and overlap branch. Record init, operation and all inputs. Replay through public production decisions from a separate package. Compare every observable and effect at init and each step. Never copy expectations into actual state. Require witnesses to kill terminal reactivation, stale acceptance, double increment, failed rollback, early due and inclusive queue admission mutants. Keep seed and failing trace. Shrink and replay genuine regressions before checking them into tests.

Keep dispatch in one routine branch before fallback. Append one contiguous symbolic block in `odin/operator/operator.odin` in table order above followed by serve. At merge place it after the integrated tail, currently `Serve_Generation` at 99. Derive the base from that predecessor. Preserve every earlier ordinal. Extend group rendering, help, operator tests, `tests/operator_consumer` and `odin/operator/tests/check.py` together. Assert the entire previous prefix and unique new IDs in both directions. Preserve sibling task entries, proof gates, gitlinks, model policies and tracked inventories.

Verification owns `git diff --check HEAD` and `mise run --jobs 1 verify:routines`. Record each final exit status and complete log path. Incomplete evidence stays open. The coordinator runs `mise run test` on integrated sources.
