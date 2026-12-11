> **2026-12-02 closeout:** Phase 7 is complete pending commit (core gate accepted); Phase 8 is skipped. Phase 9 O1/O2: oracle coverage 818/818 and `formal:verify` green. Extension-wave plan criteria remain separately tracked below where task-specific evidence is still needed.

# Noko implementation schedule

Status: planning closure pending. Design authority: [verification and cutover](../design-docs/specs/design-verification-cutover.md) §§2.2, 2.5, 2.7, 7–8; [desktop](../design-docs/specs/design-gpui-desktop.md) §7; [decisions](../design-docs/specs/decisions.md) D1–D25; [bot-drone orchestration](../design-docs/specs/design-bot-drone-orchestration.md); [Tailcat P2P mesh](../design-docs/specs/design-distributed-tailcat-p2p.md). This is an execution schedule, not authorization to implement before GATE-0.

## Global rules

D17 and D21 prohibit Rust production implementation until GATE-0 closes. Start each task from a clean tree, coordinate shared files, and preserve unrelated changes. No push is authorized (`gitPush: false`). Apply the Git Email Privacy Gate before commits, tags or pushes; no tool attribution or co-authorship trailers. Split touched Rust files before they reach 1,000 lines. Enforce the five-crate `unsafe_code` ceiling in the architecture and audit plans. D12 forbids gateway terminology on user-facing surfaces; D16 excludes standalone Apple tools as workflow plugins; D20 requires decoupled `noko-plugin.toml` manifests and pinned executables. Follow each plan's detailed signatures, invariants, pitfalls and test matrix.

For each implemented phase, run the applicable focused tests and the following common gates when their tasks exist, including macOS and Linux root and non-root parity. A future command is not evidence that it has already passed:

```sh
export CARGO_TERM_QUIET=true
export NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
cargo build --workspace --locked
cargo clippy --workspace --all-targets -- -D warnings
cargo nextest run --workspace --locked
mise run formal:verify
mise run audit
```

## GATE-0: planning closure before IMPL-00

- [ ] Integrate `plan/wave6-work-pkg-registry` (three Phase 5 plans and four Runtime modules), `plan/wave7-server-cli-bots-ask` (six Phase 6–7 plans and five Services modules), and `plan/wave8-gpui-schedule-cutover` (five Phase 8–10 plans, this schedule, and two Desktop/Audit modules) onto `main`. Verify all 46 plans and all 52 Lean leaf modules and their umbrella imports; sibling files below are awaiting merge, not local copies.
- [ ] Resolve W8-REC-01 / W3-AMEND-01 with one narrow owner-authorized reconciliation before Phase 0/3/9 `units.toml` activation: 24 units, 55 to 59 binaries, 54 to 58 formulas, in the historical inventory. Reconcile active CLI and service units using the Phase 8 exclusion.
- [x] W8-REC-06 resolved: all three `WebPublicIpGuard` theorems were reproved without `bv_decide`; the three-axiom allowlist is unchanged (evidence: `target/IMPL-07/evidence/P7-90/formal-verify.log`).
- [ ] Execute the exact fail-fast GATE-0 commands in [cutover §7](../design-docs/specs/design-verification-cutover.md): Check C builds with warnings as errors and scans for `sorry`, non-Routine `admit`, and prohibited attributes, treating scanner errors as failures; Check A and B run the complete `lake env lean --stdin` environment audit. The isolated `NokoSpec.AuditFixture` negative test must fail with the specified implemented-by diagnostic. The existing pure `Foundation.Routine.admit` is distinguished from the tactic. No Phase 9 tooling is needed for this gate.

## Phase lanes and plan inventory

All paths below are relative to `impl-plans/active/`. Main means the planning artifact is already on main; Wave 8 means it is authored on the current planning branch and awaits integration. Dependencies within a lane are governed by the individual plans; parallelize only independent tasks and disjoint writes. Each phase exits only after its plans' completion criteria, tests and relevant common gates pass.

| Lane / dependencies / exit | Plan files and origin | Owning Lean contracts (`NokoSpec.` prefix) |
|---|---|---|
| IMPL-00: GATE-0; workspace and foundation integration | Main: `p0-foundation-workspace.md`, `p0-foundation-fs-flock.md`, `p0-foundation-http-retry.md`, `p0-foundation-sqlite-process.md`, `p0-foundation-cron-cliargs.md`, `p0-release-supply-chain.md` | Common and Foundation |
| IMPL-01: IMPL-00; SDK and authentication contracts pass | Main: `p1-acp-protocol.md`, `p1-gatewaykit-graphql.md`, `p1-oauth-googleauth.md` | Protocol, Common.GoogleTokenSource, Common.WriteRetry |
| IMPL-02: IMPL-01; agent drivers and CLI pass; parallel with 03A, 03B, 04A | Main: `p2-aiagents-core-drivers.md`, `p2-aiagents-codex-antigravity.md`, `p2-aiagents-agent-cli-embed.md` | Agents, Common.WriteRetry |
| IMPL-03A: IMPL-01; Google and productivity plugin contracts pass; parallel with 02, 03B, 04A | Main: `p3-plugin-gmail.md`, `p3-plugin-ganalytics-gdocs-gcal.md`, `p3-plugin-gmarketing-gservice.md`, `p3-plugin-ocr-youtube.md`, `p3-plugin-notion-wrike.md` | Plugins.Google, Plugins.Productivity, Common.TomlSubset |
| IMPL-03B: IMPL-01; social, web, storage and platform contracts pass; parallel with 02, 03A, 04A | Main: `p3-plugin-x-instagram.md`, `p3-plugin-meta-tiktok.md`, `p3-plugin-resend-thread.md`, `p3-plugin-web-webhooky.md`, `p3-plugin-s3-anydoc.md`, `p3-apple-macos.md` | Plugins.SocialWebApple, Common.WriteRetry |
| IMPL-04A: IMPL-01; workflow, storage and loop contracts pass; parallel with 02, 03A, 03B | Main: `p4-workflow-model-validate.md`, `p4-memory-history.md`, `p4-session-store.md`, `p4-loop-convergence.md` | Core.WorkflowGraph, Core.WorkflowValidate, Core.SessionStore, Core.LoopPolicy, Core.LoopConvergence |
| IMPL-04B: IMPL-04A; runner, watchdog, nested and distributed lease internals pass | Main: `p4-runner-core.md`, `p4-node-stall-recovery.md`, `p4-runner-nested-fanout.md`, `p4-distributed-controller-worker.md`, `p4-specialist-surface-observe.md` | Core.RunnerCore, Core.NodeStallWatchdog, Core.NestedFanout, Core.DistributedLeaseFence, Core.SpecialistStore |
| IMPL-05: IMPL-04B; work, transaction, retention and registry integration passes | Awaiting `plan/wave6-work-pkg-registry`: `p5-work-runtime.md`, `p5-dirtxn-retention.md`, `p5-pkg-registry.md` | Runtime.WorkRuntime, Runtime.DirTxnAtomicity, Runtime.RetentionPolicy, Runtime.PkgRegistryResolve |
| IMPL-06. After IMPL-02, IMPL-04B and IMPL-05. Retained HTTP/GraphQL server, auth, admission, sandbox and plugin hosting. Remove draft legacy HTTP routes and GraphQL roots before merge. | `p6-server-http-graphql.md`, `p6-sandbox-publicweb.md`, `p6-plugin-host-catalog.md` | Services.ServerAuthSandbox, Services.PublicWebPolicy, Services.PluginSystem |
| IMPL-07. After IMPL-03A, IMPL-03B and IMPL-06. Core CLI, model catalog (B2), ScopePolicy (B5), store libraries TK1–TK4, store-side TK5 and TK6; P6C-D1, D2 excluding write_ownership/change_tracking (concurrency above 1 requires every branch target to be read-only, AMB-07), D3 and D4. | `p7-cli-noko-root.md`, `p7-bots-pairing.md`, `p7-tasks-knowledge-stores.md`, `p6-closeout-ledger.md` | Services.ServerAuthSandbox, Services.TaskKnowledgeModel |
| IMPL-07 extension waves (formerly IMPL-12). After core CLI waves and before IMPL-09. Native monja/kaiba extensions, Single-Bot (`D38`)/Drone orchestration BD1–BD9 and B1 (including D27 BD8 and D29 autonomous pull-queue, merge queue and discovery), Tailcat mesh M1–M7, D28 `noko tui` and ACP delegator, and store CLI (`noko board`, `noko knowledge`, `noko search`). Both core and extension waves must pass before IMPL-09. Lindera is deferred pending an approved vendored dictionary. | `p7-tasks-knowledge-stores.md`, `p7-bot-drone-orchestration.md`, `p7-tui-bot-orchestrator.md`, `p7-tailcat-mesh-delegation.md` | Protocol.TailcatBotMesh, Protocol.MeshDelegation, Services.BotDroneLifecycle, Services.AutonomousTaskPool, Services.TuiBotOrchestrator, Services.TaskKnowledgeModel |
| IMPL-08. Skipped. Desktop belongs to a separate project. | Historical GPUI plans only | No desktop acceptance gate |
| IMPL-09. After IMPL-00–07. Run applicable oracle, differential, staleness and interop gates for retained contracts. Incremental work may start after IMPL-00. | `p9-lean-oracle-differential-tests.md` | In-scope leaf modules and optional Aeneas kernels |
| IMPL-10. After IMPL-00–07 and applicable IMPL-09. Verify in-scope release and cutover. | `p10-cutover-verification.md` | Audit.TraceabilityCompleteness and applicable models |
| IMPL-11: CLI and plugin closeout and applicable IMPL-09 and IMPL-10 checks; closeout in progress, including outstanding carry-over and running-product parity | Main: p11-impl11.md and p11-riela-e2e-parity.md | Update affected Lean models and prove correspondence where a modeled contract changes |

The Noko roadmap skips the Phase 8 desktop application for a separate project. Apply Phases 9–11 to the CLI, services, workflows, and plugins that Noko ships. Desktop-only deliverables and tests are outside this execution path.

### D25 scope and merge gate

IMPL-06: completed for merge (2026-12-02). Workspace gate passed (P6C-12b); catalog adjudication recorded (P6C-11e); residual deferrals ratified in `active/p6-closeout-ledger.md`. P6C-09d, P6C-16e, P6C-17 and P6C-17b record repair evidence.

Phase 6 closeout deferrals (ratified 2026-12-02; decisions recorded in the ledger):

| ID | Scope | Owning phase |
|---|---|---|
| P6C-D1 | Production Apple Container admission | IMPL-07 |
| P6C-D2 | Fanout policies, concurrency, items, dependencies, output inclusion and external fanout; write ownership and change tracking require closeout verification | IMPL-07; carry-over tracked in IMPL-11 |
| P6C-D3 | Production chat connectors | IMPL-07 |
| P6C-D4 | Cursor ACP launcher grant and TypeSafe registration | IMPL-07 |
| P6C-D5 | Media residuals and parity closeout | IMPL-11 in progress |

Parity inventory follow-up: assign owners and restore the older missing scenario references in the plugin, surface, Web API and unit inventories. The closeout coverage run reported 590 missing references in `target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair8-parity-coverage.log`; this remains a separate open gate.

D36 (planned as D26) assigns MEDIA-0..8 to Phase 7: MEDIA-0 (docs) and MEDIA-1–3 in Wave 1, MEDIA-4–5 in Wave 2, MEDIA-6 after the composition root, MEDIA-7 Lima smoke, and MEDIA-8 after Apple Container admission. MEDIA-P6 covers the Phase 6 fail-closed host path. P7-23 delivered Apple Container admission; unsupported cases remain fail-closed. P7-3 owns authenticated owner composition; P7-15 owns the plugin exec handoff in `completed/p7-cli-noko-root.md`.

[D25](../design-docs/specs/decisions.md) governs execution in both the main checkout and the Phase 6 worktree. Where an older plan, dispatch file, design table or proof checklist disagrees, apply the [Bot/Drone design](../design-docs/specs/design-bot-drone-orchestration.md) and the scope below.

| Superseded surface | Phase disposition | Replacement |
|---|---|---|
| `noko-ask`, the public/hidden Ask CLI, Ask GraphQL, and flat multi-bot CRUD | No Phase 7 implementation. Remove legacy GraphQL exposure during Phase 6 closeout. | Main Bot, Topic-scoped Drones and direct `DroneOutputRef` delivery |
| HTTP polling `POST /distributed/v1/worker`, worker-only bearer wiring and `noko worker` | Retire the draft listener route in Phase 6. Supersede the public Phase 7 worker command. | Tailcat mesh with Yamux and typed JSON-RPC |
| `rp1.`, `POST /api/v1/pairing/redeem`, paired-remote GraphQL forwarding, `noko serve pairing` and `noko remote` | Remove Phase 6 routes and roots. Supersede Phase 7 tasks B3, B4 and B6. | Tailcat peer identity and Main-to-Sub delegation |

- [x] IMPL-06 D25 surface gate (`target/d25-cleanup/coordinator-server-graphql-rerun.log`, 341 passed). Remove draft runtime exposure and test that superseded HTTP routes and GraphQL roots cannot be reached. Recompute the active SDL/scope inventory. Retain local admission, lease fencing, task handover, authentication, sandbox, plugin host and provider catalog.
- [x] Reconciled main design, execution plans and Lean proofs from `83ab98e` into the Phase 6 worktree. Phase 6 was subsequently closed and merged.
- [ ] IMPL-07 merge gate. Check CLI/help/dispatch inventory and reject superseded command shapes. Finish direct `noko run` on the retained runner.
- Historical proof artifacts may remain buildable. Required differential, cutover and parity evidence covers shipped behavior and explicit D25 differences. No legacy Ask, pairing or polling-worker implementation or proof promotion is an exit criterion.
- Plan Main Bot/Topic/Drone, `noko send` and mesh delivery once the open design items in §§9–10 are resolved for the relevant slice. The [Tailcat design](../design-docs/specs/design-distributed-tailcat-p2p.md) supplies transport, fencing, bounded streams and durable delivery. For Noko, the orchestration design supplies the one-hop execution authority. Replacement work has its own acceptance criteria and is independent of the retained IMPL-06/07 exit gates.

## Formal inventory

The historical 52-leaf planning inventory is `Common/{AssocMap,ListLemmas,Rel,WriteRetry,GoogleTokenSource,TomlSubset}` (6), `Foundation/{Fsafe,Httpx,Retry,Flock,Cron,Routine,CliArgs}` (7), `Protocol/{AcpWire,AcpStateMachine,GatewayKitTier,GatewayKitGqlBudget}` (4), `Agents/{AgentDriverPolicy,CodexIsolatedResume}` (2), `Plugins/Google/{GmailTier,GoogleOAuthScope,DocsCalendarMutate,MarketingServicePolicy}` (4), `Plugins/Productivity/{NotionTier,WrikeTier,OcrYoutubePolicy}` (3), `Plugins/SocialWebApple/{SocialTierPolicy,WebPublicIpGuard,WebhookySecurity,S3AnydocPolicy,ApplePlatformGate}` (5), `Core/{WorkflowGraph,WorkflowValidate,SessionStore,LoopPolicy,LoopConvergence,RunnerCore,NodeStallWatchdog,NestedFanout,DistributedLeaseFence,SpecialistStore}` (10), `Runtime/{WorkRuntime,DirTxnAtomicity,RetentionPolicy,PkgRegistryResolve}` (4), `Services/{PluginSystem,ServerAuthSandbox,PublicWebPolicy,BotPairingAuth,AskRouterPolicy}` (5), `Desktop/GpuiStateMachine` and `Audit/TraceabilityCompleteness` (2). The 41 baseline leaves, nine sibling leaves and two Wave 8 leaves total 52; see cutover §2.7 for umbrella wiring. This inventory records provenance. Use the D25 scope above for acceptance.

## Dependency graph

```mermaid
flowchart TD
  G["GATE-0"] --> A["IMPL-00"] --> B["IMPL-01"]
  B --> C["IMPL-02"]
  B --> D["IMPL-03A"]
  B --> E["IMPL-03B"]
  B --> F["IMPL-04A"] --> H["IMPL-04B"] --> I["IMPL-05"]
  C --> J["IMPL-06"]
  H --> J
  I --> J
  J --> K["IMPL-07"]
  D --> K
  E --> K
  K --> KX["IMPL-07 extension waves"] --> M["IMPL-09"] --> N["IMPL-10"] --> O["IMPL-11"]
```

The principal critical path is GATE-0 → IMPL-00 → IMPL-01 → IMPL-04A → IMPL-04B → IMPL-05 → IMPL-06 → IMPL-07 → IMPL-09 → IMPL-10. Actual duration depends on lane completion; IMPL-02 and both IMPL-03 lanes must join before their indicated consumers.
