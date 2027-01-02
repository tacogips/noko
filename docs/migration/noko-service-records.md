# R6 private workflow records

First design for [service records](service.md#records). All checks are open.
Require explicit approval from independent read-only design review before edits.
Use the indexed Rust fixtures at a5e62e1 as data. Range numbers below refer
to the two files in `ODIN-HANDOFF-servicerecords-index.md`.

## Ownership

* `odin/memory` already decides expected parent, live state, deletion and
  signed 64-bit exhaustion. Reuse `memory.decide` with an empty receipt for
  fresh mutations. Keep R5 receipts and history unchanged.
* `memorycli` calls `memory/store` with a root per operation. Its private
  SQLite handles, 128-byte identifier grammar and 65536-byte opaque values
  cannot serve these keys or scans. Follow its checked file and transaction
  rules. Keep separate files and schemas. Hako owns an embedded search
  connection and supplies the pinned SQLite archive through `build:hako-sqlite`.
  Neither provides a scoped process broker.
* Add `odin/records` for typed calls, admission, rendering, query matching
  and pure decisions. Add `records/client` for private IPC and workflow
  dispatch. Only `records/owner` opens the records database. Keep its C API,
  statements, schema and lock private. Compose process modes in `odin/cmd/noko`.
  Keep existing routes, grants, gitlinks and proof gates intact. Leave
  discovery, catalog registration, GraphQL and providers to their owners.

## Authority and lifetime

The trusted host starts one child per private principal store. Pass a held
directory and separate inherited socket pairs for each local client.
Bind principal, workflow, permitted operations and shared scopes once from
trusted launch state. Close unrelated descriptors before dispatch. No public
listener. No ambient authority from a workflow file. Require a bound workflow
call and check the channel grant again at the owner before any lookup.
Never accept SQL, paths, identity or grants from authored data.

Use versioned length-prefixed frames, one outstanding call per channel,
bounded waits and request IDs for cancellation. Cap request bodies at
2100000 bytes and reply bodies at 4100000 including metadata. Check lengths
before allocation. Reject unknown tags, bad versions, duplicate decoded
fields, invalid UTF-8, truncated or trailing data and numeric overflow.
Close a broken channel. Never echo private inputs or paths in diagnostics.
Borrow bytes through return. Copy retained inputs and SQLite columns before
reuse. Return caller-allocated results with one destroy operation. Test failed
allocation and every exit for rollback, statement release, handle closure
and child reaping.

Require a canonical private directory with verified ownership and permissions.
Walk without following links. Pin device and inode. Reject traversal, aliases,
replacement, hard-linked files and unsafe database, lock or journal siblings.
Hold an exclusive process lock before opening through final close. A second
owner fails before recovery. Use fixed names, bound parameters, rollback
journaling and full sync. Let pinned SQLite recover a valid hot journal
before validating schema, integrity and heads. Refuse unrecognized or corrupt
state without rebuilding it. No custom VFS or Swift encoding. Never serve
legacy shared state or cache. Cache eviction and rebuild cannot touch records.

## Checked transition

Identify a stream by principal, resolved scope, record kind and exact key
bytes in separate columns. Default to workflow scope. Allow explicit sharing
only under the channel grant. Use binary ordering and explicit lengths.
Absence starts at zero. A deleted head still carries its positive revision.
Return that fence to authorized typed readers even when the workflow sees
a miss. Never include hidden rows in counts, offsets, lists or queries.

Pin the expected revision before sending a mutation. For historical KV calls
without a revision, bind a fresh scoped observation once per invocation.
Never refresh it on retry. Require explicit expectations for page and
checkpoint updates. Inside one immediate transaction compare the full stream
and expected head. A mismatch conflicts even on delete. A matching delete
of a missing entry returns false without advancing. Map a set to Put on
absence or deletion and Update on live state. Only an accepted change
advances from r to r + 1. Reject exhaustion. Commit value or tombstone,
revision and timestamps together. Preserve creation time on update.
Recreation requires the current deletion fence. Never reset or purge it.

Validate the complete encoded response before commit. Publish success only
after commit. Invalid, denied, stale, too large, busy or cancelled before
commit leaves the old head. Poll during lock waits. On uncertain sync,
commit or lost reply report unknown outcome and reconcile by scoped read
after recovery. Never blindly resubmit. Recovery exposes the old state or
one whole committed successor. An acknowledged change must survive.

## Workflow and byte contract

Use file 1 lines 656–960 for the six built-ins and exact JSON projections.
Keep revision metadata outside legacy KV output. Accept absent version or
`1`. Require object input. Check both config and input before config takes
precedence. Reject `kvRoot`, `storeId`, `owner` and ungranted scopes even
when shadowed. Scope is nonempty through 512 bytes. Keys are nonblank
through 1024 bytes. Reserve `noko/page-state/` and the gateway namespace
`noko/gateway/` across ordinary calls including checkpoint keys. Check
decoded names before dispatch. Never URL-decode or normalize stored bytes.
Keep internal kinds isolated even for empty-prefix enumeration.

For `noko/kv-set` prefer valueTemplate over value. Render nested arrays and
object values through depth 64. Resolve whole trimmed double-brace paths
from input or its named fields. Preserve JSON types. Reject missing or
empty segments, mixed interpolation and malformed braces. Bound expansion
before copying. Charge compact UTF-8 JSON separately for input, config,
rendered value and stored record at 1000000 bytes each. Stored cost sums
raw key, encoded value and both timestamps across returned rows. Check
lengths before fetching large columns. Cap complete serialized workflow
output at 4000000 bytes including escaping, duplicated values and framing
inside the JSON. Use checked subtraction. Equality fits. One byte over
fails without partial JSON or mutation.

Get distinguishes stored null from a miss with default. List uses literal
prefix, ascending byte order, limit 1–100 default 100 and offset 0–100000
default zero. Keep the lower store limit range 1–1000. Preserve entries,
keys, count and pagination exactly. No silent truncation.

For typed query scan live scoped rows in one snapshot. Match decoded string
values or compact JSON for other values. Support literal substrings and
bounded multiline patterns with anchors, alternation and repetition using
linear-state matching. Reject unsupported syntax. Cap pattern bytes at 1024,
visited rows at 4096, scanned bytes at 8000000 and matcher transitions at
16000000 per call. Charge skipped rows and misses. Bound SQLite work with a
progress callback and poll cancellation there and within matching. Return
explicit incomplete with reason on work exhaustion or interruption. Never
claim a complete miss. Keep byte overflow a distinct error. Start with scans.
Only use Hako candidates if complete recall is demonstrated and recheck each
match. Compare against exhaustive fixtures for newlines, alternatives without
a mandatory literal, combining marks and `日` and `日本` inside `日本語`.

## Required regressions

* File 1 lines 1–655. In an isolated private compatibility fixture preserve
  old null and empty timestamps. Update first to second and delete twice.
  Page `a%1`, `a%2`, `a_3` and `a\0z` literally. Offset one under `a%`
  returns `a%2`. Check get at 3/4 bytes and list at 7/8. Preserve a long
  creation timestamp on refused replacement. Eight ö characters exceed
  16 JSON bytes. Exercise null versus absent compare-exchange and cancel
  while a real write lock is held.
* File 1 lines 961–1558. Run actual bound workflow nodes through the CLI
  and owner. Deny direct unbound and wrong-workflow execution. Exercise
  shared p1 and owner isolation. Render cursor and state from input.
  Record item a version 1 at zero, reject stale zero, acknowledge at one
  and replay at two after reopen. Pending count changes from one to zero
  and acquire from true to false. Page a starts empty at zero. Persist
  count one, reject stale, array and 65536-character field updates, reopen
  and advance to two. Reject KV delete and checkpoint load of
  `noko/page-state/61`. Race two page updates for one winner.
* File 2 lines 1–489. Seed fixture and other with 42 and 99. Forge each
  host field and scope in both input and config for list and delete.
  Reopen and compare both values. Assert exact foreign delete false,
  local delete true, missing get and prefix list at limit three. Check
  independent page p revisions, excluded update with unchanged row counts,
  principal isolation and legacy KV/cache misses. Distinguish admission
  denial from execution failure at the handler boundary.
* Add escaped reserved names, embedded NUL, invalid surrogates, depth
  64/65, repeated template expansion and exact byte edges at every layer.
  Interrupt after a measured scan step and prove the next call succeeds.
  Barrier two separate clients at one parent. Race write/write and
  write/delete. Require one success and one conflict. Restart after delete,
  reject both stale and zero recreation, then accept the exact fence.
  Exercise competing owners, alias paths, hot journal, interrupted sync,
  precommit exit and postcommit lost reply against real files and processes.

## Acceptance and integration

Prove in runnable Lean by induction that accepted changes strictly advance
one stream, other streams stay equal and no expectation below a committed
delete can ever append there. Include refusal and signed maximum. Run the
proof without admits or added axioms. Check native decision vectors at zero,
delete, recreation and maximum. Filesystem durability remains a native check.

Model two channels, scoped heads, pending writes, revocation of pending work
on crash, commit and reopen in Quint. Record init and all action inputs.
Require deterministic Rust evaluator witnesses for both race orders, stale
recreation, denial and both recovery outcomes. Replay from a separate package
through public production decisions. Compare every head, pending state and
outcome after each step. Require the same passing traces to kill ignored
scope, stale acceptance, tombstone reset and premature publication mutants
at the intended divergence. Retain seed and minimized regression under tests.

Wire `verify:service-records` into the mise test aggregate. Require pinned
archive hashes, Lean, Quint, replay, negative controls, checked allocation,
external consumer and transitive import checks. Keep SQLite, owner, host
and provider imports out of client and pure code. Reject external use of
private handles. Exercise real debug and `-o:speed` CLI binaries. Verify
binary and fixture hashes before smoke and fault runs. Compare exact public
outputs, exits and reopened data. Keep legacy CLI and memory checks.

Use only pinned offline tools and synthetic fixtures. Resolve the build root
with `python3 -B scripts/odin_paths.py` before changing HOME. Use a private
`mktemp -d "$root/run.XXXXXXXX"` for HOME, TMPDIR, TMP, TEMP and data.
Separate binaries, traces and evidence under resolved `.raven`. Clean only
the owned scratch run. No user workspace, credentials, network, UI or live
services. Missing prerequisites, hash drift or incomplete logs fail closed.

The verification node owns `git diff --check HEAD` and
`mise run --jobs 1 verify:service-records ::: verify:discovery`.
Record tree, pins, final statuses and complete log paths. The coordinator
runs `mise run test` after integration. Keep independent final review open
until evidence is complete.

## Implementation status

First increment. Pure layer only.

* `odin/records` holds admission, the checked transition over `memory.decide`,
  an in-memory reference store, template rendering and the bounded query matcher.
  The matcher supports literal alternatives with line anchors. Other regular
  expression syntax is rejected and stays open.
* `verify:service-records` checks boundaries, counted native tests in both
  modes with fatal bad memory and two seeded mutants. It is in the test aggregate.
* Open for the next attempt. The owner process over pinned Hako SQLite, scoped
  IPC and `records/client`, the CLI modes in `odin/cmd/noko`, the Lean theorem,
  the Quint model with production replay, the real CLI smoke and fault runs,
  and hash checked fixtures. None of these claim a pass.
* Nothing here has been run. The verification node owns all results.
