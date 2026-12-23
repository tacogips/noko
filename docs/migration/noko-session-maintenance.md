# Local session maintenance

First design for the joined candidate at `8560d038`. Implementation waits
for explicit Neon approval. No verification is claimed.

## Public contract

At `a5e62e1a`, `src/commands/session.rs` sends prune to `session/prune.rs`
and reconcile to `session/inspect.rs`. The former retires whole SQLite
families before secondary cleanup. The latter locks and rereads old Running
snapshots before saving Failed with failure kind Stalled. Keep the observable
cases in `tests/integration/cli_session_{prune,reconcile}.rs` as the reference.
The native authority is the selected runstore journal. The local task
database is SQLite. Keep the joined Hako and odin-graphql pins. No Turso.

Route only these exact verbs from `runhost.session_main` to
`session_maintenance_darwin.odin`. Preserve all other dispatch and help.

    noko session reconcile --profile-dir ROOT --profile NAME [--session ID]... [--abandoned-after-hours H] [--apply] [--output json|text]
    noko session prune --profile-dir ROOT --profile NAME [--dry-run] [--retention-hours H] [--max-families N] [--workflow-id ID]... [--output json]

Use the explicit localconfig locator and read-only admission used by
`environment session`. Resolve both effective leaves under the same
profile data root. Bind settings revision, paths and directory identities.
No creation, implicit profile, HOME or project search, path overrides or
fallback. Parse before IO. Allow options in any order, unique except for
distinct selectors. Use canonical run IDs, workflow validation and checked
unsigned decimal conversion. Hours default to 24 and allow zero. Check
conversion to milliseconds. Family limit defaults to 100 and must be
positive within the directory bound. Reject extras, malformed values,
duplicates and unsupported options with exit 2 and empty stdout.
Name rejected `--session-store` and `--artifact-root` flags. Both `--scope X`
and `--scope=X` get “session prune does not accept --scope. Remove --scope
to process only the configured database store.” Each verb's `--help` exits
0 without IO. Prune help includes “--scope is not accepted” and explains
`skippedArtifacts` and the artifact-only limit.

Emit bounded LF-terminated JSON by default. Reconcile returns `sessions`
in numeric ID order with string `sessionId`, boolean `applied` and `reason`.
Text emits one JSON row per line. Omitted selectors consider all confirmed
runs. Report candidate, protected, changed or locked without claiming a
write. Only a confirmed successor gets `applied=true` and `reconciled`.
Exit 0 for complete reports including deliberate skips and empty scans.
Exit 1 for unavailable authority, unsupported storage, contention, changed
evidence, uncertain commits, IO or output failure. Report any earlier
committed work accurately. Never expose source, payload or task secrets.

## Checked decision

For each selected identity and head, a refusal or preview changes neither
history nor artifacts. An apply can append at most one terminal record.
Artifact removal requires a retained confirmed terminal head and fresh
ownership of exactly that directory. Neither verb grants execution rights.

* Reuse `walk_root`, local volume, UID, ACL, exact name, no-follow and
  descriptor checks. Use the bounded `directory_scan` and `directory_confirm`
  path and status checks from `session_read_darwin.odin`. Verify every
  pair, frozen source, policy, pin, binding, selected stream and receipt
  before effects. Reject incomplete membership, corrupt tails and overflow.
  Do not infer ownership from an ID. Recheck the profile and named roots.
* Take `acquire_existing_owner` without creating a lock. Hold through
  publication. Under that owner rebuild with the real plan and result
  reader. Match identity, contract, boot, revision, digest and terminal
  against discovery. Require `control_receipt_exact` and the live owner
  token and cursor. Repeat the checks at commit. Never call resume, drive,
  busy cancellation or the operator-only workflow reconcile command.
* Under the same lock use `task_store_open` in Read mode with the pinned
  root and the task reader transaction rules. Only verified absence of
  both task files is pristine. Check attempts by canonical run ID, heads,
  handovers and successor session references with the existing typed
  loaders. Protect any linked attempt or claim, including expired leases
  and unresolved handovers. Refuse inconsistent enrollment, unknown phases,
  failed reads and ambiguous links. Never acquire a second writer or
  initialize, repair or update task data.

### Reconcile

Admit ordinary local literal runs with a confirmed running scheduler,
no active entries or live tickets, no pending question, cancellation,
external effect or recovery ambiguity. Exclude monitored, derived, family,
window, review and grant-dependent runs. Use a valid same-boot monotonic
sample at or after the last committed tick. Require elapsed time since
`last_ms` at least H hours **and** actual deadline expiry. The inclusive
age comparison alone never authorizes a stop. Unknown UTC activity in
`session_activity_read`, a missing lock, file times and clock loss prove
nothing. Preserve live, terminal, reserved, dispatched, lost and paused runs.

With one fresh checked sample require `runstate.prepare` for Recover to
produce precisely the terminal Timeout Poll at revision plus one. Otherwise
decline. Pass that same sample and stamp to `runstore.recover`. Keep the
recovery fence, revision ceiling and normal publication barriers. Swap
scratch only on definite commit, publish the guarded receipt and confirm
it against the selected head. On unknown commit stop and use `resolve`
under fresh ownership. Accept only the exact predecessor or successor.
Never retry automatically or append to repair a receipt. A stale receipt
requires existing guarded repair before reporting success. Reopen and
repeat must leave the winning revision and digest unchanged.

### Prune

Limit the first safe unit to a verified standalone terminal literal run
without dependants, outstanding uncertain receipts, pins or live references.
Require positive proof of independence across the full scan. Protect a
whole linked or unresolved family. Match workflow selectors against the
confirmed definition. Use the same boot and age checks on the terminal
tick. Visit oldest eligible tick first then numeric ID. Count only new
eligible cleanups against the limit. Continue past absent and kept entries.

Use the Rust `noko-retention/src/artifacts.rs` marker
`.noko-artifact-owner.json` inside the decimal session directory. Read at
most 64 KiB as a private regular file. Require version 1, exact `sessionId`
and canonical `sessionStore` equal to the pinned store path. Never follow
the supplied path. A foreign marker yields `artifactOwnedByAnotherStore`.
Invalid, duplicate, mismatched or unreadable evidence yields
`artifactOwnerUnreadable`. Only proven absence permits layout ownership.
Require an exclusive configured profile pair of default runs and artifacts
leaves with no competing binding. Otherwise use `artifactRootNotBoundToStore`.
Reject links, aliases, mount crossings, unexpected file types and replacement.

Keep both RC1 reservation names, journal, receipts, source and all blobs
intact. Reconfirm durable selection before cleanup. Preflight the complete
bounded tree relative to pinned descriptors. Under cooperating writers,
recheck membership, marker bytes and owner immediately before an exclusive
same-parent rename to private quarantine. Never overwrite a destination.
Require durable, store-bound cleanup intent identifying the original and
staged names, directory identity and head before moving anything. Reuse
the local publication barriers. Restore the exact directory on precommit
failure. Sync the rename and commit cleanup before unlinking staged files.
On uncertain publication preserve both evidence and bytes for resolution.
After commit retry only verified staged remnants. Never remove a replacement.
If safe staging, rollback or binding is unavailable, refuse before mutation.
Cleanup metadata confers no run authority.

Report `dryRun`, `deletedFamilies` (zero while history is retained),
`selectedArtifacts`, `removedArtifacts`, `pendingCleanup` and nonempty
`skippedArtifacts` sorted by session ID with `sessionId`, `path` and
`reason`. Keep skipped locations in durable cleanup metadata on apply.
Rediscover them across reopen and configuration changes without granting
deletion outside the current configured root. Clear only on confirmed
absence. Preview includes pending rows and never creates or clears them.
Deliberate retention is a skip. Failed cleanup stays pending and exits 1.

## Explicit gaps

* Native Timeout maps to failed in the directory. Stalled requires a
  dispatched key in `decide_priority`. Never invent one. Exact Rust Stalled,
  age-only failure before deadline, cross-boot age and arbitrary string
  snapshot IDs remain unsupported.
* No atomic family retirement and tombstone API covers RC1, replay,
  lineage and dependent readers. Decline authoritative deletion, historical
  SQLite snapshot migration, multi-run reclamation and `--max-payload-bytes`
  pressure (Rust default 256 MiB). Do not fabricate byte or cap results.
  Keep memory, other roots and unrelated content untouched. Report any
  further unsupported shape or missing cleanup guarantee separately.

## Limits of the first implementation

* Any derived child in the store makes every family protected. Parent links
  are not resolved one by one.
* An uncertain recovery commit exits 1 without calling `resolve` in the same
  process. The next invocation reads the selected head under a new owner.
* One durable kept location is stored per run. An earlier location that still
  exists is not replaced by a newer one.
* A tree with a link, a shared file or more than the walk bounds is left in
  place and counted in `pendingCleanup` with exit 1. It has no skip reason.
* Allocation, cancellation and receipt write failures are not injected by the
  new tests. Real task enrollment is not exercised by them either.
* The deterministic Quint witnesses are the retained regressions. No
  separately minimized failing trace file is checked in.

## Acceptance before closure

1. Keep typed decisions in `odin/sessionmaintenance` independent of IO.
   Runhost composes localconfig, runstore and the decision. Keep storage
   handles private. Borrow inputs for one call, copy retained fields,
   check bounds and allocations, release locks and descriptors once and
   wipe scratch with its owning allocator. Use the package skill's deps.py
   before and after, require the host and external replay to import the
   decision and forbid reverse, CLI, SQLite, provider and Raven dependencies
   there. Preserve existing guards and use named constants.
2. Prove in Lean by induction over steps for a fixed identity that refusal
   preserves state, a committed terminal absorbs retries, and removal
   implies durable retention and fresh ownership with marker precedence.
   Audit axioms and run boundary examples. Model two owners and two families
   in Quint with init, inspect, race, preview, commit, rollback, reopen and
   retry. Require deterministic witnesses for each outcome plus seeded ITF.
   Record every input and operation. Replay inputs alone through the public
   production decision and compare all observables from init, including
   revision, cause, disposition, remaining limit and pending set. Require
   a real semantic mismatch for stale revision acceptance and foreign
   marker bypass. Broken runners never count. Retain seed and minimized
   failing regression under `tests/session_maintenance`. Native tests own IO.
3. Build the real CLI and external consumer in checked debug and
   `-o:speed` with bad memory fatal. Use fresh empty private roots only.
   Produce a real confirmed nonterminal literal head before dispatch,
   release the producer and let its short deadline expire with H zero.
   Check preview, apply, status, list, replay and two fresh process reopens.
   Require one additional Poll, Timeout, failed listing and no relaunch.
   Race owners and changed heads. Exercise every exclusion above, real
   task enrollment, missing or replaced lock, bad receipt, clock boundaries,
   lost acknowledgement on either side of selection and receipt failure.
4. Pin historical help, usage and JSON through public argv. Test matching,
   absent, foreign and broken markers, identical IDs in two stores, custom
   roots, retained skips after root change and disappearance, and a later
   eligible family with limit one. Verify actual owned removal. Reopen
   status and compare reserved names, journal bytes, SQLite rows and
   unrelated binary sentinels after success and refusal. Inject allocation,
   cancellation, replacement, sync, rename, partial cleanup and write
   failures. Check rollback, restart, no leaks and no false success.
5. Add `verify:session-maintenance` to the normal mise test aggregate.
   Preserve every existing task, assertion, model, mutant and count except
   genuine additions. Use pinned mise tools. Resolve
   `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
   `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP
   and fixtures. Keep generated traces and binaries under `.raven`.
   Clean only owned scratch. No live data, providers, services or UI.

Verification owns the joined scope check, `git diff --check HEAD` and
`mise run --jobs 1 --continue-on-error verify:session-maintenance ::: verify:run-reconcile ::: verify:session-directory ::: verify:session-reports`.
Record final exits and complete log paths for foreground runs. Missing
evidence leaves the gate open. The coordinator runs `mise run test`.
Neon reviews hardcoding, readability, product behavior, proof and test
integrity and reports remaining gaps separately.
