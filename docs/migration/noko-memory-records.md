# Workflow memory records

First design only. Implementation requires explicit approval from read-only design review.
All checks remain open. The reference is Rust at `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
Use the intersection of catalog_rows, maintenance option parsing and the memory handler.
Use store/records and store/history for transaction semantics.

## Invariant and ownership

One database binds one memory ID. Each positive record ID has exactly one immutable workflow,
optional node and registration instant. Every link resolves inside that database and workflow.
Every visible record equals its current immutable snapshot. One accepted write adds exactly
one snapshot and advances revision once. A refused request changes no durable state.
Every query observes one committed state and records access only for selected records.

* `odin/memoryrecords` owns typed commands, canonical values, authorization, write decisions
  and query admission. Keep it free of IO, CLI, SQLite and providers for external replay.
* `odin/memoryrecords/store` imports that policy. It owns private paths, clock, Hako handles,
  schema and transactions. Revalidate public inputs even for direct callers.
* `odin/memoryrecordcli` owns strict argv decoding and rendering. Compose at the existing
  `odin/cmd/noko` memory branch. Keep `memorycli.run(args[2:], ...)` intact for raw commands
  and pending snapshot work. Leave raw memory, operator inventory, other routes, evidence,
  dependencies and gitlinks untouched.

Borrow argv and request slices through return. Copy SQLite columns before stepping.
Return one caller-allocated result with one destroy operation. Free partial results on error.
Finalize statements, roll back pending work and close handles on every exit. Check allocation,
byte sums, signed counters and C length conversions before use.

## Dispatch and wire contract

Select a typed Raw, Record, Help or Reject before stdin or store access. For `update`,
evaluate both pure grammars on the complete argv. Use the existing public `memorycli.parse`
for raw validity. Accept exactly one success. Preserve standalone raw help. Reject mixed,
ambiguous or incomplete forms. Never retry another route after an error. Pass other raw
verbs through unchanged. Only the seven named verbs can enter record handling.
For example, these forms must reach different owners in a disposable fixture.
Use the ID returned by save and a raw stream already at version one.

```sh
noko memory update m --memory-root "$DIR" --workflow-id w --record-id "$ID" --payload-json null
printf beta | noko memory update --store "$RAW" --scope w --key k --expected 1 --delivery d2
```

Require `noko memory VERB ID --memory-root DIR` with one positional ID. Allow options
around ID and nonempty attached values for valued options. Reject flag tokens as missing
values, extra positionals, unknown flags, repeated singletons and valued booleans.
Standalone verb help has no effects. Require `--workflow-id` except for metadata.
Only the following additional options apply.

| Verb | Accepted options |
| --- | --- |
| save | Require `--payload-json`. Allow `--node-id` and repeated `--tag`, `--related-id`, `--file`. |
| update | Require `--record-id` and `--payload-json`. Allow repeated tags, related IDs and files as on save. Allow bare `--clear-files` only without files. |
| load, search | Optional `--record-id`, `--limit`, `--max-payload-bytes` and repeated `--match`, `--tag`, `--related-id`. |
| tags, related-ids | Optional `--record-id` and `--limit` only. |
| metadata | No additional options. |

Reject `--payload-file` to avoid arbitrary reads. File values are inert strings.
Reject `--all-workflows`, `--registered-at`, `--history-retention`, `--offset`, `--sort`
and query payloads. Reject ignored metadata filters. These restrictions include deliberate
narrowing of Rust. No implicit home root or record stdin.

Use binary equality without normalization. Memory IDs match `[A-Za-z0-9_-]{1,128}`.
Require nonblank UTF-8 workflow, node and tag values through 256 bytes each.
Bound file strings at 1024 bytes and each repeated field at 128 items unless stricter below.
Reject NUL, invalid encoding and over 2,000,000 argv bytes. Require canonical positive
decimal IDs and limits through signed i64 maximum.

Accept one strict JSON value through 1,000,000 bytes before and after encoding,
depth 64 and 100,000 values. Accept null, booleans, strings, signed i64 integers,
arrays and objects. Reject fractions, exponents, overflow, duplicate decoded keys,
invalid surrogate pairs and trailing data. Encode zero uniformly. Sort decoded object
keys recursively by UTF-8 bytes. Preserve array order and duplicates. Use compact UTF-8,
escape quote and backslash, use standard short control escapes then lowercase Unicode
escapes for remaining controls. Apply the same codec on read. Reject noncanonical storage.

Success writes one JSON line and exits 0 with empty stderr. Writes return the Rust record
in field order `recordId memoryId workflowId nodeId registeredAt tags relatedRecordIds files payload`.
Absent node is null. Keep version and revision in storage. Queries return recursively
sorted objects with one array under `records`, `tags` or `relatedIds`. Metadata returns
`databasePath` from the verified open database and `memoryId` from its identity row.
Missing metadata fails. Never echo a guessed path as success.
Usage errors exit 2 before IO. Store errors exit 1. Emit bounded diagnostics without
payloads and no success bytes on refusal. Prepare output before commit and publish after
commit. Report output failure separately since it cannot undo a commit.

## SQLite boundary

Support only a new private format at `DIR/ID.sqlite`. Require an existing private,
owner-controlled absolute directory and a complete path through 1024 bytes.
Reject traversal, aliases, links in any component, hard-linked files, special files
and unsafe sidecars. Use anchored no-follow checks, SQLite NOFOLLOW and identity
checks under a cooperating owner lock. Refuse unsupported filesystems or uncertain
identity. Assume no hostile replacement inside the private root. Workflow is an
explicit scope supplied by the trusted local caller. It grants no OS authority.

Use pinned local Hako SQLite only. Require SQLite 3.37 or later with STRICT tables,
foreign keys enabled, defensive mode, trusted schema off and extension loading disabled.
Use bound parameters, DELETE journal, full sync and bounded busy waits of five seconds.
Use `length(CAST(value AS BLOB))` for UTF-8 bytes without requiring newer octet_length.
Check header and format before writable access. Validate exact schema, indexes, constraints,
identity and versions again inside the serving transaction. Reject extra objects including
triggers and views. Never initialize an existing empty file. Refuse corrupt, foreign,
raw, Rust v7, v8, pre-index and unknown layouts without repair, backfill or migration.
Rust v8 permits mixed entries and optional lookup tables. A version number alone cannot
identify compatible data. Legacy file import and snapshot invalidation remain open.

Only save without links may create. Serialize creators using the private directory lock.
Publish a fully committed private sibling exclusively and atomically. Clean only owned
scratch on failure. Recheck the winner under lock. Never replace an existing database.
Use application ID `0x4e4b5243`, user version 1 and these STRICT relations.

* Identity has one checked singleton key, memory ID and last allocated ID.
* Records use integer primary key, workflow, nullable node, UTC registration, canonical
  payload, tags, related IDs and files. Index workflow then descending registration and ID.
* Versions key by record and version. Store nullable parent and full canonical record JSON.
  State keys by record with current version, last version and revision. Enforce record,
  parent and head references. Access rows store record ID and reference time.

Use one immediate transaction for validation, decision and effects. Hold the directory
lock through publication or close. Check exact owner and
optional caller node constraint against persisted data. Resolve each link before allocation.
Existing self-links on update are allowed. Never infer ownership from a tag or link.
Save allocates last ID plus one starting at one. Use trusted UTC RFC3339 with fixed
microsecond precision and Z. Reject invalid clock values. Allow ties. Order writes by
counters independently of clock movement. Update preserves ID, owner, node and registration.
Replace payload, tags and links. Omitted lists become empty except files, which default
empty on save and survive update until replaced or explicitly cleared.

Start version and revision at one with null parent. Even identical updates append
last version plus one with current as parent, advance current and last and increment
revision. Keep the high water mark across future head moves. Validate head content,
identity, types, counters, affected row counts and references. Reject overflow, missing
history or disagreement. Never synthesize prior versions. Later version reads, restore,
undo and redo own their commands and optimistic revision checks.

## Selection

Missing database under a valid root and absent or foreign record IDs return empty query
arrays. Distinguish absence from IO errors. Select by exact workflow and optional ID
before scanning. Order by registration descending then numeric ID descending.
Use one snapshot for sizes, data, policy, projection and access rows.

1. Default limit 30, range 1 through 100. Charge every visited candidate before filtering.
   Fail on row 1001, over 10,000,000 cumulative bytes or over 1,000,000 per row.
   Sum stored bytes of payload, tags, related IDs, files, node and timestamp before fetching.
   Null node costs zero. Enforce the row ceiling on writes too.
2. Require any requested tag and any requested related ID within their respective groups.
   Empty groups pass. Then enforce `--max-payload-bytes` per payload from 1 through
   1,000,000 with default 1,000,000. This also bounds the haystack.
3. Match any supplied pattern against canonical payload text including keys.
   Admit only nonempty literal regex fragments consisting of Unicode letters, digits,
   ASCII space, underscore or hyphen. Use case-sensitive linear substring search per
   pattern. Cap at 32 patterns of 1024 bytes each. Reject all others before opening.
   Never expand globs or reinterpret regex syntax. Rust Regexpx uses a 1,000,000
   backtrack limit. Lookaround and backreferences remain unsupported.
4. Stop at the result limit. Project sorted distinct tags by UTF-8 bytes or IDs numerically
   only from that page. Bound buffered output at 16,000,000 bytes. Never truncate.
   Insert one reference per selected record with one shared clock sample, including
   projections. Errors discard the whole page and roll back every reference.

## Acceptance and integration

Add `verify:memory-records` to `mise.toml` and the test aggregate following
`verify:memory-history`. Keep that gate unchanged. Use small shared fixture helpers,
pinned mise tools, Raven builds, package checks and `build:hako-sqlite`.
Fail on missing prerequisites, skipped mandatory cases or incomplete logs.

* Run real checked debug and `-o:speed` binaries in fresh processes on disk. Adapt
  `memory_catalog_operations_execute` with explicit root. Capture returned IDs, reopen,
  compare exact UTF-8 bytes and independently inspect SQLite snapshots and references.
  Exercise both update forms, raw history and diff, reordered flags, attached values,
  help, mixed forms, missing values and every refused flag. Count store and stdin calls
  on invalid input. Assert zero and compare directory contents and database bytes.
* Adapt `reopened_workflow_records_match_regex_and_preserve_legacy_rows` and
  `search_text_uses_sorted_keys`. Distinguish nested key order, escaped duplicates,
  malformed JSON, non-ASCII, literal hits and misses, invalid `[`, glob, lookaround
  and `(abc) \1` refusal. Keep full regex parity open. Check file preserve, replace
  and clear, wrong owner and node, missing and foreign links, duplicate tags and links,
  equal timestamps, IDs 2 and 10, AND across groups, OR within groups and filtered ID misses.
* Probe below, at and above limits. Include filtered oversized payloads, early stop
  before row 1001, late scan failure, projection after paging and no-result success.
  Race creators and owners, reopen after interrupted writes and interleave reads with
  updates. Check unique IDs, complete versions, unchanged unrelated rows and no torn pages.
  Adapt history pruning and stale head cases to high water and parent checks.
  Treat historical v7 migration and pre-index backfill fixtures as unchanged refusals.
* Exercise foreign headers, copied identity, spoofed schema, links, read and step errors,
  malformed stored fields, lock contention, counter exhaustion and injected allocation,
  statement and commit failures. Check rollback and cleanup with fatal bad-memory checks.
  Compile an external consumer, reject private imports and check transitive dependencies
  with the package helper. Verify linked Hako and absence of system SQLite fallback.
* Run a pinned Lean proof over natural counters bounded by signed i64 maximum.
  Given a positive current at most last and a valid owner, prove accepted update has fresh version
  greater than every retained version bounded by last, parent equal to current and
  revision increased once. Prove mismatch or exhaustion leaves state unchanged.
  No admits or new axioms. Check native boundary vectors separately.
* Model two owners, links, file modes, head moves, budgets and rollback in Quint.
  Require deterministic witnesses for success and each refusal. Replay init and every
  action through public production decisions from decoded inputs only. Compare outcomes,
  IDs, owners, files, versions, parents, counters, selected order and references.
  Require targeted mutants dropping owner checks, clearing omitted files, reusing current
  plus one, reversing ties or charging only hits to diverge at the intended step.
  Keep seeds and minimized failing traces. Neither proof covers native SQLite atomicity.

Use only synthetic offline fixtures. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR,
TMP and TEMP with separate data and scratch directories. Clean only that run.
Keep builds and traces separate under `.raven`. No real workspaces, credentials,
providers, network, UI or external services.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:memory-records ::: verify:memory-history`.
Record complete log paths and final exit statuses. The coordinator runs `mise run test`
on integrated sources. Keep incomplete controls failing. Approval and passing scoped
checks do not establish full migration parity.
