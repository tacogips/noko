# Command Design

This document specifies the command-line interface, exit codes, environment variables, desktop launch flags, and Homebrew distribution units for **noko** (`D12`, `D14`, `D15`, `D16`, `D18`, `D19`, `D20`, `D21`).

---

## 1. Binaries and Dispatch

| Binary | Role |
|--------|------|
| `noko` | Primary workflow, plugin, session, server, and operations CLI (this document). |
| `noko-app` | Native GPUI desktop application (launch flags in section 7). |
| `noko-<tool>[-<tier>]` | Independently installable, compile-time tier-isolated CLI binaries; official plugins execute both via `noko-plugin.toml` and standalone (`D20`, section 5). |

### 1.1 `noko` Command Dispatch

`noko` uses typed parsers over `noko_cliargs::Scanner` (AMB-04 ratified); every route is registered in `noko-surface`.

**Retained top-level subcommands (32; AMB-22 ratified):**

- Workflow (11): `run`, `workflow`, `package`, `node`, `rrun`, `session`, `loop`, `task`, `specialist`, `call-step`, `workflow-call`
- Services (9): `plugin`, `serve`, `graphql`, `gql`, `events`, `routine`, `hook`, `instance`, `environment`
- Catalog (2): `model`, `provider`
- Maintenance (7): `memory`, `cache`, `doctor`, `storage`, `gc`, `setup`, `voice`
- Security and metadata (3): `auth`, `sandbox`, `version`

`task` remains the Work Runtime command. `board` is reserved for the monja store CLI in Phase 7 extension waves, along with `knowledge` and `search` (AMB-02 ratified). `send`, `research`, `topic`, `drone` and `mesh` also belong to extension waves. Ask, flat bot management, remote forwarding, worker and pairing routes are superseded by D25. Historical command descriptions below do not authorize these superseded surfaces.

Leaf commands (no nested subcommands): `gql`, `rrun`, `gc`, `version`, `call-step`, `workflow-call`.

### 1.2 Explicitly Excluded Legacy Commands and Options

| Excluded Item | Reason |
|---------------|--------|
| Legacy tool-forwarding command family (D12/D15) | Rejected with exit code `2` (usage error). |
| Legacy container worker binary and custom RPC worker entrypoint | Removed per `D14` and `D20`: replaced by `herdr`-style `noko-plugin.toml` manifest-and-subprocess plugin execution. |
| `kaiba instance ...`, `graphql note-document`, `serve --note-api`, `serve --note-root` | Excluded by owner ruling (`D1`-`D13`). Passing them fails with exit code `2` (usage error). |
| Apple built-in workflow plugins (`noko/apple-*`) | Excluded per `D16`: `noko-apple` and `noko-apple-reader` are standalone macOS CLI tools only. |
| `package registry sync`, `workflow run --workflow-json`, `workflow run --workflow-json-file` | Stale upstream doc artifacts absent from runtime behavior; use `package temp-run` or `workflow register --mutable`. |
| Deprecated alias binaries (`google-documents`, `google-marketing` reader alias) | Not carried over (`D14`, `D15`). |

---

## 2. Global Conventions

- **Help (`--help` / `-h`)**: Prints clean usage text on stdout and exits `0` on **every** command path, including `noko serve --help` (an intentional Rust-idiomatic fix over the legacy Swift quirk that exited `1` with JSON, per `D15`). Tokens after `--` are never treated as help requests.
- **Version (`--version` / `noko version`)**: Prints the version from root `VERSION`, the binary name, and `runtime: "rust"` (for JSON output).
- **Output format (`--output`)**: Supports `jsonl` (default for machine/streaming commands), `json`, `text`, and `table` (available on `workflow list|status`, `package search|list`, `plugin list`, `session list|latest`, `loop list|history`, and `instance` commands). Defaults: `text` for `package`, `plugin`, `doctor`, `gc`, `storage`; `json` for `cache`, `environment`, `specialist`; `json|text` for `model` and `provider`.
- **Scope (`--scope`)**: `project | user | auto` (and `all` where noted). `direct` is rejected with exit code `2`.
- **Working directory**: `--working-dir` (alias `--working-directory`).
- **Remote selection**: Paired-remote selection is superseded; `--remote` and `--all-remotes` are rejected (AMB-05 ratified).
- **Leading-dash option values**: Option values starting with `-` must be passed as `--option=<value>`.
- **Supported ergonomic aliases**: `--working-directory`, `--source`/`--from`, `--destination`/`--dest`/`--to`, `--overwrite`/`--force`/`-f`, `--event-file`/`--file`, `--query`/`--document`, `--query-file`/`--document-file`, `--local-path`/`--registry-local-path`.

---

## 3. Exit Codes

### 3.1 `noko` Exit Codes

| Code | Constant | Meaning |
|------|----------|---------|
| `0` | `ExitCode::Success` | Command succeeded |
| `1` | `ExitCode::Failure` | Runtime, I/O, validation, or execution failure |
| `2` | `ExitCode::Usage` | CLI usage, argument, or configuration error |
| `3` | `ExitCode::LoopGateFailed` | Loop gate check failed (`loop gates --check`, `loop regress`) |
| `4` | `ExitCode::NoLoopEvidence` | No loop evidence recorded (`loop regress`) |
| `5` | `ExitCode::HandoverSuspended` | Run or resume suspended for handover |
| `125` | `ExitCode::ContainerGuardFailed` | Container isolation verification failed |

`noko gc` exits `0` (success), `1` (target failed or busy), or `2` (usage/config error).

### 3.2 Standalone Plugin / Tool Binary Exit Codes

Each standalone `noko-*` binary defines a typed exit-code enum matching its domain semantics (always `0` for success, `2` for usage errors, and domain-specific non-zero codes for auth/rate-limit/unknown-mutation-outcome/unavailable states, documented per plugin crate).

---

## 4. `noko` Subcommand Tree

### 4.1 `workflow`

| Command | Arguments and Flags |
|---------|---------------------|
| `workflow validate <workflow>` | `--scope`, `--output jsonl\|json\|text`, `--workflow-definition-dir <dir>`, `--executable`, `--structure`, `--host <host>`, `--strict-host`, `--working-dir` |
| `workflow inspect\|usage <workflow>` | Same shared options as `validate` (`usage` is an alias of `inspect`) |
| `workflow list [query]` | `--scope`, `--exclude-mutable`, `--activation active\|deactivated`, `--provenance mutable\|immutable`, `--description <text>`, `--output ...\|table` |
| `workflow status <workflow>` | `--output ...\|table` |
| `workflow register <path> --mutable` | `--overwrite`, `--working-dir`, `--output` |
| `workflow update <workflow> <path>` | `--scope auto\|project\|user`, `--origin-id <id>`, `--output` |
| `workflow delete\|activate\|deactivate <workflow>` | `--scope`, `--origin-id`, `--output` |
| `workflow consolidate` | `--source <workflow>` (repeat, `>= 2`), `--source-origin <WORKFLOW_ID=ORIGIN_ID>` (repeat, unique workflow IDs), `--replacement <path>`, `--retire deactivate\|delete`, `--output` |
| `workflow manifest validate <manifest-path>` | `--output`, `--executable`, `--working-dir` |
| `workflow checkout <workflow>` | `--source`/`--from`, `--destination`/`--dest`/`--to`, `--overwrite`/`--force`/`-f`, `--yes`, `--scope` |
| `workflow create <workflow>` | `--source`, `--destination`, `--overwrite`, `--scope` |
| `workflow self-improve <workflow>` | `--change-set-id`, `--expected-digest`, `--source-session-id`, `--proposal-id`, `--review-session-id`, `--yes`, `--dry-run`, `--reason` |
| `workflow versions <workflow>` | `--output json\|text` |
| `workflow version show <workflow> <snapshot-id>` | `--output json\|text` |
| `workflow version diff <workflow> <from> <to>` | `--output json\|text` |
| `workflow restore <workflow> <snapshot-id>` | `--yes`, `--output json\|text` |
| `workflow definition <action> <workflow>` | Actions: `history\|show\|diff\|update\|update-prompt\|restore\|undo\|redo\|import\|export\|prune\|purge-history`. Value options: `--actor`, `--actor-kind`, `--evidence`, `--expected-revision`, `--expected-version`, `--field`, `--file`, `--from`, `--from-file`, `--history-retention`, `--keep`, `--limit`, `--node`, `--output`, `--patch`, `--reason`, `--session-store`, `--text`, `--text-file`, `--to`, `--to-source`, `--version`, `--workflow-definition-dir`. Flags: `--all-workflows`, `--authored`, `--dry-run`, `--force`, `--overwrite`, `--yes`. |
| `workflow package <...>` | Alias of `package` family |
| `run <workflow>` | See below |

**`workflow self-improve` semantics**: The command derives a change set from the admitted context and proposal of the owned source session; it does not maintain a separate change-set store. `--source-session-id` is required. `--dry-run` proposes a change without publication; `--yes` applies a reviewed change and requires `--change-set-id`, `--expected-digest`, and a non-blank `--reason`. The expected digest is the new definition revision, expressed as 64 lowercase hexadecimal characters. An optional `--proposal-id` checks the proposer execution identity. `--review-session-id` is rejected because the source session supplies the admitted context evidence. Exactly one of `--dry-run` and `--yes` is required. Local application requires a trusted administrator, an owned terminal session, a valid active pinned definition, and the same validation and publication authority used by the in-session apply operation. The command returns a JSON result; exit 0 means proposed, applied, no change, or unchanged; exit 1 means rejection, skip, lookup failure, or application error; exit 2 means invalid options.

**`noko run` options** (in-process ExecutionFactory chain and LocalOwner; AMB-17 ratified):

| Flag | Notes |
|------|-------|
| `--variables <json\|@file>`, `--variables-file <path>` | Mutually exclusive |
| `--node-patch <json>` | Per-node runtime patch |
| `--instance <name>`, `--instance-scope project\|user`, `--save-instance <name>` | Rejected with exit 2; named instances are deferred to IMPL-11 |
| `--mock-scenario <path>` | Local mock scenario |
| `--max-steps <n>`, `--max-concurrency <n>`, `--max-loop-iterations <n>`, `--disable-default-loop-guard` | Execution limits |
| `--default-timeout-ms <n>`, `--timeout-ms <n>` | Step and run deadlines |
| `--agent-silence-warning-ms <n>` (default `120000`), `--agent-silence-monitor-interval-ms <n>` (default `1000`) | Passive silence warnings |
| `--stall-recovery` / `--no-stall-recovery`, `--stall-check-interval-seconds <n>`, `--stall-threshold-seconds <n>`, `--stall-nudge-grace-seconds <n>`, `--stall-strategy nudge\|rerun`, `--stall-nudge-prompt <text>`, `--stall-max-nudges <n>`, `--stall-max-handover-restarts <n>` | Built-in Node Stall Watchdog run-level overrides (`D18`; validated before session creation) |
| `--artifact-root <dir>`, `--session-store <dir>`, `--resume-session-id <id>`, `--entry-step <step-id>` | Store, resume, and entry controls |
| `--from-registry` | Registry provenance |
| `--endpoint <url>`, `--auth-token-env <VAR>`, `--auth-token <token>` | Remote GraphQL execution; plain HTTP is allowed only for loopback |
| `--working-dir`, `--workflow-definition-dir`, `--scope`, `--output jsonl\|json\|text` | Shared options |

`--entry-step` starts a fresh run at the named step and conflicts with `--resume-session-id`. `--disable-default-loop-guard` conflicts with `--max-steps` and `--max-loop-iterations` and sets a 1,000,000-step ceiling. `--max-concurrency` accepts 1 through 256. Launch overrides survive recovery and rerun.

The silence monitor is passive, CLI-only, and not persisted. Its warning threshold must be 1..=86400000 ms; its polling interval must be 100..=60000 ms and no greater than the warning threshold.

Remote runs require a workflow name and an authentication token. They reject `--mock-scenario`, `--session-store`, `--artifact-root`, `--working-dir`, `--workflow-definition-dir`, `--scope`, `--resume-session-id`, silence-monitor options, and instance options before I/O. `--timeout-ms` is a client deadline; a timed-out server-side run continues. `loop start` rejects `--endpoint`.

### 4.2 `package` (alias `workflow package`)

| Command | Arguments and Flags |
|---------|---------------------|
| `package init <dir>` | `--package-name`, `--workflow-definition-dir <relative>`, `--overwrite`, `--output` |
| `package pack <dir>` | `--destination <path>`, `--overwrite` |
| `package validate <dir\|archive.nokopkg\|archive.rielapkg\|archive.zip>` | `--output` |
| `package install [name\|dir\|archive]` | `--source <path>`, `--locked`, `--scope project\|user`, `--overwrite`, `--pre-install-check off\|warn\|reject`, `--pre-install-check-container docker\|podman\|auto`, `--registry <id>`, `--registry-url <url>`, `--local-path`/`--registry-local-path <path>`, `--no-dependencies` |
| `package ci [name]` | `--scope`, `--working-dir` |
| `package list\|search\|status [name]` | `--scope`, `--tag <tag>` (repeat), `--backend <backend>` (repeat), `--limit <n>`, `--refresh`, `--registry`, `--all`, `--output ...\|table` |
| `package update <name\|github-tree-url>` | `--dry-run` |
| `package remove <name>` | `--scope` |
| `package checkout <github-dir-url>` | `--scope`, `--overwrite`, `--pre-install-check*` |
| `package run\|temp-run <name\|dir\|archive>` | `--mock-scenario <path>`, workflow run options |
| `package publish <workflow-dir>` | `--package-id <id>`, `--registry <id\|url>`, `--registry-local-path <path>`, `--branch <branch>`, `--create-pr`, `--pr-base <branch>`, `--yes`, `--dry-run` |
| `package registry add\|list\|index` | `index <registry-root>`: `--destination`, `--registry <id>`, `--registry-url <url>`, `--check` |

### 4.3 `plugin` (`D20`, `D23`, `herdr`-style Manifest & Subprocess Plugins)

Manages plugins declared via `noko-plugin.toml` (`id`, `name`, `version`, `min_noko_version`, `description`, `platforms`, `[[build]]`, `[[actions]]` with pinned `executable`, `workflow_ids`, and `host_scopes`, optional `[[commands]]` for `noko plugin exec` CLI support, `[[events]]`, `[[startup]]`). Shared options: `--scope project|user|auto`, `--working-dir`, `--output text|json|table`.

| Command | Arguments and Flags | Behavior |
|---------|---------------------|----------|
| `plugin search [query]` | `--scope`, `--registry <id>`, `--cmd-only`, `--installed-only`, `--available-only`, `--refresh`, `--offline`, `--output text\|json\|table` | Searches the unified plugin catalog (built-in default catalog + configured custom plugin registries + installed/linked plugins) by ID, description, command name, or workflow ID; displays install state (`available`/`installed`/`linked`), registry, and `cmd` support. `--offline` forbids any network refresh. |
| `plugin download <id>` | `--version <semver>`, `--scope`, `--registry <id>`, `--overwrite`/`--force`, `--dry-run`, `--offline`, `--output text\|json` | Downloads, verifies publisher trust anchor and SHA-256 digest, and atomically installs a cataloged plugin package (default or custom registry) into `<scope>/plugins/installed/<id>/` via `noko-dirtxn` (clearing any `auto_install_suppressed` marker). `--dry-run` prints the resolved `ReleaseId`, manifest preview (`[[actions]]`, `[[commands]]`, pinned executables, `host_scopes`), expected SHA-256 digest, and trust anchor status with zero disk writes. `--offline` fails closed without network I/O. |
| `plugin install <id\|source>` | `--scope`, `--registry <id>`, `--overwrite`/`--force`, `--no-build`, `--offline`, `--output` | Installs a plugin from a catalog `<id>` (default or custom registry, using the verified prebuilt download pipeline) or from a local directory, archive, or git URL; validates `noko-plugin.toml` and platform compatibility; runs optional `[[build]]` commands only for explicit source installs unless `--no-build`. |
| `plugin uninstall <id>` | `--scope`, `--purge-state`, `--output` | Stops running `[[startup]]` processes, revokes active plugin tokens, and removes the installed plugin directory (for cataloged default/custom plugins, returns the entry to `available` with `auto_install_suppressed = true` so `plugin exec` will not silently reinstall it until explicit `download`/`install`; config/state retained unless `--purge-state`). |
| `plugin update [<id>]` | `--all`, `--dry-run`, `--no-build`, `--scope`, `--output` | Updates one or all installed plugins from their recorded source/catalog and re-validates `noko-plugin.toml` (invalidating any prior per-release unconfined exec approval). |
| `plugin link <dir>` | `--scope`, `--overwrite`, `--output` | Links a local plugin development directory containing `noko-plugin.toml` without copying. |
| `plugin unlink <id>` | `--scope`, `--output` | Removes a local plugin link without deleting the source directory. |
| `plugin enable <id>` | `--scope`, `--output` | Marks an installed/linked plugin enabled for workflow actions, `[[commands]]`, `[[events]]`, and `[[startup]]`. |
| `plugin disable <id>` | `--scope`, `--output` | Marks a plugin disabled without uninstalling it, stopping `[[startup]]` and revoking active tokens. |
| `plugin list` | `--scope`, `--enabled-only`, `--disabled-only`, `--installed-only`, `--available-only`, `--cmd-only`, `--output text\|json\|table` | Lists unified plugin packages (installed/linked plugins plus built-in default catalog entries by default) with ID, version, state (`available`/`installed`/`linked`), enabled state, registry/source kind, `cmd` command names, and declared action/command/event counts. |
| `plugin config-dir <id>` | `--scope`, `--ensure`, `--output text\|json` | Prints the owner-only `0700` configuration directory (`NOKO_PLUGIN_CONFIG_DIR`) for `<id>`, creating it if `--ensure` is passed. |
| `plugin config show` | `--scope user\|project\|effective`, `--output text\|json` | Displays `[plugin.exec]` configuration including per-rule `user`/`project` provenance for `denied_commands`, `sandbox`, `unsandboxed_releases`, and `auto_install`. |
| `plugin config deny <command-path>` | `--scope user\|project`, `--output text\|json` | Appends a normalized command name (e.g. `"x-writer"`) or subcommand path (e.g. `"x-reader digest"`) to `denied_commands` in the selected scope. |
| `plugin config allow <command-path>` | `--scope user\|project`, `--output text\|json` | Removes an entry from `denied_commands` in the selected scope only; can never remove or relax a `user`-scope denial from `project` scope. |
| `plugin config set-sandbox <true\|false> [--release <release-id>]` | `--scope user`, `--output text\|json` | Updates `[plugin.exec].sandbox` (and optional approved immutable `ReleaseId` allowlist) in `user` scope only (rejected in `project` scope). |
| `plugin config set-auto-install <true\|false>` | `--scope user\|project`, `--output text\|json` | Updates `[plugin.exec].auto_install` in the selected scope. |
| `plugin action <id> <action>` | `--variables <json\|@file>`, `--config <json>`, `--env <json>`, `--sandbox auto\|container\|seatbelt\|bubblewrap`, `--timeout-ms <n>`, `-- [args...]` | Executes a declared `[[actions]]` command using its manifest-pinned `executable` as a bounded subprocess with plugin root cwd and injected `NOKO_BIN_PATH`, plugin-scoped `NOKO_SOCKET_PATH`/`NOKO_API_URL`, per-invocation `NOKO_PLUGIN_AUTH_TOKEN` (bound to `(id, action, granted_host_scopes)`), `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_ROOT`, `NOKO_PLUGIN_CONFIG_DIR`, and `NOKO_PLUGIN_STATE_DIR`. Arguments in `--variables`, `--config`, or `-- [args...]` cannot override the pinned executable or escalate `granted_host_scopes`. |
| `plugin exec --list` | `--scope`, `--output text\|json\|table` | Standalone listing form (no `<command>` operand): lists all `[[commands]]` entries across installed/linked and catalog plugins with pinned executable, install state, and both whole-command and conditional subcommand-path denial annotations. |
| `plugin exec <command> [-- args...]` | `--scope`, `--sandbox auto\|container\|seatbelt\|bubblewrap`, `--offline`, `--timeout-ms <n>`, `-- [args...]` | Executes a plugin CLI command declared in `noko-plugin.toml` `[[commands]]` (e.g., `noko plugin exec x-reader -- health`). Authorizes the canonical operation from the final child argv (including manifest `args` prefix) against `[plugin.exec].denied_commands` BEFORE download or spawn. Fails closed if the plugin does not declare `[[commands]]`, is disabled, or is denied. For `available` (non-suppressed) catalog plugins, performs hook-free verified download on demand unless `--offline` or `auto_install = false` (`--offline` forbids all network I/O). Runs inside `noko-sandbox` by default; unconfined execution requires explicit user-scope approval of the exact immutable `ReleaseId` and never injects `NOKO_PLUGIN_AUTH_TOKEN`/`NOKO_SOCKET_PATH`. Returns `noko` runner exit codes (`1`/`2`) on pre-launch errors and passes through the child process exit code once spawned. |
| `plugin log <id>` | `--follow`, `--limit <n>`, `--since <ISO-8601>`, `--output text\|jsonl\|json` | Displays or tails structured execution logs for `<id>` (`[[startup]]`, `[[actions]]`, `[[commands]]`, and `[[events]]` runs). |

### 4.4 `node` and `rrun`

| Command | Flags |
|---------|-------|
| `node search\|list [query]` | `--scope`, `--registry <id>`, `--refresh`, `--output json\|text\|table` |
| `node install <plugin-or-package>` | `--scope project\|user`, `--registry`, `--source <path>` |
| `node run <plugin-name>` | `--variables <json\|@file>`, `--mock-scenario`, `--config <json>`, `--env <json>`, `--sandbox auto\|seatbelt\|bubblewrap`, `--sandbox-options <json\|@file>` (only `{timeoutMs}`), `--sandbox-allow-plugin-bin <exe>` (repeat), `--sandbox-deny-plugin-bin <exe>` (repeat), `--sandbox-plugin-max-tier read\|write\|admin`, `--output json\|text` |
| `rrun <plugin-name>` | Alias of `node run` |

The sandbox selection and options are narrow-only assertions. Container-isolated plugin actions: deferred to IMPL-11 (no container backend for plugin isolation; platform binaries).

**Deterministic Workflow Plugin Identifier Resolution (`noko node run`, `rrun`, and workflow plugin nodes)**:

1. **Manifest binding contract**: Every `[[actions]]` entry in `noko-plugin.toml` binds one pinned tier `executable` (for example `noko-gmail-reader`) to explicit single-token `workflow_ids` (canonical `noko/<name>` and any supported legacy `riela/<name>` aliases) and minimal `host_scopes` (default `[]`).
2. **Resolution rule**: Given a workflow plugin identifier, `noko-plugin` resolves it deterministically across enabled plugins to a unique `(plugin_id, manifest_action, pinned_tier_executable)` triple before spawning:
   - **Gmail reader example**: Both `noko/gmail-read` and legacy `riela/gmail-gateway-read` resolve to `(plugin_id = "gmail", action = "read", executable = "noko-gmail-reader")` (equivalent to invoking `noko plugin action gmail read`), while `noko/x-read` and legacy `riela/x-gateway-read` resolve to `(plugin_id = "x", action = "read", executable = "noko-x-reader")`.
   - **No tier escalation from arguments**: Workflow variables, flags, and `-- [args...]` are forwarded only to the single pinned `executable` (whose binary links only its compile-time tier crate); arguments can never redirect resolution to a higher tier (such as `noko-gmail-sender` or `noko-gmail-draft`).
   - **Fail-closed on missing, disabled, excluded, or ambiguous bindings**: Unknown identifiers, disabled plugins, excluded Apple identifiers (`D16`), or duplicate `workflow_ids` across two enabled plugins fail closed with a deterministic resolution error before spawning any subprocess.

### 4.5 `session`

| Command | Flags |
|---------|-------|
| `session list` | `--workflow <name>`, `--status created\|running\|completed\|failed\|cancelled`, `--limit 10`, `--scope`, `--session-store`, `--output ...\|table` |
| `session latest --workflow <name>` | `--scope`, `--output ...\|table` |
| `session progress <id>` | `--follow`, `--poll-interval 2.0` (`0.1..3600`), `--include-children`, `--output text\|jsonl\|json` (`--follow` rejects `json`) |
| `session health <id>` | `--output`; `backendActivity: active\|quiet\|stalled-suspect\|unknown` |
| `session status\|continue\|step-runs\|export\|logs <id>` | `--session-store`, `--message-json`, `--message-file`, `--prompt-variant`, `--continue-session`, `--resume-step-exec`, `--follow` (`logs`), `--output` |
| `session rerun <id> <step-id>` | `--preserve-history`, `--max-steps <n>`, `--scope`, `--output` |
| `session resume <id>` | `--retry-failed-step`, `--max-steps <n>`, `--scope`, `--output` |
| `session handover <id>` | `--reason <text>` |
| `session reconcile` | `--scope project\|user`, `--session-store`, `--working-dir`, `--session <id>` (repeat), `--abandoned-after-hours <h>`, `--apply`, `--output json\|text` (dry-run by default) |
| `session monitor` | `--workflow <id>`, `--max-output-age-seconds <n>`, `--event-root <dir>`, `--event-source <id>`, `--scheduler-max-silence-seconds <n>`, `--require-app`, `--app-profile <name>`, `--timeout-seconds <n>` (`1..300`), `--scope`, `--session-store`, `--output json\|text` |
| `session prune` | `--session-store <abs>`, `--artifact-root <abs>`, `--memory-root <abs>`, `--workflow-id <id>` (repeat), `--retention-hours 24`, `--max-payload-bytes 268435456`, `--max-families <n>`, `--dry-run`, `--output json` |

For a failed session, `--retry-failed-step` creates a history-preserving rerun destination. When a session has exhausted its step budget, `session resume --max-steps <n>` extends the persisted budget and resumes the same session. A live session's admitted step budget cannot be changed. A preserved rerun whose history cannot be verified is rejected with `RERUN_HISTORY_UNVERIFIABLE`. Reruns of version 2 or 3 sessions with a non-null `defaultTimeoutMs` are rejected with `RERUN_TIMEOUT_UNSAFE` because durable worker shutdown cannot be established.

`session continue` delivers a durable, idempotent Direct message to a Monitored or Projection target when the session is suspended or at a step boundary. It rejects `--prompt-variant`, `--continue-session`, `--resume-step-exec`, and `--follow` with exit 2.

### 4.6 `loop`

| Command | Flags |
|---------|-------|
| `loop status\|evidence\|gates <session-id>` | `--session-store`, `--output`; `gates`: `--check`, `--gate` |
| `loop list`, `loop history <workflow>` | `--workflow`, `--status active\|created\|running\|completed\|failed`, `--gate-decision accepted\|rejected\|needs_work\|skipped`, `--limit 50`, `--output ...\|table` |
| `loop recover <session-id>` | `--from-step <step>` or `--from-gate <gate>` |
| `loop start <workflow>` | `--var k=v` (repeat), `--variables`, workflow run options |
| `loop promote <workflow>` | `--scope`, `--workflow-definition-dir` |
| `loop stats`, `loop diff --baseline <id>`, `loop findings --format sarif\|json` | Loop reporting and SARIF export |
| `loop baseline set\|show\|clear` | `--session`, `--note`, `--force` |
| `loop regress` | Exit codes `0 / 3 / 4 / 1` |

### 4.7 `task` (Work Runtime)

Shared options: `--scope`, `--session-store`, `--working-dir`, `--output`.

| Command | Flags |
|---------|-------|
| `task list` | `--state`, `--intent`, `--workflow`, `--limit`, shared |
| `task show <task-id>` | shared |
| `task run <task-id>` | shared, `--dry-run` |
| `task decide <task-id>` | shared, `--accept`, `--reject`, `--rerun`, `--cancel`, `--principal`, `--expected-version`, `--decision-id` |
| `task handover <task-id>` | shared, `--reason`, `--now`, `--to`, `--sink`, `--principal` |
| `task takeover <task-id>` | shared, `--packet`, `--force-orphan`, `--clone-into`, `--traits`, `--principal`, `--endpoint`, `--handover-id`, `--auth-token`, `--auth-token-env`, `--manager-session-id` |
| `task answer <task-id>` | shared, `--question`, `--answer-json`, `--answer-file`, `--text`, `--option`, `--use-default`, `--principal` |
| `task handovers` | shared |
| `task reconcile` | shared, `--expired-leases`, `--dry-run`, `--sink` |
| `task serve` | `--takeover`, `--endpoint`, `--poll-interval-ms`, `--once`, `--traits`, `--auth-token`, `--auth-token-env`, `--manager-session-id`, shared |

### 4.8 `specialist`

| Command | Flags |
|---------|-------|
| `specialist catalog\|catalog-refresh` | `--state-root <path>`, `--working-dir` |
| `specialist submit <request-id>` | `--workflow <registered>`, `--specialist-config <path>`, `--state-root <path>`, `--variables <json>` |
| `specialist status\|cancel <task-id>` | `--state-root` |
| `specialist execute <dispatch-id>` | `--state-root`, `--working-dir` |
| `specialist reconcile\|smoke` | `--state-root` |
| `specialist serve` | `--transport-config`, `--once`, `--route`, `--cursor`, `--limit`, `--event-id`, `--source-event-id`, `--remote-receipt-id`, `--request-id`, `--task-id`, `--outcome`, `--body`, `--query`, `--evidence`, `--expected-generation`, `--expected-version`, `--origin-id`, `--mock-scenario` |

### 4.9 `instance` and `environment`

| Command | Flags |
|---------|-------|
| `instance list\|show\|create\|update\|remove [identity]` | `--workflow <id>`, `--scope project\|user\|all`, `--instance-scope`, `--variables`, `--node-patch`, `--env KEY=VALUE` (repeat), `--env-file <path>`, `--display-name`, `--workflow-definition-dir`, `--working-dir`, `--cwd`, `--profile`, `--output json\|jsonl\|text\|table` |
| `instance reload <identity>` | `--reason <text>`, `--workflow-definition-dir`, `--interrupt-running`, `--wait-idle`, `--timeout-seconds`, `--profile <p>`, `--cwd` |
| `instance run <identity>` | `--variables`, `--wait`, `--timeout-seconds`, `--poll-interval-seconds`, `--allow-overlap`, `--profile`, `--cwd` |
| `instance executions <identity>` | `--limit`, `--profile`, `--cwd` |
| `instance cancel <identity>` | `--session <id>`, `--reason`, `--wait`, `--timeout-seconds`, `--profile`, `--cwd` |
| `environment status\|reload` | `--instance <id>`, `--profile <p>`, `--output json` |

Owner operator commands (`instance reload|cancel|run|executions`, `environment status|reload`) connect to the dedicated owner operator Unix control socket of `noko serve` or `noko-app` (`~/.noko/nokoapp/control.sock`, authenticated by an operator-only credential file never injected into plugin subprocesses and excluded from plugin sandbox read paths; returns `app_not_running` when absent). Plugin subprocesses receive the separate plugin-scoped socket (`plugin-api.sock` via `NOKO_SOCKET_PATH`) and/or `NOKO_API_URL` paired with a per-invocation `NOKO_PLUGIN_AUTH_TOKEN`; plugin tokens are unconditionally denied `instance cancel`, `instance reload`, `environment reload`, and unrelated plugin management on both transports.

For these commands, named `--profile` values are future work (IMPL-11); only `default` is currently accepted, and other values exit with a usage error (2). `instance run --wait` waits until the execution reaches a terminal state unless `--timeout-seconds` is supplied. The server retains the 100 most recent completed execution records per instance; active executions are retained separately.

Instance runs and reloads assemble execution per launch so inventory and admissions are refreshed. The serve process's plugin actions must be supplied to that assembly; this integration remains incomplete. Instance execution does not support handover-request nodes; a suspended execution reported by the control service maps to exit code 5.

Serve GraphQL external fanout is unavailable in Phase 7 and fails closed when a trusted callee resolver is unavailable (the runner reports `external fanout requires a trusted callee resolver`). Support is deferred to IMPL-11, which requires a principal-bound asynchronous preflight in the GraphQL execution API.

### 4.10 `events`, `routine`, and `hook`

| Command | Flags |
|---------|-------|
| `events validate` | `--workflow-definition-dir`, `--event-root <dir>`, `--scope`, `--output` |
| `events emit <source-id>` | `--event-file`/`--file <path>`, `--event-root`, `--workflow-definition-dir`, `--artifact-root`, `--session-store`, `--mock-scenario`, `--dry-run`, `--output` |
| `events list` | `--event-root`, `--status <status>`, `--limit`, `--output` |
| `events replay <receipt>` | `--event-root`, `--read-only`, `--output` (persists replay receipt without executing) |
| `events serve` | `--event-root`, `--read-only`, `--limit <n>`, `--dry-run`, `--workflow-definition-dir`, `--session-store`, `--artifact-root`, `--runtime-environment-file`, `--runtime-environment-channel` |
| `events replies` | `--event-root`, `--limit`, `--output` |
| `events schedules list\|inspect\|cancel` | `--event-root`, `--output` |
| `routine create` | `--name`, `--task`, `--schedule "<6-field cron>"` or `--every 30m`, `--workflow <name>`, `--completion-criteria`, `--timezone`, `--deactivate-workflow-on-completion`, `--overlap-policy skip\|cancelRunning\|queue\|concurrent`, `--max-queued-runs`, `--max-concurrent-runs`, `--instruction <text>`, `--routine-store`, `--event-root`, `--working-dir` |
| `routine list` | `--status`, `--limit` (`1..1000`), `--routine-store` |
| `routine inspect\|enable\|disable\|delete <id>` | `--routine-store` |
| `routine complete <id>` | `--note`, `--routine-store` |
| `routine set-overlap-policy <id>` | `--overlap-policy <v>` or `--clear-overlap-policy`, `--max-queued-runs`, `--max-concurrent-runs`, `--routine-store` |
| `hook codex\|claude\|cursor` | Reads vendor hook payload on stdin |

**Webhooky Relay-to-Host Event Path (`noko events serve` + `noko-webhooky`, `D15`/`D20`)**:

- **Subscription ownership & lifecycle**: `noko-events` (`noko events serve`) owns every configured Webhooky event source subscription. For each active Webhooky source, `noko-events` launches the enabled `webhooky` official plugin's stream command (`noko-webhooky`) via `noko-plugin`'s bounded subprocess runner, restarts it cleanly on runtime-environment generation changes, and terminates it on shutdown. `noko-webhooky` remains independently executable as a standalone CLI (`brew install tacogips/tap/noko-webhooky`) with zero compile-time coupling to `noko-events`.
- **Source-to-host record flow**: `noko-webhooky` connects to the upstream Webhooky relay and streams structured JSONL records (`{ "t": <epoch_sec>, "fetched": <bool>, "payload": <json> }`) on stdout to `noko-events` (or submits one-shot events via `noko events emit <source-id>` / authorized plugin event-ingress scope `events:emit:<source-id>`). Host-to-plugin reactive `[[events]]` hooks continue to receive `NOKO_PLUGIN_EVENT_JSON` separately.
- **Host-owned filtering, deduplication, read-only handling, and dispatch**: Inside `noko-events`, every ingested Webhooky record passes through: (1) fetched-record filter (`record.fetched && !source.include_fetched` is dropped), (2) envelope construction with `provider = "webhooky"` and source-scoped deduplication key `<source_id>:<sha256(canonical_payload, t)>` (duplicate keys are suppressed without re-triggering workflows), (3) `--read-only` / `NOKO_EVENTS_READ_ONLY` handling (evaluates dry-run triggers without dispatching workflows or persisting receipts), and (4) live workflow dispatch via `noko-runner` with dispatch-failure receipts.

### 4.11 `serve`, `graphql` (`gql`), `call-step`, and `workflow-call`

| Command | Flags |
|---------|-------|
| `serve` | `--host` (default `127.0.0.1`), `--port` (default `8787`, persisted in `~/.noko/serve-web.json`), `--server-name <name>`, `--web-root <dir>`, `--session-store`, `--working-dir` |
| `serve status\|health\|overview\|graphql` | One-shot probes against the same contract |
| `graphql schema` | Prints executable GraphQL SDL |
| `graphql execute\|document` | `--query`/`--document`, `--query-file`/`--document-file`, `--operation-name`, `--variables` |
| `graphql session\|inspect-session\|workflow-session\|session-health\|manager-session <id>` | `--session-store`, `--output` |
| `graphql session-progress <id>` | `--include-children`, `--session-store`, `--output` |
| `graphql send-manager-message\|replay-communication\|retry-communication-delivery\|retry-communication` | `--message-json`, `--message-file` |
| `gql` | Alias of `graphql` |
| `call-step`, `workflow-call` | `--workflow-definition-dir`, `--variables`, `--message-json`, `--message-file`, `--session-store`, `--artifact-root`, `--timeout-ms`, `--max-steps`, `--mock-scenario`, `--resume-step-exec`, `--continue-session`, `--prompt-variant` |


`serve --before-snapshot` is deferred to IMPL-11 and is rejected as unsupported in this release (usage exit 2). The serve configuration provider defaults to profile `default`, assistance `on`, vendor `openai`, model `default`, an `openai` catalog containing `default`, and color scheme and options `light`. HTTP is enabled, with the listener port supplied by the serve options and the bound port reported at runtime.

The CLI manager-session and manager-control operations are blocked: manager-control runtime absent; GraphQL planned difference; IMPL-11.

`workflow-call` creates a caller anchor session and links the child through `parent_session_id`; the anchor records the result in a `_rielaCrossWorkflow` message. `--resume-step-exec` and `--continue-session` provide agent-conversation continuity, while `--prompt-variant` selects a node's `promptVariants` entry.


### 4.12 `auth` and `sandbox`

| Command | Flags |
|---------|-------|
| `auth invite <user>` | WebAuthn passkey enrollment (`NOKO_WEB_ORIGIN`, `NOKO_WEB_AUTH_ROOT`) |
| `auth users`, `auth revoke-user <user>`, `auth revoke-key <credential-id>` | Passkey administration |
| `sandbox run -- <exe> [args]` | `--backend auto\|container\|seatbelt\|bubblewrap`, `--options <json>`, `--working-dir`, `--read-path` (repeat), `--write-path` (repeat), `--credential-path` (repeat), `--env <NAME>` (repeat), `--allow-network`, `--container-image`, `--timeout-ms` (default `120000`) |
| `sandbox container list` | `[--output text\|json]` |
| `sandbox container register <name>` | `--runtime podman\|docker\|apple-container --image <ref> [--runner-path <abs>] [--replace]` |
| `sandbox container remove <name>` | `[--force]` |
| `sandbox container default` | `<name>` or `--runtime <rt> --image <ref> [--runner-path <abs>]` or `--clear` |
| `sandbox container show` | `[<name> \| --default] [--resolve] [--output]` |

`--resolve` uses the composition environment and live container inventory. A failed resolution reports the fail-closed reason and exits 125 (ContainerGuard); it never suggests host execution.

### 4.13 `memory` and `cache`

| Command | Flags |
|---------|-------|
| `memory save <memory-id>` | `--workflow-id`, `--payload-json` or `--payload-file`, `--node-id`, `--tag` (repeat), `--related-id` (repeat), `--file <path>` (repeat), `--history-retention <n>`, `--registered-at <ISO-8601>`, `--memory-root` |
| `memory update <memory-id>` | `--workflow-id`, `--record-id`, `--payload-json`, `--tag`, `--related-id`, `--file` or `--clear-files`, `--history-retention`, `--memory-root` |
| `memory load\|search <memory-id>` | `--workflow-id` or `--all-workflows`, `--match <regex>` (repeat), `--tag`, `--related-id`, `--limit 30`, `--max-payload-bytes 1000000` (`1..67108864`), `--memory-root` |
| `memory metadata\|tags\|related-ids <memory-id>` | `--limit 30`, `--offset 0`, `--sort value-asc\|value-desc`, `--memory-root` |
| `memory history <memory-id>` | `--record-id`, `--before-version`, `--limit 30` |
| `memory show-version <memory-id>` | `--record-id`, `--version`, `--diff-against <version\|head>` |
| `memory restore-version <memory-id>` | `--record-id`, `--version`, `--expected-head-version`, `--history-retention` |
| `memory undo\|redo <memory-id>` | `--record-id`, `--expected-head-version`, `--memory-root`, `--output` |
| `memory retire-history <memory-id>` | `--memory-root <abs>`, `--record-id`, `--workflow-id`, `--node-id`, `--tag`, `--expected-head-version`, `--through-version`, `--dry-run` |
| `cache configure <cache-id>` | `--ttl-seconds` (default `86400`, `1..31536000`), `--max-bytes` (default `268435456`), `--cache-root` |
| `cache put <cache-id>` | `--scope`, `--entries-file <path\|->`, `--key`, `--fetched-at`, `--payload-file`, `--references-file`, `--request-file`, `--cache-root` |
| `cache get <cache-id>` | `--scope`, `--keys-file`, `--key`, `--max-output-bytes` (default `67108864`), `--cache-root` |
| `cache keys\|protect\|reconcile\|delete\|prune <cache-id>` | `--scope`, `--entries-file`, `--references-file`, `--key`, `--expected-revision`, `--cache-root` |
| `cache maintain` | `--cache-ids-file`, `--max-duration-seconds` (default `120`), `--cache-root` |

### 4.14 `setup`, `voice`, `doctor`, `storage`, and `gc`

| Command | Flags |
|---------|-------|
| `setup container` | `--yes`, `--dry-run`, `--print-script`, `--open-installer`, `--output json\|text` |
| `voice listen` (macOS) | `--inbox <dir>`, `--device <uid>`, `--threshold-db -45`, `--min-speech-ms 300`, `--silence-ms 700`, `--max-utterance-ms 15000`, `--pre-roll-ms 400`, `--retain-seconds 600`, `--voice-processing true\|false`; emits 16-bit PCM 16 kHz mono WAV + JSONL |
| `voice devices` (macOS) | Lists audio input device UIDs (non-macOS platforms return a clean `unavailable` error) |
| `doctor`, `doctor storage` | `--scope`, `--working-dir`, `--top <n>` (`storage`), `--output text\|json` |
| `storage compact` | `--apply`, `--max-batch <n>`, `--abandoned-after-hours <h>`, `--allow-live-vacuum`, `--session-store`, `--memory-root`, `--kv-root`, `--cache-root`, `--results-max-age-days`, `--results-max-total-bytes`, `--messages-max-age-days`, `--messages-max-total-bytes`, `--output text\|json` |
| `storage container` | `--reclaim`, `--keep-storage-mib <n>`, `--working-dir`, `--output json\|text` |
| `gc` | `--scope user\|project\|all` (default `all`), `--working-dir`, `--session-store`, `--dry-run`, `--results-max-age-days`, `--results-max-total-bytes`, `--messages-max-age-days`, `--messages-max-total-bytes`, `--logs-max-age-days`, `--logs-max-total-bytes`, `--output text\|json` |

### 4.17 `model` and `provider`

| Command | Arguments and Flags |
|---------|---------------------|
| `model list` | `--provider <instance-id>`, `--scope auto\|project\|user`, `--output json\|text` |
| `provider list` | Options |
| `provider show <instance-id>`, `provider refresh [<instance-id>]`, `provider remove <instance-id>` | Options (`refresh` is passive health/credential verification only) |
| `provider add` | `--id <id>` and `--driver <driver>` (required), `--custom-model <model-id>` (repeat), `--label`, `--account`, `--provider-name`, `--provider-proxy`, `--api-key-env <NAME>`, options |
| `provider update <instance-id>` | `--custom-model <model-id>` or `--clear-custom-models` (mutually exclusive), `--label`, `--account`, `--provider-name`, `--provider-proxy`, `--api-key-env <NAME>`, options |

---

## 5. Standalone Tool Binaries, Official Plugins, and Homebrew Units

Per `D12`, `D14`, and `D20`, every official plugin executes **both** as a `noko` plugin (via `noko-plugin.toml`) **and** as an independently installable `noko-*` standalone CLI binary with one Homebrew formula per binary (`brew install tacogips/tap/noko-gmail-reader`). Formula names, descriptions, and help strings never contain the word "gateway". Each standalone family maps to its concrete upstream command inventory under the read-only `vemna` reference corpus (`/Users/taco/gits/tacogips/vemna/design-docs/references/riela-source/`) with Rust-idiomatic parity (`D15`).

**Summary**: **24 units**, **59 binaries**, **58 formulas**, **1 macOS cask (`noko-app`)** (reconciled per owner-authorized `W3-AMEND-01`).

**Release Catalog Validation Rules (`noko-release-units`)**:
1. **1-to-many archive-to-binary partition**: Every binary crate in `bins/*` belongs to exactly one archive unit in `packaging/homebrew/units.toml` (e.g., `noko-gmail` archives 5 tier binaries; `noko-google-documents` archives 6 tier binaries; `noko-google-document-ocr` archives 4 binaries; `noko-youtube` archives 2 binaries; 24 units total -> 59 binaries).
2. **1:1 formula/cask correspondence**: Every non-cask binary maps 1:1 to a Homebrew formula (58 formulas), and `noko-app` maps 1:1 to the single macOS cask (1 cask).
3. **Official plugin manifest resolution**: All 20 dual-mode official plugin packages under `crates/plugins/*` MUST declare a valid `noko-plugin.toml` whose every `[[actions]]`, `[[events]]`, and `[[startup]]` executable resolves to a shipped binary in `units.toml` and `bins/*` (dangling targets fail validation).
4. **Standalone-only units**: `noko`, `noko-app`, `noko-ai-agents`, and macOS-only `noko-apple` (`D16`) are declared `standalone_only = true` in `units.toml` and require no workflow `noko-plugin.toml` manifest (`noko-apple` is forbidden from shipping one).

| Unit (Archive Name) | Binaries in `bin/` | Homebrew Formula / Cask | Targets | Mode & Upstream Command Inventory | Homebrew Description (D12-Clean) |
|---------------------|--------------------|-------------------------|---------|-----------------------------------|----------------------------------|
| `noko` | `noko` | Formula `noko` | `darwin-arm64`, `darwin-x64`, `linux-arm64`, `linux-x64` | Core CLI (`cli-1.md`..`cli-4.md`, `delta-53f3a229.md`, Section 4 including `noko plugin`; excludes `kaiba` and `gateway` alias) | Workflow orchestration and plugin runtime CLI |
| `noko-app` | `Noko.app` (`noko-app`) | Cask `noko-app` | `darwin-arm64` (native Linux tarball also built) | Desktop app (`app-web.md`, Section 7 launch flags; native GPUI shell) | Native GPUI desktop application for noko |
| `noko-ai-agents` | `noko-ai-agents` | Formula `noko-ai-agents` | all 4 | Standalone CLI & in-process ACP host (`riela-source/agent-gateway.md`) | Multi-vendor AI agent CLI and ACP host |
| `noko-x` | `noko-x-reader`, `noko-x-writer` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-a.md`, `x` chapter) | Tier-isolated X read and write CLI and plugin tools |
| `noko-gmail` | `noko-gmail-reader`, `-sender`, `-draft`, `-threads`, `-message-box` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-b.md`, `gmail` chapter) | Tier-isolated Gmail CLI and plugin tools |
| `noko-google-service` | `noko-google-service-reader`, `-writer`, `-admin`, `-deleter`, `-auth` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-a.md`, `google-service` & `google-auth` chapters) | Tier-isolated Google Cloud and Workspace CLI and plugin tools |
| `noko-google-analytics` | `noko-google-analytics-reader`, `-writer`, `-admin` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-b.md`, `google-analytics` chapter) | Tier-isolated Google Analytics CLI and plugin tools |
| `noko-google-documents` | `noko-google-docs-reader`, `-writer`, `noko-google-sheet-reader`, `-writer`, `noko-google-drive-reader`, `-writer` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-b.md`, `google-documents` chapter; deprecated alias excluded) | Tier-isolated Google Docs, Sheets, and Drive CLI and plugin tools |
| `noko-google-calendar` | `noko-google-calendar-reader`, `-writer` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `google-calendar` chapter) | Tier-isolated Google Calendar CLI and plugin tools |
| `noko-google-marketing` | `noko-google-marketing-reader`, `-writer`, `-deleter`, `-admin` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `google-marketing` chapter; deprecated alias excluded) | Tier-isolated Google Marketing CLI and plugin tools |
| `noko-google-document-ocr` | `noko-google-document-ocr-reader`, `-writer`, `-deleter`, `noko-google-document-ocr` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `google-document-ocr` chapter; `W3-AMEND-01` compile-time tier-isolated plugin binaries + full standalone CLI; in-process RS256 JWT) | Tier-isolated Google Document OCR CLI and plugin tools |
| `noko-notion` | `noko-notion-reader`, `-writer` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-a.md`, `notion` chapter) | Tier-isolated Notion CLI and plugin tools |
| `noko-youtube` | `noko-youtube-reader`, `noko-youtube` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-a.md`, `youtube` chapter; `W3-AMEND-01` compile-time tier-isolated read/collect binary + full standalone CLI) | Tier-isolated YouTube data and transcript CLI and plugin tools |
| `noko-wrike` | `noko-wrike-reader`, `-writer`, `-admin` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-a.md`, `wrike` chapter) | Tier-isolated Wrike CLI and plugin tools |
| `noko-apple` | `noko-apple`, `noko-apple-reader`; `libexec/NokoAppleNotifier.app` | 1 per binary | `darwin-arm64` only (`D16`) | Standalone macOS CLI ONLY, NOT a workflow plugin (`riela-source/gateways-b.md`, `apple` chapter) | Standalone macOS Apple Calendar, Reminders, Notes, Mail, and Notification CLI tools |
| `noko-s3` | `noko-s3` | Formula `noko-s3` | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `s3` chapter) | S3-compatible object storage CLI and plugin tool |
| `noko-web` | `noko-web` | Formula `noko-web` | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `web` chapter + Section 5.1 below) | Web extraction, strategy-learning, and SSRF-guarded fetch CLI and plugin tool |
| `noko-webhooky` | `noko-webhooky` | Formula `noko-webhooky` | all 4 | Official plugin + standalone CLI (`D20`; `services.md` webhooky event source + standalone webhook client) | Webhook ingress and relay CLI and event plugin tool |
| `noko-anydoc` | `noko-anydoc` | Formula `noko-anydoc` | all 4 | Official plugin + standalone CLI (`D20`; `p3-anydoc.md` document conversion + optional `NOKO_ANYDOC_BIN` fallback) | Document conversion CLI and plugin tool |
| `noko-resend` | `noko-resend-reader`, `-writer` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `resend` chapter) | Tier-isolated Resend email CLI and plugin tools |
| `noko-thread` | `noko-thread-reader`, `-writer` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `thread` chapter) | Tier-isolated Threads CLI and plugin tools |
| `noko-instagram` | `noko-instagram-reader`, `-writer` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `instagram` chapter) | Tier-isolated Instagram CLI and plugin tools |
| `noko-meta-marketing` | `noko-meta-marketing-reader`, `-writer`, `-deleter`, `-trusted-head-broker` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `meta-marketing` chapter) | Tier-isolated Meta Marketing CLI, spend-safe broker, and plugin tools |
| `noko-tiktok-business` | `noko-tiktok-business-reader`, `-writer` | 1 per binary | all 4 | Official plugin + standalone CLI (`riela-source/gateways-c.md`, `tiktok-business` chapter) | Tier-isolated TikTok Business CLI and plugin tools |

### 5.1 `noko-web` Strategy Lifecycle CLI Contract

Distinct from Layer 5 `noko-publicweb` (which provides low-level SSRF-guarded public HTTP/feed transport), `noko-web` (official plugin `crates/plugins/web`) owns the persistent extraction-strategy store, LLM-assisted strategy learning, and strategy-backed fetching:

| Command | Arguments and Flags | Behavior |
|---------|---------------------|----------|
| `noko-web config init` | `--path <file>`, `--force` | Writes `0600` JSON configuration template (`0700` parent dir); refuses overwrite without `--force`. |
| `noko-web fetch <url>` | `--count <n>` (default `20`), `--learn-if-missing`, `--relearn-on-failure`, `--max-attempts <n>`, `--pretty` | Fetches latest structured items using the stored strategy for `<url>`; optionally learns a missing strategy or re-learns on extraction failure over the SSRF-guarded `noko-httpx` transport. |
| `noko-web strategy list` | `--json` | Lists all stored extraction strategies (ID, version, extraction kind, success/failure counts, source URL, name). |
| `noko-web strategy show <id>` | `--json` | Prints a single stored strategy definition (fails with strategy-not-found error if absent). |
| `noko-web strategy delete <id>` | — | Deletes a stored strategy by ID (fails with strategy-not-found error if absent). |
| `noko-web strategy learn <url>` | `--count <n>`, `--hints <text>`, `--schema-file <path>` | Learns and persists a new extraction strategy for `<url>`, optionally constrained by hints and a JSON schema file. |
| `noko-web strategy update <url-or-id>` | `--count <n>`, `--hints <text>`, `--schema-file <path>` | Re-learns and increments the version of an existing strategy in the persistent store. |

### 5.2 Intentional Standalone Command Exclusions

- Deprecated alias binaries (`google-documents`, `google-marketing` reader alias) are not shipped (`D14`, `D15`).
- `noko-apple` and `noko-apple-reader` (plus `NokoAppleNotifier.app`) are standalone macOS CLI utilities only (`D16`): they may invoke minimal Swift helpers or ObjC/CoreFoundation bridges on `#[cfg(target_os = "macos")]` with clean non-macOS stubs so Linux builds cleanly, and are **NOT** registered as built-in `noko` workflow plugins.
- Every standalone command answers its upstream version request (`--version`, or `version` for `noko-x-*`) and reports `runtime: "rust"` alongside the `noko-*` binary name.

---

## 6. Environment Variables

### 6.1 Lookup and Child Export Rule

1. Primary variables use the `NOKO_` prefix. When `NOKO_<X>` is unset, owning composition-root adapters optionally check the legacy `RIELA_<X>` fallback where listed below. `NOKO_<X>` always takes precedence.
2. Node and plugin execution contracts exported to child processes emit `NOKO_*` (plus optional legacy `RIELA_*` workflow node aliases where compatibility mode is enabled) through a single `EnvMap` builder.
3. No library crate calls `std::env::var` directly; `noko-archtest` enforces environment isolation in composition roots (`bins/*`).

### 6.2 Core Runtime and Plugin Variables

| Primary Variable | Legacy Fallback | Purpose |
|------------------|-----------------|---------|
| `NOKO_BIN_PATH` | None (`D20`) | Absolute path to active `noko` CLI binary injected into plugin subprocesses |
| `NOKO_SOCKET_PATH`, `NOKO_API_URL` | None (`D20`) | Dedicated plugin-scoped local Unix socket (`plugin-api.sock`, never owner `control.sock`) or HTTP/GraphQL API URL injected into plugin subprocesses; both enforce per-invocation `NOKO_PLUGIN_AUTH_TOKEN` authorization |
| `NOKO_PLUGIN_AUTH_TOKEN` | None (`D20`) | Short-lived, per-invocation bearer token injected into plugin subprocesses, bound in the host to `(invocation_id, plugin_id, action_or_hook, granted_host_scopes)` and revoked on exit; required on both `NOKO_SOCKET_PATH` and `NOKO_API_URL`, never logged, and never authorized for owner management (`instance cancel`/`reload`, `environment reload`, managing other plugins) |
| `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_ROOT`, `NOKO_PLUGIN_CONFIG_DIR`, `NOKO_PLUGIN_STATE_DIR`, `NOKO_PLUGIN_EVENT_JSON` | `RIELA_ADDON_STATE_DIR` (state dir fallback only) | Plugin identity, working directory root, `0700` config/state directories, and JSON event payload injected into `noko-plugin.toml` subprocess runs (`D20`) |
| `NOKO_API_KEY` | `RIELA_API_KEY` | Client API key for remote GraphQL |
| `NOKO_MANAGER_SESSION_ID`, `NOKO_MANAGER_STEP_ID`, `NOKO_MANAGER_NODE_EXEC_ID` | `RIELA_MANAGER_*` | Manager context injected into manager nodes |
| `NOKO_SESSION_STORE`, `NOKO_ARTIFACT_DIR`, `NOKO_MEMORY_ROOT`, `NOKO_CACHE_ROOT`, `NOKO_ROUTINE_STORE` | `RIELA_*` | Store and artifact root overrides |
| `NOKO_WORKFLOW_HOME` | `RIELA_WORKFLOW_HOME` | User-scope home (default `~/.noko`, fallback `~/.riela`) |
| `NOKO_CREDENTIAL_DIR` | `RIELA_CREDENTIAL_DIR` | Remote registrations and tokens (`${XDG_STATE_HOME:-~/.local/state}/noko/credentials`) |
| `NOKO_WORKFLOW_DEFINITION_DIR`, `NOKO_WORKFLOW_MANIFEST` | `RIELA_WORKFLOW_*` | Workflow root and server manifest selection |
| `NOKO_WORKFLOW_ID`, `NOKO_WORKFLOW_EXECUTION_ID`, `NOKO_NODE_ID`, `NOKO_NODE_EXEC_ID`, `NOKO_WORKFLOW_INPUT`, `NOKO_WORKFLOW_OUTPUT`, `NOKO_MAILBOX_DIR` | `RIELA_*` | Command, container, and plugin node process contract |
| `NOKO_KIRO_ACP_CONFINED_LAUNCHER`, `NOKO_KIRO_ACP_WORKING_DIR` | — | Trusted Kiro ACP launcher and working directory |
| `NOKO_AGENT_BACKEND`, `NOKO_AGENT_ACP_VERSION` | `RIELA_AGENT_BACKEND`, `RIELA_AGENT_GATEWAY_ACP_VERSION` | Backend identifier and ACP protocol version (`1` or `2`) |
| `NOKO_ASK_TOOL_TRANSPORT`, `NOKO_ASK_SCRIPTED_BACKEND` | `RIELA_ASK_*` | Force `rounds` transport or scripted test backend |
| `NOKO_CODEX_AGENT_EXECUTABLE`, `NOKO_CLAUDE_CODE_AGENT_EXECUTABLE`, `NOKO_CURSOR_CLI_AGENT_EXECUTABLE`, `NOKO_GIT_EXECUTABLE`, `NOKO_ANYDOC_BIN` | `RIELA_*` (except `NOKO_ANYDOC_BIN`) | External executable overrides |
| `NOKO_CONTAINER_RUNTIME`, `NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB`, `NOKO_CONTAINER_MIN_FREE_MIB`, `NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS` | `RIELA_CONTAINER_*` | Container runtime (`auto\|container\|docker\|podman`) and limits |
| `NOKO_SANDBOX_SEATBELT`, `NOKO_SANDBOX_WORKER_EXECUTABLE`, `NOKO_COMMAND_LOCKS` | `RIELA_*` | Sandbox and command lock overrides |
| `NOKO_RETENTION`, `NOKO_RETENTION_AUTOMATIC` | `RIELA_RETENTION*` | Inline retention JSON policy and automatic toggle |
| `NOKO_GC_RETENTION_DAYS` | `RIELA_GC_RETENTION_DAYS` | Removed legacy setting: if non-empty, fail fast with migration diagnostic |
| `NOKO_EVENTS_READ_ONLY`, `NOKO_WEB_ORIGIN`, `NOKO_WEB_AUTH_ROOT`, `NOKO_WEB_RUN_LINK_TEMPLATE`, `NOKO_CONTROLLER_CONFIG` | `RIELA_*` | Events, WebAuthn origin/store, run links, distributed controller |
| `NOKO_OTEL_ENABLED`, `NOKO_OTEL_ENDPOINT`, `NOKO_OTEL_TRACES_ENABLED`, `NOKO_OTEL_METRICS_ENABLED`, `NOKO_OTEL_LOGS_ENABLED`, `NOKO_OTEL_SERVICE_NAME`, `NOKO_OTEL_RESOURCE_ATTRIBUTES`, `NOKO_OTEL_MAX_BUFFER_RECORDS`, `NOKO_OTEL_PARENT_SURFACE` | `RIELA_OTEL_*` | OpenTelemetry export |
| `NOKO_HOOK_RECORDING`, `NOKO_HOOK_CAPTURE_RAW`, `NOKO_HOOK_STRICT` | `RIELA_HOOK_*` | Vendor hook capture controls |
| `NOKO_APP_ROOT`, `NOKO_APP_HOME`, `NOKO_APP_EXECUTABLE`, `NOKO_APP_BUNDLE_ID` | `RIELA_APP_*` | Desktop app paths and bundle ID (`com.tacogips.noko.app`) |
| `NOKO_TELEGRAM_BOT_TOKEN`, `NOKO_TELEGRAM_CHAT_ID`, `NOKO_DISCORD_BOT_TOKEN`, `NOKO_DISCORD_CHANNEL_ID`, `NOKO_SLACK_BOT_TOKEN`, `NOKO_SLACK_CHANNEL_ID`, `NOKO_MATRIX_ACCESS_TOKEN`, `NOKO_MATRIX_HOMESERVER_URL` | `RIELA_*` | Built-in default chat event source credentials when `tokenEnv` is omitted |
| `NOKO_TEST_LIVE_<AREA>`, `NOKO_FORMAL_ORACLE` | None | Test-only live and Lean-oracle verification gates |

### 6.3 External Credential Variables (Retained Unchanged)

External provider and service credential variables keep their established names so users do not reconfigure existing secrets (passed explicitly via plugin configuration / composition roots, never read ambiently by library crates): `NOTION_API_KEY`, `OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, `XDG_STATE_HOME`, plus existing external service config/token-store variables (`GMAIL_GATEWAY_*`, `WRIKE_GATEWAY_*`, `GOOGLE_SERVICE_GATEWAY_*`, `GOOGLE_ANALYTICS_GATEWAY_*`, `GOOGLE_DOCUMENTS_GATEWAY_*`, `YOUTUBE_GATEWAY_*`, `APPLE_GATEWAY_*` — treated purely as external credential bindings, never exposed in user-facing help prose per `D12`).

---

## 7. `noko-app` (Native GPUI Desktop) Launch Flags

| Flag | Purpose |
|------|---------|
| `--profile <name>` | Select named desktop profile |
| `--import-workflow-or-package <path>` | Import workflow directory or `.nokopkg`/`.rielapkg` on launch |
| `--open-workflows` | Open directly to the Workflows workspace view |
| `--open-desktop` | Bring main GPUI window to foreground on launch |
| `--no-autostart-daemons` | Suppress automatic startup of background event/routine/plugin daemons |
| `--project-root <dir>` | Set default project workspace directory |
| `--home-root <path>`, `--app-root <path>` | Override home and desktop state directories |
| `--start-web-server` | Start embedded `noko-server` HTTP/GraphQL listener alongside the GPUI window |

---

## 8. References

- [architecture.md](architecture.md) — Workspace crate graph, `D20` plugin runtime, and GPUI desktop architecture
- [decisions.md](decisions.md) — Binding owner decisions `D1`-`D21`
- [dependencies.md](dependencies.md) — Crate selection and supply-chain policy
- [design-bot-drone-orchestration.md](design-bot-drone-orchestration.md) — Future CLI design for `noko run`, `noko send`, `noko topic`, `noko drone`, and `noko mesh`

## Phase 7 operational limits (2026-12-02)

`instance` and `environment` do not accept `--server`; authenticated remote operator routes are deferred to IMPL-11. The five GraphQL manager-control catalog operations, including manager session and communication controls, remain unavailable pending that work. `--instance`, `--instance-scope` and `--save-instance` are rejected pending IMPL-11. `storage container`, executable container setup, and live voice capture remain unavailable; setup installation steps belong to IMPL-10. `providerProxy` is rejected when non-null.

Cursor and Kiro use operator-configured ACP launchers and authorized catalog model lists with a required default. The placeholder model means agent default. A non-placeholder model is membership-checked and selected only if the agent advertises model selection.
