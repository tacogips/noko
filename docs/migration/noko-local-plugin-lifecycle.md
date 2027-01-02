# Local plugin lifecycle

First design against Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
Design review approved this plan and the implementation follows it.
Check results come from the verification step and are not recorded here.

## Implementation notes

* Code lives in `odin/pluginregistry` and `odin/pluginregistry/local`.
* The registry lock uses `flock` with a wait of about ten seconds. Rust
  interoperability stays unproven because the LockFile source is absent.
* Publication requires `F_FULLFSYNC`. A filesystem without it is refused.
* Storage is implemented for Darwin only. Other platforms refuse.
* Log input must end with a line feed. Duplicate keys in an event are refused.
* Ancestors must belong to root or the caller. A world-writable ancestor
  needs the sticky bit.
* Owner failure and index or lock replacement are exercised only through
  the fault build of the adapter tests.

## Scope and ownership

Add one exact branch in `odin/cmd/noko/main.odin` before fallback.
Match `plugin` and only `list`, `enable`, `disable` or `log`. These are the
four `Cli.plugin.*` bindings in scope. Keep sibling `config` and `config-dir`
reachable in either merge order. Leave operator tables, other spellings,
transports, dependencies and existing proofs alone.

* `odin/pluginregistry` owns typed requests, strict decoding, ordered
  projection and the pure transition. It imports no OS or host code.
* `odin/pluginregistry/local` imports that contract. Its process entry
  borrows argv and maps results to streams and exits. Private Darwin files
  own descriptor operations, locks, clock and publication. Other platforms
  refuse unsupported storage explicitly. Never expose raw handles to main.
* Borrow input bytes only through the call. Keep parsed spans alive through
  rendering or encoding. Allocate results with the caller allocator and
  provide one destroy operation. Release partial allocations, handles and
  locks on every exit. Check lengths before arithmetic and ABI conversions.

## Command contract

Follow `src/commands/plugin.rs` parse and run. Scan separate
`--scope user|project` and `--working-dir DIR` anywhere after the operation.
Rust assigns repeated values in order. Accept identical repeats and reject
conflicting targets as a safety restriction. Default to user and cwd.
Resolve an existing caller directory even for user scope. Select exactly
`HOME/.noko/plugins` or `WORK/.noko/plugins` for project. Never merge,
search parents, fall back across scopes or change process cwd.

List takes nothing or `--output text|json`. Others take one non-flag ID.
Reject missing or flag-shaped values, attached forms, terminators, extras
and catalog-only options including state filters, follow, limit and since.
Usage exits 2 before IO. Invalid ID, unsupported state and IO failure exit
1 with bounded diagnostics and no success output. Never echo inputs,
paths, hidden IDs or file contents on error. Success exits 0. Writes are silent.
The exact Rust ID parser is missing. Restrict IDs to 1 through 64 lowercase
ASCII letters, digits or internal hyphens pending source confirmation.

## Registry invariant

Use only `registry.json`. Derive an independent golden fixture from
`registry.rs` RegistrySnapshot serialization, `registry/record.rs` constructors
and `lifecycle.rs` link_with_approved_manifest. Check the following shape
with a separate decoder before and after real CLI writes. Never seed it
through the production codec.

* Compact UTF-8 JSON with `records` then integer `version` equal to 1 and
  a final LF on write. Accept at most 4 MiB including LF and 4096 records.
  Reject trailing data, duplicate decoded keys at any depth, duplicate
  IDs even across states, wrong types and missing required fields.
* Writer field order is `enabled`, `binary_digests`, `trust_tier`,
  `trust_tier_migrated`, `id`, `installed_at`, `manifest_digest`,
  `root_path`, `source_kind`, `source_uri`, `updated_at`. Flags are booleans.
  The sorted path to digest map defaults empty. Tier defaults null and
  accepts Read, Write, Emit and the Admin alias. Migration defaults false
  and the writer omits false. Digests are 64 lowercase hex digits.
  Parse RFC 3339 instants and require installation no later than update.
* Require clean absolute non-root paths without controls or traversal.
  Paths and source URLs have separate 4096 byte limits. Reject credentials.
  File URLs must decode to valid absolute paths. Other URLs require a host
  and hierarchical base. Never dereference a URL. `Installed` binds to
  `STORE/installed/ID`. `Linked` requires a disjoint root and its exact
  file URL. Reject ambiguous encodings.
* Both Rust structs deny unknown fields. Preserve opaque optional data
  including unfamiliar binary map entries, alias spelling and omitted
  fields. Refuse unknown schema members without rewriting any bytes.
  Passing new extension fields through a v1 write lacks writer support.

For a valid snapshot keyed by scope and ID, a change replaces only the
selected record's enabled bit and updated_at. Require UTC now at least
the previous update. Preserve every other value including disabled and
hidden records. Encode in ascending ID order. Equal requests leave bytes,
inode and time unchanged after applicable checks. Missing targets never
create storage. No shadow index or overlay is valid.

## Visibility and parity limits

* List a genuinely absent store or absent index in a valid store as empty.
  Text emits one ID, tab, enabled or disabled and LF per visible record.
  JSON emits a compact array and LF, including `[]` when empty. Sort by ID.
  Each object has ordered keys `name`, `source`, `state`, `version`. Use
  the ID, lowercase installed or linked, the same state and manifest version.
  Buffer all output until validation completes.
* Rust text uses metadata. JSON and every enable, even repeated enable,
  require a current registration. Pin `noko-plugin.toml`, bound it to
  16 MiB, parse UTF-8 TOML and match ID and SHA-256 of exact bytes.
  Support the evidenced data-only manifest with id, name and SemVer
  version and empty binary map. Reject duplicate or unsupported semantics.
  Never infer version from registry or accept a digest alone as admission.
  Full platform checks and executable pinning lack an in-scope equivalent.
  Refuse JSON or enable requiring those checks. Disable remains a metadata
  operation even with an unavailable source.
* Rust list migrates missing tiers, warns on failures, skips failed rows
  in JSON and consumes migration notices. This lane cannot change trust.
  Keep null or missing tiers hidden from both projections and inaccessible
  by ID. Give a generic unsupported migration diagnostic without identifying
  rows. Preserve pending notices. Treat direct hidden requests like absent
  ones. Never grant trust or claim migration parity.
* Rust log reads `logs/ID/plugin.jsonl` verbatim without a membership check.
  Require visible membership and private storage here. No event schema
  or historical redactor is established. Bound input to 4 MiB and validate
  every UTF-8 JSON object line before output. Emit only a fixed
  `[redacted]` line per event in file order. Empty logs emit nothing.
  Missing, malformed or unsafe logs fail. Raw output remains a gap.

## Storage and failure boundaries

Follow `registry/storage.rs`. Open existing components relative to pinned
directories without following links. Check effective owner, type, private
0700 store and installed, config, state and logs directories, private log
parents, regular single-link 0600 metadata and logs, and no extended ACL.
Use nonblocking close-on-exec opens. Reject unsafe ancestors and special
files. Never initialize or repair a partial store on refusal.

Pin the existing 0600 `.registry.lock` by device and inode. Use shared
read locks and exclusive read-write locks across processes. Recheck names
against handles after acquisition. Read fresh under lock. Require a proven
compatible lock primitive before claiming Rust interoperability. The
underlying LockFile implementation is absent. Refuse unavailable locking.

Any `.installed-transaction.json` entry blocks all four operations.
Only installed recovery may reconcile staged and previous trees against
committed metadata or finish purge. Never touch them. Suppression is a
separate sorted unique ID array in `auto-install-suppressed.json` for
auto-install after uninstall. Absence means empty. These operations
neither consult nor change it. It cannot hide or disable a registration.

Revalidate root, lock, index identity and bytes, journal absence and any
pinned inputs before output or commit. Stage a unique exclusive 0600 sibling,
write fully, sync and close it. Atomically rename over the checked index,
sync the directory and reopen to verify identity and complete contents
under the same lock. Clean only owned unpublished scratch. Before publication
failure leaves original bytes intact. If unchanged state cannot be established
or post-rename sync or verification fails, report publication uncertain,
exit 1 and never retry or roll back blindly. Require cooperating writers
and private directories. Advisory locking cannot exclude a hostile owner
between the last check and rename. Refuse detected races.

## Acceptance evidence

1. Reproduce `cli_plugin.rs` linked fixture with ID fixture, name Fixture,
   version 1.0.0 and no commands. Independently compute its digest and
   use a Read tier. Check exact empty JSON, linked JSON, disable, disabled
   JSON and tab text, enable and repeat both in fresh processes. Add an
   installed peer, unsorted input, opaque optional values and the same ID
   in independent user and project stores. Check working directory selection,
   all exits and streams, invalid grammar and unchanged sibling dispatch.
2. Adapt `cli_plugin_trust.rs` healthy and damaged legacy pair to verify
   the documented visibility gap. Check hidden canaries on both streams,
   absent IDs, stale clocks, missing sources, ID and digest changes,
   suppression independence and redaction of nested and escaped log data.
   Exercise limits at and beyond bounds, bad versions, duplicates, malformed
   final rows, wrong owner, modes, ACLs, hard links, symlink components,
   special files and missing or replaced locks. Compare complete fixture
   trees on refusal. Inject owner failures without changing real permissions.
3. Cover installed tests interrupted after old or new tree moves and after
   metadata commit by asserting journal refusal only. Inject swaps, short
   writes, sync, rename and reopen faults through private adapter seams.
   Match the storage publication uncertainty regression. Require whole old
   or new documents. Synchronize separate CLI writers on distinct IDs and
   competing requests on one ID. Verify blocking, serial outcomes, preserved
   changes and fresh reopen. Check allocator leaks, failure cleanup and
   descriptor counts in debug and `-o:speed`.
4. Run a warning-free Lean theorem over a scoped map. Prove target value,
   preservation at every unequal key, refusal identity and repeated success
   idempotence including time. No placeholders or extra axioms. Model two
   scopes and IDs in Quint with init and recorded operation inputs.
   Require deterministic witnesses for list, log, toggle, repeat, hidden,
   absent, mismatch and journal refusal. Replay init and every step through
   production decisions from inputs alone. Compare full state, visibility,
   order, result and write intent. Require observed divergence for mutants
   crossing scopes, dropping inactive peers, leaking hidden rows, ignoring
   mismatch and rewriting repeats. Retain minimized regressions under tests.
   Neither formal check proves filesystem durability.
5. In `mise.toml` add only `verify:local-plugin-lifecycle` and append it
   once to `tasks.test`. Preserve every existing gate. Require pinned tools,
   package checks, positive public imports and negative private imports
   failing for the intended symbol, proofs, replay, memory tests and real
   `odin/cmd/noko` process suites in both modes. Missing prerequisites fail.

Resolve the build root with `python3 -B scripts/odin_paths.py` before
changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private scratch,
TMPDIR, TMP and TEMP. Isolate synthetic HOME and work trees there. Separate
builds, traces and reports under run-specific `.raven` paths. Clean only
owned scratch. No user state, real credentials, providers, network, UI,
plugin execution, installation, admission changes or approval changes.

Verification owns these foreground commands. Record final status and
complete log path for each. Incomplete evidence leaves the gate open.
The coordinator runs `mise run test` after integration.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise exec -- odin check odin/pluginregistry -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:local-plugin-lifecycle
```
