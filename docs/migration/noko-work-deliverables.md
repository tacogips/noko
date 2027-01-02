# Local work deliverables

First design only. Explicit approval by the read-only design reviewer is required
before implementation. All checks below are planned.

## Evidence and scope

At Noko `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`noko-work/src/deliverables.rs` collects store references.
`workstore/deliverable.rs` validates report and packet values.
`handover/model.rs` clears sinks and digest for the version one packet hash.
None of these operations verifies the referenced objects. Preserve existing
report validation, packet limits, digest rules and sink order. Do not parse
legacy packets as new records or add fields to signed requests.

Odin stores signed delivery bytes in the workboard image. Its managed task
has a current delivery and a signed history head. Use this narrower local
authority. Verify only an exact local copy of the accepted payload. Labels,
projection results and publication claims remain descriptive. No claim covers
a repository, remote document, file tree or external publication. No automatic
workflow collection, dispatch, network access or distributed transaction.

## Typed values and projection

Decode a closed tagged union. Require the matching camelCase body and reject
duplicate keys, extra fields, bad types and unknown tags at every level.
Require nonblank strings including present optional strings and list members.
Keep optional absent or null values distinct from empty strings during validation.

| Kind | Required checks |
| --- | --- |
| `repository` | Require root, remote, branch, baseRevision, dirtyPaths and state. Allow optional headCommit. State is published, checkpointFailed with reason, or unpublished with optional lastKnown. |
| `document` | Require store, ids and producedByStepIds. Allow optional instance. |
| `artifactBundle` | Require files with path, sha256 and unsigned bytes. Check at most 16 files and 524288 total bytes by remaining budget. Require location with kind store, gitRef, file or command, locator, digest and valid timestamp writtenAt with offset. |
| `localOnly` | Require kind and path. Allow optional unsigned bytes. |

Use u64 counts for declared bytes and exactly 64 lowercase hex digits for
SHA-256. Preserve empty historical arrays where allowed. Validate every
element before returning the OR of checkpoint failures. A failure flag grants
no rights. Never substitute declared lengths or location digests for measured
values. Treat all paths, commands, remotes and locators as inert strings.

Expose a pure collector over plugin, bounded output and declarations
(`store`, optional `instanceField`, `idFields`). Use literal top-level keys.
Skip stores starting with `kaiba/`. Skip a declaration if its requested
instance is missing or non-string. Keep a string instance even when empty.
Collect only nonempty string IDs without trimming. Set localOnly false.
Independently collect `id` and `key` with absent instance and localOnly true
only for plugins starting with `noko/memory-` or `noko/kv-`.
Deduplicate and sort by store, instance (absent first), ID and localOnly
(false first) using byte order. Keep both locality variants. A whitespace
ID can project but fails nonblank record validation. Projection never writes.

## Association invariant

At each successful record, list or verify decision, hold the work directory
writer lock and reload the validated board through its store. Check directory
device, inode and bound nonce. Require the exact topic and task, managed
Accepted phase and Done status. Require current generation, attempt, task
revision, worker Deliver ID and reviewer Accept head. Match the signed
Accept reference to that Deliver and the resulting revision to the signed
pre-revision plus one with checked arithmetic. Use production history replay
for signatures, actors, sequence and content. Require caller expectations to
match, including board version on write. Never refresh stale inputs silently.
Record the observed board version for audit. Unrelated later board edits
alone do not retire an association.

Reject missing, unmanaged, pending, rejected, superseded, reopened or mismatched
parents. Refuse unresolved publication until locked reopen, identity checks
and successful durability confirmation of the image and directory. A cached
snapshot or a caller flag cannot confirm a commit. Retain retired rows but
never serve them as current. No operation edits the board or closes a task.

Read a nonempty plain byte stream into bounded memory through EOF before
locking. Limit it to workboard MAX_TEXT (4096 bytes). Reject overflow,
short input against the signed payload length and read errors. Compare measured
length, SHA-256 and every byte with the signed delivery under lock. Repeat
on persisted bytes before verification or export. Equal metadata alone fails.

## Routes and ownership

Append operations to `odin/operator` without moving existing entries.
Add new files in `odin/workplan` and `odin/workcli` for admission, help,
parsing, Darwin dispatch and bounded rendering. Keep the existing work entry
and admission before IO. Use `noko work ACTION --store DIR --topic TOPIC`
with explicit task, revision, generation, attempt, delivery and accept IDs
from handover inspection. Extend inspection additively only if required.

* `deliverable-record` requires the existing local profile, local target,
  exact `--operation noko.work.deliverable-record`, write grant and expected
  board version. Read one bounded frame from stdin with a four-byte big-endian
  metadata length, one UTF-8 typed JSON value and the raw payload through EOF.
  Return the immutable ID and measured digest and length.
* `deliverable-list` returns only IDs, kind, parent fences, publication
  sequence, digest and length in ascending committed sequence. Support text
  and JSON. Never print raw labels, paths, payloads or signatures.
* `deliverable-verify --id ID` reopens and checks one exact scoped record.
  Return bounded verification metadata. Only explicit `--export` may send
  verified bytes to the caller's stdout alone. Reject JSON with export.
  Stage the full result before output. A short write fails and may leave a
  prefix. Never replay a write on output failure.

Keep typed values, projection and the association decision in
`odin/workdeliverables`. Import pure workboard types only among work packages.
Put Hako and descriptor handling in `odin/workdeliverables/store`. Borrow
the work root and use `odin/workboard/store` for validated load under the
same lock as run_edit. Keep the lock through SQLite commit or read materialization.
Use independent lock descriptions across concurrent callers and serialize
shared handles. Keep Hako out of workboard and workplan. Check authority
again at the public store boundary. Never accept a caller-built board as proof.
Borrow inputs for one call. Copy retained bytes and results with the supplied
allocator. Provide one release operation per owned result. Release partially
built values, statements, connections and locks on every exit.

## Local publication

Use pinned Hako SQLite under a fixed private child of the opened work root.
Bind schema version and root identity. Check ownership, permissions, file
type, links and identity for the directory, database and journal. Refuse
unsafe or unsupported opens before following a link. Use fixed SQL and bound
values, memory temporaries and durable rollback journaling. Reads create
nothing. Missing storage means empty list or absent ID. Reject corruption,
unknown schemas and unexpected sidecars without resetting data.

Bound metadata to 16 KiB per record, nesting to 16 and collection entries
to 256 per request including projection candidates. Cap storage at 4096 rows
and 64 MiB of database pages. Bound list pages to 32 rows with a scoped
sequence cursor and initial high water mark. Enforce existing tighter output
limits. Check sizes before allocating or adding. Reject overflow without
truncation.

In one immediate transaction insert a single immutable row with complete
parent identity, canonical typed metadata, measured digest, length and inline
blob. Derive the ID by SHA-256 over a versioned length-delimited encoding of
the parent fences, kind, metadata, digest and length. Exclude observation
version and sequence from identity. Recompute on read. Exact repeats return
the original row after validation. Refuse conflicting bytes for the same ID.
Allocate a unique increasing sequence inside the transaction. Never replace
or resequence. Validate read-back before commit and confirm by fresh reopen.

Report distinct invalid, denied, stale, absent, busy, limit, corrupt and IO
failures with nonzero exit and no input echo. Proven rollback leaves no new
row or sequence advance. If commit, sync, identity or read-back leaves the
outcome uncertain, return Indeterminate with candidate ID. Reconcile by
locked reopen and exact comparison before retry. Never claim rollback from
a lost acknowledgement. Trust the private local owner. Whole-store replacement
by that owner and authenticity of unsigned labels are outside scope.

## Acceptance and proof plan

1. Add a runnable pinned Lean file beside the pure package. Define a transition
   on an ordered immutable row list and a current confirmed parent. Prove by
   induction that every insertion matches its then-current accepted fences
   and bytes, old rows remain a prefix and refusal preserves state. Prove
   that changing attempt or head disables verification of an old row.
   Use no admits or new axioms. Treat validated history and byte equality
   as inputs. This does not prove SQLite, hashing or native IO.
2. Model pending, accept, record, duplicate, refuse, reopen, verify and
   uncertain commit with both recovery outcomes in Quint. Start at init.
   Record all action inputs. Require deterministic witnesses for every branch
   plus fixed-seed Raven traces. Replay decoded inputs through public production
   decisions from a separate consumer. Compare reason, visibility, fences,
   ordered rows, sequence and uncertainty after every step including init.
   Require semantic divergence for mutants allowing pending, ignoring attempt
   or head, trusting length alone, advancing on refusal, reversing order or
   treating uncertainty as success. Fail on missing witnesses or broken runners.
3. Exercise all four kinds, invalid nested states, bad dates, uppercase hashes,
   unknown sinks, empty arrays, 16 versus 17 files, exact byte cap and u64
   overflow. Follow checkpointFailed with malformed data. Shuffle projections,
   repeat IDs, vary absent and empty instances, wrong types, denied prefixes
   and local collisions. Assert exact ordered output. Preserve report and
   packet fixtures and existing handover gates. Historical handover_store
   tests cover tampered digest, failed insert rollback and absent reads.
   Recreate these failure shapes against real local storage.
4. Drive real debug and `-o:speed` binaries through create, Todo, assign,
   deliver, accept, record, fresh-process list, verify and byte-exact export.
   Use synthetic signer fixtures. Check denial before acceptance, stale reopen,
   wrong root and task, forged metadata, same-size substitution, corrupt blob,
   truncated frame, cap plus one, output failure and no content in diagnostics.
   Race writers and reopen against record. Check pagination, exact retries,
   locked reads, unsafe links, rollback cuts and lost commit acknowledgement
   by reopening both stores. Compare board bytes and unrelated operator order.
5. Run checked allocator leak and allocation failure sweeps. Compile external
   positive consumers and negative typed-ID and private-helper probes with
   expected diagnostics. Use the package dependency helper to require store
   imports and exclude Hako, host, provider and runtime imports from pure code.
   Check the real CLI link against pinned Hako.

## Integration handoff

After approval add `verify:work-deliverables` to `mise.toml` and the test
aggregate. Follow `verify:work-handover` prerequisites and Raven builds
shell. Require every suite above. Fail closed on missing tools, pins, fixtures
or incomplete logs. Keep dependency gitlinks and independent gates intact.
Use only synthetic offline fixtures. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` per suite for
private HOME, TMPDIR, TMP and TEMP with separate data and scratch directories.
Keep binaries and generated traces in distinct owned directories under
`.raven`. Clean only owned scratch runs. Retain logs and seeds under
`.raven`. Promote only minimized regression traces to `tests`.
No live services or user data.

The verification node owns the foreground checks below. Record final exit
status and complete log path for each. The coordinator owns integrated
`mise run test`. No build, proof or test result is claimed here.

```sh
git diff --check HEAD
mise run --jobs 1 verify:work-deliverables ::: verify:work-handover
```
