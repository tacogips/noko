> Installed stores, unpacked registries and HTTPS catalogs: see `noko-plugin-catalog.md`, which replaces the limits below.

# Legacy plugin acquisition, node install, action and command execution

Revision against historical Rust `a5e62e1a` and independent base `87cbcbec`.
This document defines the package boundaries, command contracts, storage and
transport rules, formal proofs and verification gates for `Cli.node.install`,
`Cli.plugin.download`, `Cli.plugin.action` and `Cli.plugin.exec`.
Check results come from the verification step and are not recorded here.

## Historical and current anchors

Historical behavior comes from five files at `a5e62e1a`.

* `src/commands/node.rs` (`NodeCommand::parse`, `NodeCommand::execute` and the
  `install` branch of `NodeCommand::run`, including workflow-package refusal
  with exit status 2 and manifest identifier verification).
* `src/commands/plugin.rs` (`PluginCommand::parse`, `valid_download_args`,
  `valid_exec_args`, `install_from_registry` and top-level `--scope` and
  `--working-dir` scanning).
* `src/commands/plugin/acquire.rs` (`download_scoped`, `transaction_lock`,
  `install_release_at`, `check_catalog_serial`, `decode_release` and
  `verified-releases` sidecar writing).
* `src/commands/plugin/action.rs` (`run`, `distinct_store_roots`, `--offline`,
  scoped lookup, manifest and trust checks and confined launch).
* `src/commands/plugin/exec.rs` (`run`, `--list`, `--sandbox`, `--grant-cwd`,
  `grantable_cwd`, denial enforcement, auto-install checks and trailing `--`
  arguments).

Current Odin routing and boundaries at `87cbcbec` constrain where new code
lives.

* `odin/cmd/noko/main.odin` routes `node list|search` to `node_catalog_main`,
  `node run` to `nrhost.process_main`, `plugin config|config-dir` to
  `plugincli.process_main` and `pluginregistry/local` verbs (`list`, `enable`,
  `disable`, `log`, `install`, `link`, `unlink`, `uninstall`, `update`,
  `trust`, `search`) to `pluginlocal.process_main`.
* `odin/pluginregistry/manifest.odin` restricts manifests to inert data-only
  declarations.
* `verify:local-plugin-lifecycle` forbids `odin/pluginregistry` and
  `odin/pluginregistry/local` from importing `vendor`.
* `verify:node-catalog` forbids `odin/nodecatalog` and `odin/nodecatalog/local`
  from importing `vendor`.

## Scope and package architecture

Keep `odin/pluginregistry`, `odin/pluginregistry/local`, `odin/pluginpolicy`,
`odin/pluginpolicy/local`, `odin/nodecatalog` and `odin/nodecatalog/local`
untouched so their vendor-free boundaries and existing verification gates stay
intact.

Introduce one pure decision package and one local Darwin adapter, then wire two
CLI entry files in `odin/cmd/noko/main.odin`.

* `odin/pluginexec` owns pure argument parsing, extended plugin manifest
  parsing, trust-tier calculation, command denial matching, signed catalog
  release verification, protected working directory checks and pre-launch
  admission decisions. It has its own bounded TOML reader because the reader in
  `odin/pluginpolicy/local` is private. It imports only `odin/pluginregistry`
  and Odin core packages including `core:crypto/ed25519`. It forbids `vendor`,
  `odin/pluginexec/local`, `odin/cmd`, `odin/aicli`, `odin/adapter`,
  `odin/runhost`, `core:os` and `core:sys/posix`.
* `odin/pluginexec/local` imports `odin/pluginexec`, `odin/pluginregistry`,
  `odin/pluginpolicy/local` (whose `show` yields the merged policy and keeps the
  user catalog table) and `vendor/odin-http-client/odin/http`. It owns store
  resolution of commands and actions. It forbids `odin/cmd`, `odin/aicli`, `odin/adapter` and `odin/runhost`. Private Darwin
  files own filesystem descriptors, `flock` locks, atomic publication,
  `catalog-serials.json`, `verified-releases` sidecars, configuration reading,
  loopback HTTP catalog fetches, staging cleanup and confined fixture
  subprocess execution. Non-Darwin targets live in `_other.odin` and refuse
  explicitly without fallback.
* `odin/cmd/noko/node_install_darwin.odin` owns `node_install_main` and is
  wired in `odin/cmd/noko/main.odin` for exact `node install`.
* `odin/cmd/noko/plugin_exec_darwin.odin` owns `plugin_exec_main` and is wired
  in `odin/cmd/noko/main.odin` for exact `plugin download`, `plugin action` and
  `plugin exec`.

All edits stay within `docs/migration/noko-legacy-plugin-exec-acquire.md`,
`odin/cmd/noko/main.odin`, `odin/cmd/noko/main_test.odin`,
`odin/cmd/noko/node_install_darwin.odin`,
`odin/cmd/noko/node_install_darwin_test.odin`,
`odin/cmd/noko/plugin_exec_darwin.odin`,
`odin/cmd/noko/plugin_exec_darwin_test.odin`, `odin/pluginexec/`,
`tests/plugin_exec/` and the matching tasks in `mise.toml`.

### Lifetime, ownership and Odin safety rules

* Borrow input slices and strings only for the duration of a single call.
* Allocate owned results with the caller allocator and provide one matching
  `destroy_*` procedure per owned type.
* Release partial allocations, staging directories, file descriptors and locks
  on every normal and error exit.
* Check signed indices against bounds before unsigned conversion, keep lengths
  and offsets in matching types, and guard zero progress and short reads or
  writes.
* Never use Odin reserved words `foreign` or `distinct` as identifiers.
* Keep private helpers marked `@(private)` or `@(private = "file")` and verify
  inaccessibility with a negative compile probe.

## Command contracts

All usage errors exit 2 before touching stores, config files or network
endpoints. Runtime, policy, drift, signature and IO refusals exit 1 with
bounded diagnostics on stderr and no partial success output on stdout.
Successful acquisition or install exits 0. Action and command execution
propagate the child exit code and exit 1 if terminated by a signal.

### `noko node install`

Grammar matches `src/commands/node.rs`.

* `noko node install <plugin> [--scope auto|project|user] [--registry ID] [--source PATH]`
* `noko node install --help` or `-h` prints usage and exits 0.
* Accept separate or attached `--flag=value` forms, reject duplicate options,
  empty values, unknown options, `--refresh`, `--output` and missing plugin
  operands with exit 2.
* Resolve the candidate local path from `--source` or, when `--source` is
  absent, from the positional `<plugin>` operand relative to the current
  working directory. If `noko-package.json` or `riela-package.json` exists as a
  regular file inside that directory, print
  `workflow packages must be installed with noko package install <path>` to
  stderr and exit 2.
* `--scope project` targets `WORK/.noko/plugins`. `--scope user` and
  `--scope auto` target `HOME/.noko/plugins`.
* When `--source` is absent and `--registry ID` is given, read user-only
  `[plugin.catalog]` config from `$XDG_CONFIG_HOME/noko/config.toml` when
  `XDG_CONFIG_HOME` is non-empty and absolute, falling back to
  `$HOME/.config/noko/config.toml` (matching `odin/plugincli/cli_darwin.odin`
  and `odin/pluginpolicy/local/store_darwin.odin`), verify that its configured
  `registry_id` matches `ID`, and acquire the signed release through the shared
  catalog installation path into the selected scope.
* When installing from a local source path, parse and validate the plugin
  manifest in `odin/pluginexec`. If `--source` was supplied, require
  `manifest.id == <plugin>` and refuse mismatches with
  `plugin source does not match requested identifier`.
* Refuse duplicate installations in the target store, pin manifest and
  executable digests, copy files into `STORE/installed/<id>` with private
  permissions and publish v1 `registry.json` atomically under
  `.registry.lock` and `.release-transaction.lock`.

### `noko plugin download`

Global `noko plugin` flags `--scope user|project` and `--working-dir DIR` are
parsed anywhere after the operation word and strictly before any `--`
terminator, matching `src/commands/plugin.rs`. Once `--` is encountered, option
scanning stops and all tokens after `--` are forwarded verbatim as trailing
child arguments so child operands cannot redirect store or policy roots.

* Grammar matches `valid_download_args`. Require exactly one non-flag plugin ID
  accepted by `pluginregistry.valid_id`, at most one `--dry-run` flag and no
  other options.
* Refuse immediately if the plugin ID is already installed or linked in either
  `HOME/.noko/plugins` or `WORK/.noko/plugins` with
  `plugin is already installed or linked`.
* Load `[plugin.catalog]` from the user config file only, resolved as
  `$XDG_CONFIG_HOME/noko/config.toml` when `XDG_CONFIG_HOME` is non-empty and
  absolute and falling back to `$HOME/.config/noko/config.toml`. If
  `WORK/.noko/config.toml` declares `[plugin.catalog]` (when its canonical path
  differs from the user config file), refuse with
  `plugin catalog enrollment is user-only`.
* If `[plugin.catalog]` is configured, fetch the signed catalog index over
  loopback HTTP via `vendor/odin-http-client/odin/http`, verify the release's
  Ed25519 signature using `core:crypto/ed25519` against the configured
  publisher keys,
  check `catalog_serial >= last_accepted_serial` from
  `HOME/.noko/plugins/catalog-serials.json`, verify release manifest identity
  and version match, and refuse any manifest declaring `[[build]]` hooks with
  `catalog plugin declares build hooks`.
* On `--dry-run`, print
  `<id>\t<version>\t<archive_sha256>\tsha256:<manifest_digest>` to stdout and
  exit 0 without creating or modifying stores, sidecars or serials.
* When `[plugin.catalog]` is not configured, both forms refuse with
  `plugin catalog endpoint is not configured`. Historical dry-run discovery
  through local package registries is not available here and is a parity gap.
* On non-dry-run configured acquisition, download the uncompressed ustar
  archive from the loopback catalog into bounded memory, verify archive SHA-256
  and manifest digest, take the user store `.release-transaction.lock`,
  re-check serial monotonicity, stage the tree beside its destination in the
  selected scope store, write `verified-releases/<id>.json` for user scope,
  publish the record and then persist `catalog-serials.json`. Before any tree
  changes, the new serial file is written, synced and closed under both locks
  as a private 0600 stage in a fresh 0700 holder directory below the user
  store, known by the identity read from its open descriptor. A stage that
  cannot be made installs nothing. One that is missing or replaced just before
  publication leaves the plugin unpublished. After the record is published the
  stage is captured under a second name, checked, renamed over the recorded
  file and checked again. Both captures inside the holder, for transfer and for
  removal, are exclusive renames: a file another writer put at the destination
  is never replaced. It stays with the holder, which the diagnostic names, and
  an operator inspects and removes both. A transfer collision leaves the
  recorded serial unchanged and keeps the plugin; a removal collision also
  keeps the stage. Cleanup removes only the file that was written and an empty
  holder; anything else stays and is named. A failed rename or directory
  sync after the record is published keeps the plugin and fails, saying whether
  the recorded serial is unchanged, written but not confirmed durable, or not
  confirmed at all. The next acquisition recovers such a serial: registry
  install, download and automatic acquisition reconcile the pending intents
  home-wide before they judge a duplicate or a rollback, and the install does so
  again under its transaction lock before the last admission. The decision is in
  `odin/pluginexec/intent.odin`, its storage and reconciliation in
  `odin/pluginexec/local/recover_darwin.odin`. A confirmed publication
  settles or advances it only when release evidence bound to that publication,
  supplied by the caller and never taken from the intent, the file digests or a
  stage, names the same registry, plugin, version, target and archive digest and
  the installed path, manifest and tree match. Missing or incomplete evidence
  blocks and another release is a mismatch; both keep the intent, also when the
  recorded serial already covers it. A user publication's evidence is its
  verified sidecar. A project store has none, so its evidence is a receipt in
  the user store, which nothing reads for trust.
  * Intents are private files `serial-intents/<SHA-256 of the installed
    path>.intent` in the user store, receipts `serial-receipts/<same>.json`. An
    intent is made durable before any effect and never replaces a pending one.
  * Reconciliation takes the transaction lock and the index lock of the intent's
    store. It reaches the user store and that store one component at a time
    without following a link, takes the existing lock files without creating
    them, reads everything from the held directories and refuses when a path no
    longer leads to them. It syncs the store before it calls anything absent or
    confirmed, reads the installed manifest and tree again and requires the
    evidence record to equal the index record. Only an enabled installed record
    of the intended folder is followed: a linked or disabled one opens nothing.
    A missing store or lock, a failed sync, a changed record, missing evidence
    or a damaged intent keeps the intent. With no intent folder it reads nothing
    and writes nothing.
  * A project store that is not laid out (no index lock) is not made while a
    pending intent or capture records an installation in it, for any plugin, or
    while one of them cannot be judged. The install refuses under the
    transaction lock, before any project folder or lock exists, and names the
    file. An empty store at that path would show a published install as never
    made.
  * The user store is `.noko/plugins` below the resolved HOME, as spelled: it is
    never resolved again, also under the transaction lock. Only a folder that is
    not there holds no intent. A link, another kind of object or a failed open
    on the way refuses every catalog acquisition and every install.
  * An intent is removed in two steps. It is moved to `<same>.capture`, and only
    the file that was judged is deleted there. Another file that was moved goes
    back while the intent name is free and otherwise stays captured. A captured
    intent is reconciled like any other, before the intents, and nothing new is
    persisted for its path while it exists. The diagnostic names the file that
    stays. A removal whose folder sync fails is reported as unconfirmed and is
    not counted as done; after a crash the file may be judged again, which
    cannot lower a watermark.
  * A watermark is only raised, for the intent's registry, and the intent goes
    only after that file is synced and confirmed, or already covers the serial,
    or nothing was published.
  * A dry run reconciles read-only: it writes and removes nothing and judges
    rollback against the watermark that recovery would record.
  * A pending intent of the requested registry, or of the installation path,
    that cannot be resolved refuses the acquisition and names the file that
    stays. An intent that cannot be decoded refuses every registry. A project
    store that was deleted with an intent pending keeps blocking its registry
    until the named file is removed.
  * The install persists the exact intent before its first effect, binding the
    tree digest, and writes the user sidecar or the project receipt before the
    index is published. A receipt grants no trust. An intent that cannot be
    recorded installs nothing.
  * A catalog install reads both scopes again under the transaction lock, so a
    publication that finished in the other one refuses it as installed. It takes
    the index locks in path order and does not create a store to look into it. A
    source install looks at its target scope alone.
  The plugin index and a verified sidecar are replaced
  through the same kind of owned stage, in a `.index.*` or `.sidecar.*` holder
  beside the file: no staging name is removed before it is created, and a file
  another writer put in the holder stays and is named. A tree left without a record by an interrupted
  install is removed by the next install, after both removal paths were
  prepared and checked.
  A lock holder reads its store again: a root that cannot be looked up, or is
  no longer there, is an unsafe store and never an empty one. Only `ENOENT`
  is absence, also during discovery.
  A source tree or a list of catalog names that cannot be read or kept whole
  refuses the operation.
  Both reads of `catalog-serials.json`, before the download and under the lock,
  treat only a missing file at the whole path as an empty watermark. A path,
  buffer or decode that cannot be allocated refuses the operation.

### `noko plugin action`

* Grammar requires at least `<plugin>` and `<action>`, with optional
  `--offline` and global `--scope` or `--working-dir` flags only before `--`,
  and all tokens after `--` forwarded verbatim as trailing child arguments.
  Validate `<plugin>` with `pluginregistry.valid_id`.
* Deduplicate `HOME/.noko/plugins` and `WORK/.noko/plugins` by canonical path so
  `WORK == HOME` counts one store once.
* Load effective merged policy and user-only `[plugin.catalog]` config using
  `$XDG_CONFIG_HOME/noko/config.toml` when `XDG_CONFIG_HOME` is non-empty and
  absolute, falling back to `$HOME/.config/noko/config.toml`, merged with
  `WORK/.noko/config.toml`.
* Look up `<plugin>` across distinct stores. If absent and neither `--offline`
  nor disabled `auto_install` blocks acquisition and `[plugin.catalog]` is
  configured, verify the
  signed release, refuse if the action declares `host_scopes` or the manifest
  declares `[[build]]`, `[[events]]` or `[[startup]]`, install the release and
  reload stores. Otherwise return `plugin action not found` with exit 2.
* Refuse if the plugin record is disabled (`plugin is disabled`), if `<plugin>`
  resolves to conflicting entries across scopes (`ambiguous plugin action`), if
  the manifest does not declare `<action>` (`plugin action not found`, exit 2),
  if the action lacks a workflow binding or executable entrypoint, or if the
  manifest digest, manifest ID or pinned binary digest drifted since
  registration.
* An action that is acquired first has its whole argument list (declaration,
  options, trailing words) prepared before the release is downloaded. What is
  then installed must declare the same executable, arguments, workflow bindings,
  host scopes and confinement as the signed action. An installed action has its
  list prepared before it is admitted.
* Compute required trust tier from declared `host_scopes` (`Read` when empty,
  `Write` for write scopes, `Emit` for emit/admin scopes) and require the
  recorded `trust_tier` to be present and at least the required tier.
* Launch the pinned fixture executable in a confined child process with a
  scrubbed environment, trailing arguments, bounded stdin up to 8 MiB and
  forwarded stdout and stderr.
  Each launch runs a copy of the verified executable under a name it alone
  holds, and removes it after the child. The removal needs no memory, never
  takes another file that holds the name, and its failure is reported without
  replacing an earlier result; a successful child then ends in a failure.
  Standard input is copied into a private file that is unlinked at creation and
  belongs to one invocation. A short or failed transfer, or more than 8 MiB,
  launches nothing. Every argument and environment string is prepared before the
  fork, and the child keeps no descriptor above its three streams.

### `noko plugin exec`

* Grammar matches `valid_exec_args`. Accept `--list`, `--offline`,
  `--sandbox auto`, `--grant-cwd read|write`, a command name and optional `--`
  followed by verbatim trailing child arguments. Parse global `--scope` and
  `--working-dir` flags only before `--`. Reject duplicate flags, unknown flags,
  `--sandbox` values other than `auto`, `--grant-cwd` values other than `read`
  or `write`, `--list` combined with `--grant-cwd` or a command or `--`, and
  missing command when `--list` is absent. All usage violations exit 2.
* Load effective merged policy from the user config file
  (`$XDG_CONFIG_HOME/noko/config.toml` when `XDG_CONFIG_HOME` is non-empty and
  absolute, falling back to `$HOME/.config/noko/config.toml`) and
  `WORK/.noko/config.toml` using `odin/pluginpolicy` merge rules so project
  config can only add denials and disable `auto_install` and can never relax
  user policy.
* On `--list`, scan enabled plugins across distinct stores, admit each plugin
  manifest and digest, warn on stderr and skip any plugin that fails admission,
  and print sorted unique command names one per line.
* On command execution, check the command name against effective denials
  immediately and refuse matches with `plugin command denied by policy`.
* If `--grant-cwd` is set, validate the canonical current working directory
  against protected paths (`/` root, `HOME`, any path containing `.noko/plugins`,
  a directory containing `.noko/plugins` and the parent directory of the `noko`
  executable) and refuse protected targets before launch.
* Resolve the command across distinct stores (or auto-install when absent,
  online, `auto_install` enabled, catalog configured, no
  `host_scopes` and no `[[build]]`, `[[events]]` or `[[startup]]` hooks,
  verifying the installed command definition matches the signed manifest
  command).
* Combine manifest default `args` and user trailing arguments after `--`, and
  re-check effective denial rules against the full command and argument vector
  (`command_allowed`).
* Refuse `stdin = "tty"` with `plugin command tty mode is not supported`.
* Verify manifest digest, pinned executable digest and required trust tier
  (`required_tier(command.host_scopes, command.cwd_access == Write)` compared
  against recorded `trust_tier`, plus refusing `--grant-cwd write` unless the
  command declares `cwd_access = "write"`).
* Launch the pinned fixture executable in a confined child process with
  scrubbed environment, validated working directory grant when requested,
  bounded stdin up to 8 MiB and forwarded stdout and stderr.

## Storage, catalog and cryptographic contracts

* `registry.json` remains strict v1 compatible with `odin/pluginregistry`.
  Every record written by `node install` or `plugin download` encodes all
  required fields in historical writer order, sets `binary_digests` to the
  sorted map of relative executable paths to lowercase 64-hex SHA-256 digests,
  sets `trust_tier` to `Read` by default and ends with a single line feed.
* `verified-releases/<id>.json` matches `pluginregistry.decode_verified`
  (`record`, `signature_sha256`, `installed_dir_digest` and `release_id`).
* `catalog-serials.json` stores a private (`0600`) JSON object mapping registry
  IDs to non-decreasing `u64` serial numbers. Any serial strictly less than the
  stored value is refused.
* Catalog HTTP transport uses `vendor/odin-http-client/odin/http` with plain
  HTTP restricted strictly to loopback addresses (`127.0.0.1` or `::1`),
  bounded body sizes and explicit timeouts. No public endpoints or live
  providers are contacted.
* Cryptographic checks use only Odin standard library implementations
  (`core:crypto/ed25519` for catalog index signatures and `core:crypto/sha2`
  for archive, manifest, binary and tree digests).
* Atomic publication uses `O_NOFOLLOW`, owner and mode checks, `F_FULLFSYNC`
  and `renameat` under `.release-transaction.lock` and `.registry.lock`.
* `installed_dir_digest` hashes the sorted regular files. For one file it equals
  the registry single file tree digest.
* The verified executable bytes are copied to a private file in the store state
  directory and that copy is launched.

## Formal verification contract

### Lean proof

Create `odin/pluginexec/proofs/Pluginexec.lean` with zero placeholders (no
`sorry`, `admit`, `axiom`, `native_decide` or `unsafe`). Model the pure
admission and acquisition decision state and prove the core safety theorems.

* Denial safety. If any effective denial rule matches the command or its final
  argument vector, `decideLaunch` returns refusal and never returns `.Allow`.
* Drift safety. If the manifest digest, manifest ID or pinned binary digest
  differs from the registered record, `decideLaunch` returns refusal.
* Trust safety. If the plugin is disabled, untiered or holds a trust tier
  strictly below `requiredTier`, `decideLaunch` returns refusal.
* Acquisition safety. If a release has a build hook, an already-installed
  plugin ID, an invalid signature or a serial smaller than the stored serial,
  `decideAcquire` returns refusal.

### Quint model, deterministic replay and mutants

Create `odin/pluginexec/model.qnt` and `odin/pluginexec/replay/`.

* Avoid Quint reserved builtins `head`, `next` and `item`, and never place
  `val` bindings after effect expressions.
* Model plugin registry state, catalog serial watermarks, effective denial
  rules, manifest and binary digests, trust tiers and launch or acquisition
  outcomes.
* State invariant `safe` asserting that no launch occurs when denied, disabled,
  drifted, ambiguous or under-tiered, and no acquisition commits on duplicate
  install, build hooks, invalid signature or serial rollback.
* Include deterministic `*_run` witness tests covering happy paths and every
  refusal class.
* Build `odin/pluginexec/replay` as a separate package that replays Quint ITF
  traces through the public `odin/pluginexec` decision procedures.
* Provide seeded mutants behind `#config(PLUGINEXEC_MUTANT, "")`
  (`allow_denied`, `skip_drift`, `skip_trust`, `allow_serial_rollback`,
  `allow_build_hook`) and verify that every mutant fails replay.

## Verification gate and test plan

Add `verify:plugin-exec-acquire` to `mise.toml` and include it in
`[tasks.test]` `depends` while preserving all existing tasks. The gate runs
under `.raven/raven builds run` with isolated temporary directories from
`scripts/odin_paths.py`.

1. Package boundary checks via `deps.py`.
   * `odin/pluginexec` requires `odin/pluginregistry` and forbids `odin/pluginexec/local`, `odin/cmd`, `odin/aicli`,
     `odin/adapter`, `odin/runhost` and `vendor`.
   * `odin/pluginexec/local` requires `odin/pluginexec`, `odin/pluginregistry`,
     `odin/pluginpolicy/local` and `vendor/odin-http-client/odin/http` and forbids
     `odin/cmd`, `odin/aicli`, `odin/adapter` and `odin/runhost`.
   * `odin/cmd/noko` requires `odin/pluginexec` and `odin/pluginexec/local`.
2. Private symbol probe confirming internal parser, storage and launcher
   helpers in `odin/pluginexec` and `odin/pluginexec/local` fail to compile
   when imported from outside.
3. Lean proof check via `.raven/raven lean prove` plus keyword scan rejecting
   `sorry`, `admit`, `axiom`, `native_decide` and `unsafe`.
4. Quint check, deterministic `*_run` ITF trace export, randomized invariant
   runs, production replay and mutant negative controls.
5. Native unit tests in both `none` (`-debug`) and `speed` modes with
   `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and `-define:ODIN_TEST_THREADS=1`
   for `odin/pluginexec`, `odin/pluginexec/local` and `odin/cmd/noko`
   (`main_test.odin`, `node_install_darwin_test.odin`,
   `plugin_exec_darwin_test.odin`).
6. End-to-end integration harness `tests/plugin_exec/check.py` running both
   debug and speed `noko` binaries against isolated synthetic plugin fixtures
   and an owned loopback HTTP catalog server covering `node install`,
   `plugin download`, `plugin action`, `plugin exec`, `XDG_CONFIG_HOME` user
   config resolution (denials, `auto_install = false` and `[plugin.catalog]`
   enrollment), `--` option termination forwarding `--scope` and `--working-dir`
   verbatim to children, drift tampering, denial enforcement, CWD grant
   refusals, serial rollback refusal and recovery.

## Explicit parity limits

* No live network catalog, real publishing, real accounts, credentials or
  external package execution are supported or claimed.
* macOS kernel sandbox profiles (`sandbox-exec`) and interactive `tty` stdin
  mode are outside this local fixture lane. `--sandbox auto` runs the confined
  fixture launcher with scrubbed environment and CWD grant enforcement, while
  unsandboxed execution and `tty` stdin refuse explicitly.
* Storage and process execution are implemented for Darwin only. Non-Darwin
  builds refuse explicitly.
* Auto-install suppression after uninstall is not persisted by the Odin store,
  so it is not enforced.
* No official registry trust anchor is embedded. Every catalog needs configured
  publisher keys.
* Records written here pin executables. The existing `noko plugin` verbs that
  admit data-only manifests (`enable`, `disable`, JSON `list`) refuse them as
  unsupported.
* Unsandboxed approval and `--sandbox off` are not offered.
* Agent access remains behind Miko and is not touched by this lane.
