# Local package store lifecycle, lockfile, Hako SQLite sync and package execution

Design revision for independent Neon review. Implementation starts only after explicit review approval. Keep all unavailable remote and legacy parity items open.

## Historical and current anchors

This slice ports `Cli.package.checkout`, `Cli.package.ci`, `Cli.package.install`, `Cli.package.remove`, `Cli.package.run`, `Cli.package.sync`, `Cli.package.temp-run` and `Cli.package.update` from Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340` onto the independent Odin base at `87cbcbec` with pinned Hako SQLite and `odin-graphql`. Noko uses SQLite through Hako and never Turso.

Historical Rust anchors are `src/commands/work/package.rs` (`Command::run` for `install`, `remove`, `ci`, `update`, `checkout` and `dependency_satisfied`), `src/commands/work/package/local.rs` (`Command::ci`, `Command::update`, `Command::checkout`), `src/commands/work/package/sync.rs` (`SyncScope`, `UNSYNCED_HINT`, `build_sync_hook`, `reconcile_verified_store_sync`), `src/commands/work/package/execute.rs` (`Command::run_package`, `prepare_installed_package_run`, `prepare_ephemeral_package_run`, `execute_db_workflow`) and `crates/core/noko-pkg/src/package_store/operations.rs` (`PackageStore::install`, `remove`, `replay_requests`).

Current Odin anchors constrain package boundaries.

* `odin/cmd/noko/main.odin` routes both `package` and `workflow package` to `pkgcli.process_main` when `pkgcli.claims` returns true.
* `odin/pkgcli/parse.odin` lists `checkout`, `install`, `update`, `remove`, `ci`, `sync`, `publish`, `run` and `temp-run` as unavailable and returns `package: unsupported package operation: <verb>`.
* `tests/local_package_contracts/gate.sh` forbids `odin/pkgcli` from importing `odin/runhost`, `odin/runstore`, `odin/flowrun` and `vendor/hako`, and pins `pkgcli` to 7 unit tests.
* `odin/catalog/sqlite_darwin.odin` links `vendor/hako/.raven/libhako_sqlite.a` produced by `build:hako-sqlite`.
* `odin/runhost/catalog_host.odin` and `vendor/miko` provide durable workflow execution and offline agent access behind Miko.

## Package boundaries and routing

Leave `odin/pkgcli` untouched so its 7 unit tests and import prohibitions remain intact. Keep `publish` handled by `odin/pkgcli` as an unavailable verb so this slice stays independent of any publish slice.

Create three units under the allowed file scope.

1. `odin/pkgstore` (package `pkgstore`) owns the pure lockfile model, store transaction state machine, dependency closure, strict CI pin-replay checker, update and removal planner, checkout eligibility check and SQLite sync reconciliation decision. It imports only `core:*` and `odin/pkgview`. It forbids `odin/cmd`, `odin/pkgcli`, `odin/runhost`, `odin/runstore`, `odin/flowrun`, `odin/catalog`, `vendor/hako`, `vendor/miko` and all filesystem or OS calls.
2. `odin/pkgstore/local` (package `pkgstore_local`) owns safe descriptor filesystem operations, exclusive `.packages.lock` coordination, `.pkg-txn.json` journaling, atomic `noko-lock.json` and `.pkg-admissions/<key>.json` commits, archive unpacking through `odin/pkgarchive`, offline local registry discovery through `odin/pkgregistry`, read-only store checkout copying, Hako SQLite reconciliation against `vendor/hako/.raven/libhako_sqlite.a` and synced or ephemeral workflow execution through `odin/runhost` and `vendor/miko`. Naming the package `pkgstore_local` avoids link collisions with `pluginregistry/local`.
3. `odin/cmd/noko/package_store_darwin.odin` (package `main`) owns argv parsing for the 8 verbs, scope and path normalization, and host wiring into `pkgstore_local`.

In `odin/cmd/noko/main.odin`, dispatch the 8 exact verbs (`install`, `ci`, `update`, `remove`, `checkout`, `sync`, `run`, `temp-run`) to `package_store_main` immediately before `pkgcli.claims` for both `noko package <verb>` and `noko workflow package <verb>`. Call `flowrun.native_ignore_sigpipe()` before `package_store_main`. Every other `package` verb, including `publish`, `init`, `validate`, `list`, `status`, `pack`, `search` and `registry`, continues to route to `pkgcli.process_main` unchanged.

## Memory, ownership and Odin safety rules

Borrow argv slices and read-only view buffers only for the duration of a call. Pass an explicit `mem.Allocator` for owned results and expose a matching destroy procedure for every owned aggregate. Unwind partial allocations, open file descriptors, SQLite prepared statements, SQLite connections and held store locks in reverse order via `defer` on every exit path.

Bound manifest, lockfile, receipt and workflow file reads at 16 MiB before allocation. Bound tree walks to 100000 entries, depth 128, 1 GiB per file and 4 GiB total. Compute length and offset differences in signed `int` locals and check bounds before converting to unsigned sizes. Guard every read and write loop against zero progress and short I/O. Never use Odin reserved words `foreign` or `distinct` as identifiers.

## Command contracts

All 8 verbs accept both `noko package <verb>` and `noko workflow package <verb>`. Argument parsing runs before any filesystem, store or SQLite access. Usage errors exit 2 with empty stdout and a diagnostic on stderr. Runtime refusals exit 1 with empty stdout and `package: <reason>\n` on stderr (except `sync --output json` which emits structured JSON failure output matching historical `emit_sync_error`). Success exits 0.

### Common rules and roots

Project scope uses `storeRoot = cwd/.noko/packages` and `lockRoot = cwd`. User scope uses `storeRoot = HOME/.noko/packages` and `lockRoot = HOME/.noko`. Never walk ancestor directories to guess a store root. Resolve `--working-dir` against canonical `cwd` when supplied. Resolve typed paths without following symlinks on the final suffix, matching `pkgcli` rules.

The reply of a command carries what became of the store apart from its text: committed, database not synced and recovery required. Recovery required is set by an unconfirmed journal or lockfile publication, an unresolved move, a failed rollback or cleanup and a checkout whose previous destination is not confirmed back. A durable journal keeps it set until a verified cleanup. If the diagnosis cannot be copied to the caller, a fixed text is printed instead. Recovery required comes first, exits 1 and claims no commit.

The filesystem key for any package name is upper-case percent encoding via `pkgview.installed_key`. Lockfile precedence selects `noko-lock.json` before `riela-lock.json` at `lockRoot`. Never fall through a malformed winner.

### `install`

```text
noko package install [SOURCE] [--source SOURCE] [--scope project|user] [--locked] [--overwrite] [--no-dependencies] [--registry ID] [--registry-url URL] [--local-path DIR] [--registry-local-path DIR] [--working-dir DIR] [--output text|json]
```

* When `--locked` is set, delegate directly to `ci` with the same scope, source, registry and dependency options.
* Require exactly one source via positional operand or `--source`, never both.
* Resolve the source in order. Use offline local registry discovery when `--registry`, `--registry-url`, `--local-path` or `--registry-local-path` is given, or when the typed path does not exist on disk. Otherwise treat an existing directory as a local `Source` package and an existing `.nokopkg` regular file as an `Archive` package unpacked through `odin/pkgarchive`. Refuse live network or GitHub URLs offline.
* Inspect and verify the package manifest, `noko-pkg-sha256-v1` digest and workflow definitions before touching the store.
* Unless `--no-dependencies` is set, walk manifest dependencies transitively. A dependency already installed and verified in the same scope is satisfied without re-acquiring or rewriting, even under `--overwrite` (matching historical `dependency_satisfied`). Resolve missing dependencies from configured offline local registry roots. Refuse cycles, duplicate IDs, unsupported plugin pins or any missing dependency before acquiring the write lock.
* Acquire exclusive `.packages.lock`, verify no stale `.pkg-txn.json` blocks the store, reject already installed targets unless `--overwrite` is set, stage the tree and canonical `.pkg-admissions/<key>.json` receipt (private mode 0700 directory, mode 0600 file, `schemaVersion` 1, SHA-256 envelope digest, `lockEntryDigest`, `packageDigest` and sorted workflow refs), atomically commit `noko-lock.json`, reconcile Hako SQLite and clear `.pkg-txn.json`. On any failure before commit, roll back staged entries and leave prior store, lockfile, receipts and SQLite intact.

### `ci`

```text
noko package ci [NAME] [--source SOURCE] [--scope project|user] [--no-dependencies] [--registry ID] [--registry-url URL] [--local-path DIR] [--registry-local-path DIR] [--working-dir DIR] [--output text|json]
```

* Read and verify the existing lockfile under the store guard. Refuse missing, malformed, truncated or unsupported lockfiles and refuse pending `.pkg-txn.json` before any write.
* Select all locked entries, or one named entry (plus its transitive locked dependencies when invoked via `install --locked` without `--no-dependencies`).
* Enforce strict pin checks against `--source`, `--registry`, `--registry-url` and `--local-path` / `--registry-local-path`. Any mismatch fails with `package ci lock mismatch for <name>` and writes nothing.
* Re-materialize each selected entry from its recorded local source (`Source`, `Archive`, `Installed` or offline `Registry`). Recompute its `noko-pkg-sha256-v1` digest and verify exact equality with the locked `sha256:` pin, package name and version. Any mismatch or missing source fails before commit and leaves the store and SQLite unchanged.
* Commit verified trees and admission receipts under exclusive `.packages.lock`, preserve exact lockfile pins and reconcile Hako SQLite.

### `update`

```text
noko package update NAME [--scope project|user] [--dry-run] [--local-path DIR] [--registry-local-path DIR] [--working-dir DIR] [--output text|json]
```

* Require one package name already present in the scope lockfile. Refuse absent packages with `package <name> is not installed`.
* Re-acquire the package from its locked local source (`Source`, `Archive` or local `Registry`). Refuse `GitHub` or remote sources offline as unsupported.
* Verify manifest, digest and installed dependencies in the same scope.
* Refuse, also in a preview, a replacement that closes a cycle through installed packages. A leaf replacement does no cycle work.
* With `--dry-run`, compute the upsert plan and print planned changes without modifying the store, lockfile, receipts or SQLite.
* Without `--dry-run`, atomically replace the installed tree, admission receipt and lockfile entry under exclusive `.packages.lock` and reconcile Hako SQLite.

### `remove`

```text
noko package remove NAME [--scope project|user] [--working-dir DIR] [--output text|json]
```

* Require one package name present in the scope lockfile. Refuse absent packages with `package <name> is not installed`.
* Refuse removal when another installed package in the same scope declares a dependency on `NAME`, leaving store, lockfile and SQLite unchanged.
* Under exclusive `.packages.lock`, record `.pkg-txn.json`, remove the installed package directory and its `.pkg-admissions/<key>.json` receipt, atomically update `noko-lock.json`, prune the package workflows from Hako SQLite and clear `.pkg-txn.json`.

### `checkout`

```text
noko package checkout NAME [--destination DIR] [--scope project|user] [--overwrite] [--working-dir DIR] [--output text|json]
```

* Copy an installed, verified package tree from the selected scope into a writable target directory without mutating the store, lockfile, admission receipts or Hako SQLite.
* Default destination to `cwd/<name>` (with scoped `@scope/pkg` normalized safely to a single leaf or validated relative path). Reject unsafe paths, symlinks, hard links, traversal and any destination overlapping `storeRoot` or `lockRoot`.
* Verify the installed package against its lockfile pin and admission receipt before copying. Refuse missing, tampered or corrupted installations.
* Require `--overwrite` when the destination already exists. Stage into a sibling temporary directory, verify every copied file and mode, and publish atomically. Never touch or delete files outside the target.
* Historical Rust `Command::checkout` cloned a live `GitHubSource` repository using `git`. Because live network endpoints and external GitHub fetches are forbidden offline, `checkout` refuses GitHub URL inputs explicitly as unsupported instead of claiming remote parity.

### `sync`

```text
noko package sync [--scope user|project|all] [--working-dir DIR] [--output text|json]
```

* Default `--scope` to `all`, reconciling `user` before `project` so project workflows referencing user workflows resolve in order. Reject invalid scope names with `scope must be user, project, or all`.
* Skip scopes where `storeRoot` or `.packages.lock` does not exist. When no scopes exist, print `no package stores found to sync` in text mode or `{"ok":true,"scopes":[]}` in JSON mode.
* For each present scope, acquire shared `.packages.lock`, refuse unrecovered `.pkg-txn.json` or corrupted lockfiles, read the verified lockfile and compute its normalized 64-hex SHA-256 `lock_digest`.
* Verify every locked package directory, admission receipt and `noko-pkg-sha256-v1` digest against the locked pin, and validate every declared workflow definition. Any mismatch fails the scope without mutating SQLite.
* In one `BEGIN IMMEDIATE` Hako SQLite transaction, upsert admitted workflows for `(store_scope, store_root)`, prune stale rows no longer in the lockfile and monotonically advance `package_sync_state` with `(store_scope, store_root, lock_digest, generation + 1)`.
* Running `sync` again when `package_sync_state.lock_digest` already equals the verified lockfile digest and all workflow rows match produces `inserted=0`, `updated=0`, `pruned=0` and `unchanged=N` with no row rewrites.

### `run` and `temp-run`

```text
noko package run TARGET [--scope project|user] [--working-dir DIR] [--store DIR] [--input FILE] [--output text|json]
noko package temp-run PATH [--scope project|user] [--working-dir DIR] [--store DIR] [--input FILE] [--output text|json]
```

* Both verbs execute a package workflow through `odin/runhost` over Hako SQLite with offline agent access behind `vendor/miko`. Never invoke live providers, external runtimes or network endpoints.
* `temp-run` requires `PATH` to be an existing local package directory or `.nokopkg` archive. Missing paths fail with `package path not found: <path>`. It verifies package integrity and workflow definitions, stages the admitted workflows in connection-scoped SQLite `TEMP` tables so `main` tables and the installed store suffer zero mutation, and executes the entry workflow via `runhost`.
* `run` checks whether `TARGET` resolves to an existing local directory or `.nokopkg` archive and runs ephemerally when it does. Otherwise `TARGET` names an installed package in the selected scope.
* Installed `run` never falls back to disk scanning. It checks `.packages.lock` and `.pkg-txn.json`, computes the verified lockfile digest, and requires an exact match against `package_sync_state.lock_digest` in Hako SQLite. If the database is missing, behind or out of sync, refuse with `package store not synced to database; run 'noko package sync'`.
* Select the single active workflow for the package, or the workflow whose ID equals the package name when multiple workflows exist. Otherwise refuse with the historical multi-workflow disambiguation message.
* Execute the selected workflow through `runhost` using the offline Miko fixture adapter and private run store directory, returning the execution result and exit status.

## Hako SQLite schema and sync state

Link `vendor/hako/.raven/libhako_sqlite.a` in `odin/pkgstore/local` using the same defensive SQLite open settings as `odin/catalog/sqlite_darwin.odin` (`SQLITE_DBCONFIG_DEFENSIVE = 1`, load extension disabled, `PRAGMA foreign_keys = ON`, `PRAGMA trusted_schema = OFF`, `PRAGMA synchronous = FULL`, `PRAGMA fullfsync = ON`, `PRAGMA busy_timeout = 0`).

Resolve the SQLite database path from explicit test/runtime configuration (`NOKO_DB_PATH` or `HOME/.noko/noko.db` under an isolated private root). Never hardcode a local path.

```sql
CREATE TABLE IF NOT EXISTS package_sync_state (
  store_scope TEXT NOT NULL CHECK(store_scope IN ('user', 'project')),
  store_root  TEXT NOT NULL,
  lock_digest TEXT NOT NULL CHECK(length(lock_digest) = 64),
  generation  INTEGER NOT NULL CHECK(generation >= 1),
  PRIMARY KEY (store_scope, store_root)
) STRICT;

CREATE TABLE IF NOT EXISTS package_workflows (
  store_scope     TEXT NOT NULL CHECK(store_scope IN ('user', 'project')),
  store_root      TEXT NOT NULL,
  package_name    TEXT NOT NULL,
  package_version TEXT NOT NULL,
  workflow_id     TEXT NOT NULL,
  relative_path   TEXT NOT NULL,
  definition_json BLOB NOT NULL,
  content_digest  TEXT NOT NULL CHECK(length(content_digest) = 64),
  active          INTEGER NOT NULL CHECK(active IN (0, 1)),
  PRIMARY KEY (store_scope, store_root, package_name, workflow_id)
) STRICT;
```

Ephemeral `temp-run` uses `CREATE TEMP TABLE temp_package_workflows` with the same row shape on the open connection and never writes to `main.package_workflows` or `main.package_sync_state`.

## Formal verification plan

Keep the Lean proof and Quint model inside `odin/pkgstore` alongside the pure state machine.

### Lean proof (`odin/pkgstore/proofs/Pkgstore.lean`)

Prove four theorems over the pure state machine matching `odin/pkgstore` without warnings, `sorry` or extra axioms.

1. Sync monotonicity. Every admitted `sync` or store mutation commit leaves `generation` non-decreasing (`nextGen >= prevGen`), aligns `syncedDigest = lockDigest`, and re-syncing an already synced state with the same digest is idempotent with zero row changes.
2. Stale-pin refusal. A `ci` replay or `sync` check rejects any candidate whose package name, version, digest or source pin disagrees with the locked pin.
3. Refusal preservation. By induction over any list of refused or interrupted steps (corrupted lockfile, stale pin, missing dependency, overwrite denied, pending transaction), the committed lockfile digest, store generation and synced SQLite digest remain identical to their prior values.
4. Read-only and synced-run safety. `checkout` and `temp-run` never alter committed store, lockfile or `main` SQLite state, and installed `run` is admitted only when `syncedDigest = lockDigest`, the lockfile is valid and no pending transaction is open.

Lean proves the pure decision and state-transition rules. Native Odin and CLI tests cover POSIX locking, atomic renames, archive inflation, SHA-256 framing, Hako SQLite durability and `runhost` execution.

### Quint model and production replay (`odin/pkgstore/model.qnt`)

Model the store lifecycle, lockfile validity, pending transaction flag, dependency presence, sync generation, `lockDigest`, `syncedDigest`, `lastOutcome` and `writeCount` in `odin/pkgstore/model.qnt`. Avoid Quint builtins and reserved names (`head`, `next`, `item`) and never place `val` bindings after effects.

Assert an invariant `inv` covering sync generation monotonicity, refusal preservation, stale-pin rejection, unsynced-run rejection and zero-write guarantees for `checkout`, `temp-run` and all refusals.

Generate deterministic ITF traces via `quint test` for every success and refusal class (install, overwrite refusal, missing dependency, ci pin match, ci stale pin refusal, corrupted lockfile, update, remove, checkout no-write, sync idempotence, unsynced run refusal, synced run success, temp-run no-write). Replay every trace through an independent `odin/pkgstore/replay` binary that drives the public `odin/pkgstore` production decision functions and compares every observable state field after init and each step.

Compile at least one targeted mutant (for example `-define:PKGSTORE_MUTANT=stale_pin` that accepts a mismatched CI pin, plus `-define:PKGSTORE_MUTANT=unsynced_run` that skips the sync check) and require the replay runner to reject the mutant with `STATE_MISMATCH` on the exact witness trace.

## Verification and gate plan

Add `verify:package-store-sync` in `mise.toml` (depending on `noko:raven`, `verify:packages` and `build:hako-sqlite`) and append `verify:package-store-sync` once to `tasks.test.depends`. Preserve all existing tasks and dependencies.

`tests/package_store/gate.sh` (run under `.raven/raven builds run -- sh -e -c`) owns the full gate for `verify:package-store-sync`.

1. Dependency checks via `.agents/skills/odin-package-design/scripts/deps.py`.
   * `odin/pkgstore` forbids `odin/cmd`, `odin/pkgcli`, `odin/runhost`, `odin/runstore`, `odin/flowrun`, `odin/catalog`, `vendor/hako`, `vendor/miko`.
   * `odin/pkgstore/local` requires `odin/pkgstore`, `odin/pkgview`, `odin/pkgarchive`, `odin/pkgregistry`, `odin/runhost` and forbids `odin/pkgcli`, `odin/cmd`.
   * `odin/pkgcli` forbids `odin/pkgstore`, `odin/runhost`, `odin/runstore`, `odin/flowrun`, `vendor/hako`.
   * `odin/cmd/noko` requires `odin/pkgstore`, `odin/pkgstore/local`, `odin/pkgcli`.
   * `odin/pkgstore/replay` requires `odin/pkgstore`, `vendor/raven/quint-odin` and forbids `odin/cmd`, `odin/pkgcli`, `odin/pkgstore/local`.
2. Formal proof checks run `.raven/raven lean prove odin/pkgstore/proofs/Pkgstore.lean`, `.raven/raven quint check odin/pkgstore/model.qnt`, seeded Rust simulation (`quint run`), deterministic ITF witness generation (`quint test`), production replay and compiled mutant rejection.
3. Counted Odin unit tests in both `-o:none` (debug) and `-o:speed` with `-vet`, `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and `-define:ODIN_TEST_THREADS=1` for `odin/pkgstore`, `odin/pkgstore/local` and `odin/cmd/noko`.
4. Real-binary acceptance via `tests/package_store/cli.py` against freshly built debug (`-o:none`) and optimized (`-o:speed`) `odin/cmd/noko` binaries under isolated temporary directories beneath `RAVEN_RUN_DIR` (resolved through `scripts/odin_paths.py` with `TMPDIR`, `TMP`, `TEMP`, `HOME`, `cwd` and SQLite DB all isolated inside the run directory). Exercise both `noko package` and `noko workflow package` routes across every verb.
   * `install` from directory, `.nokopkg` archive and local registry, `--overwrite`, transitive dependency install, missing dependency refusal and `--locked` delegating to `ci`.
   * `ci` strict pin replay, stale pin mismatch refusal and corrupted lockfile refusal.
   * `update` dry-run and real update, plus not-installed refusal.
   * `remove` with SQLite pruning, dependent-package refusal and not-installed refusal.
   * `checkout` to writable target with byte-identical store, lockfile, receipts and SQLite before and after, plus overwrite guard and refused GitHub URL.
   * `sync` across `user`, `project` and `all`, idempotent second run, text and JSON output, and tampered tree refusal.
   * `run` refusing an unsynced store with `UNSYNCED_HINT`, succeeding after `sync` through `runhost` and the offline Miko fixture, and `temp-run` executing from a directory and archive with zero `main` SQLite mutation.

In `tests/package_lifecycle/cli.py`, update `UNAVAILABLE` to `("publish",)` only so `publish` retains its exact unsupported error and no-write invariant, and add independently specified positive and refusal checks for the 8 verbs in this slice across both routes.

## Open parity gaps

The following historical Rust capabilities depend on live network endpoints, external runtimes or separate slices and remain explicitly refused offline.

* GitHub `install`, `checkout`, `update` and `ci` of public repositories are implemented in `noko-package-github.md` (written, not yet built or run). Private repositories remain refused.
* Remote HTTPS registry fetching or `--refresh` against live endpoints.
* `Cli.package.publish` (handled in a separate independent slice and kept unavailable in `odin/pkgcli`).
* Container pre-install scanning (`--pre-install-check` container runner) and external package code execution.

The workflow verification step owns `git diff --check HEAD`, the checkout scope validator, and `mise run --jobs 1 --continue-on-error verify:package-store-sync ::: verify:local-package-contracts ::: verify:package-lifecycle ::: verify:catalog-durable ::: verify:packages`. No verification commands run during this design revision.
