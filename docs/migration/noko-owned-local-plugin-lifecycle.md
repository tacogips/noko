# Owner-controlled local plugins

First design on `8560d038`. Neon approval is pending. All checks below are
acceptance requirements. Keep the approved local plugin lifecycle and plugin
owner policy contracts in force for their existing commands.

## Invariant

Only the effective owner can change one exact registration in one selected
private store. A committed install has an independent copy. A committed link
has only a reference to an external directory. Neither can replace the other.
Every refusal preserves the last committed state including absence. No command
confers execution, release verification, sandbox or network permission.

Bind approval to owner, scope, store, exact ID, kind, canonical root and
source URI, full SemVer including build metadata, exact action names and
SHA-256 of the complete admitted bytes. Bind each pending change also to
the entire prior record, index snapshot and pinned filesystem identities.
Recheck all of them before committing. A changed input cancels the decision.
Never transfer approval by ID, path, version, digest or matching action alone.

Use the v1 record as the local admission record. Its digest covers all
manifest fields. The tier is a ceiling for that content only. Read is the
baseline, with no grant to run code. Effective elevated approval requires a
current exact match and explicit owner selection. On drift deny use even
if the stored tier still says Write or Emit. A refusal cannot rewrite that
record. No cached approval survives a recheck. Update always drops the old
approval, even for identical content. Only a fresh confirmed choice in that
operation may raise the new tier. Removal drops the whole registration.

## Native command contract

Follow `a5e62e1a` in `src/commands/plugin.rs`, its five modules and
`crates/services/noko-plugin/src/lifecycle.rs` and `lifecycle/installed.rs`.
Use one exact operation decoder behind the existing plugin dispatch in
`odin/cmd/noko/main.odin`. Unknown words retain fallback. Leave list,
enable, disable, log, config-dir, config including set-sandbox and set-egress,
root options and unrelated dispatch intact.

Reuse the registry scanner for separate `--scope user|project` and
`--working-dir DIR` anywhere after the verb. Reject conflicting repeats.
Resolve work from cwd without changing cwd. Select only `WORK/.noko/plugins`
or `HOME/.noko/plugins`. Require explicit scope for mutations to avoid
default global writes. This tightens Rust's user default. Reject project
aliases of user storage. Resolve relative sources from process cwd.

| Tail after `plugin` | Successful effect |
| --- | --- |
| `install DIR` | Admit a new ID and copy the exact manifest into a fresh private `installed/ID`. Record Installed and the original directory file URI. |
| `link DIR` | Admit a new ID in place. Record Linked with the external root and its matching file URI. Create no installed copy or filesystem link. |
| `unlink ID` | Remove only a visible Linked row. Never touch its source. Permit removal of a broken link by checked registry identity. |
| `uninstall ID` | Remove only a verified local Installed row and its matching managed copy. Preserve original source, config, state, logs and suppression. |
| `update ID DIR` | Replace only a verified local Installed copy with an independently admitted same-ID source. Refresh URI, digest, tier and update time. Preserve installation time, enabled state and private data. |
| `trust ID --tier read|write|emit --yes` | Revalidate the visible local registration and current content. Change only the chosen tier. An identical confirmed choice writes nothing. Never re-pin drift. |
| `search [QUERY] [--output text|json]` | Query offline official metadata without opening a store. Default to all IDs and text. |

Install, link and update allow one `--trust write|emit` and one `--yes`.
Accept split or equals tier syntax for both flag names. Options may flank
the target after the mandatory leading update ID. Require `--yes` for every
explicit tier including read. Never prompt. Alone it grants nothing.
An explicit scoped install or link approves only the inspected inert source
at baseline unless a tier is confirmed. Create enabled rows with matching
UTC timestamps and empty binary maps. Reject backwards clocks. Advance an
equal update timestamp by one checked nanosecond as Rust does. Reject
duplicates including hidden rows, missing targets, wrong kinds, legacy
migration targets and remote or verified release targets. Preserve all peers.

Search projects the 29 retained bindings in historical `catalog/data.rs`,
excluding additional bindings and aliases. Keep one provenance-backed
inventory of plugin and action names. Filter plugin IDs by literal
case-sensitive substring, deduplicate and sort ascending. Never infer IDs
from executable names or local registrations. Emit one ID per line or
compact `{"plugins":[]}` with the matching array and LF. Empty text is
zero bytes. Search makes no claim of availability or installation.

Reject unknown, duplicate, missing, extra or flag-shaped operands, invalid
option combinations and terminators with usage exit 2 before IO. Domain,
confirmation, authority and storage failures exit 1 with bounded stderr
and empty stdout. Success exits 0 with silent mutations. Omit Rust's
interactive scope report for this scope-free subset. Buffer search before
output and fail on write errors. Never print input paths or private data.

## Admission and publication

Keep typed requests, tiers, admission, registry edits and pure decisions
in `odin/pluginregistry`. Extend the shared parser and codec once. Keep
descriptor IO, locks and transactions private in `odin/pluginregistry/local`.
Main passes argv only. No second store, public raw writer, provider, database
or host dependency in the decision package. Borrow argv and decoded spans
through encoding. Copy retained data with the caller allocator. Destroy
partial results, pins, descriptors and locks on every exit.

* Accept only a caller-owned private directory containing exactly one
  regular single-link 0600 `noko-plugin.toml`. Use the existing UTF-8,
  ID, name, SemVer, size and path checks. Allow optional inert `[[actions]]`
  entries with one unique `name` each using the ID grammar. Preserve spelling
  and order. This metadata-only extension must round trip through JSON list
  and enable admission. Reject unknown fields, duplicate declarations,
  executables, commands, hooks, scopes, extra files and nonempty binary maps.
  Never interpret names as commands or owner credentials.
* Require exact directory entries even on case-insensitive filesystems.
  Reject traversal, links, ACLs, special files, unsafe ancestors, root,
  HOME or work itself as source, protected settings and overlap with either
  store in either direction. Use descriptor-relative no-follow walks and
  the existing owner, mode, index, limit and lock checks. Recheck directory
  membership, device, inode and bytes through publication. A copied manifest
  must verify independently. Later operations on a copy need no original.
* Only successful install or link may initialize missing storage. Stage a
  complete private layout under the nearest checked parent and publish
  the first missing component exclusively after rechecking absence. Never
  repair partial stores. For existing stores hold the exclusive registry
  lock from fresh read through verified publication. Respect existing
  journal refusal in other verbs. Use the existing atomic index publisher
  for metadata changes. Keep all existing v1 fields and bounds.
* For copy changes sync a private sibling stage and durable
  `.installed-transaction.json` before moving live data. Record operation,
  owner, target, before and after index identities and digests, tree pins
  and owned stage and backup names. Include absence. Move old aside and
  place new as applicable, sync parents and check the live tree. The atomic
  index rename commits. Require full sync and reopen under lock before
  success. Remove only proven transaction debris and sync journal removal.
* Before commit restore the exact old tree by rename on failure. On restart
  under the same lock reconcile only a recognized transaction with matching
  pins and complete old or new index. Restore old before commit or finish
  cleanup after it. Never follow journal paths or guess from names. An
  ambiguous journal, failed rollback or uncertain publication blocks success
  and further writes. Keep recovery evidence and never undo another writer.
  This assumes cooperating writers and private Darwin storage. Refuse
  unavailable guarantees. Rust lock and journal interoperability remain open.

## Historical gaps

Rust could retain elevated trust across updates, migrate legacy tiers and
admit pinned binaries from an operator directory. Those paths, builds,
interactive approval and executable action manifests remain outside this
contract. The local tier never creates or consumes a verified installation
or approval receipt. Leave owner policy and global settings untouched.

Rust `acquire.rs` checked catalog serials, signatures, archive and installed
content before recording user release evidence. HTTPS uninstall could warn
after suppression failed. Local file uninstall has no such write. Download,
remote update, catalog dry runs, implicit acquisition from action or exec,
launch policy, streaming and purge remain gaps. Never fetch, launch,
simulate a receipt or report these paths as successful. Keep Hako SQLite,
odin-graphql and all pins unchanged. No Turso.

## Acceptance after Neon approval

1. Extend `verify:local-plugin-lifecycle` in place through the existing
   `tasks.test` dependency. Keep `verify:plugin-owner-policy` and all prior
   tasks, tests, counts, models, mutants and package guards. Add real cases
   under `tests/plugin_local_lifecycle/` and reuse `tests/pluginregistry/`
   fixtures. Run checked and speed native builds with bad memory fatal,
   allocation failures, descriptor cleanup, external consumer and negative
   private import checks. Verify transitive package boundaries.
2. Drive the linked CLI in fresh processes for every step. Adapt historical
   `cli_plugin.rs`, `cli_plugin_bindir.rs`, `cli_plugin_trust.rs`,
   `cli_plugin_acquire.rs` and installed lifecycle and trust digest tests
   using inert fixtures only. Independently decode v1 records and hash files.
   Vary IDs, action names, versions, roots and option order. Check both scopes
   with the same ID, disabled update, confirmed elevation, reset and fresh
   approval, unlink versus uninstall, original deletion versus linked drift,
   repeated trust and data preservation. Check exact streams and exits.
   Compare full search against the historical projection including gmail,
   shared google-documents actions, partial queries, case misses and JSON.
3. Compare whole trees on refusal including identities, bytes, modes and
   untouched global canaries. Cover omitted scope, protected roots, malformed
   arguments, stale or hidden rows, owner mismatch, altered action or version,
   same-version byte drift, equal-byte swaps during approval, wrong kinds,
   forged release evidence, limits, partial stores and unsupported journals.
   Inject short writes, swaps, sync, rename and reopen failures. Interrupt
   around both tree moves and index commit. Check recovery and concurrent
   readers and writers after reopen. Distinguish uncertain outcomes from
   refusals. Require a subsequent valid operation on restored fixtures.
4. Prove in Lean over an owner and scope keyed map that refusal is identity,
   success preserves every other key and elevated approval after replacement
   implies fresh confirmation for the exact new identity. Derive the result
   from the transition and field comparisons. No assumed conclusion,
   warnings, placeholders or new axioms. Filesystem and digest assumptions
   need independent native checks.
5. Model two scopes and IDs, competing changes, approval, drift, commit,
   rollback and reopen in Quint. Record operation and inputs from `init`.
   Require deterministic witnesses for each verb and rejection class.
   Replay inputs alone through the public production Odin decision from a
   separate importer. Compare full state, tier, effective approval, output,
   reason and write intent at init and every step. Require real divergence
   at the expected step for a mutant carrying Write across update and one
   ignoring digest drift. Reject crashes or missing witnesses as controls.
   Keep seeds and minimized genuine regressions under tests.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before HOME changes.
Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP and isolated
synthetic HOME, XDG and work roots. Keep generated traces and binaries under
run-specific `.raven`. Clean only owned scratch. No real data or services.

Verification owns the foreground diff and combination checks and
`mise run --jobs 1 --continue-on-error verify:local-plugin-lifecycle ::: verify:plugin-owner-policy`.
Require final status and complete log path for each. The coordinator owns
`mise run test`. Neon reviews hardcoding, readability, product behavior,
proof and test integrity and reports remaining gaps separately.
