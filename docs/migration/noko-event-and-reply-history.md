# Read historical events and replies

First design. Both operations remain open. Require explicit approval from independent read-only design review before implementation. Reviewers record findings and verdict only.

## Scope and integration

Target only `Cli.events.list` and `Cli.events.replies`. The reference is Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Use `services/events.rs` and `events/operations.rs` for CLI behavior, `noko-events/src/{contract,receipts}.rs` for receipts and `noko-store-sqlite/src/inbound_receipts.rs` for summaries.

* Insert one early conditional at the top of the existing exact events branch in `odin/cmd/noko/main.odin`. Call a new sibling host helper only for list and replies. Preserve every original line in order, including the fallback to `events_main`. Never search arbitrary argument values for a verb. Preserve native init, receive, replay, deliver, ack, help and errors. Leave schedules, catalog, GraphQL, operator registrations and dependency pins alone.
* The host borrows argv, parses, resolves paths and renders. Use the public `localconfig` root validation boundary. Rust `config_paths.rs` resolves `paths.event_root` and `paths.database`. Current Odin settings expose only run store and artifact root. Neither identifies historical data. Require one explicit `--local-root BASE` for these offline reads until those settings exist. Use the Rust base defaults `BASE/events/receipts.jsonl` and `BASE/sessions/runtime-message-log.sqlite`. Resolve only the requested input. Never infer a home, initialize a profile or fall back after refusal. Automatic discovery and custom split paths remain gaps.
* `odin/eventhistory/policy` owns pure admission, selection, ordering, outcome and publication decisions. Keep it free of storage, CLI and provider imports. `odin/eventhistory` owns synchronous list and replies APIs with separate private JSONL and Hako readers. Keep SQL, handles, decoding and descriptor helpers private. Neither package imports the native ledger, transport, host or tests.
* Borrow paths through return. Copy SQLite values before stepping. Return a complete caller-allocated snapshot with one destroy operation or an empty failure result. Check arithmetic and allocation before copying. Subtract Odin lengths as int before conversion to size_t. Close descriptors, locks, statements, transactions and scratch on every path.

## CLI contract

Route exact leaves `noko events list` and `noko events replies`. Accept separate and nonempty attached long values. Reject extra positionals with `invalid event command arguments`. Match scanner errors for missing values and `invalid option` for empty attachments. Validate values before duplicate detection. Report `unknown option --NAME` and `duplicate option --NAME`. Keep removed flags including `--event-root` and `--session-store` invalid.

* Default limit is 100. Parse decimal u32 as Rust does. Require 1 through 1000 inclusive at both boundaries. Report `--limit must be between 1 and 1000` for invalid syntax, overflow or range.
* Accept status dispatched, skipped or failed. Otherwise report `invalid event status`. Validate on both verbs. Filter only list. Accept output json, jsonl, text or table. Otherwise report `invalid output format`.
* Preserve shared parser options. Scope accepts project, user, all or auto, else `invalid scope`. Accept event-file, file, mock-scenario and runtime-environment-channel values and bare read-only and dry-run flags without using them for reads. Leaf help exits 0 before storage. Usage exits 2 before storage.
* Success exits 0. Sort object keys recursively, including payload objects. Preserve array order. Emit compact UTF-8 JSON with a final newline. JSON wraps the array under `events` or `replies`. JSONL prints one unwrapped object per line and zero bytes for no rows. Default, text and table all print the bare array, including `[]`.
* Storage, validation and resource failures exit 1 with a bounded diagnostic on stderr. Never include file bytes, SQLite messages or payloads in errors. Keep stdout empty until all checks and serialization succeed. Check output writes and report failure if the sink breaks. Already written bytes cannot be recalled.

## Snapshot invariants

Require an existing absolute private base. Walk components from a trusted descriptor without following links. Reject traversal, unsafe ownership or modes, linked leaves and nonregular inputs. Inspect before opening, use nonblocking no-follow opens and compare descriptor and named identities. Bound lock waits. Recheck identity, size and change metadata through publication preparation. Refuse races, short reads, growth and unverifiable snapshots. Never create, fix, migrate or delete anything on read.

**List.** Only confirmed absence of the receipt path beneath an admitted base gives empty success without creation. Hold a shared lock during the stable read. Enforce the historical 64 MiB cap before and during reading with an extra-byte probe. Split on LF. Ignore only zero-length segments. Accept a complete last record without LF. Validate every nonempty record, including filtered rows and rows later evicted from the window. Bound scratch per record and reuse it. Retain only a sliding window of the most recent matches with capacity equal to the limit. Once full, each new match evicts the oldest retained match and releases its storage. Publish the window from newest to oldest. Bound nesting and total allocation. Fail on exhaustion without truncating data.

Require UTF-8 and one complete typed JSON object per record. Reject missing, duplicate known or mistyped fields, invalid numbers, unknown kinds and trailing garbage. Follow Serde for ignored extra struct fields. Rebuild the typed output. Keep the exact snake_case names.

* Require string `receipt_id`, `event_id` and `rule_id` plus objects `envelope` and `outcome`.
* The envelope requires string `source_id` and `event_id`, signed i64 `occurred_at` and present `payload` of any JSON type including null. Preserve both event IDs independently and preserve nested data.
* The outcome tag is `kind`. Lowercase `dispatched` requires string `session_id`. Lowercase `skipped` and `failed` require string `reason`.

The result is the last limit matches of the physical log, returned in reverse physical order. In list notation this is `take limit (reverse (filter p xs))`. This follows the reference, which filters, reverses and then truncates. Match all when status is absent. Never sort by time or deduplicate.

**Replies.** Use pinned Hako SQLite only. Open the existing verified file read-only without create. Use a single consistent read transaction and memory-only scratch. Prevent path substitution and sidecar writes. Refuse unsupported journal or WAL states if a committed snapshot cannot be guaranteed. Never ignore a live WAL with immutable mode. Refuse missing databases, missing or old schemas, views in place of the table, corruption, busy timeout and invalid selected column types. Check step through completion and finalize before publishing.

Read only `workflow_inbound_receipt_state`. Bind the validated limit after `ORDER BY created_at DESC, rowid DESC`. Compare signed 64-bit keys. Keep distinct rows even with equal receipt strings. Emit exactly string `receipt`, nullable string `session_id`, string `state`, i64 `created_at` and nullable i64 `delivered_at` and `terminal_at`. Emit explicit nulls. Never select origin, workflow, message bodies or unrelated data for output.

| Stored outcome | Summary state |
| --- | --- |
| pending | claimed |
| delivered | delivered |
| rejected or no_effect | rejected |
| uncertain or any other text under the historical SQL ELSE | dispatch_started |

Use the stored outcome alone. Missing outcome support is a schema failure. Never reconstruct outcomes from timestamps, the claims table or native durable ledger data. Live dispatch, replay, schema upgrades and recovery remain outside this read contract.

## Acceptance after approval

Add only `verify:event-reply-reads` to the mise test aggregate. Follow `verify:event-delivery` conventions. Preserve every current task, proof, ODIN flag, Sonnet 5.6 setting and Hako pin. No Turso. Fail closed on missing pinned tools, unavailable checks or incomplete evidence.

1. Build the real CLI and independent importing consumer in debug and `-o:speed`. Exercise both APIs and both CLI leaves with varied synthetic fixtures. Check allocator tracking, failed allocation, cleanup and repeated calls. Check transitive imports with the package helper. Require host to reader to policy linkage. Compile a valid consumer then require a separate private-helper import to fail specifically for visibility. Check native linkage and reject fixture constants or test-only result paths in production.
2. Compare subprocess exit, stdout bytes and stderr for every format, empty and absent log, empty table, help, unknown and removed flags, extra arguments, duplicates, invalid status, scope and output, missing values and limits 0, 1, 1000, 1001, negative, malformed and overflow. Use over 1000 rows to distinguish default and maximum. Assert that both keep the newest rows in newest-first order. Pin native help and routing including option values named list or replies.
3. Reproduce `cli_events.rs` with skipped one then failed two and three. Failed with limit 1 returns three. The upstream test asserts only the count and outcome kind, so assert the receipt ID too. Failed with limit 2 returns three then two. Exercise dispatched, repeated IDs, reversed times, escaped Unicode, nested arrays and sorted objects, null payload and i64 edges. Reject wrong case, missing nested fields, wrong variant data, whitespace-only lines, bad UTF-8 and corruption after the window fills, in an evicted row or in a filtered row. Probe exactly 64 MiB and one byte over.
4. Seed a committed SQLite fixture with the historical rowid table and composite primary key on origin, workflow and receipt. Include the migrated outcome column with default uncertain and nullable terminal time. Reproduce `inbound_receipts_list.rs` with tied one, two, three returning three then two. Add a newer timestamp with lower rowid. Exercise all mapping branches, null versus zero, ignored valid reply status and matching receipt IDs across independent sources. Assert unrelated sentinel values never escape. Test rollback, missing columns, bad types, late failure, locks and corrupt files.
5. Probe symlink components and leaves, FIFO under timeout, unsafe roots, replacement and concurrent change. Assert zero partial output. Compare bytes, metadata excluding access time and directory inventories before and after repeated success and refusal. Restore only fixture-owned inputs and require successful reread. A native ledger alone cannot satisfy replies.
6. Run a warning-free Lean proof beside policy without placeholders or new axioms. Define the streaming selection as a bounded tail window over matches. Prove by prefix induction that the reversed window equals `take limit (reverse (filter p xs))`, including eviction after saturation. Prove the signed pair comparison agrees with descending lexicographic order and the inclusive limit guard agrees with the domain. Exercise executable definitions on boundary and tie witnesses. These results cover comparisons only.
7. Model idle, admitted, scanning, complete, published and refused in Quint. Track operation, inputs, status, limit, retained tail window, newest-first event output, reply keys and mapped states, snapshot validity, error and visible rows. Refusal exposes no rows. Publish only after stable completion. Reset between requests. Use deterministic witnesses for missing log, invalid args, late corruption, replacement, missing schema, ties, no_effect and restored success. Replay decoded inputs through public production decisions from a separate package. Compare initialization and every observable after each step. Use a witness with more matches than the limit. Require divergences for truncate-before-filter, first-match selection, forward-order output without the reverse, early publish, reversed tie, wrong no_effect and off-by-one mutants. Restore clean replay. Avoid reserved identifiers and parenthesize action predicates.

Use isolated foreground fixtures only. Resolve the build root with `python3 -B scripts/odin_paths.py` before changing HOME. Use a private `mktemp` run beneath that root for TMPDIR, TMP and TEMP per AGENTS. Keep fixture scratch, HOME, XDG and databases in private checkout Raven runs. Separate builds, traces and scratch. Clean only owned paths. Preserve minimized replay regressions under tests. No real homes, messages, credentials, providers, services, network, UI or external processes beyond owned tools and test children.

## Verification handoff

The verification node owns these foreground commands. Record final exit status and complete log path for each. The coordinator runs `mise run test` on integrated sources.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:event-reply-reads ::: verify:event-delivery
```

No builds, proofs or tests ran during design. Report actual CLI, consumer, model and theorem coverage separately after verification. Keep unsupported storage states and configuration gaps explicit. Require independent final review before closure.

## Implementation notes

The code is written. The implementer could not run the compiler or any check, so nothing below counts as verified until the gate passes. Both operations stay open until then and until final review.

* `odin/eventhistory/policy` holds the pure decisions. `odin/eventhistory` holds the two readers. `odin/cmd/noko/events_history_darwin.odin` is the host. `main.odin` gains one line.
* `odin/eventhistory/check.py` is the gate behind `verify:event-reply-reads`. Process fixtures are in `tests/event_reply_reads/check.py`. The consumer is `tests/eventhistory_consumer`.
* A rollback-journal database is opened read-only under SQLite locks. A write-ahead database without a WAL file is copied into memory with its two header version bytes set to rollback. The file on disk is not changed.

## Remaining gaps

* `--local-root` is required. There is no configured or automatic discovery of the event root or database, and no split custom paths.
* A write-ahead database with any `-wal` file is refused, including while a historical process holds it open. A write-ahead image above 256 MiB is refused.
* One receipt record is limited to 2,097,152 parsed values and 127 nested levels. Retained rows are limited to 128 MiB.
* Only the exact third argument selects these reads. Options placed before `list` or `replies` still reach the native parser.
* The historical argument scanner source is not in the reference data. The messages `option requires a value` and `option value looks like an option` are not confirmed against it. Leaf help text is new because it names `--local-root`.
* A repeated key in a payload keeps its last value. Extra struct fields are ignored but must still be valid JSON with finite numbers.
* Live dispatch, replay, schema upgrades and recovery are not covered.
