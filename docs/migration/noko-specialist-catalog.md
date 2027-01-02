# Specialist catalog and refresh

First design only. Independent read-only design review must explicitly approve this contract before implementation. All gates remain open.

## Checked baseline and decisions

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, `specialist_cards_from_db` lists visible active workflows for the selected directory. It opens the composition store even when the command separately opens a state root. Both commands return the same projection. Only refresh writes `.noko/specialist-catalog.json`. Use the nested `SpecialistCard` and `Card` from `compact.rs`. The reply has one field named `cards`. Do not use the compact registry document or run ranked workflow resolution.

In Odin, `catalog/page_darwin.odin` lists live heads in binary ID order. Its inner join alone cannot establish completeness or ownership. `sqlite_darwin.odin` reads ownership and claim separately. `owner_darwin.odin` binds config, store and database identity under two locks. `snapshot_darwin.odin` checks content and re-admits the plan. Preserve these checks.

## CLI and roots

Insert one exact hook inside the existing specialist and drone branch in `odin/cmd/noko/main.odin`, before `workcli.delegation_main`. Match only `specialist catalog` and `specialist catalog-refresh`. Preserve every existing line in order and all fallback behavior. Leave operator tables alone. Accept each of `--working-dir PATH` and `--state-root PATH` once in either order. Reject missing, blank, duplicate, extra or unknown arguments before I/O with exit 2. Return one deterministic JSON line on success and exit 0. Operational refusals exit 1 with a fixed redacted reason on stderr and no success payload.

Proposed local layout for review. Resolve the working directory from cwd, defaulting to dot. Bind config to `.noko/config` there. Use the selected state root as the catalog store, defaulting to `state` there. Resolve relative state paths against the working directory. Accept absolute paths under the same ownership rules. Use these exact config and store directories with `workflow catalog init` and subsequent authoring commands. Specialist never consults ambient catalog overrides, home or session stores. This deliberately makes the selected store authoritative. A different store cannot inherit an existing config binding.

Only a wholly absent default pair on a fresh list yields an uninitialized empty result. Refuse partial state, an absent explicit root or an existing snapshot without authority. Refresh requires an initialized pair even for zero cards. Never initialize, recover, create locks or directories, update receipts or read cards from disk on list. Require a noncreating owner path with existing locks and read-only SQLite. Refuse recovery-required state. Keep normal owner operations unchanged.

## Ownership and invariants

1. The host owns argv, descriptor acquisition, output and exit codes. Reuse catalog directory checks and the local principal with read rights only. Walk components by descriptor without following links. Reject traversal, unsafe ancestors, wrong owners, aliases and overlapping store, config or output files. Require private caller-owned directories at the working root, config, store and `.noko` with mode 0700. Pin and recheck identities through publication.
2. Keep SQLite through Hako inside `odin/catalog`. Add a narrow verified enumeration there. Hold the owner fences across the operation. In one stable read transaction exhaust list cursors under one authority and high water mark. Reconcile against live heads so missing history cannot silently drop a row. Check exact ID, sequence, commit and non-delete kind. Admit only live, user-owned, unclaimed local heads in that binding. Exclude tombstones, reserved and hidden rows before content access. Refuse malformed flags, inconsistent history, duplicate keys, stale cursors or failed authority checks. Never select a shadow or old version.
3. Verify each eligible snapshot with existing size, digest, ID, compilation and instance checks. Supply no implicit bindings or permissions. Fail the whole request if admission needs unavailable inputs. Return only bounded public metadata and identity. Keep raw bytes, SQL handles and private helpers inside catalog. Wipe source and release plans, statements and transactions on every path.
4. `odin/specialistcatalog` owns projection, ordering, encoding and publication decisions. Keep Darwin file operations private and separate from pure decisions. Import catalog through its public API only. No CLI, transport, runner, provider or test imports. Borrow the owner for one call. Copy retained fields into caller-allocator storage. Provide one release operation for the owned result. Return zero owned output on refusal. Close all descriptors and release locks even on cancellation or allocation failure.

Each eligible head contributes exactly one entry. Sort ascending by UTF-8 bytes of the tuple `(scope, originId, workflowId)`. Emit only these fields.

| Field | Value |
| --- | --- |
| `card.scope`, `source`, `active` | `user`, `mutable`, true for the admitted local user class |
| `card.workflowId`, `workflowName` | Exact catalog ID |
| `card.originId` | `db:` followed by ID |
| `revision` | `sha256:` followed by lowercase source revision hex |
| `card.shortSummary` | Public string shortSummary, else description, else empty string |
| `card.tags`, `card.domain` | Public string tags in source order and string domain, defaulting to an empty array and empty string |

The current plan projection lacks those optional discovery fields. Use the empty defaults. Never mine step text, paths or private JSON. The source spelling above is the proposed Odin wire value. The historical record refers to a re-exported enum. Package provenance, project visibility, independent activation and richer metadata need durable backend support. Do not infer them from directories or claims. Reject unsupported representations and keep existing schema admission strict. Live status is the local activation boundary.

## Publication

List never writes. Refresh serializes the complete bounded reply before replacement. Reject overflow or truncation. Take a nonblocking destination fence shared by all refresh writers before reading. Return busy on contention. Validate any old leaf as a caller-owned regular single-link 0600 file. Stage exclusively at mode 0600 in the same pinned directory. Write fully, sync and verify exact bytes and identity. Recheck destination absence or original identity, root binding, authority, commit and head identities under the fences. Return stale on drift. Keep those fences through atomic rename. Never unlink the old result first.

Rename commits. Every earlier refusal preserves previous bytes or absence. Remove only the invocation's own verified staging file. Sync the parent before reporting durable success. Report post-rename sync uncertainty or output failure distinctly as already replaced with no rollback claim. Readers can see only complete old or new files. Refuse unsupported filesystem guarantees before staging. Never trust the published file as authority after restart.

## Acceptance and proof plan

* Build the pinned real noko in checked debug and `-o:speed` with existing flags and no probe switches. Reproduce Rust `specialist_catalog_missing_is_empty`, `specialist_catalog_refresh` and `specialist_catalog`. Register through real workflow catalog commands. Compare refresh, disk and fresh-process list with both explicit `state` and omitted root. Check initialized empty refresh, reverse insertion across page boundaries, independent source hashes, update, delete, restore and refresh back to empty. Change source without refreshing and prove list ignores the old file. Vary IDs and private canaries. Reject fixture tables and tree scans.
* Use disjoint working roots, a different cwd, conflicting synthetic environment and cross-paired stores. Check reserved and claimed rows in controlled store fixtures. Probe corrupt content, missing history, mismatched instance, denied inputs and last-page failure. Check no bodies or hidden IDs in any output. Compare directory entries, database bytes, receipts and write counters around reads. Check bad argv, old delegation and drone routes, near matches and ordered preservation of existing main lines.
* Exercise lock contention, stale identities, symlink components and leaves, hard links, wrong modes and owner mismatch. Use synthetic stat inputs for ownership cases unavailable to one account. Inject short write, sync, rename, cancellation and allocation faults at the production boundary. Seed a valid prior snapshot, compare exact bytes on every precommit refusal, then restore conditions and retry. Check reader atomicity, postcommit uncertainty, cleanup and restart. Distinguish injected cases from real CLI evidence.
* Run an independent importing consumer with checked memory, borrowed-buffer mutation, leak and double-release checks. Use the package dependency helper, private access negative compilation and linked CLI checks. Require production dispatch and Hako. Exclude Turso and new launch dependencies. Preserve Sonnet 5.6, existing flags, pins and proofs.
* Beside the owner, run warning-free Lean over the same bytewise tuple comparison and admission and commit predicates. Prove comparison agrees with lexicographic order including prefixes and ties. Prove emission requires visibility, live ownership, no claim and verified identity. Prove replacement requires refresh, complete staging, exclusive ownership and equal observed and current bindings and versions. Prove refusal preserves the prior value. Include executable positive and negative witnesses and audit axioms. No placeholders. Filesystem guarantees require native checks.
* Model init, author, update, delete, reserve, list, acquire, stage, drift, refuse, replace, sync and restart in Quint. Record operation and inputs in each post-state. Require deterministic witnesses for empty and populated success, filtered reads, busy, stale, damage and failed publication. Replay decoded inputs through public production decisions from another package. Compare status, ordered cards, versions, fence, staged and published values and writes at init and every step. Require divergence for inverted order, ignored claim, stale revision, list write and early replace mutants. Retain seed and shrink genuine divergences into regression traces under tests.

## Integration

After approval add exactly `verify:specialist-catalog` to `mise.toml` and the existing test aggregate. Preserve all other tasks. Use pinned tools and fail closed on missing prerequisites or incomplete logs. Run foreground only. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP. Separate private Raven run directories for builds, traces and synthetic fixtures including HOME, XDG and databases. Clean only owned artifacts. No live providers, credentials, user data, network, UI, servers or workflow launches.

The verification node records final exits and complete log paths for these commands.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise exec -- odin check odin/specialistcatalog -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:specialist-catalog
```

The coordinator runs `mise run test` on integrated sources.

## Implementation and integration notes

The design review approved this contract. The implementation is in the following places.

* `odin/catalog/published_darwin.odin` adds `open_reader`, `enumerate_active` and `publishable`. Owner operations are unchanged.
* `odin/specialistcatalog` holds projection, encoding, publication decisions and private Darwin file operations. Its model, proof, replay and native tests are beside it.
* `odin/cmd/noko/specialist_catalog_darwin.odin` is the host. `main.odin` has one new branch before the delegation fallback.
* `tests/specialist_catalog` holds the gate, the public consumer and the private access probe.
* `mise.toml` adds `verify:specialist-catalog` and lists it in the test aggregate.

Behavior to know when integrating.

* A reader holds both catalog locks shared. A concurrent authoring command reports busy and can be retried.
* The destination fence is an advisory lock on the `.noko` directory. No lock file is created.
* A leftover journal, WAL or shared memory file is reported as recovery required. Run a `workflow catalog` command to recover.
* A killed refresh can leave a `.specialist-catalog.*.tmp` file. It is never read or removed by a later run.
* `noko specialist --help` does not list the two commands because the operator tables are unchanged.
* Cancellation, parent sync uncertainty, destination drift and allocation failure are injected only in native tests. The CLI gate provokes a real short write.

Gaps which still need a different backend.

* `shortSummary`, `tags` and `domain` are always empty because the plan schema rejects these fields.
* `source` is always `mutable` and `scope` is always `user`. Package provenance, project visibility and independent activation are not stored.
* A definition which needs launch inputs cannot be verified. The whole request is refused.
* Refresh refuses a non-local filesystem. No fixture exercises that refusal.
* Owner mismatch has no native or CLI case because one account cannot create such a file.
* Reader atomicity during a concurrent rename relies on the platform and has no stress case.
