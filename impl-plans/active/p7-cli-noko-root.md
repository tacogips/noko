# Phase 7 Primary CLI, Host, and Events Implementation Plan

**Status**: Ready for the retained CLI after Phase 6 closeout.
**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §5, §9, §11; `command.md` §1–4; `decisions.md` D12, D14, D16, D19–D25; `design-docs/specs/design-bot-drone-orchestration.md`
**Created / Last Updated**: 2026-12-01

> **D25 scope**. P7-3 delivers direct `noko run` and the retained CLI. Main Bot `send`, `topic`, `drone` and `mesh` depend on approved orchestration plans. The superseded Ask, flat bot management, HTTP worker, remote forwarding and `serve pairing` routes are absent.

## Scope and dependencies

Implement `noko-app-core`, `noko-events`, and thin `bins/noko` composition root. Depends on foundation, workflow/runner, server, sandbox and plugin contracts. Plugin packages are subprocess dependencies only, never compile-time service dependencies. This document plans future Rust work; it does not assert implementation or Lean proof completion.

## Tasks and module tree

| Task | Deliverable | Dependencies | Completion |
|---|---|---|---|
| P7-1 | host paths, profile, supervision, editor | fsafe, server, plugin | socket and lifecycle tests |
| P7-2 | event contracts and sources | runner, cron, plugin | source, cursor, replay tests |
| P7-3 | CLI routing and composition | P7-1, P7-2, surface, Phase 6 D22 registry | retained command inventory and route parity |
| P7-4 | platform helpers and integration | P7-3 | help, shutdown, voice and maintenance matrix |

```text
crates/app/noko-app-core/src/{lib,paths,profiles,supervisor,editor}.rs
crates/services/noko-events/src/{lib,contract,validate,serve,sources,cursors,plugin_hooks}.rs
bins/noko/src/{main,cli,dispatch,internal,composition}.rs
```

Representative public contracts, using domain types supplied by their owning crates:
```rust
pub struct HostPaths { pub app_root: PathBuf }
impl HostPaths { pub fn control_socket_path(&self) -> PathBuf; pub fn control_secret_path(&self) -> PathBuf; pub fn plugin_socket_path(&self) -> PathBuf; }
pub enum RestartPolicy { Never, OnFailure, Always }
pub struct EventEnvelope { pub source_id: SourceId, pub event_id: EventId, pub payload: JsonValue, pub occurred_at: Timestamp }
pub struct EventTrigger { pub source: SourceId, pub rule: RuleId }
pub struct EventRule { pub id: RuleId, pub source: SourceId, pub workflow: WorkflowId }
pub struct EventReceipt { pub event_id: EventId, pub outcome: DispatchOutcome }
pub struct EventReplay { pub receipt_id: ReceiptId, pub read_only: bool }
pub trait EventSource { async fn next(&mut self) -> Result<EventEnvelope, EventError>; }
pub trait EventDispatcher { async fn dispatch(&self, event: EventEnvelope) -> Result<EventReceipt, EventError>; }
pub enum NokoCommand { Run(RunArgs), Workflow(WorkflowArgs), Package(PackageArgs), Node(NodeArgs), Rrun(RrunArgs), Session(SessionArgs), Loop(LoopArgs), Task(TaskArgs), Specialist(SpecialistArgs), CallStep(CallStepArgs), WorkflowCall(WorkflowCallArgs), Plugin(PluginArgs), Serve(ServeArgs), Graphql(GraphqlArgs), Gql(GqlArgs), Events(EventsArgs), Routine(RoutineArgs), Hook(HookArgs), Instance(InstanceArgs), Environment(EnvironmentArgs), Model(ModelArgs), Provider(ProviderArgs), Memory(MemoryArgs), Cache(CacheArgs), Doctor(DoctorArgs), Storage(StorageArgs), Gc(GcArgs), Setup(SetupArgs), Voice(VoiceArgs), Auth(AuthArgs), Sandbox(SandboxArgs), Version(VersionArgs) }
```

## Host and daemon contracts

- Profiles/settings reside in `~/.noko/nokoapp/`, with read-only fallback `~/.riela/rielaapp/`. Automatic assistant vendor selection checks `codex`, `claude`, `cursor-agent` on configured PATH, then `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`/`CLAUDE_API_KEY`, `CURSOR_API_KEY`. Explicit settings override automatic selection; library crates receive `EnvMap`, not ambient environment.
- One `HostPaths` implementation on macOS/Linux owns filesystem pathname `<app_root>/control.sock` (0600), `<app_root>/operator/control.secret` (0700 directory, 0600 secret) and `<app_root>/plugin/plugin-api.sock` (0700 directory, 0600 socket). Owner control authenticates with secret; plugin socket accepts only active scoped `noko_plg_` tokens. `noko-plugin` injects the identical plugin socket path; owner secret/control path are excluded from all plugin sandboxes. HTTP plugin auth is independently enforced at Stage 1, with 401 no fallback and owner-control 403.
- Supervise event loops, bot schedulers and enabled plugin `[[startup]]` processes with `JoinSet`, `CancellationToken`, bounded shutdown, JSONL logs, and `never | on-failure | always` restart policies. Disable stops plugin startups; cancellation must not restart them. Workflow editor manages launch, node settings, definitions, run evidence and editable copies; omit `/api/v1/workflow-editor/generations`.

## Events contracts and sources

- Validate unique IDs, route conflicts `/events/<encoded-id>`, uppercase env names, cron-only overlapPolicy, template references and envelopes. Support cron, webhook, webhooky, chat-sdk, discord, file-change, slack, telegram, matrix, s3-repository, sequential-list and Custom. Provide `noko events serve`, receipts and replay with `--read-only` / `NOKO_EVENTS_READ_ONLY` preventing mutation.
- Native live sources: cron with overlap and paused bot handling; file-change snapshot polling; telegram, discord, slack and matrix via HTTPS polling. Every source cursor/offsetPath, dedupe store and history path must pass `event_root_relative` and `noko-fsafe::Root` with O_NOFOLLOW, including symlink/ancestor escapes (U-P7-01). Discord enforces `filters.ignore_bots`, `filters.ignore_self`, `filters.require_mention`; require bot/application ID for latter filters (U-P7-02). Scrub tokens; under admission gate persist offsets only after triggered dispatches settle.
- Supervise enabled `noko-webhooky` plugin stream via bounded plugin runner; parse JSONL `{t,fetched,payload}`, drop fetched records unless configured, deduplicate `<source_id>:<sha256(canonical_payload,t)>`, respect read-only, dispatch via runner. No compile-time dependency on plugin implementation. Deliver outbound session/workflow/bot `[[events]]` hooks with `NOKO_PLUGIN_EVENT_JSON` and scoped invocation token. Runtime environment pipe uses fds >= 3, increasing generation frames <= 1 MiB and <= 4096 immutable managed names; restart generation-sensitive sources safely.

## CLI inventory and routing

All in-scope top-level commands have typed per-command clap structs, matched to `command.md` §1.1/§4 as limited by D25 and `noko-surface` by a route bijection test:

| Group | Commands |
|---|---|
| Workflow | `run`, `workflow`, `package`, `node`, `rrun`, `session`, `loop`, `task`, `specialist`, `call-step`, `workflow-call` |
| Services | `plugin`, `serve`, `graphql`, `gql`, `events`, `routine`, `hook`, `instance`, `environment` |
| Catalog | `model`, `provider` |
| Maintenance | `memory`, `cache`, `doctor`, `storage`, `gc`, `setup`, `voice` |
| Security and metadata | `auth`, `sandbox`, `version` |

`noko-cliargs` handles `--`, `--opt=val` with leading-dash values. Exact one-argument hidden modes `__noko-private-workflow-worker`, `__noko-node-worker` are handled before clap. No addon worker or Apple phone-audio internal modes. Root SIGINT/SIGTERM cancels with bounded retention hooks. `noko serve --help` and all help use stdout and exit 0 (U-P7-04); no dead GraphQL stubs. Implement plugin search/download/install/uninstall/update/link/unlink/enable/disable/list/config-dir/config/action/exec/log (`D23`: unified catalog search/download, `plugin exec <command> [-- args...]` with `--list`/`--offline`, and `plugin config show|deny|allow|set-sandbox|set-auto-install` enforcing monotonic project denials and user-only sandbox toggle); `noko hook {codex,claude,cursor,gemini}` (U-P7-10).

`noko voice listen|devices` supports macOS audio, VAD 16 kHz mono 16-bit PCM with -45 dB threshold, 6 dB hysteresis, pre-roll and configurable timing, atomic WAV inbox and retention; Linux reports unavailable. `noko setup container` supplies dry-run, print-script, yes and open-installer planner; `noko sandbox container {list,register,remove,default,show}` (D22) manages named container profiles and the per-environment registered default container (e.g., `podman`, `apple-container`, `docker` + default image) used when a workflow node requests in-container execution with `default`; `doctor`, `doctor storage`, `storage compact`, `storage container`, `gc` provide safe maintenance. TUI uses ratatui and supports headless runner. Exit codes 0 success, 1 failure, 2 usage, 3 loop gate, 4 no evidence, 5 handover suspended, 125 container guard. Reject removed flags and legacy settings with migration diagnostics without exposing prohibited terminology in user-facing text.

## Test matrix and pitfalls

| Area | Required cases |
|---|---|
| Host | macOS/Linux exact socket paths and modes, owner auth, token-only plugin socket, secret exclusion and Stage 1 no-fallthrough |
| Supervision/editor | each restart policy, disable and cancellation, JSONL, editor paths and removed generation route |
| Event contracts | source validation, route collisions, receipts, replay, read-only, malformed templates, generation frame bounds |
| Sources | every native source offset containment with traversal/symlink, Discord self/mention and missing ID, redaction, dispatch-before-offset |
| Webhooky/hooks | fetched filter, canonical source-scoped dedup, read-only, restart, outbound scoped token and event JSON |
| CLI | retained command inventory and `noko-surface` bijection; typed argument checks, `--`, equals form, rejection of superseded commands and flags, plugin lifecycle, `plugin search`/`download --dry-run`/`exec --list`/`config show|deny|allow|set-sandbox|set-auto-install` grammar, `--offline` zero-network invariant, child exit-code passthrough vs pre-launch runner exit codes, four hooks, help stdout exit 0, hidden modes and removed routes |
| D22 container CLI | Register, list, show, set the default, and remove a profile using a temporary private application root. Reopen the registry between commands. Verify per-environment default selection and its overrides, concrete selection independent of those overrides, and clear errors for missing profiles and unavailable runtimes or images. Verify that execution never falls back to the host. |
| Integration | SIGTERM and bounded shutdown, VAD boundaries/Linux unavailable, setup dry-run, GC symlink safety, TUI/headless |

Pitfalls: treating same-UID permissions as confinement, persisting offsets before dispatch settles, and treating aliases as independent routes can break security or replay correctness.

## Lean traceability and verification

`formal/NokoSpec/Services/PluginSystem.lean` traces plugin lifecycle, resolution, confinement and scoped authorization; `ServerAuthSandbox.lean` traces server authentication and sandbox boundary. Associate applicable theorems with runtime positive and negative tests; formal work is owned by its separate wave plan.

After implementation run `CARGO_TERM_QUIET=true cargo test -p noko-app-core -p noko-events -p noko`, `CARGO_TERM_QUIET=true cargo clippy -p noko-app-core -p noko-events -p noko --all-targets -- -D warnings`, and `cd formal && lake env lean -DwarningAsError=true NokoSpec/Services/PluginSystem.lean`. For nextest set `NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1`.

## Completion criteria

- [ ] Implement P7-1 through P7-4, including retained commands and sources.
- [ ] Verify all five D22 container management subcommands against the same private registry used for workflow execution. Reuse the Phase 6 parser and resolver, and add the registry write operations required by `register`, `remove`, and `default`.
- [ ] Execute test matrix and verification; record results and Lean theorem mapping.
- [ ] Review integration and update progress before completion.

## Progress log

### 2026-11-28
Plan authored; Rust implementation and verification are future work.

### 2026-12-01
Added D22 acceptance checks for CLI registry writes, reopening the registry, and actual container selection. Phase 7 implementation remains queued behind the Phase 6 merge.

All 13 targeted Phase 6 registry and workflow-container contract tests passed (`target/p6-d22-registry-contract-current.log`). These cover the read and resolution behavior the CLI will reuse.
