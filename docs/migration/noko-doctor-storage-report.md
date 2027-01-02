# Read-only doctor storage

Design review approved this plan. The implementation is written. The full gate has not passed yet. One run stopped at the Lean proof. That proof is edited and awaits a rerun. The historical baseline is `a5e62e1`, chiefly `src/commands/maintenance/doctor.rs`, the maintenance scanner, the CLI catalog and `tests/integration/cli_maintenance.rs`. Only `Cli.doctor.storage` moves here.

## Route and ownership

Keep the local branch in `odin/cmd/noko/main.odin` as the sole hook. In `local_main` select only group `doctor` with exact first argument `storage` before `parse_local`. Preserve profile doctor, its help and readiness exits, every other branch, grant and owner check. The historical bare alias would collide. Leave `noko.doctor` and its ordered operator tables intact. Expose storage usage through its own help. No service binding.

Put scope selection, walk admission, checked accumulation and ranking in `odin/doctorstorage`. Export only typed inputs, results and decisions needed by the host and replay. No filesystem, process, SQL, transport, test or host imports. Put descriptor reads in Darwin files in `odin/doctorstorage/local`. Import the pure package there. Keep argv, environment selection, rendering and exit mapping in the command host. Follow the descriptor pattern in `odin/localconfig` without exporting private profile helpers.

Borrow argv and observation slices for one call. Copy retained names before advancing the iterator. The caller supplies the allocator and releases the report once. Readers defer every descriptor, iterator, statement and connection close on success, refusal and cancellation. Release partial allocations on failure. Bound scratch independently of top. Check lengths in Odin int before converting to native sizes.

## Command contract

```text
noko doctor storage [--scope user|project|all] [--working-dir PATH] [--top N] [--output text|json]
```

Default to user, current directory, 20 and text. Accept separate values and nonempty attached values. Consume every occurrence and use the last value per option, including output. Parse top as checked unsigned machine decimal with optional leading plus. Accept zero and leading zeros. Never allocate by requested top. Reject overflow, negatives, empty or missing values, unknown flags, extra operands and invalid enums before any observation. Exit 2 with bounded usage on stderr and empty stdout. Help via `-h` or `--help` exits 0 without observation. Never echo rejected input.

Require absolute HOME. Use `HOME/.noko/nokoapp` as app_root for user storage and `working_dir/.noko` for project. This app root is a design assumption from the default runtime paths in `src/composition/config.rs`. The historical doctor receives it from composition. Confirm at review. Do not substitute NOKO_STATE_DIR, the profile directory or the database parent. Resolve relative working paths from the invocation directory without changing cwd. Preserve supplied spelling in working_dir and joined display paths. Never expand shell syntax. Inspect only the entry for `HOME/.riela`. Even a dangling link sets both legacy flags. Never descend into legacy data, including through an overlapping working path.

## Accounting invariant

1. Visit the selected roots in user then project order for all. Each immediate child contributes one row with its full path and logical bytes. Include arbitrary names, files, empty directories and zero rows. Keep equal basenames, hard links and repeated root occurrences distinct. Do not count root metadata or collapse by inode.
2. Walk from trusted descriptors with no following of links at any component. Check identity on descent. Never open special files or read file contents for size. A link contributes zero. A directory contributes only its descendants. Other entries contribute the observed metadata length. Start each child at depth zero with 100000 visits. Admit iff depth is at most 64 and visits remain. Charge once before stat, including failure and links. Stop enumeration at exhaustion. Use deterministic name order before spending a shared subtree budget.
3. Missing root and empty root yield no rows. Distinguish absence, wrong type, refused link and read failure. Keep a listed child at zero after failed stat. On interrupted enumeration keep completed contributions once, stop that iterator and continue unaffected siblings or roots. Mark incomplete observations with bounded reason codes. Never restart and double count. A depth or visit cutoff also marks partial. Totals describe observed bytes only.
4. Sum all rows with checked u64 addition before taking any prefix. Sort bytes descending then full path ascending by case-sensitive component order as in Rust Path. Preserve encounter order for exact ties. Emit the first min(top, count) rows. Zero hides all rows and leaves the sum unchanged.
5. Proposed hard ceilings per report are 100000 immediate rows, one million directory entries examined and 64 MiB owned storage including sort scratch and encoded output. Check capacity before append. Refuse excess, unrepresentable names, arithmetic overflow, allocation failure or unsafe base resolution with exit 1 and a bounded diagnostic. Never publish an arbitrary capped prefix as complete. Buffer before writing. Fail on short or interrupted output that cannot be completed. Never switch formats or retry the report.

## One report

Exit 0 for a rendered observation, including diagnosed partial reads and unavailable optional services. Emit one JSON object and newline for json. For text emit sorted top-level keys each followed by `": "`, the same JSON value and newline. Escape names and paths exactly once. Use deterministic field and diagnostic order. No banners, raw errors, environment dump, config values, file contents or probe transcripts.

Keep `home`, `app_root`, `working_dir`, `legacy_riela_present`, `legacy_riela_symlink` and `storage` with scope, bytes and stores of path and bytes. Add a bounded `diagnostics` object keyed by component with status and reason counts for partial, refused or unavailable observations. Keep optional diagnostics separate from byte completeness.

* Resolve `config.path` under absolute XDG_CONFIG_HOME or the unset fallback `HOME/.config`, then `noko/config.toml`. Reject relative XDG. Report absent_defaults or valid with valid true only after admission. Invalid input gives invalid, false and a safe error. Unsupported validation gives unavailable and false. Do not treat a readable file as valid.
* Inspect selected `packages` directories under `HOME/.noko` and `working_dir/.noko`. User locks live at the store root and project locks at its parent. Respect `noko-lock.json` before `riela-lock.json`, strict decoding and the 16 MiB limit. Skip absent stores and absent locks. Diagnose unrecognized, corrupt, dangling or inaccessible state separately. Exercise the historical `packages.lock.json` fixture as unsynced evidence without blessing its schema.
* In `package_sync` include scope, canonical store_root and synced. Include the historical hint `package store not synced to database; run 'noko package sync'` on false and a safe error on failed observation. True requires a trusted consistent lock digest after removing its leading `sha256:` and one exact matching `package_sync_state.lock_digest` by store_scope and store_root. Use only an admitted database path and existing strict read-only Hako SQLite support. Missing file, table or row, duplicate rows, mismatch and query failure cannot establish sync. No create, migration, sidecar, lockfile write, repair or Turso. If safe consistent reads are unavailable, leave sync explicitly unavailable and false.
* Preserve `tools` keys git, docker, podman, container, bwrap and sandbox-exec. Only approved local discovery in absolute PATH entries may establish presence. Never run arbitrary PATH binaries. Keep `sandbox_backends` keys bubblewrap, sandbox_exec and container false when disabled or unsupported. Presence alone grants no readiness. Keep `bubblewrap_version.required` at 0.13.1. Missing approved detection gives null detected and false satisfied. For approved banners compare numeric versions and include upgrade or container advice on unsupported versions. No shell or new process probe.
* Read only trusted `app_root/containers.toml` within 256 KiB. Require owned private directory and single-link private regular file with registry checks. Emit only name, runtime, image and default in `containers`. Distinguish missing, invalid and unsupported registry from an admitted empty list. Never launch a container, connection, provider or agent.

Full historical config admission, guarded package reads, registry parsing and version probing need independent evidence. Record each missing capability as a gap with explicit unavailable diagnostics and conservative values. Never substitute fixture answers or claim parity from an empty list.

## Implemented gaps

These stay open. The report never claims readiness or synchronization for them.

* Config admission is not ported. An absent file is `absent_defaults`. A present regular file is `unavailable`.
* Lockfiles get a strict JSON and outer shape check only. Entry fields are not admitted. No database is opened, so `synced` is always false.
* The container registry has no decoder. A trusted file is `unavailable` and `containers` is empty.
* No version probe exists. `detected` is null. The version comparison is exercised by unit tests only.
* Sandbox backends are always false.
* Path normalization drops `name/..` before the walk. When `name` is a link or is missing, the report scans the lexical parent while the displayed path still spells the supplied form. No test covers this case.
* Native tests do not drive the 100000 row, visit or one million entry ceilings on disk. Unit tests and the proof cover the comparisons.

## Integration notes

The only shared edits are the early return in `local_main` and the `verify:doctor-storage` task with its one aggregate entry in mise.toml. New code lives in `odin/doctorstorage`, `tests/doctorstorage` and `odin/cmd/noko/doctor_storage_darwin.odin`.

## Acceptance before integration

* Prove the production admission inequalities, checked sum over admitted contributions and stable comparison in owner-local Lean. Represent paths by ordered component sequences and ties by ordinal. Prove the ranked prefix bound and total independence from top including zero. Run pinned Lean with concrete boundary evaluations and no warnings, placeholders or added axioms. Filesystem identity, native widths and decoding remain native obligations.
* Model selected roots, remaining visits, depth, pending child, accumulated bytes, rows, incomplete reasons, limit and terminal result in Quint. Record operation and inputs after init and every step. Witness wrong scope, link, missing stat, interrupted read, boundary depth, exhaustion, tie, duplicate, overflow, refusal and completion deterministically. Replay decoded inputs through public production decisions from another package. Compare all observables at init and each step. Reject isolated mutants reversing ties, charging excluded nodes, dropping earlier bytes, wrapping sums or summing only visible rows. Require the intended mismatch and restored clean replay. Retain seed and minimized failing ITF for regressions.
* Check direct imports and compiler dependency lists with the package helper. Require the pure dependency from the reader and independent consumer. Forbid reverse imports and provider or transport dependencies. Compile positive public calls and negative private access probes. Check the intended compiler error and restored positive build. Test tracked allocations, cleanup on each injected failure, descriptor balance and exact cap boundaries in both modes.
* Install the real production `noko` pair privately in debug and `-o:speed` with established ODIN flags. Test the historical project sizes 3 and 20 at top 1 for total 23 and sole row 20. Change names and sizes between calls. Compare an independent full oracle across scopes, 21 default candidates, top 0, maximum, ties, overlapping roots, spaces, escapes and relative cwd. Parse every text value against JSON. Check repeated output flags in both orders, attached forms, malformed options, help, exits, streams and old profile and adjacent routes.
* Exercise absent and empty trees, unknown names, legacy sentinel, dangling and live links at every level, link replacement, unreadable entries, interrupted iterators, disabled backends, corrupt config, registry, locks and database. Test matching and stale durable evidence where supported. Feed synthetic 0.9.0 and 0.13.1 banners to the comparison only. Use controlled reader faults for transient failures and verify recovery after restoration. Compare before and after trees, content, modes, links and database sidecars. Assert no extra paths, leaked canaries or dispatch. Keep fault injection out of release argv and environment.
* Add only `verify:doctor-storage` once to `tasks.test.depends` in mise.toml. Follow the Raven foreground pattern with `noko:raven`, `verify:packages`, `build:hako-sqlite` and `build:noko`. Preserve every existing task, pin, gitlink, proof and Sonnet 5.6 selection. Fail closed on missing prerequisites, skipped witnesses or incomplete logs.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private temporary variables TMPDIR, TMP and TEMP. Use the checkout's private Raven run for separate build, trace and fixture directories including synthetic HOME, XDG, PATH, cwd and databases. No symlink roots, broad globs, real accounts, secrets, user stores, live processes, network, UI or external services. Clean only owned fixtures. Keep complete logs and final exit statuses for each foreground command.

After approval and implementation the verification node owns `git diff --check HEAD` and `mise run --jobs 1 verify:doctor-storage`. The coordinator owns integrated `mise run test`. Report proof scope, replay, installed CLI results and remaining gaps separately. Leave any unverified obligation open.
