# Noko implementation schedule

Status: planning closure pending. Design authority: [verification and cutover](../design-docs/specs/design-verification-cutover.md) §§2.2, 2.5, 2.7, 7–8; [desktop](../design-docs/specs/design-gpui-desktop.md) §7; [decisions](../design-docs/specs/decisions.md) D1–D21. This is an execution schedule, not authorization to implement before GATE-0.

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
- [ ] Resolve W8-REC-01 / W3-AMEND-01 with one narrow owner-authorized reconciliation before Phase 0/3/9 `units.toml` activation: 24 units, 55 to 59 binaries, 54 to 58 formulas, and one cask.
- [ ] Resolve W8-REC-06 under owner scope: three existing `WebPublicIpGuard` `bv_decide` proofs violate the strict axiom audit. Follow the authorized disposition in the design; do not silently widen the `{propext, Classical.choice, Quot.sound}` policy.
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
| IMPL-04B: IMPL-04A; runner, watchdog, nested and distributed integration passes | Main: `p4-runner-core.md`, `p4-node-stall-recovery.md`, `p4-runner-nested-fanout.md`, `p4-distributed-controller-worker.md`, `p4-specialist-surface-observe.md` | Core.RunnerCore, Core.NodeStallWatchdog, Core.NestedFanout, Core.DistributedLeaseFence, Core.SpecialistStore |
| IMPL-05: IMPL-04B; work, transaction, retention and registry integration passes | Awaiting `plan/wave6-work-pkg-registry`: `p5-work-runtime.md`, `p5-dirtxn-retention.md`, `p5-pkg-registry.md` | Runtime.WorkRuntime, Runtime.DirTxnAtomicity, Runtime.RetentionPolicy, Runtime.PkgRegistryResolve |
| IMPL-06: IMPL-02, IMPL-04B, IMPL-05; server security and plugin host pass | Awaiting `plan/wave7-server-cli-bots-ask`: `p6-server-http-graphql.md`, `p6-sandbox-publicweb.md`, `p6-plugin-host-catalog.md` | Services.ServerAuthSandbox, Services.PublicWebPolicy, Services.PluginSystem |
| IMPL-07: IMPL-03A, IMPL-03B, IMPL-06; CLI, bots and Ask integration pass | Awaiting `plan/wave7-server-cli-bots-ask`: `p7-cli-noko-root.md`, `p7-bots-pairing.md`, `p7-ask-routing.md` | Services.BotPairingAuth, Services.AskRouterPolicy, Services.ServerAuthSandbox |
| IMPL-08: IMPL-06, IMPL-07; native desktop, host and packaging tests pass | Wave 8: `p8-gpui-shell-navigation.md`, `p8-gpui-workflow-watchdog-views.md`, `p8-gpui-plugins-agents-packaging.md` | Desktop.GpuiStateMachine, Core.NodeStallWatchdog |
| IMPL-09: IMPL-00–08; full oracle, differential, staleness and interop gates pass; incremental oracle work may start after IMPL-00 | Wave 8: `p9-lean-oracle-differential-tests.md` | All 52 leaf modules; optional Aeneas five-kernel boundary |
| IMPL-10: IMPL-00–09; audit, documentation, security, platform and live sign-off pass | Wave 8: `p10-cutover-verification.md` | Audit.TraceabilityCompleteness; all 52 modules for coverage |

## Formal inventory

The 52 leaf modules are `Common/{AssocMap,ListLemmas,Rel,WriteRetry,GoogleTokenSource,TomlSubset}` (6), `Foundation/{Fsafe,Httpx,Retry,Flock,Cron,Routine,CliArgs}` (7), `Protocol/{AcpWire,AcpStateMachine,GatewayKitTier,GatewayKitGqlBudget}` (4), `Agents/{AgentDriverPolicy,CodexIsolatedResume}` (2), `Plugins/Google/{GmailTier,GoogleOAuthScope,DocsCalendarMutate,MarketingServicePolicy}` (4), `Plugins/Productivity/{NotionTier,WrikeTier,OcrYoutubePolicy}` (3), `Plugins/SocialWebApple/{SocialTierPolicy,WebPublicIpGuard,WebhookySecurity,S3AnydocPolicy,ApplePlatformGate}` (5), `Core/{WorkflowGraph,WorkflowValidate,SessionStore,LoopPolicy,LoopConvergence,RunnerCore,NodeStallWatchdog,NestedFanout,DistributedLeaseFence,SpecialistStore}` (10), `Runtime/{WorkRuntime,DirTxnAtomicity,RetentionPolicy,PkgRegistryResolve}` (4), `Services/{PluginSystem,ServerAuthSandbox,PublicWebPolicy,BotPairingAuth,AskRouterPolicy}` (5), `Desktop/GpuiStateMachine` and `Audit/TraceabilityCompleteness` (2). The 41 baseline leaves, nine sibling leaves and two Wave 8 leaves total 52; see cutover §2.7 for umbrella wiring.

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
  J --> L["IMPL-08"]
  K --> L --> M["IMPL-09"] --> N["IMPL-10"]
```

The principal critical path is GATE-0 → IMPL-00 → IMPL-01 → IMPL-04A → IMPL-04B → IMPL-05 → IMPL-06 → IMPL-07 → IMPL-08 → IMPL-09 → IMPL-10. Actual duration depends on lane completion; IMPL-02 and both IMPL-03 lanes must join before their indicated consumers.
