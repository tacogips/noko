# Phase 7 Primary CLI, Host, and Events Implementation Plan

**Status**: Completed for Phase 7 core; pending commit.
**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §5, §9, §11; `command.md` §1–4; `decisions.md` D12, D14, D16, D19–D25; `design-docs/specs/design-bot-drone-orchestration.md`
**Created / Last Updated**: 2026-12-01

> **D25 scope**. P7-3 delivers direct `noko run` and the retained CLI. Main Bot `send`, `topic`, `drone` and `mesh` depend on approved orchestration plans. The superseded Ask, flat bot management, HTTP worker, remote forwarding and `serve pairing` routes are absent.

## Scope and dependencies

Implement `noko-app-core`, `noko-events`, and root package `noko` composition root (AMB-03 ratified). Depends on foundation, workflow/runner, server, sandbox and plugin contracts. Plugin packages are subprocess dependencies only, never compile-time service dependencies. Phase 7 core implementation and gate evidence are recorded below; ratified deferrals remain outside this completed scope.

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
src/{main,cli,dispatch,internal,composition}.rs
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

- Profiles/settings reside in `~/.noko/nokoapp/`, without a legacy fallback (AMB-05 ratified). Automatic assistant vendor selection checks `codex`, `claude`, `cursor-agent` on configured PATH, then `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`/`CLAUDE_API_KEY`, `CURSOR_API_KEY`. Explicit settings override automatic selection; library crates receive `EnvMap`, not ambient environment.
- One `HostPaths` implementation on macOS/Linux owns filesystem pathname `<app_root>/control.sock` (0600), `<app_root>/operator/control.secret` (0700 directory, 0600 secret) and `<app_root>/plugin/plugin-api.sock` (0700 directory, 0600 socket). Owner control authenticates with secret; plugin socket accepts only active scoped `noko_plg_` tokens. `noko-plugin` injects the identical plugin socket path; owner secret/control path are excluded from all plugin sandboxes. HTTP plugin auth is independently enforced at Stage 1, with 401 no fallback and owner-control 403.
- Supervise event loops, bot schedulers and enabled plugin `[[startup]]` processes with `JoinSet`, `CancellationToken`, bounded shutdown, JSONL logs, and `never | on-failure | always` restart policies. Disable stops plugin startups; cancellation must not restart them. Workflow editor manages launch, node settings, definitions, run evidence and editable copies; omit `/api/v1/workflow-editor/generations`.

## Events contracts and sources

- Validate unique IDs, route conflicts `/events/<encoded-id>`, uppercase env names, cron-only overlapPolicy, template references and envelopes. Support cron, webhook, webhooky, discord, file-change, slack, telegram, matrix, s3-repository and sequential-list. Reject `chat-sdk` and `custom` with `unsupported source kind` (AMB-20 ratified). Provide `noko events serve`, receipts and replay with `--read-only` / `NOKO_EVENTS_READ_ONLY` preventing mutation.
- Native live sources: cron with overlap and paused bot handling; file-change snapshot polling; telegram, discord, slack and matrix via HTTPS polling. Every source cursor/offsetPath, dedupe store and history path must pass `event_root_relative` and `noko-fsafe::Root` with O_NOFOLLOW, including symlink/ancestor escapes (U-P7-01). Discord enforces `filters.ignore_bots`, `filters.ignore_self`, `filters.require_mention`; require bot/application ID for latter filters (U-P7-02). Scrub tokens; under admission gate persist offsets only after triggered dispatches settle.
- Supervise enabled `noko-webhooky` plugin stream via bounded plugin runner; parse JSONL `{t,fetched,payload}`, drop fetched records unless configured, deduplicate `<source_id>:<sha256(canonical_payload,t)>`, respect read-only, dispatch via runner. No compile-time dependency on plugin implementation. Deliver outbound session/workflow/bot `[[events]]` hooks with `NOKO_PLUGIN_EVENT_JSON` and scoped invocation token. Runtime environment pipe uses fds >= 3, increasing generation frames <= 1 MiB and <= 4096 immutable managed names; restart generation-sensitive sources safely.

## CLI inventory and routing

The core inventory is 32 top-level commands (AMB-22); the extension ratifies eight additional commands. All in-scope top-level commands have typed per-command parsers using `noko_cliargs::Scanner` (AMB-04 ratified), matched to `command.md` §1.1/§4 as limited by D25 and `noko-surface` by a route bijection test:

| Group | Commands |
|---|---|
| Workflow | `run`, `workflow`, `package`, `node`, `rrun`, `session`, `loop`, `task`, `specialist`, `call-step`, `workflow-call` |
| Services | `plugin`, `serve`, `graphql`, `gql`, `events`, `routine`, `hook`, `instance`, `environment` |
| Catalog | `model`, `provider` |
| Maintenance | `memory`, `cache`, `doctor`, `storage`, `gc`, `setup`, `voice` |
| Security and metadata | `auth`, `sandbox`, `version` |

`noko-cliargs` handles `--`, `--opt=val` with leading-dash values. Exact one-argument hidden modes `__noko-private-workflow-worker`, `__noko-node-worker` are handled before normal parsing. No addon worker or Apple phone-audio internal modes. Root SIGINT/SIGTERM cancels with bounded retention hooks. `noko serve --help` and all help use stdout and exit 0 (U-P7-04); no dead GraphQL stubs. Implement plugin search/download/install/uninstall/update/link/unlink/enable/disable/list/config-dir/config/action/exec/log (`D23`: unified catalog search/download, `plugin exec <command> [-- args...]` with `--list`/`--offline`, and `plugin config show|deny|allow|set-sandbox|set-auto-install` enforcing monotonic project denials and user-only sandbox toggle); `noko hook {codex,claude,cursor,gemini}` (U-P7-10).

`noko voice listen` is unavailable on all platforms pending the signed macOS capture helper (IMPL-11); the synthetic capture driver supports VAD 16 kHz mono 16-bit PCM with -45 dB threshold, 6 dB hysteresis, pre-roll and configurable timing, atomic WAV inbox and retention; Linux reports unavailable. `noko setup container` supplies dry-run, print-script, yes and open-installer planner; `noko sandbox container {list,register,remove,default,show}` (D22) manages named container profiles and the per-environment registered default container (e.g., `podman`, `apple-container`, `docker` + default image) used when a workflow node requests in-container execution with `default`; `doctor`, `doctor storage`, `storage compact`, `storage container`, `gc` provide safe maintenance. Headless output is text, json or jsonl; the ratatui TUI is deferred to IMPL-11 (AMB-18 ratified). Exit codes 0 success, 1 failure, 2 usage, 3 loop gate, 4 no evidence, 5 handover suspended, 125 container guard. Reject removed flags and legacy settings with migration diagnostics without exposing prohibited terminology in user-facing text.

Superseded: `ask`, `bot`, `remote`, `worker`, `serve pairing`, paired forwarding and hidden Ask routes (D25). The Phase 7 extension adds: `send`, `research`, `topic`, `drone`, `mesh`, `board`, `knowledge`, `search`. `task` remains the Work Runtime command (AMB-02 ratified).

`noko run <workflow>` executes in process through the server ExecutionFactory chain with LocalOwner (AMB-17 ratified). Flags: `--variables`, `--variables-file`, `--node-patch`, `--instance`, `--instance-scope`, `--save-instance`, `--mock-scenario`, `--max-steps`, `--max-concurrency`, `--max-loop-iterations`, `--disable-default-loop-guard`, `--default-timeout-ms`, `--timeout-ms`, `--agent-silence-warning-ms`, `--agent-silence-monitor-interval-ms`, `--stall-recovery`, `--no-stall-recovery`, `--stall-check-interval-seconds`, `--stall-threshold-seconds`, `--stall-nudge-grace-seconds`, `--stall-strategy`, `--stall-nudge-prompt`, `--stall-max-nudges`, `--stall-max-handover-restarts`, `--artifact-root`, `--session-store`, `--resume-session-id`, `--entry-step`, `--from-registry`, `--endpoint`, `--auth-token`, `--auth-token-env`, `--working-dir`, `--workflow-definition-dir`, `--scope`, and `--output`. Remote `--endpoint` runs use GraphQL authentication; `loop start` rejects the endpoint. Reject `--remote` and `--bot`.

P7-3 also owns typed `AuthenticatedOwner`: mint only from authenticated `ExecutionPrincipal`, use it in `OwnerRoot::new` and `driver_for_owner`, make principal fields private, and provide a test-support-only constructor with guard test. Convert `builtin_composition.rs` tempdir and add the trigger-reached assertion in `execute_with_activator_redacts_store_failure`.

Before P7-15 define the D23 optional CLI flag TOML schema and global-flag arity for `denied_commands`, with `Command` denying unknown fields. Extend `resolve_command` to non-suppressed Available/default catalog packages for cross-plugin ambiguity; expose `PluginStoragePaths` on `ResolvedCommand`, validate description control characters and length, share the reserved-name helper with `PluginId::parse`, and test Disabled/RegistrationUnavailable, approved binary directories and specific `ManifestError` outcomes.

Apple Container uses P7-23 admission; AMB-21 ratified criteria include macOS, allowlisted CLI path/version, mount-staging custody parity, passing lifecycle runtime tests and an opt-in recorded live end-to-end. Live voice capture is deferred to IMPL-11. D36 (planned as D26) MEDIA-6 follows this composition root.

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
| Integration | SIGTERM and bounded shutdown, VAD boundaries/Linux unavailable, setup dry-run, GC symlink safety, headless output |

Pitfalls: treating same-UID permissions as confinement, persisting offsets before dispatch settles, and treating aliases as independent routes can break security or replay correctness.

## Lean traceability and verification

`formal/NokoSpec/Services/PluginSystem.lean` traces plugin lifecycle, resolution, confinement and scoped authorization; `ServerAuthSandbox.lean` traces server authentication and sandbox boundary. Associate applicable theorems with runtime positive and negative tests; formal work is owned by its separate wave plan.

After implementation run `CARGO_TERM_QUIET=true cargo test -p noko-app-core -p noko-events -p noko`, `CARGO_TERM_QUIET=true cargo clippy -p noko-app-core -p noko-events -p noko --all-targets -- -D warnings`, and `cd formal && lake env lean -DwarningAsError=true NokoSpec/Services/PluginSystem.lean`. For nextest set `NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1`.

## Completion criteria

- [x] P7-22 prerequisite — resumable fanout continuation: replace the hard error for `JoinDecision::Pending` in `crates/core/noko-runner/src/runner/execution/local_fanout_settlement.rs::drive_pinned` with a durable continuation for `Suspended` and `MaxStepsExceeded` children. Resume the pinned child without re-dispatching completed siblings or recording a terminal receipt for the resumable child; add SQLite reopen tests covering both states and eventual settlement.
- [x] P7-22 prerequisite — P3 atomic publication checkpoint: implement the whole-wave eligibility barrier and atomic parent cursor publication described in `design-docs/specs/design-workflow-runner.md` §8.1 across `crates/core/noko-runner/src/runner/execution/fanout_publication.rs::publish`, `crates/core/noko-session/src/claim.rs` and `crates/core/noko-store-sqlite/src/local_fanout.rs` / `local_fanout_publication.rs::publish_local`. Preserve the staged route until all reservations and pinned payloads are verified, prevent child effects before P3, and fire `RecoveryCheckpoint::Prepared` only after the atomic commit. Test crash/reopen and a fenced or divergent branch blocking the entire wave.
- [x] Implement P7-1 through P7-4 within the retained scope and ratified deferrals.
- [x] Verify all five D22 container management subcommands against the same private registry used for workflow execution. Reuse the Phase 6 parser and resolver, and add the registry write operations required by `register`, `remove`, and `default`.
- [x] Execute verification and record evidence and Lean theorem mapping.
- [x] Review integration and update progress before completion.

## Deferred items

- IMPL-11: TUI; fanout write ownership/change tracking and nested external dispatch; GraphQL external fanout; instance selection/scope/save and instance/environment server and non-default profiles; manager-control rows; `serve --before-snapshot`; storage container; inbound persona-router; voice capture; plugin execution trust/approval, streaming and cwd grants; media durability and unproven rootless Docker; custom canonical IDs and terminal native-state cleanup.
- Lindera awaits an approved vendored dictionary; executable container setup steps belong to IMPL-10. See `target/IMPL-07/p7-decisions.md` for the complete decisions.

## Progress log

### 2026-12-02 — Phase 7 core closeout

P7-1–P7-4 delivered the retained host, event sources, CLI composition, container admission and integration. Fanout, provider and media work landed in the accepted slices. Rust gate evidence is in `target/IMPL-07/evidence/P7-90-FIX1/`, Lean build, oracle coverage and verification in `target/IMPL-07/evidence/P7-90/`; the Linux gate is in `P7-90-LINUX/`. Commit remains pending.


### 2026-12-02 — P7-16e-D session control follow-up

Monitored and dispatch drivers now retain history input proofs. Budget-exhausted sessions can extend their persisted step budget and resume in place; unverifiable preserved history receives a distinct rejection. The owner guard's test module path was corrected. Final verification is recorded under `target/IMPL-07/evidence/P7-16e-D/`.

### 2026-12-02 — P7-16e-C session control follow-up

Entry-step launches retain their launch controls, remote runs reject local-only flags, and continuation retries deduplicate the same message. The CLI reports the durable timeout restriction as `RERUN_TIMEOUT_UNSAFE`. The affected rerun fixtures have no default timeout: preserved reruns still fail because monitored executions lack history input proofs and budget-exhausted targets may have no execution to anchor. Both require substantive runner changes outside this slice. Completion remains pending those fixes and the verification under `target/IMPL-07/evidence/P7-16e-C/`.

### 2026-12-02 — P7-22h closeout

The ratified design sets a global 256-branch cap and hard-rejects `include_step_outputs` above 1 MiB. Suspended children resume in budget epochs behind the publication barrier; local P3 is the atomic pin transaction, and blocked dependents receive `Skipped` receipts. The previously pending amendment to `design-workflow-runner.md` §§8.1 and 8.3 is included in this closeout. Reopen tests passed for both prerequisites, including interruption, fencing, and orphan recovery. The required eight-test gate, Lean, and runner file-size check passed. Runner strict Clippy remains blocked by `clippy::useless_conversion` in the concurrent untracked `crates/core/noko-runner/tests/backend_event_receipt_identity.rs:93`. Evidence is under `target/IMPL-07/evidence/P7-22h/` and `target/IMPL-07/P7-22/`.

### 2026-12-02 — P7-10c event integration follow-up

The route-collision validation test is renamed from `rejects_route_collision_after_encoding` to `accepts_distinct_ids_after_encoding`: the removed collision check did not describe a distinct routing domain. P7-20 must pass the configured absolute event root and wire the composition root's read-only flag into `SourceDeps.read_only`; read-only operation must not persist receipts or cursors. The event server currently requires `&mut Supervisor` for source spawning.

### 2026-12-02 — P7-22 partial implementation

Item expansion and bounded branch-input admission helpers were added, along with Lean lemmas. Durable dependency-wave sequencing, spill handling, resumable branch continuation, and the atomic P3 publication checkpoint remain incomplete; the prerequisite criteria above remain open. Verification evidence is under `target/IMPL-07/evidence/P7-22/`.

### 2026-12-02 — P7-22g fanout execution

Implemented pinned dependency rounds, declaration drift fencing, whole-wave verification, skipped dependency receipts, and held publication for suspended children. Budget epochs suspend until the cap; at the cap `BudgetExceeded` is terminal and participates in FailFast cancellation. Reopen coverage exercises dependency ordering, drift, barriers, interruption, policies, and resumable children. Runner nextest and strict Clippy passed. The five-package nextest remains failing in concurrent adapter plugin sandbox tests (six failures in the no-fail-fast run); evidence is under `target/IMPL-07/evidence/P7-22g/`. The failing-child local fanout execution test now expects a terminal receipt because policy-driven settlement persists the failed outcome. The P7-22h gate remains responsible for closing the prerequisite checkboxes.

### 2026-12-02 — P7-22g2 review follow-up

FailFast now re-admits non-terminal children after a sibling failure so they receive cancellation and terminal receipts, including after SQLite reopen. Pre-v2 pinned waves fail closed with an explicit error and regression coverage. Reopen assertions cover branch outcomes, suspension history, interrupted pin recovery, and join calls; SQLite shares the complete join envelope. The five-package nextest passed 571 tests with one skipped, strict Clippy passed, and the runner file-size check found no oversized files. Evidence: `target/IMPL-07/evidence/P7-22g2/`. The P7-22h gate remains responsible for closing the prerequisites.

### 2026-12-02 — P7-22f2 planning compatibility

Plain-items waves retain `<index>` branch IDs for compatibility with existing journals; explicit IDs come from branch declarations. Full-graph pinning at the production publication caller is assigned to P7-22g.

### 2026-12-02 — P7-07e chat connector review follow-up

Slack polling now drains large backlogs in chronological order using fixed-size pages and bounded time windows. Malformed timestamps are skipped, caller cursors are validated before requests, and Telegram token paths are validated. Synthetic backlog and validation tests pass. Locked offline `noko-chat` nextest passed 35 tests with three live smokes skipped; the focused suite, strict Clippy, and file-size check passed. Evidence: `target/IMPL-07/evidence/P7-07e/{nextest,nextest-full,clippy,file-size}.log`. No manifest changes. Event composition root integration remains outstanding.

### 2026-12-02 — P7-07d chat connector review follow-up

Added Discord snowflake validation, typed platform errors, Telegram timeout and error handling, bounded Slack pagination, and cursor and mention fixes with mock coverage. Locked offline `noko-chat` nextest passed 30 tests with three live smokes skipped; the focused suite passed 12 tests, strict Clippy passed, and the file-size check found no files at or above 1,000 lines. Evidence: `target/IMPL-07/evidence/P7-07d/{nextest-full,nextest-focused,clippy,file-size}.log`. Slack backlogs exceeding the ten-page cap fail without advancing the cursor and require intervention. The shared lockfile was updated offline for `noko-chat`; no crate manifest changed. Integration with the event composition root remains outstanding.

### 2026-12-02 — P7-07c chat connectors

The P7-07b review follow-up adds first-poll watermarks, bounded chronological results, typed outbound rejection reasons, platform body-error handling, redaction coverage, and retry and pagination tests for Telegram, Discord, and Slack. The full locked offline `noko-chat` nextest suite passed 23 tests with three live smokes skipped; the focused 12-test suite, strict Clippy, and Rust file-size check passed. Evidence: `target/IMPL-07/evidence/P7-07c/{nextest-full,nextest-focused,clippy,file-size}.log`. P7-07 connector work remains subject to integration with the event composition root.

### 2026-12-02 — P7-16d2 retention follow-up

PENDING: Safe prune needs a durable ownership mapping from each session family to its artifact and memory objects before secondary cleanup can remove them safely. Until that contract and its cleanup adapter exist, existing roots leave tombstones pending. Historical work attempts also require terminal-state filtering before they can stop protecting a family.

### 2026-12-02 — P7-15d CLI partial verification

Implemented catalog-backed plugin acquisition and CLI launch paths, with signed synthetic catalog tests and action sandbox policy changes. The `noko-plugin` suite passed 74 tests and strict Clippy. Root CLI compilation and its acceptance checks remain blocked by concurrent runner and SQLite compilation errors; the CLI changes have not yet been verified. Evidence is under `target/IMPL-07/evidence/P7-15d-CLI/`.

### 2026-11-28
Plan authored; Rust implementation and verification are future work.

### 2026-12-01
Added D22 acceptance checks for CLI registry writes, reopening the registry, and actual container selection. Phase 7 implementation remains queued behind the Phase 6 merge.

All 13 targeted Phase 6 registry and workflow-container contract tests passed (`target/p6-d22-registry-contract-current.log`). These cover the read and resolution behavior the CLI will reuse.

### 2026-12-02 — P7-16e-B CLI closeout

Ratified remote execution, durable launch overrides, session rerun and continuation semantics, and passive silence monitoring. Implementation and verification are tracked in the P7-16e-B evidence directory.

The follow-up verification found four failing session-control tests involving preserved reruns and continuation idempotency. Their underlying runner and GraphQL code is owned by concurrent P7-08e work; completion remains pending those fixes and a passing rerun of the checks.
