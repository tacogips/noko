# RC1 durable run identity

First design only. Independent read-only design review must explicitly
approve this contract before implementation. All gates remain open.

## Authority and retention

Scope is local Darwin `noko workflow run --store ROOT --run-id ID FILE`
and its status and resume evidence. Assume trusted ancestors, a stable
private local root and cooperating writers. Keep canonical decimal IDs
from 1 through 18446744073709551615. The operator chooses the ID.
Gaps and descending choices are valid. Scope uniqueness to one store.

For ID i let J be its 16 lowercase hex digits and H be `h-` followed by J.
The root entries H and J are the permanent reservation index. Either
entry alone excludes i. The bytes below them do not decide availability.

* In `odin/runhost/execute.odin`, `execute_run` acquires the owner and
  checks both names. In `fs_darwin.odin`, `make_host_dir` uses exclusive
  mkdir, syncs the parent and verifies the opened binding. This first
  mkdir excludes competitors before source, binding or journal publication.
* In `odin/runstore/create_darwin.odin`, create calls `reserve_directory`
  in `reserve_darwin.odin`. It checks ownership, exclusively creates J,
  syncs the root and checks the directory and owner again before journal
  selection. Neither path rolls back a name. J alone also protects
  reservations made through runstore. Runstore alone does not check H.
* The current Odin CLI has no durable run prune, GC or store reset path.
  Runstore removes pending staging data. Host receipt and family writers
  clean temporary files. None removes H or J. Catalog deletion preserves
  versions. Its project and store binding in `catalog/authority_darwin.odin`
  identifies a separate catalog. It cannot allocate or release a run ID.
  Keep catalog, family, review, rerun and other operations unchanged.
* Simulate retention by removing bulk files inside closed runs. Future
  retention must preserve both names and root ownership. Losing either
  whole subtree is a damage test. Erasing both names externally really
  does reopen the ID. That destroys all per-ID authority and is outside
  supported retention. There is no evidence left to distinguish this
  from first use. Add no counter, global index, migration or repair.

## Creation decision

Require valid input, verified root and live exclusive owner. Require
positive evidence of absence for both names before any per-ID write.
Keep root-relative no-follow checks, exact spelling, device and inode,
effective UID, private modes, ACL checks and lock binding. Refuse busy,
invalid or unverifiable authority before allocation. Preserve acquire
diagnostics. Never replace a malformed lock. As in `open_lock_entry`,
initial lock creation requires verified absence, exclusive creation,
binding and sync. External deletion of the permanent lock between opens
is outside the writer protocol. Absence alone cannot identify an old
lock. Loss of a live binding must stop the writer.

One narrow correction is justified. In `fs_darwin.odin`, `named_meta`
collapses lookup errors and absence. `entry_exists` can then accept a
second ENOENT after an I/O failure. For durable run creation use one
no-follow stat decision per name with bounded EINTR retries. Only ENOENT
means absent. Any entry, even a dangling link, means occupied. All other
failures mean unknown. Never retry a hard error into absence. Keep other
callers unchanged. Revalidate authority before reservation. Keep work
bounded independently of history size. No enumeration or neighbour I/O.

Runhost owns a small pure production decision over authority and the
two observations. Default unknown refuses. Only verified and twice
absent permits an exclusive attempt. Keep native probes and handles
private. Preserve exit 1, empty stdout and `stale_reserve` for occupied
or uncertain names. Never complete a partial pair on retry. A failed
mkdir, sync or binding check stops publication and dispatch. Leave all
created names in place. Claim crash durability only after successful
sync. Preserve existing unknown commit reporting.

Keep runhost importing runstore. No reverse edge, catalog dependency or
new runtime package. Use value inputs and results. Borrow names for one
call. The session owns its allocator-backed buffers and host descriptor.
Runstore owns the lock and root duplicates until token close. The caller
closes each returned reservation descriptor once. Check allocator failure,
descriptor balance and cleanup on success, refusal and partial creation
with tracking enabled. Never delete a fence during cleanup.

## Public regression gate

Put the harness, models and external consumers under `tests/run_identity`.
Retain runhost F/RC1. It checks success beside damaged source and removes
the whole J subtree for 88. It does not measure reads or prove retention
of both names. Run the following on real macOS storage with debug and
`-o:speed` builds of `odin/cmd/noko`, both ordinary and driver variants.
Use separate processes and inspect disk and exact CLI reports after exit.

1. Persist distinct runs 41, 86 and 88 through public argv. Save verified
   views and directory identities. Remove all payloads for 88 while keeping
   both empty directories. Flip one byte of 41's source without changing
   length. Run 7 successfully. Require its own verified terminal and
   reopen 86 unchanged. Retry all used IDs and compare prior bytes and
   inodes. Require refusal without replacement, repair or launch.
2. Resume 41 with otherwise valid inputs. Require exit 1 and exactly
   `noko: workflow resume: corrupt_validate` plus LF on stderr. Status
   must also fail. With valid structural evidence allow only id, revision,
   digest, terminal and verification set to `structural`. Check null
   terminal on unfinished work. Without trusted evidence require no view.
   Check unchanged journal, zero new Dispatch and zero starts. Repeat on
   a runnable unfinished fixture with a local synthetic worker. Prove
   the intact control can dispatch. Missing or corrupt journals, bindings
   and results must never yield accepted partial history.
3. Independently remove only journal, only source, only J or only H.
   Try empty singletons, malformed pairs, regular files, dangling links
   and aliases resolving to the chosen name. Exercise both positions.
   Force hard lookup error followed by would-be ENOENT and exhausted
   EINTR. Require no new sibling. Check fresh IDs beside unrelated damage.
   Cover 1, maximum, zero, overflow and leading zeros. Reject syntax
   before store access.
4. Exercise invalid root, linked root, nonempty or linked lock, held
   owner and lost binding before mkdir. Assert no candidate names, launch
   or silent repair. Race two creators for one ID. Require one winner
   and busy or stale loser. Stop and reap a driver at synced H, synced J
   and after create before dispatch. Retry from a new process. Check
   persistent exclusion and independent fresh success. Inject sync
   failures and check surviving entries. Never infer power loss from exit.

Under `RUNHOST_DRIVER` only, observe actual filesystem attempts before
open, metadata lookup and read in both packages, including failed calls.
Track root-relative names and descriptor provenance through close and
reuse. Cover source, binding, pins, results, journal, pending and sidecars.
Count enumeration separately. Audit direct syscall paths for bypasses.
Use bounded per-process evidence with start and completion markers.
Fail on missing, truncated, overflowed or unattributed evidence. For fresh
7 require own activity, zero foreign attempts and zero scans. Compare
against an empty store. With the same watched IDs require real status
reads of 86's source and journal. Inject a real prior read during fresh
creation in a negative control and require the zero check to reject it.
Check a failed open too. Count dispatch and starts at production boundaries.
Keep probes, faults and barriers out of ordinary builds. Inspect symbols
and marker strings and run ordinary binaries with driver controls set.
Require unchanged behavior and no probe output.

## Proof and integration

* Run pinned Lean on a standalone theorem without admits or new axioms.
  Model a set of fenced IDs as the union of H and J presence. Prove by
  induction over supported steps that a successful first mkdir adds a
  fresh ID, later steps preserve membership and no second creation can
  succeed. Include interrupted publication, payload deletion, restart
  and refusal. Prove changing unrelated payloads preserves eligibility.
  Separate logical presence from unknown observations. Assume sound
  absence, serialization and durable synced names. Native tests cover
  those assumptions and actual reads.
* Check a bounded Quint model with two or more IDs, independent names,
  authority, observations, payload state and process loss. Record init,
  each operation and inputs. Require deterministic ITF witnesses for
  both singleton fences, uncertainty, broken owner, crash, prune, retry
  and fresh neighbour. Replay from a separate Odin importer through the
  same production decision used by create. Derive actual state from
  inputs and transitions. Compare every observable at init and each step.
  Require specific mismatches for compiled mutants ignoring H, ignoring
  J, admitting unknown or bad authority, freeing on prune or blocking a
  fresh neighbour. Compilation failure cannot kill a mutant.
* Check public decision imports and expected private access failures.
  Verify transitive dependencies with the package helper before and
  after changes. Preserve existing proof and package gates.
* Add `verify:run-identity` to `mise.toml` and the test dependency list.
  Require pinned tools and all modes, controls and witnesses. Fail closed
  on missing prerequisites. Resolve `root=$(python3 -B scripts/odin_paths.py)`
  before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private
  scratch, TMPDIR, TMP and TEMP. Isolate synthetic home, store and work
  paths there. Use distinct owned build, trace and log paths under
  `.raven`. Clean only owned scratch and disposable outputs. Retain
  complete logs and failing seeds. No network, services, live providers,
  secrets, personal files or UI.

After approval and implementation the verification node runs once in
the foreground and records each exit status and complete log path.

    git diff --check HEAD
    mise run --jobs 1 verify:run-identity ::: test:runstore

The coordinator runs `mise run test` on integrated sources. Keep RC1
open through independent review and verified evidence. Merge only the
scoped host, store, harness and task changes. Preserve other aggregate
entries and dependency pins.
