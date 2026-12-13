# Command Design

This document specifies the command-line interface, exit codes, environment variables, desktop launch flags, and Homebrew distribution units for **noko** (`D12`, `D14`, `D15`, `D16`, `D18`, `D19`, `D20`, `D21`, `D39`).

> **D39 Supersession Notice ([design-config-db-workflows.md](design-config-db-workflows.md))**: Under binding decision `D39`, all per-command runtime path override flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`), `--from-registry`, multi-store `gc --session-store`, and ad-hoc path environment variables (`NOKO_WEB_AUTH_ROOT`, `NOKO_PLUGIN_REGISTRY_URL`, `NOKO_GIT_EXECUTABLE`/`RIELA_GIT_EXECUTABLE`, `NOKO_VOICE_HELPER_PATH`, `NOKO_DEFAULT_CONTAINER_PROFILE`, `NOKO_DEFAULT_CONTAINER_RUNTIME`, `NOKO_DEFAULT_CONTAINER_IMAGE`) are removed and rejected with exit code `2` (or ignored for env vars). All storage/runtime paths come solely from `~/.config/noko/config.toml` (`$XDG_CONFIG_HOME/noko/config.toml` or `$HOME/.config/noko/config.toml`) managed by `noko config {path,show,init,validate,set}`, and all workflows are stored exclusively in SQLite as validated compact JSON. Historical per-command option tables below retain context only where not superseded by `D39`.

---

## 1. Binaries and Dispatch

| Binary | Role |
|--------|------|
| `noko` | Primary workflow, plugin, session, server, and operations CLI (this document). |
| `noko-app` | Native GPUI desktop application (launch flags in section 7). |
| `noko-<tool>[-<tier>]` | Independently installable, compile-time tier-isolated CLI binaries; official plugins execute both via `noko-plugin.toml` and standalone (`D20`, section 5). |

### 1.1 `noko` Command Dispatch

`noko` uses typed parsers over `noko_cliargs::Scanner` (AMB-04 ratified); every route is registered in `noko-surface`.

**Top-level subcommands (42; adds `tui` per `D28` and `config` per `D39`):**

- Workflow (11): `run`, `workflow`, `package`, `node`, `rrun`, `session`, `loop`, `task`, `specialist`, `call-step`, `workflow-call`
- Services (10): `plugin`, `serve`, `tui`, `graphql`, `gql`, `events`, `routine`, `hook`, `instance`, `environment`
- Catalog (2): `model`, `provider`
- Maintenance & Config (8): `config`, `memory`, `cache`, `doctor`, `storage`, `gc`, `setup`, `voice`
- Security and metadata (3): `auth`, `sandbox`, `version`
- Extension (8): `send`, `research`, `topic`, `drone`, `mesh`, `board`, `knowledge`, `search`

`task` remains the Work Runtime command; `board` is the monja store CLI (AMB-02). The eight extension commands are part of the Phase 7 target inventory; `--bot` remains superseded and is rejected. Ask, flat bot management, remote forwarding, worker and pairing routes are superseded by D25. Historical command descriptions below do not authorize these superseded surfaces.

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
| Per-command path override flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`), `--from-registry`, `workflow register --mutable` | Removed per `D39` ([design-config-db-workflows.md](design-config-db-workflows.md)); rejected with exit code `2`. Configure paths in `~/.config/noko/config.toml` via `noko config` and manage workflows in SQLite via `noko workflow`. |

---

## 2. Global Conventions

- **Help (`--help` / `-h`)**: Prints clean usage text on stdout and exits `0` on **every** command path, including `noko serve --help` (an intentional Rust-idiomatic fix over the legacy Swift quirk that exited `1` with JSON, per `D15`). Tokens after `--` are never treated as help requests.
- **Version (`--version` / `-V` / `noko version`)**: Prints the version from root `VERSION`, the binary name, and `runtime: "rust"` (for JSON output). Passing `--version` or `-V` as the sole top-level flag prints the same version string as `noko version` and exits `0`; trailing arguments after `--version` or `-V` fail with exit `2`.
- **Agent Skill (`--skill`)**: Prints the compile-time embedded Agent Skill markdown (`skills/noko/SKILL.md` for `noko --skill`, or `skills/noko-<command>/SKILL.md` for standalone `noko <command> --skill` and exact known nested subcommands such as `noko workflow show --skill`, `noko sandbox run --skill`, or `noko gql send-manager-message --skill`) verbatim to stdout, prints nothing to stderr, and exits `0` before command parsing, config admission, filesystem I/O, database opens, or network calls ([design-cli-skills.md](design-cli-skills.md)). Recognition uses exact command-token slice matching (never flattening tokens or consulting wildcard help fallbacks) with no preceding flags or `--`, so option values such as `--message '--skill'`, positional operands such as `noko config set <key> '--skill'`, unknown/wildcard/quoted-multiword tokens (`noko workflow definition typo --skill`, `noko workflow 'definition history' --skill`), and tokens after `--` are never intercepted; `--help`/`-h` before `--` takes precedence over `--skill`; trailing arguments after leading `noko --skill` (except `--help`/`-h`) and retired/unknown/hidden commands with `--skill` exit `2`.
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

### 4.0 Phase 7 extension commands (EXT-01, EXT-24, EXT-25)

```text
noko send <instruction> [--topic <slug>] [--detach] [--local | --node <env>] [--workflow <id>] [--after <drone-id>]... [--working-dir <dir>] [--output text|json|jsonl]
noko research <question> [--topic <slug>] [--thread <ref>] [--output text|json]
noko research show <thread> [--output text|json]
noko research close <thread>
noko research promote <thread> --title <title>
noko topic list [--output text|json]
noko topic show <slug>
noko topic create <slug> [--repo <path> | --project [<path>]] [--allow-delegate-tag <tag>]... [--allow-node <env>]... [--local-only] [--sync-mode bundle|presynced] [--preferred-workflow <id>]...
noko topic set-policy <slug> [policy flags as for create]
noko drone list [--topic <slug>] [--status queued|running|waiting|stalled|disconnected|completed|failed|cancelled] [--output text|json]
noko drone status <id> [--follow] [--output text|json] [--export-workflow <dir>]
noko drone answer <id> --request <rid> (--option <id> | --text <text>)
noko drone cancel <id>
noko drone approve <proposal-id> [--reject]
noko mesh init --env-id <id> --role main|sub [--listen <tailnet-ip:port>] --tailscale-socket <abs-path> [--reset]
noko mesh peer add <env-id> --peer-id <stable-id> --role main|sub [--addr <ip:port>]
noko mesh peer remove <env-id>
noko mesh peer list [--output text|json]
noko mesh serve
noko mesh nodes [--output text|json]
noko mesh telemetry [<node>] [--output text|json]
noko mesh delegate-policy set <node> --allow-tags <a,b>
noko mesh delegate-policy show <node>
noko board list [--parent <id> | --topic <slug>] [--status <s>] [--output text|json]
noko board show <id> [--output text|json]
noko board create --title <t> (--parent <id> | --topic <slug>) [--kind task|folder|project] [--status <s>]
noko board move <id> (--parent <id> | --root)
noko board locate <id> --parent <id>
noko board unlocate <id> --parent <id>
noko board status <id> <status> --expected-revision <n>
noko board comment <id> --body <text> [--reply-to <comment-id>]
noko board promote <comment-id>
noko board link <id> (--drone <id> | --note <id>)
noko board view <parent-id | topic:slug> [--output text|json]
noko knowledge add --library <l> --notebook <n> (--file <path> | --stdin) [--topic <slug>] [--tag <class:value>]...
noko knowledge show <id> [--output text|json]
noko knowledge list [--library <l>] [--notebook <n>] [--topic <slug>] [--category chat-log|knowledge] [--output text|json]
noko knowledge search <query> [--topic <slug>] [--class <class>] [--limit <n>] [--output text|json]
noko knowledge link <src-id> <dst-id>
noko knowledge attach <note-id> --file <path> [--media-type <type>]
noko knowledge update <id> (--file <path> | --stdin) --expected-revision <n>
noko search <query> [--scope all|knowledge|tasks] [--topic <slug>] [--class <tag-class>]... [--limit <1..=50>] [--jev-filter] [--jev-threshold <0..=1>] [--jev-mode noul|score] [--output text|json]
noko search index [--output text|json]
noko search reindex [--allow-omitted-sources] [--output text|json]
noko search status [--output text|json]
```

`--after` accepts at most eight same-Topic Drone IDs. Detach requires a persistent Bot host. Send text output reserves stdout for the Drone body and writes progress and escalation to stderr. Research close archives before distillation. The local store CLI uses LocalOwner authorization and Human mutation attribution; it cannot write chat-log notes. Search synchronizes its task and knowledge index before querying (independent of local memory-store health); an explicitly requested Jev filter fails closed if unavailable. `noko search index` runs an incremental Tantivy index sync over local tasks, knowledge, and `<app_root>/memory` (treating an absent, never-enrolled `<app_root>/memory` directory as empty without creating it, and never scanning owner-isolated host roots) and emits the structured index report (`documents_indexed`, `documents_deleted`, `applied_sequences`, `rebuilt`, `rebuild_reason`, `generation`), propagating `rebuilt: true` with `rebuild_reason: "initialized" | "recovered"` when opening the index required initial creation or corruption recovery; `noko search reindex` invokes direct staged rebuild (`reindex_stores_at`) from sequence zero into a new fsynced generation without prior destructive open-time recovery (preserving a healthy legacy v3 flat index on pre-cutover interruption) and emits the same report with `rebuilt: true, rebuild_reason: "explicit_reindex"` (failing closed when previously enrolled memory sources are omitted or `enrollment_unverified` is set after metadata recreation unless `--allow-omitted-sources` explicitly adopts the supplied source set); `noko search status` inspects the active index generation, schema version, analyzer identity, document counts, per-source watermarks, and enrollment verification state read-only without creating or mutating on-disk index state (`D40`, [design-search-tantivy.md](design-search-tantivy.md)). Pass `--` before the query when searching for literal terms starting with `index`, `reindex`, `status`, or `-`. Management subcommands accept only their documented flags (`--output text|json`, default `text`, plus `--allow-omitted-sources` on `reindex`) and exit `2` on unexpected arguments or flags. Mesh serve is Sub-only and foreground; Main does not listen.



### 4.1 `workflow`

| Command | Arguments and Flags |
|---------|---------------------|
| `workflow validate <workflow>` | `--scope`, `--output jsonl\|json\|text`, `--workflow-definition-dir <dir>`, `--executable`, `--structure`, `--host <host>`, `--strict-host`, `--working-dir` |
| `workflow inspect\|usage <workflow>` | Same shared options as `validate` (`usage` is an alias of `inspect`) |
| `workflow list [query]` | `--source user\|package`, `--package <name>`, `--scope auto\|user\|project`, `--activation active\|deactivated`, `--description <text>`, `--output ...\|table` (D39: DB-only caller-visible listing; `--exclude-mutable` removed) |
| `workflow show <id>` | `--compact`, `--scope auto\|user\|project`, `--output text\|json` (D39: pretty-prints stored compact JSON by default; `--compact` prints verbatim minified JSON) |
| `workflow import <path>...` | `--overwrite`, `--output text\|json` (D39: atomic file/bundle-to-DB user workflow import via `DefaultValidator::validate_with_payloads`) |
| `workflow export <id>` | `--file <path>`, `--dir <dir>`, `--compact`, `--scope auto\|user\|project`, `--output text\|json` (D39: `--dir <dir>` required whenever payloads or file/directory assets are present; selects a top-level payload directory disjoint from all occupied asset roots — `nodes`, `.noko-exported-payloads`, `.noko-exported-payloads-1`, ... — explicitly wires `nodeFile` references in `workflow.json`, preserves execution metadata including `requiredEnvironment` and `stallRecovery`, and reconstructs file/directory assets for lossless re-import) |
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
| `--instance <name>`, `--instance-scope project\|user`, `--save-instance <name>` | Select or save named workflow instance settings, with project or user scope |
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
| `package run\|temp-run <name\|dir\|archive>` | `--mock-scenario <path>`, workflow run options (D39: installed `<name>` runs from persistent SQLite `main.workflows` under scoped package owner; direct `<dir\|archive>` validates via `DefaultValidator::validate_with_payloads` and runs via connection-scoped SQLite `temp.ephemeral_workflows` with zero persistent catalog mutation; `--workflow-definition-dir` removed) |
| `package sync` | `--scope user\|project\|all` (default `all`), `--output text\|json` (D39: idempotent reconciliation of verified installed packages from trusted lockfiles into SQLite `workflows` under scoped package owners) |
| `package publish <workflow-dir>` | `--package-id <id>`, `--registry <id\|url>`, `--registry-local-path <path>`, `--branch <branch>`, `--create-pr`, `--pr-base <branch>`, `--yes`, `--dry-run` |
| `package registry add\|list\|index` | `index <registry-root>`: `--destination`, `--registry <id>`, `--registry-url <url>`, `--check` |

### 4.3 `plugin` (`D20`, `D23`, `herdr`-style Manifest & Subprocess Plugins)

Manages plugins declared via `noko-plugin.toml` (`id`, `name`, `version`, `min_noko_version`, `description`, `platforms`, `[[build]]`, `[[actions]]` with pinned `executable`, `workflow_ids`, and `host_scopes`, optional `[[commands]]` for `noko plugin exec` CLI support, `[[events]]`, `[[startup]]`). Shared options: `--scope project|user|auto`, `--working-dir`, `--output text|json|table`.

The operator may set `[plugin].binary_directory` in `~/.noko/config.toml` to an absolute approved directory containing shipped plugin binaries. The configuration file must be owner-controlled, mode `0600`, and have a single link. Malformed or insecure configuration is rejected; without an approved directory, shipped binary admission fails closed. Project configuration cannot grant this authority.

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

The sandbox selection and options are narrow-only assertions. Container-isolated plugin actions are unavailable; plugin isolation uses platform sandbox binaries.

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

`session prune` processes one store: `--session-store`, or the user store. It does not accept `--scope` (usage error, exit 2). Without `--artifact-root` and `--memory-root`, the project store (`<cwd>/.noko/sessions`) uses the project roots and every other store uses the application roots. Artifact directories are removed only under the ownership rule in section 4.14; kept ones are listed in `skippedArtifacts`. Keeping a directory is not a failure (exit 0).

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
| `specialist reconcile` | `--state-root`, `--event-id`, `--expected-generation`, `--remote-receipt-id`, `--task-id`, `--request-id`, `--expected-version`, `--outcome`, `--evidence` |
| `specialist smoke` | `--state-root` |
| `specialist serve` | `--transport-config`, `--once`, `--route`, `--cursor`, `--limit`, `--source-event-id`, `--body`, `--query`, `--origin-id`, `--mock-scenario` |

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

These commands accept named `--profile` values and select profile-scoped instance storage. `instance run --wait` waits until the execution reaches a terminal state unless `--timeout-seconds` is supplied. The server retains the 100 most recent completed execution records per instance; active executions are retained separately.

Instance runs and reloads assemble execution per launch so inventory and admissions are refreshed. The serve process's plugin actions must be supplied to that assembly; this integration remains incomplete. Instance execution does not support handover-request nodes; a suspended execution reported by the control service maps to exit code 5.

Serve GraphQL external fanout requires a trusted, principal-bound callee resolver and fails closed when that authority is unavailable.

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


`serve --before-snapshot` is unsupported (usage exit 2); use `workflow versions --before-snapshot` for version pagination. The serve configuration provider defaults to profile `default`, assistance `on`, vendor `openai`, model `default`, an `openai` catalog containing `default`, and color scheme and options `light`. HTTP is enabled, with the listener port supplied by the serve options and the bound port reported at runtime. One-shot probes (`serve status|health|overview|graphql`) read `~/.noko/serve-web.json` (mode `0600`), map wildcard binds (`0.0.0.0` -> `127.0.0.1`, `::` -> `::1`) to verified loopback dials with bracketed IPv6 `Host` headers, and restrict the ephemeral loopback-only `graphql` probe credential to verified loopback connections (failing closed on `serve graphql` when bound to a concrete non-loopback address while keeping `status`/`health`/`overview` unauthenticated).

The CLI exposes manager-session and manager-control operations through the GraphQL service commands.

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
| `gc` | `--scope user\|project\|all` (default `all`; with `--session-store` and no `--scope`, only that store), `--working-dir`, `--session-store`, `--dry-run`, `--results-max-age-days`, `--results-max-total-bytes`, `--messages-max-age-days`, `--messages-max-total-bytes`, `--logs-max-age-days`, `--logs-max-total-bytes`, `--output text\|json` |

**Store selection (`gc`)**: `--session-store DIR` without `--scope` processes only `DIR`; an empty value is a usage error, and a missing directory yields no target. If `DIR` is the user or project store, that store's policy and artifact root apply, and logs and generated history are not touched. `--scope all` processes the user and project stores and `DIR`. `--session-store` with `--scope user` or `--scope project` is a usage error (exit 2). This differs from Riela, which also processes the user and project stores. With `--output text`, `gc` prints human-readable summaries for `results`, `messages`, `logs`, and targets (never raw JSON object literals).

**Artifact ownership (`gc` and `session prune`)**: `<artifact-root>/<session-id>` is removed only if it belongs to the pruned store. A `.noko-artifact-owner.json` marker inside the directory (`version`, `sessionId`, `sessionStore`) decides first. An unmarked directory belongs to the store only when the artifact root is the user store's or the project store's own root. Any other existing entry is kept and listed (`skippedArtifacts`; `targets[].skippedArtifacts` for `gc`) with `sessionId`, `path`, and `reason`: `artifactRootNotBoundToStore`, `artifactOwnedByAnotherStore`, or `artifactOwnerUnreadable`. Its cleanup stays pending (counted in `pendingCleanup` / `pendingCleanupCount`), and later runs, including dry runs, list it until the directory is removed. A live run that applies results retention with the same artifact and memory roots then completes the cleanup. Noko currently creates no per-session artifact directory itself; code that adds one must claim it through `noko_retention::artifacts::claim_session_artifacts`, which writes the marker.

### 4.17 `model` and `provider`

| Command | Arguments and Flags |
|---------|---------------------|
| `model list` | `--provider <instance-id>`, `--scope auto\|project\|user`, `--output json\|text` |
| `provider list` | Options |
| `provider show <instance-id>`, `provider refresh [<instance-id>]`, `provider remove <instance-id>` | Options (`refresh` is passive health/credential verification only) |
| `provider add` | `--id <id>` and `--driver <driver>` (required), `--custom-model <model-id>` (repeat), `--label`, `--account`, `--provider-name`, `--provider-proxy`, `--api-key-env <NAME>`, options |
| `provider update <instance-id>` | `--custom-model <model-id>` or `--clear-custom-models` (mutually exclusive), `--label`, `--account`, `--provider-name`, `--provider-proxy`, `--api-key-env <NAME>`, options |

### 4.18 `config` (`D39`)

Manages the single user configuration file (`$XDG_CONFIG_HOME/noko/config.toml` or `$HOME/.config/noko/config.toml`, mode `0600`), the sole source of truth for storage and runtime paths (`[paths]`, `[plugin.catalog]`, `[tools]`, `[sandbox.default_container]`). Composition capture resolves the config path first (Stage A; invalid `XDG_CONFIG_HOME` or missing `HOME` fails closed with exit `2` for all commands) and then admits the file (Stage B; invalid file content/permissions fail operational commands with exit `2` while keeping `config path`, `config validate`, and `config init --force` reachable). Full schema, precedence table, and validation rules live in [design-config-db-workflows.md](design-config-db-workflows.md).

| Command | Flags | Behavior |
|---------|-------|----------|
| `config path` | `--output text\|json` | Print resolved config file path, resolution source (`xdg` or `home`), and existence (exit `0` even if file content is invalid). |
| `config show` | `--effective`, `--output toml\|json` | Display persisted config or fully resolved effective config with defaults (exit `1` if file is invalid). |
| `config init` | `--force`, `--output text\|json` | Create `0700` dir and `0600` default `config.toml` atomically (`--force` atomically replaces a recoverable regular file under a safe parent with exit `0`, and refuses symlinks, non-regular leaves, or unsafe parents with exit `1` leaving targets untouched). |
| `config validate` | `--output text\|json` | Validate permissions, TOML syntax, path invariants, URLs, and default container settings; exits `0` when valid/absent, `1` with structured diagnostics when invalid, `2` on usage/locator error. |
| `config set <key> <value>` | `--output text\|json` | Set an allowlisted typed dotted key, validate the full resulting config in memory, and write atomically (`0600`); exits `2` on unknown key/invalid value and `1` if existing file is corrupt. |

---

## 5. Standalone Tool Binaries, Official Plugins, and Homebrew Units

Per `D12`, `D14`, and `D20`, every official plugin executes **both** as a `noko` plugin (via `noko-plugin.toml`) **and** as an independently installable `noko-*` standalone CLI binary with one Homebrew formula per binary (`brew install tacogips/tap/noko-gmail-reader`). Formula names, descriptions, and help strings never contain the word "gateway". Each standalone family maps to its concrete upstream command inventory under the read-only `vemna` reference corpus (`/Users/taco/gits/tacogips/vemna/design-docs/references/riela-source/`) with Rust-idiomatic parity (`D15`).

**Summary**: **25 units**, **61 binaries**, **60 formulas**, **1 macOS cask (`noko-app`)** (reconciled per owner-authorized `W3-AMEND-01`).

**Release Catalog Validation Rules (`noko-release-units`)**:
1. **1-to-many archive-to-binary partition**: Every binary crate in `bins/*` belongs to exactly one archive unit in `packaging/homebrew/units.toml` (e.g., `noko-gmail` archives 5 tier binaries; `noko-google-documents` archives 6 tier binaries; `noko-google-document-ocr` archives 4 binaries; `noko-youtube` archives 2 binaries; 25 units total -> 61 binaries).
2. **1:1 formula/cask correspondence**: Every non-cask binary maps 1:1 to a Homebrew formula (60 formulas), and `noko-app` maps 1:1 to the single macOS cask (1 cask).
3. **Official plugin manifest resolution**: All 21 dual-mode official plugin packages under `crates/plugins/*` MUST declare a valid `noko-plugin.toml` whose every `[[actions]]`, `[[events]]`, and `[[startup]]` executable resolves to a shipped binary in `units.toml` and `bins/*` (dangling targets fail validation).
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
| `noko-pdf` | `noko-pdf`, `noko-pdf-reader` | 1 per binary | all 4 | Official plugin + standalone CLI (D-P11-PDF; lopdf-based PDF read tier and full manipulation tier; no upstream counterpart) | Tier-isolated PDF inspection and manipulation CLI and plugin tools |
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

### 5.3 `noko-pdf` and `noko-pdf-reader` CLI Contract

Both binaries support the read tier; the full binary also supports the write tier. Inputs are PDF paths; page selectors specify pages and ranges. See [PDF design](design-plugin-pdf.md) for detailed behavior.

| Command | Tier | Arguments and Flags | Behavior |
| --- | --- | --- | --- |
| `info` | read | input | Reports page count, version, encryption, Info and bounded XMP metadata. |
| `outline` | read | input | Reports bookmark titles, levels and pages. |
| `text` | read | input, `--pages SEL` | Extracts bounded per-page text. |
| `pages` | read | input | Reports page boxes, dimensions and rotation. |
| `attachments` | read | input | Lists embedded files and file annotations. |
| `images` | read | input | Lists image properties per page. |
| `extract-attachments` | read | input, `--output-dir DIR` | Extracts bounded, safely named attachments. |
| `extract-images` | read | input, `--output-dir DIR`, `--pages SEL` | Extracts images and sidecars where needed. |
| `validate` | read | input | Reports structural and encryption findings. |
| `merge` | write | inputs, `--output F` | Merges documents. |
| `split` | write | input, `--output-dir DIR`, `--ranges SEL;SEL` or `--each-page` | Splits selected ranges or pages. |
| `extract-pages` | write | input, `--pages SEL`, `--output F` | Extracts selected pages. |
| `delete-pages` | write | input, `--pages SEL` | Deletes selected pages. |
| `reorder` | write | input, `--order SEL` | Reorders using a permutation of all pages. |
| `rotate` | write | input, `--pages SEL`, `--degrees 90\|180\|270\|-90` | Adds and normalizes page rotation. |
| `set-metadata` | write | input, `--title`, `--author`, `--subject`, `--keywords`, `--creator`, `--producer`, `--clear-metadata` | Sets supplied fields or clears Info and XMP. |
| `optimize` | write | input | Prunes and compresses objects and reports sizes. |
| `decrypt` | write | input, `--password-file F` or `--password-stdin`, `--output F` | Decrypts a document. |
| `encrypt` | write | input, `--algorithm aes-256\|aes-128\|rc4-128`, `--user-password-file F`, `--owner-password-file F`, `--allow-legacy-rc4`, `--output F` | Encrypts with the selected algorithm. |

Global options include `--json`, `--pretty`, `--repair`, `--password-file F` and `--password-stdin`. Limits below are default / hard cap; zero or above-cap values are usage errors. The merge input count defaults to and is capped at 64.

| Flag | Default | Cap |
| --- | --- | --- |
| `--max-input-bytes` | 128 MiB | 1 GiB |
| `--max-objects` | 500000 | 5000000 |
| `--max-pages` | 10000 | 100000 |
| `--max-stream-bytes` | 64 MiB | 1 GiB |
| `--max-decompressed-bytes` | 512 MiB | 4 GiB |
| `--max-output-bytes` | 512 MiB | 4 GiB |
| `--max-text-bytes` | 16 MiB | 16 MiB |
| `--max-extracted-files` | 1000 | 1000 |
| `--timeout-ms` | 30000 | 600000 |

The absolute worker-request ceiling is 11,454,294,784 bytes, covering base64 encoding of 64 default-size 128 MiB inputs plus 1 MiB of request overhead. Configured limits can impose a lower ceiling.

Mutations require `--output F`, or `--output-dir DIR` for split, unless `--in-place` is used for a single-input mutation. Existing outputs require `--force`; output must differ from every input after canonicalization except for `--in-place`, which uses a sibling temporary file and atomic rename. Plugin mode denies in-place and requires relative input and output paths contained within the working directory, with no `..` or symlink escape.

AES-256 (V5 R6) is the default; AES-128 (V4) and RC4-128 (V2) are supported. RC4 requires `--allow-legacy-rc4`; 40-bit V1 and R5 are unsupported. Encrypted input must first be decrypted; passwords are omitted from output, errors and logs.

Workflow actions `noko/pdf-read` and `noko/pdf-write` invoke `workflow-read` on the reader and `workflow-write` on the full binary, respectively. Stdin accepts `{version: '1', addon: {config: {limits: <camelCase limits>}, inputs: {operation, path|paths, pages, outputDir|output, password?, ...}}}`. The success envelope contains `status`, `addon`, `stepId`, `pdf: {operation, result, outputs}`, `replyText` and `when: {always, has_text, has_outputs, has_failures}`. Standalone success contains `status`, `tool`, `operation`, `result`, `outputs`; errors contain `status` and `error: {kind, message, exitCode}`. Workflow policy rejects non-version-1 requests, nonempty `addon.env`, binary or workflow overrides, writes through read, and in-place operation.

The following PDF exit codes refine the standalone convention in [section 3.2](#32-standalone-plugin--tool-binary-exit-codes):

| Exit code | Error kind |
| --- | --- |
| 0 | ok |
| 2 | usage |
| 3 | policyDenied, tierDenied, outputExists, pathEscape |
| 4 | invalidPdf, unsupported |
| 5 | limitExceeded, timeout |
| 6 | passwordRequired, wrongPassword |
| 7 | io |
| 8 | libraryPanic, workerFailed, internal |

---

## 6. Environment Variables

### 6.1 Lookup and Child Export Rule

1. Under `D39` ([design-config-db-workflows.md](design-config-db-workflows.md)), **only** `XDG_CONFIG_HOME` and `HOME` locate the single configuration file (`config.toml`) at the composition root. Operator path-override variables (`NOKO_WEB_AUTH_ROOT`, `NOKO_PLUGIN_REGISTRY_URL`, `NOKO_GIT_EXECUTABLE`/`RIELA_GIT_EXECUTABLE`, `NOKO_VOICE_HELPER_PATH`, `NOKO_DEFAULT_CONTAINER_PROFILE`, `NOKO_DEFAULT_CONTAINER_RUNTIME`, `NOKO_DEFAULT_CONTAINER_IMAGE`) are removed and never read by production code.
2. Primary non-path runtime variables use the `NOKO_` prefix. When `NOKO_<X>` is unset, owning composition-root adapters optionally check the legacy `RIELA_<X>` fallback where listed below. `NOKO_<X>` always takes precedence.
3. Node and plugin execution contracts exported to child processes emit `NOKO_*` (plus optional legacy `RIELA_*` workflow node aliases where compatibility mode is enabled) through a single `EnvMap` builder.
4. No library crate calls `std::env::var` directly; `noko-archtest` enforces environment isolation in composition roots (`bins/*`) and forbids references to removed `D39` path override env vars.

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
| `NOKO_MUSE_ACP_CONFINED_LAUNCHER`, `NOKO_MUSE_ACP_WORKING_DIR` | — | Trusted Muse ACP launcher and working directory |
| `NOKO_AGENT_BACKEND`, `NOKO_AGENT_ACP_VERSION` | `RIELA_AGENT_BACKEND`, `RIELA_AGENT_GATEWAY_ACP_VERSION` | Backend identifier and ACP protocol version (`1` or `2`) |
| `NOKO_ASK_TOOL_TRANSPORT`, `NOKO_ASK_SCRIPTED_BACKEND` | `RIELA_ASK_*` | Force `rounds` transport or scripted test backend |
| `NOKO_CODEX_AGENT_EXECUTABLE`, `NOKO_CLAUDE_CODE_AGENT_EXECUTABLE`, `NOKO_CURSOR_CLI_AGENT_EXECUTABLE`, `NOKO_MUSE_AGENT_EXECUTABLE`, `NOKO_GIT_EXECUTABLE`, `NOKO_ANYDOC_BIN` | `RIELA_*` (except `NOKO_MUSE_AGENT_EXECUTABLE`, `NOKO_ANYDOC_BIN`) | External executable overrides |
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
- [decisions.md](decisions.md) — Binding owner decisions `D1`-`D39`
- [dependencies.md](dependencies.md) — Crate selection and supply-chain policy
- [design-bot-drone-orchestration.md](design-bot-drone-orchestration.md) — Future CLI design for `noko run`, `noko send`, `noko topic`, `noko drone`, and `noko mesh`
- [design-cli-skills.md](design-cli-skills.md) — Agent Skill markdown files (`skills/noko*/SKILL.md`), compile-time embedding (`src/skills.rs`), and `--skill` CLI option contract

## Phase 7 operational limits (2026-12-02)

`instance` and `environment` accept `--server` for remote operator routes. GraphQL manager-session and communication controls are available through the CLI. Workflow runs accept named-instance selection and saving. `providerProxy` is rejected when non-null.

Cursor, Kiro, OpenCode, and Muse use operator-configured ACP launchers and authorized catalog model lists with a required default. The placeholder model means agent default. A non-placeholder model is membership-checked and selected only if the agent advertises model selection. For Muse ACP (`muse-acp`), see [design-muse-acp-and-unified-usage.md](design-muse-acp-and-unified-usage.md).
