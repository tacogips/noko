# One production speed build per verification invocation

Design for the joined working tree at `87cbcbec`. Independent Neon approved
it. Neon handles revisions separately from approval. The scoped gate is
`mise run --jobs 1 verify:noko-build-reuse`. No performance result is claimed
here.

## Progress

The current inventory is the two pinned lists in `tests/noko_artifact/check.py`:
`ROLLOUT_MISE_SITES` (80 wrapped mise lines, one entry per task and line) and
`ROLLOUT_SCRIPTS` (69 check scripts). The counts below record the first rollout.

Supported sites are the 64 eligible inline `mise.toml` recipes (the original 63
plus `verify:plugin-exec-acquire`), `build:noko`, the manager pilot and the 60
other check scripts in the rollout list below (`ROLLOUT_MISE_SITES = 64`,
`ROLLOUT_SCRIPTS = 61`), plus opted-in `production-speed` delegation from
`tests/cli_verification/matrix.py` under its own contract
(`docs/migration/noko-cli-build-reuse.md`). Mode loops, including
`verify:plugin-exec-acquire`, also pass through the helper, which runs their
`none`/`-debug` builds unchanged via direct fallback.

Deferred sites are the thread limited recipes, custom attribute builds
including event reconcile, claim transfer, hook intake and event store
compatibility, the review skip package loop, `scripts/check-noko.sh`, the
`odin/` checkers and every other exclusion below. Compiler invocation counts
are not yet measured on a full aggregate. The gate forces termination and kill
of a supervised child, a failed copy and a cleanup failure. It does not drive
a check script's own deadline runner. Its real consumers run storage
help only, which starts no worker, so a delivered binary's missing worker
denial is not exercised.

## Invariant

Every successful delivery must come from one successful real Odin production
build in this live invocation, with equal compile and link inputs at build and
delivery. Every caller must pass its own diagnostics and receive its own
executable at its original destination. No proof, test, result, driver,
fixture, store or authority is shared by this change.

At `a5e62e1a`, `src/main.rs` returns the CLI status after bounded shutdown.
`crates/services/noko-graphql/tests/integration/manager_control.rs` exercises
manager control with a SQLite store. Preserve observable process and recovery
behavior through real consumers. Keep Hako SQLite and odin-graphql, all
package boundaries, transforms, models, theorems and dependencies unchanged.

## Checked inventory

Following `depends` from `test` in the joined mise file reaches 196 tasks
including test. Forty directly require `build:noko`. These are static counts.
Neither dependency count nor source matches measure compiler invocations.

**Pilot** at mise line 262 and `tests/graphql_manager/check.py` lines 93–98.
Only the production speed iteration qualifies. Its vet list is
`main,managerpolicy,managerjournal,managergraphql`, different from release.
Keep the two none builds, both manager driver builds across modes, exact
2 and 5 native tests per mode, both consumers, boundaries, Lean, Quint,
nine named traces, 100 simulations, replay and all three mismatch controls.
Keep all four arguments to the original e2e check and its failure reporting.

**Rollout** after the pilot. The following are the plain speed branches
to integrate, subject to the eligibility checks below. Locations refer to
the supplied tree. Never select builds by line number at runtime.

* Inline mise consumers, excluding the two thread-limited recipes and the
  event attribute recipe, are the 63 original sites (lines
  329, 359, 396, 427, 763, 803, 842, 929, 960, 1021, 1096, 1119, 1169,
  1204, 1260, 1281, 1319, 1350, 1413, 1449, 1503, 1538, 1603, 1641,
  1681, 1733, 1760, 1793, 1968, 2026, 2055, 2108, 2155, 2189, 2229,
  2304, 2491, 2712, 2777, 2853, 2907, 3006, 3038, 3101, 3135, 3190,
  3265, 3301, 3346, 3416, 3471, 3497, 3547, 3654, 3732, 3796, 3829,
  3881, 4024, 4193, 4237, 4276 and 4336 in the initial tree) plus the 64th
  eligible site added in `verify:plugin-exec-acquire`
  (`odin build odin/cmd/noko -vet -vet-packages:main,pluginexec,pluginexec_local -o:"$mode" $debug -out:"$work/noko-$mode"`,
  line 4656 in the current joined tree). Its `mode=speed` iteration (empty
  `$debug`) satisfies `parse_recipe` and runs `odin check` with its exact
  `-vet -vet-packages:main,pluginexec,pluginexec_local` flags on hits; its
  `mode=none` iteration (`-debug`) falls back directly to `odin build`. Only
  `build:noko`'s direct fallback stays unwrapped (`ROLLOUT_MISE_SITES = 64`,
  `ROLLOUT_SCRIPTS = 61`).
* Under `tests/` use `gate.sh` in local_package_contracts, package_lifecycle
  and workflow_manifest. Use `gate.py` in agenthook, auth_users,
  graphql_admin_configuration, instruction, research and topicdelegation.
  Include `memory/snapshot_check.py`, `httpgrant/host_check.py` and
  `provider_transport/gate/run.py`.
* Under `tests/` use the production call in `check.py` in boardlinks,
  cache_maintenance, connectorhost, containerregistry, definition_edits,
  definition_retention, derived_finalize, documentcli, git_finalize, gmail,
  graphql_answer_task, graphql_console_inventory, graphql_definition_contracts,
  graphql_dispatch, graphql_document, graphql_web_host, instance_execution,
  knowledgecli, loop_baseline, loop_cli, memory, memory_records,
  memory_retention, memory_versions, meshlocal, monitor_usage,
  plugin_owner_policy, quotacli, rerun_blocker, sessionhandover,
  specialist_catalog, task_attempts, task_reconcile, terminal_control,
  terminal_input, topic_policy, topiccli, usage_route, voice, web_actions,
  web_editor, web_reads, workdeliverables/processes, worker_settings,
  workflow_description, workhandover/processes, workoperator and worktree.
  Both processes suites run through their parent checkers. Preserve explicit
  absolute source arguments only when they denote the same physical package
  with identical source paths in the compiled program.

**Existing reuse and exclusions**

* Discovery, review gate, searchcli, searchindex and storage-soko already
  use release output. GraphQL work, work-detail and documentcli also exercise
  the shipped executable separately. Keep those checks and all local modes.
  Documentcli line 255 has a plain speed branch. Line 273 builds mutants.
  Quota line 207 builds both modes. TUI line 718 has no speed flag.
* Keep `cli_verification/matrix.py` and `window_verification/{plan,run}.py`
  under their own contracts. The former builds four masters for 26 deliveries
  plus separate durable-plan archive builds and, under
  `docs/migration/noko-cli-build-reuse.md`, delegates only opted-in
  `production-speed` through `noko_artifact.command(argv)` when
  `NOKO_ARTIFACT_STATE` is set (keeping standalone runs, `-o:none` and
  `RUNHOST_DRIVER=true` direct, with `ROLLOUT_SCRIPTS = 61` unchanged). The
  latter shares successful slots after hashing Odin sources and retains debug
  and speed production and driver pairs. Neither owns an aggregate artifact.
  Native parity builds private pairs via mise and reuses them across journeys.
  Preserve its destination checks, 600 second timeout, release snapshots and
  literal production vet extraction.
* Defer mise 2977 and 3566 and prompt_route for thread limits. Defer 2427,
  claim_transfer and hook_intake for custom attributes. Event reconcile
  receives three binaries, so its no-argument builder adds no aggregate
  build. Do not count the separate event_store_compatibility script without
  a caller. Keep codex_route's tested direct compiler argv. In
  `scripts/check-noko.sh` pdfcli and flowgraph overwrite their debug path
  at 106 and 110. Defer both to retain that ownership. Aicli builds another
  package.
* All `odin/` checkers stay outside edit scope, including callstep,
  doctorstorage, envlive, eventhistory, eventschedules, eventstore,
  eventvalidation, flowapi, flowrun, gcsweep, instances and its patch check,
  localweb, occurrence, planhost/tests, runhost, sessiondiff, storagecompact
  and workflowcopy. Keep catalog defaults and probes. All unlisted sites,
  legacy trees, altered sources, profile writers, drivers, faults, probes,
  mutations, debug, none, tests, replay and other packages compile as before.

## Ownership and equivalence

Use one standard-library entry point, `scripts/noko_artifact.py`, with child
supervision and the deadline in `scripts/noko_child.py`. Opt in with

```sh
mise exec -- python -IB scripts/noko_artifact.py run -- mise run --jobs 1 --continue-on-error test
```

Allow the same serial launch for the manager pilot. Run the original DAG
in the foreground. Preserve ordinary standalone builds and `mise run test`.
Add only `verify:noko-build-reuse` at the end of `tasks.test.depends`.
Keep the run body, all existing names, dependencies, order, wait rules,
shells and prerequisites. Change old commands only at acquisition sites.
No PATH tricks, global tool changes, persistent lookup or command rewriting.

* Resolve the physical checkout and `python3 -B scripts/odin_paths.py`
  before HOME changes. Use a fresh private `run.XXXXXXXX` beneath that
  resolved root for TMPDIR, TMP and TEMP. Respect relocated roots and
  Raven's own child scratch and retention. After Raven placement, put
  binaries in a fresh owner-only directory under the verified physical
  Raven output root. Allow configured root links only at resolution.
* Bind a fresh random session identifier to the live foreground owner,
  checkout, UID and private directory identity. Use an owner-held exclusive
  lifetime lock and a separate publication lock. Validate the live owner
  and inherited invocation membership before trusting state. For example,
  require a fresh inherited capability matching an owner-only record and
  confirm the owner still holds the lock. Never log the capability. An environment
  path, PID or self-consistent manifest alone proves nothing. Derive fixed
  names under trusted roots. Reject nested, stale, foreign, malformed or
  replaced sessions. Never accept a caller-selected executable. Keep
  session information out of product arguments, fixtures and reports.
* At the first eligible call take the publication lock and run the original
  compiler once at the requested fresh output. Do not assume mise schedules
  release first. Stage a separate byte copy from the verified successful
  output and atomically publish the sealed master and typed receipt together.
  Keep the original single literal `odin build odin/cmd/noko ...` line in
  `build:noko` for standalone and native parity. The opted-in branch reads
  that exact recipe as argv, substituting only its known output operand.
  Keep its private work directory, move to `.raven/bin/noko` and independently
  built adjacent `noko-storage`. Never seed from release files.
  A failed producer publishes nothing. Preserve mise's continue-on-error
  policy for independent tasks. Record later fresh attempts separately.
* Accept only a real pinned Odin build from physical root, production
  `odin/cmd/noko`, one `-vet`, optional original `-vet-packages`, one
  `-o:speed` and one original private executable output. Compare ordered
  arguments after separating only diagnostics and delivery path. For every
  hit run a real `odin check` on that source with the caller's exact vet
  options and speed setting before copying. Prove diagnostic equivalence
  with a vet failure control. If unsupported, keep that recipe on real builds.
  Preserve cwd, environment, streams, logs, deadlines and status. Use the
  existing timed runner for compiler children so killing an adapter cannot
  strand Odin. Keep one deadline and log per original operation, including
  validation, check and copy. Preserve launch errors and signal mapping.
  A watchdog that fails to set up, leaves early, exits nonzero or cannot be
  stood down fails that operation before publication or delivery. It is reaped,
  and it is killed first when it could otherwise signal a reaped compiler.
  An earlier failure keeps precedence.
* Absent opt-in or unsupported recipe means the original build unchanged.
  This includes wrappers, target, CPU, allocator, defines, attributes,
  collections, different output kinds and unknown or duplicate flags.
  Never strip options to manufacture a hit. Explicitly modified trees build
  locally. Unexpected drift during a session invalidates reuse and fails
  visibly. Never retry a failed build, vet, validation or copy as a hit.
* One deadline of 3600 seconds covers an acquisition: the publication lock wait,
  every identity probe and the compiler. It is checked on each lock attempt and
  on admission, before each child starts, after each full identity sample,
  before a fallback, before staging and around the publication marker. Passing
  it rejects the operation, collects the owned children and watchdog and
  releases the lock. It never falls back to a second build.
* Each metadata probe and compiler child owns a process group with a
  parent-death watchdog, so a helper started by a probe ends with it. A probe
  keeps the caller's own signal handling.
* Once an output exists, any later failure retires it (only while it still names
  the file this call produced), invalidates the session and is final. A copy
  takes its identity before the first write, and verifies and sets its mode
  through the same descriptor. A file whose identity is unknown is left alone.
* An input tree that cannot be listed completely, contains itself or is a
  dangling placed link has no identity and is rejected. Only an absent tree is
  empty.
* Fingerprint live bytes before and after production and around each delivery.
  Use sorted, length-framed names and SHA-256 contents including additions
  and deletions. Cover the full Odin and vendor source trees, generated
  sources and all compile-time loads including `odin/connectors/host/pins.lock`,
  external resources and linked inputs. Verify all nine top-level gitlinks
  against the joined index and recursive pins against their parents, actual
  checkouts and clean dependency sources. Include untracked inputs. HEAD
  alone misses joined changes. Verify Hako's SQLite pin, build stamp,
  amalgamation C and header and `.raven/libhako_sqlite.a` under vendor/hako.
  Hash the prepared `vendor/odin-http-client/.raven/tls` tree explicitly.
  TLS preparation patches Odin sources. Do not assume a TLS archive.
  Bind compiler path, bytes, version, Odin root and imported toolchain
  collections, native target and CPU, SDK, linker, libraries and effective
  compile environment. Exclude only proven irrelevant scratch and runtime
  differences. Unknown input closure precludes reuse.
* Require a nonempty singly linked regular executable. Seal master at
  `0555`, receipt read-only and directory at `0500`. Verify owner, device,
  inode, mode, link count, size, change and modification times and digest
  against publication through no-follow descriptors. Reject links and
  path escapes in every private component. Copy exclusively into absent
  destinations in caller-owned scratch, check bytes and distinct inodes,
  then expose executable mode. Never execute the master. Reject partial
  output and clean only owned files. Reap children on interruption, restore
  directory write access and remove only this session on every exit.
  Preserve first failure, report cleanup errors and fail on cleanup alone.

## Acceptance

1. Start with independent tests under `tests/noko_artifact/`. The new gate
   uses pinned tools, private synthetic data and no nested aggregate. Compare
   actual expanded compiler argv and delivery paths with independent original
   expectations per site, including non-speed siblings. Check spaces, root
   relocation, standalone fallback, no producer yet, duplicate requests and
   simultaneous independent owners. Count actual launched builds and checks,
   successful copies, failures and fallback reasons separately by site.
2. Exercise real Odin compilation and two isolated consumer processes in
   the scoped gate. Use a fresh owner for standalone evidence. Inside the
   opted-in aggregate use its elected build and count the producer once.
   Run real Noko help and storage help with the fixed sibling, check exact
   bytes and no dispatch, then exercise missing sibling behavior against
   the original contract. Require one elected build, the exact diagnostic checks,
   equal bytes, distinct inodes, expected output and exit, and no effect
   on a peer or master after changing one copy. Check fresh ownership next
   run. Use a small separate fixture for destructive controls. Reject forged
   state, old sessions, wrong checkout, symlink and hardlink swaps, path
   traversal, pre-existing outputs, missing or tampered products, same-size
   source edits with restored times, changed embedded data, generated TLS,
   SQLite archive, recursive pin, compiler and environment. Exercise real
   fallback with distinct flags and modified sources. Force vet, producer,
   copy, child, timeout, signal and cleanup failures. Require original
   status, no invalid delivery, leaked child or reusable residue.
3. Verification owns the supplied diff and joined scope guards and
   `mise run --jobs 1 --continue-on-error verify:noko-build-reuse`. The
   coordinator checks the real joined manager path and full opted-in DAG.
   Require one actual production speed compilation across the pilot pair,
   manager vet and private delivery, pinned link checks, real release
   sibling behavior and unchanged e2e assertions. Preserve the 1800 second
   manager runner, numbered logs, timeout result and accumulated failures.
   Report any `invalid_plan` failure unchanged. Leave resolver and fixture
   repairs to their branch.
4. Reconcile aggregate receipts with real compiler launches and original
   site multiplicities. Report elected, avoided, fallback and deferred
   counts separately, including existing reuse. Require multiple real hits
   beyond the pilot. Never extrapolate whole-run time. Retain all proof,
   model, native modes with fatal bad memory, package, negative, mutation,
   isolation, consumer, profile, environment, recovery and parity gates
   in order with unchanged counts and reports. Record complete log paths
   under `.raven` and final exits. Missing evidence or any failure leaves
   acceptance open. Independent Neon reviews hardcoding, readability,
   behavior, proof and test integrity and lists remaining gaps separately.
