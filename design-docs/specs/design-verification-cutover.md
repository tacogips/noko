# Verification, Traceability Audit, and Cutover Architecture

> **2026-12-02 resolution:** W8-REC-06 is resolved: all three WebPublicIpGuard theorems were reproved without `bv_decide`, preserving the strict three-axiom allowlist. Historical baseline descriptions below do not describe the current gate; `target/IMPL-07/evidence/P7-90/formal-verify.log` records the green verification.

This document defines the **100% zero-omission traceability audit** against both read-only reference repositories (`/Users/taco/gits/tacogips/riela` at commit `53f3a229` and `/Users/taco/gits/tacogips/vemna`), the **Consolidated Upstream Defect Remediation Ledger (`D21`)**, the **Lean 4 <-> Rust JSONL Oracle & `proptest` Differential Verification Architecture** (including the optional **Aeneas** pure-kernel verification boundary), the **Master Execution Schedule (`impl-plans/SCHEDULE.md`) Contract**, and the **Cutover & Release Sign-Off Gate** (`D17`, `D19`, `D20`, `D21`).

> **Phase Scope (`D17`, `D21`)**: Wave 8 is the **final planning and Lean 4 specification wave**. No production Rust code in `src/` or `crates/`, and no edits to `Cargo.toml`, `mise.toml`, `architecture.md`, `command.md`, `decisions.md`, `AGENTS.md`, or `CLAUDE.md`, occur in this wave.

---

## 1. Global D17 & D21 Production Start Gate

Per binding owner decisions `D17` and `D21` ([decisions.md](decisions.md)), **no Rust production implementation (Phase 0 through Phase 10) begins until**:

1. All 8 planning & specification waves (`Wave 1` through `Wave 8`) are authored, adversarially reviewed (`gemini-4-neon` + `gpt-6.2-sol`), and merged onto `main` — including sibling branches `plan/wave6-work-pkg-registry` (Phase 5 + `NokoSpec.Runtime.*`) and `plan/wave7-server-cli-bots-ask` (Phases 6-7 + `NokoSpec.Services.*`) alongside this final `Wave 8` branch (`plan/wave8-gpui-schedule-cutover`).
2. Every Lean 4 module under `formal/NokoSpec/` satisfies **three distinct formal integrity gates**, executable **immediately at `GATE-0` (before Phase 0)** using the Lean 4.36.0 toolchain (`lake build` + inline runnable `lake env lean --stdin` meta-audit + source scans in Section 7 `GATE-0`, and promoted in Phase 9 to `formal/Audit.lean` covering both `NokoSpec.*` and `Oracle.*`; detailed in Section 4.1 item 3):
   - **Check A — Strict Logical Axiom Audit (`Lean.collectAxioms`)**: Preserves the protected three-axiom allowlist from [design-lean-verification.md](design-lean-verification.md) §1 (`{propext, Classical.choice, Quot.sound}` ONLY), with zero `sorryAx`, zero custom `axiom` declarations, and zero unapproved native certificate axioms (see `W8-REC-06` in Section 8 for the historical Wave 4 `WebPublicIpGuard` proofs, now reproved without `bv_decide` and passing strict Check A).
   - **Check B — Executable-Replacement & Prohibited Declaration Audit (`Lean.Compiler.getImplementedBy?`, `Lean.isExtern`, `Lean.ConstantInfo.isUnsafe`)**: Zero user `@[implemented_by ...]`, `@[extern ...]`, `unsafe`, or custom `axiom` declarations across `NokoSpec.*` (and `Oracle.*` from Phase 9), verified by BOTH the runnable Lean environment meta-check (filtering only compiler-generated inductive tag helpers `.ctorIdx`/`.ctorIdx._impl`) AND a source scan — because `#print axioms` / `Lean.collectAxioms` checks logical proof dependencies only and does NOT detect `@[implemented_by]` overrides.
   - **Check C — Proof-Placeholder Tactic Check**: `cd formal && lake build` (`-DwarningAsError=true`) passes with zero `sorry` or `admit` tactics (Lean 4 elaborates tactic `admit` to `sorryAx` and rejects it under `-DwarningAsError=true`), `! grep -rnE '\bsorry\b' NokoSpec NokoSpec.lean` passes across the entire tree, and no new functions named `admit` are introduced (explicitly distinguishing preexisting Wave 1 pure function `formal/NokoSpec/Foundation/Routine.lean:65` `def admit`, which is not a tactic and is verified `sorryAx`-free by `-DwarningAsError=true` and Check A).
3. The 100% zero-omission traceability tables in Section 2 account for every subsystem, CLI command, workflow feature, official plugin/binary, and desktop view from both `riela` and `vemna`, with every excluded item carrying an explicit owner-approved exclusion reason.
4. Every identified upstream defect in `riela` or `vemna` is remediated in `noko`'s design/Lean specs and logged in the Consolidated Upstream Defect Remediation Ledger (Section 3) rather than ported.

---

## 2. 100% Zero-Omission Traceability Audit (`riela` & `vemna` -> `noko`)

### 2.1 `riela` Repository Targets & Assets (`Package.swift` at `53f3a229`)

Every single target in `/Users/taco/gits/tacogips/riela/Package.swift` (25 `Sources/*` targets + `Packages/RielaMemory` + `web/` + `web/src-tauri/` + non-source assets) is explicitly accounted for:

| `riela` Source Target / Tree | Disposition | `noko` Target Crate(s) | Owning Design Spec | Owning Impl Plan(s) | Lean 4 Spec Module(s) |
|---|---|---|---|---|---|
| `Sources/RielaVersion` | `Ported-RustNative` | `noko-buildinfo` | `architecture.md` | `p0-foundation-workspace.md` | N/A (constants) |
| `Sources/RielaSQLite` | `Ported-RustNative` | `noko-sqlitex` (bundled `rusqlite`) | `architecture.md`, `dependencies.md` | `p0-foundation-sqlite-process.md` | `Common.Rel` |
| `Sources/CRielaSQLite3` | `Excluded-CShim` | Replaced by bundled `rusqlite` (`D15`/`D19`) | `architecture.md` §1.3 | `p0-foundation-sqlite-process.md` | N/A |
| `Sources/RielaJavaScript` | `Ported-RustNative` | `noko-jsengine` (`boa_engine`) | `architecture.md` §3.1 | `p0-foundation-cron-cliargs.md` | N/A (runtime engine) |
| `Sources/CRielaPrivateWorker` | `Excluded-CShim` | Replaced by safe Rust `noko-fsafe`/`noko-procrun`/`noko-sandbox` | `architecture.md` §1.3 | `p0-foundation-fs-flock.md`, `p6-sandbox-publicweb.md` (Wave 7) | `Foundation.Fsafe`, `Services.ServerAuthSandbox` (Wave 7) |
| `Sources/CRielaXML2` | `Excluded-CShim` | Replaced by pure-Rust `quick-xml`/`feed-rs` (`D19`) | `architecture.md` §1.3 | `p6-sandbox-publicweb.md` (Wave 7) | `Services.PublicWebPolicy` (Wave 7) |
| `Sources/CRielaPublicWeb` | `Excluded-CShim` | Replaced by pure-Rust `noko-publicweb` + `noko-httpx` | `architecture.md` §1.3, `design-plugins-social-web-apple.md` §4.1 | `p6-sandbox-publicweb.md` (Wave 7), `p3-plugin-web-webhooky.md` | `Services.PublicWebPolicy` (Wave 7), `Plugins.SocialWebApple.WebPublicIpGuard` |
| `Sources/RielaObservability` | `Ported-RustNative` | `noko-telemetry`, `noko-observe` | `architecture.md`, `design-workflow-runner.md` §10.2 | `p4-specialist-surface-observe.md`, `p6-server-http-graphql.md` (Wave 7) | N/A (OTLP exporter + read projections) |
| `Packages/RielaMemory` | `Ported-RustNative` | `noko-memory`, `noko-history` | `design-workflow-runner.md` §4 | `p4-memory-history.md` | `Common.Rel`, `Core.SessionStore` |
| `Sources/RielaCore` | `Ported-RustNative` | `noko-workflow`, `noko-session`, `noko-store-sqlite`, `noko-runner` (+ D18 Watchdog), `noko-loop`, `noko-distributed`, `noko-specialist`, `noko-surface`, `noko-observe`, `noko-retention`, `noko-bot`, `noko-modelcatalog`, `noko-ask` | `design-workflow-runner.md`, `design-node-stall-recovery.md`, `design-work-pkg-registry.md` (Wave 6), `design-server-cli-bots-ask.md` (Wave 7) | `p4-*.md` (9 plans), `p5-dirtxn-retention.md` (Wave 6), `p7-bots-pairing.md` (Wave 7), `p7-ask-routing.md` (Wave 7) | `Core.*` (10 modules), `Runtime.RetentionPolicy` (Wave 6), `Services.{BotPairingAuth,AskRouterPolicy}` (Wave 7) |
| `Sources/RielaWork` | `Ported-RustNative` | `noko-work` | `design-work-pkg-registry.md` (Wave 6) | `p5-work-runtime.md` (Wave 6) | `Runtime.WorkRuntime` (Wave 6) |
| `Sources/RielaWorkflowRegistry` | `Ported-RustNative` | `noko-registry`, `noko-pkgmanager` | `design-work-pkg-registry.md` (Wave 6) | `p5-dirtxn-retention.md` (Wave 6), `p5-pkg-registry.md` (Wave 6) | `Runtime.{DirTxnAtomicity,PkgRegistryResolve}` (Wave 6) |
| `Sources/RielaAddons` & `Sources/RielaAddonSupport` | `Replaced-D20Plugin` | `noko-plugin` (`herdr`-style `noko-plugin.toml` + 66 built-ins) & 20 official `crates/plugins/*` (`D20`) | `architecture.md` §3.4/§3.6, `design-plugins-*.md`, `design-server-cli-bots-ask.md` (Wave 7) | `p3-plugin-*.md` (10 plans), `p6-plugin-host-catalog.md` (Wave 7) | `Services.PluginSystem` (Wave 7), `Plugins.*` (12 modules) |
| `Sources/RielaAddonWorkerExecutable` | `Excluded-Legacy` | Replaced by `noko-plugin.toml` bounded subprocess execution (`D14`, `D20`) | `architecture.md` §1.3, `command.md` §1.2 | `p6-plugin-host-catalog.md` (Wave 7) | `Services.PluginSystem` (Wave 7) |
| `Sources/RielaAdapters` | `Ported-RustNative` | `noko-adapter`, `noko-sandbox`, `noko-ai-agents` | `design-aiagents-acp.md`, `design-server-cli-bots-ask.md` (Wave 7) | `p2-aiagents-*.md`, `p6-plugin-host-catalog.md` (Wave 7), `p6-sandbox-publicweb.md` (Wave 7) | `Protocol.*`, `Agents.*`, `Services.ServerAuthSandbox` (Wave 7) |
| `Sources/RielaEvents` | `Ported-RustNative` | `noko-events`, `noko-routine`, `noko-cron` | `architecture.md`, `design-server-cli-bots-ask.md` (Wave 7) | `p0-foundation-cron-cliargs.md`, `p7-cli-noko-root.md` (Wave 7) | `Foundation.{Cron,Routine}` |
| `Sources/RielaGraphQL` | `Ported-RustNative` | `noko-graphql` (`async-graphql`, 17 dead stubs excluded per `D15`) | `architecture.md`, `design-server-cli-bots-ask.md` (Wave 7) | `p6-server-http-graphql.md` (Wave 7) | `Services.ServerAuthSandbox` (Wave 7) |
| `Sources/RielaServer` | `Ported-RustNative` | `noko-server` (`axum` + `webauthn-rs`), `noko-pairing` | `architecture.md`, `design-server-cli-bots-ask.md` (Wave 7) | `p6-server-http-graphql.md` (Wave 7), `p7-bots-pairing.md` (Wave 7) | `Services.{ServerAuthSandbox,BotPairingAuth}` (Wave 7) |
| `Sources/RielaViewer` | `Ported-RustNative` | `noko-observe`, `noko-desktop` (run trace & DAG projections) | `design-workflow-runner.md` §10.2, `design-gpui-desktop.md` §4.3 | `p4-specialist-surface-observe.md`, `p8-gpui-workflow-watchdog-views.md` | `Desktop.GpuiStateMachine` |
| `Sources/RielaHook` | `Ported-RustNative` | `noko-hook` (unified vendor set + stdin fix `U-P7-10`) | `design-server-cli-bots-ask.md` (Wave 7) | `p6-server-http-graphql.md` (Wave 7), `p7-cli-noko-root.md` (Wave 7) | N/A (stdin recorder) |
| `Sources/RielaAppSupport` | `Ported-RustNative` | `noko-app-core` (excluding Kaiba `S10` and deleted editor generations) | `architecture.md` §3.7, `design-gpui-desktop.md` §2-§3 | `p7-cli-noko-root.md` (Wave 7), `p8-gpui-shell-navigation.md` | `Desktop.GpuiStateMachine`, `Services.PluginSystem` (Wave 7) |
| `Sources/RielaApp` | `Replaced-GPUI` | `noko-desktop` + `bins/noko-app` (native GPUI; dead AppKit `A9`, `A7`, Kaiba `A10` excluded) | `design-gpui-desktop.md` | `p8-gpui-*.md` (3 plans) | `Desktop.GpuiStateMachine` |
| `Sources/RielaCLI` & `RielaCLIExecutable` | `Ported-RustNative` | `bins/noko` (35 subcommands) + Layer 5 services | `command.md`, `design-server-cli-bots-ask.md` (Wave 7) | `p7-cli-noko-root.md`, `p7-bots-pairing.md`, `p7-ask-routing.md` (Wave 7) | `Foundation.CliArgs`, `Services.*` (Wave 7) |
| `Sources/RielaKaibaSupport` & `RielaKaibaAddons` | `Excluded-Kaiba` | Excluded per owner ruling `D1`-`D13` (generic env/cwd retained) | `architecture.md` §1.3, `command.md` §1.2 | `p10-cutover-verification.md` (absence gate) | `Audit.TraceabilityCompleteness` |
| `web/src-tauri/` | `Replaced-GPUI` | Native `noko-desktop` (`D17`, `D19`); `fit_window`, remote proxy, and passkey browser launch carried cleanly into Rust | `design-gpui-desktop.md` §3.3, §4.8 | `p8-gpui-shell-navigation.md`, `p8-gpui-plugins-agents-packaging.md` | `Desktop.GpuiStateMachine` |
| `web/` (SolidJS SPA) | `Replaced-GPUI` | All interactive views ported natively to GPUI (`noko-desktop`); optional browser access preserved via `noko serve` / `noko-server` | `design-gpui-desktop.md` §4 | `p8-gpui-*.md` (3 plans), `p6-server-http-graphql.md` (Wave 7) | `Desktop.GpuiStateMachine` |
| `containers/`, `examples/`, `packaging/`, `scripts/` | `Ported-RustNative` | `containers/`, `examples/` (minus kaiba/monja), `packaging/{homebrew,desktop}/`, `scripts/`, `noko-release-units` | `architecture.md` §6, `design-gpui-desktop.md` §5, §5 below | `p0-release-supply-chain.md`, `p8-gpui-plugins-agents-packaging.md`, `p10-cutover-verification.md` | `Audit.TraceabilityCompleteness` |

### 2.2 `vemna` Concrete Plan File & Capability Traceability (Reconciled Against `vemna/impl-plans/{active,completed}`)

Every concrete plan file in `/Users/taco/gits/tacogips/vemna/impl-plans/active/` and `/Users/taco/gits/tacogips/vemna/impl-plans/completed/`, its Go packages (`internal/*`, `cmd/*`), and its upstream inventory slice (`vemna/design-docs/references/riela-source/*.md`) maps explicitly across `noko`'s 8 planning waves:

#### 2.2.1 Waves 1–7 Concrete `vemna` Plan File Reconciliation

| `vemna` Exact Plan Files (`impl-plans/completed/` & `impl-plans/active/`) | `noko` Wave & Status | `noko` Impl Plan(s) & Disposition | `noko` Lean 4 Namespace |
|---|---|---|---|
| **Completed**: `p0-foundation-{extensions,fs,golden,json,process,scaffold,seams,sqlite}.md`. **Active**: `p0-release-tooling.md`, `px-supply-chain.md`, `w0-{env-archtest,env-sites,provenance-references,release-units,sqlitex-genprobe,swiftstring-debugquote}.md`. (`run00-*` Swift capture/relocation scaffolding -> `Excluded` per zero-Swift `D17`/`D19`). Ref: `riela-source/{runtime-libs,infra}.md` | Wave 1 (Merged on `main`) | `Ported-RustNative`: `p0-foundation-{workspace,fs-flock,http-retry,sqlite-process,cron-cliargs}.md`, `p0-release-supply-chain.md` (6 plans) | `NokoSpec.Common.*` (6), `NokoSpec.Foundation.*` (7) |
| **Completed**: `p1-acp-{server-client,types-v1,types-v2,wire}.md`, `p1-gatewaykit-{builders,catalog,graphql}.md`, `p1-googleauth-{bootstrap,storage}.md`, `p1-oauth.md`, `p2-aiagents-{agent,core,drivers-cli,utilities}.md`. **Active**: `p2-aiagents-{amendments,antigravity,cli-embed,codex,drivers-http}.md`, `w0-aiagents-{cli-env,closure}.md`. Ref: `riela-source/{agent-gateway,runtime-libs}.md` | Wave 2 (Merged on `main`) | `Ported-RustNative`: `p1-acp-protocol.md`, `p1-gatewaykit-graphql.md`, `p1-oauth-googleauth.md`, `p2-aiagents-{core-drivers,codex-antigravity,agent-cli-embed}.md` (6 plans) | `NokoSpec.Protocol.*` (4), `NokoSpec.Agents.*` (2) |
| **Completed**: `p3-google-service-{apis,auth,cli,core}.md`, `p3-notion.md`, `p3-wrike-{auth,core,graphql,tiers-cli}.md`, `p3-youtube.md`. **Active**: `p3-gmail-{amendments,auth,core-config,graphql-cli,provider,service-files,tokenfile,transport}.md`, `p3-google-analytics-{admin-binaries,amendments,auth-cli,core,engine,graphql-sdk,read,write}.md`, `p3-google-calendar-{cli,core,service}.md`, `p3-google-document-ocr{,-amendments}.md`, `p3-google-documents-{amendments,cli-sdk,core}.md`, `p3-google-marketing-{amendments,cli,core,requests}.md` (+ `run09-*`, `run10-*`, `run11-*`, `run12-ocr-*` slices). Ref: `riela-source/gateways-{a,b,c}.md` | Wave 3 (Merged on `main`) | `Ported-RustNative` (`D20` dual-mode plugins + standalone CLIs): `p3-plugin-{gmail,ganalytics-gdocs-gcal,gmarketing-gservice,ocr-youtube,notion-wrike}.md` (5 plans) | `NokoSpec.Plugins.{Google,Productivity}.*` (7) |
| **Completed**: `p3-s3-core.md`, `p3-x-{cli,core,operations}.md`. **Active**: `p3-anydoc.md`, `p3-apple-{amendments,cli,core,graphql,native-calendar,notes-mail,notifications-clock,phone}.md`, `p3-instagram{,-amendments}.md`, `p3-meta-marketing-{amendments,graph-reader,journal-broker,writer}.md`, `p3-resend-{amendments,cli,core,models}.md`, `p3-s3-{backends,server}.md`, `p3-thread{,-amendments}.md`, `p3-tiktok-business{,-amendments}.md`, `p3-web{,-amendments}.md`, `p3-webhooky.md` (+ `run12-{resend,thread,web,webhooky}-*`, `run13-*`, `w0-s3-closure.md`). Ref: `riela-source/gateways-{a,b,c}.md`, `services.md` | Wave 4 (Merged on `main`) | `Ported-RustNative` (`D20` dual-mode plugins + `D16` standalone macOS `noko-apple`): `p3-plugin-{x-instagram,meta-tiktok,resend-thread,web-webhooky,s3-anydoc}.md`, `p3-apple-macos.md` (6 plans) | `NokoSpec.Plugins.SocialWebApple.*` (5) |
| **Completed**: `p4-core-{contracts,definition-history,loop,model-contracts,model-evaluation,model-workflow,publication,schedule-retention,session,validate-raw,validate-semantic}.md`, `p4-memory-{evolution,history,kvcache,store}.md`, `run04-{distributed-controller-and-archtest,observe,specialist-store}.md`. **Active**: `p4-core-{distributed,node-stall-recovery,runner-conformance,runner-core,runner-nested,sessionstore-core,sessionstore-rows,specialist-store,surface-observe}.md` (+ `run04-*`, `run05-*`, `run06a-*`, `w0-{distributed-*,memory-refusal,routine-refusal,sessionstore-closure}.md`). Ref: `riela-source/{core-a,core-b}.md`, `design-node-stall-recovery.md` | Wave 5 (Merged on `main`) | `Ported-RustNative`: `p4-{workflow-model-validate,memory-history,session-store,loop-convergence,runner-core,node-stall-recovery,runner-nested-fanout,distributed-controller-worker,specialist-surface-observe}.md` (9 plans) | `NokoSpec.Core.*` (10) |
| **Completed**: `p5-pkgmanager-sources.md`. **Active**: `p5-pkgmanager-runner.md`, `p5-registry-{definition,fs,history,mutable,service}.md`, `p5-work-{handover,logic,model,store}.md`, `p7-cli4-{dirtxn-engine,dirtxn-journal,task-handover,terminal-retention}.md`, `px-registry-packages.md`, `w0-handover-finalize.md`. Ref: `riela-source/{core-b,cli-4}.md` | Wave 6 (`plan/wave6-work-pkg-registry`, awaiting merge) | `Ported-RustNative`: `p5-work-runtime.md`, `p5-dirtxn-retention.md`, `p5-pkg-registry.md` (3 plans) | `NokoSpec.Runtime.*` (4) |
| **Completed**: `p6-addon-package.md`, `p6-telemetry-hook.md`. **Active**: `p6-adapter-{agent,core}.md`, `p6-addon-catalog.md`, `p6-events-contracts.md`, `p6-graphql-{ask,bots-domain,domains,engine,registry,schema}.md`, `p6-sandbox-publicweb.md`, `p6-server-{distributed,http,passkey}.md`, `p6-services-{delta-amendments,integration}.md`, `p6-serving-viewer.md`; `p7-cli1-{container,data-addons,entry-surface,events-serve,events-sources,instance,loop,media,native-bridge,ops-commands,review,session-store}.md` (`p7-cli1-addon-worker.md` & `p7-cli1-gateway.md` `Excluded` per `D12`/`D14`/`D20`); `p7-cli2-{addon-collect,addon-core-data,addon-gateways,addon-git-ops,addon-git-store,addon-memory-persona,addon-state,addon-workflowops,nativebridge-privateworkflow,options-commands}.md` (`p7-cli2-addon-apple.md` `Excluded` per `D16`); `p7-cli3-{addon-resolver,addons,delta,integration,kernel,publicweb,retention-storage,sandbox,scoped,serve,session,specialist,task}.md`; `p7-cli4-{definition-versions,entry-coverage,resolve,run,validate-catalog,voice-tts,web-collect,web-editor,x-youtube-collect}.md`; `p7b-ask-{actions,adapter,cli,engine,mcp,model,store,tools}.md`; `p7b-bots-{activity,board-jobs,cli,core-store,integration,memory,runtime-jobs,service}.md`; `p7b-catalog-core-cli.md`; `p7b-pairing-remote-{client,server}.md`; `w0-bots-closure.md`. Ref: `riela-source/{services,cli-1..4,delta-53f3a229}.md` | Wave 7 (`plan/wave7-server-cli-bots-ask`, awaiting merge) | `Ported-RustNative` / `Replaced-D20Plugin`: `p6-server-http-graphql.md`, `p6-sandbox-publicweb.md`, `p6-plugin-host-catalog.md`, `p7-cli-noko-root.md`, `p7-bots-pairing.md`, `p7-ask-routing.md` (6 plans) | `NokoSpec.Services.*` (5) |

#### 2.2.2 Wave 8 Item-by-Item `vemna` Plan & Capability Disposition (`p8-*`, `p9-*`, `p10-*`, `px-*`)

Every concrete Phase 8–10 and `px-*` plan file in `/Users/taco/gits/tacogips/vemna/impl-plans/active/` is mapped individually below, explicitly separating retained HTTP/host capabilities from replaced Wails/WebView transport:

| Exact `vemna` Plan File | Upstream Capabilities Covered | Disposition | `noko` Owning Crate(s) & Plan(s) |
|---|---|---|---|
| `p8-app-control.md` | Single-instance owner lock + authenticated operator Unix control socket (`control.sock`) | `Ported-RustNative` | `noko-app-core` (`p7-cli-noko-root.md`, `p8-gpui-shell-navigation.md`) |
| `p8-app-daemon.md` | Supervised daemon workflow instance runtime, autostart, stop/restart, status tracking | `Ported-RustNative` | `noko-app-core` (`p8-gpui-shell-navigation.md`, `p8-gpui-workflow-watchdog-views.md`) |
| `p8-app-discovery.md` | Workspace & profile workflow discovery and instance indexing | `Ported-RustNative` | `noko-app-core` (`p8-gpui-shell-navigation.md`) |
| `p8-app-profile-settings.md` | Profile store (`ProfileName`), `active-profile.json`, appearance/web-server/worker settings, local API key store | `Ported-RustNative` | `noko-app-core` (`p8-gpui-shell-navigation.md`, `p8-gpui-plugins-agents-packaging.md`) |
| `p8-app-instance-importer.md` | Instance reload/cancel coordinators (`ReloadRequest`/`CancelRequest`), managed workflow/package importers, GitHub source materializer, 4 preinstalled default-profile bootstrap packages | `Ported-RustNative` | `noko-app-core` (`p7-cli-noko-root.md` for CLI reload/cancel; `p8-gpui-shell-navigation.md` & `p8-gpui-workflow-watchdog-views.md` for app importer & default-profile bootstrap) |
| `p8-app-host-core.md` | UI-free `Host` state machine, 2-phase owner-lock startup, optimistic revision/profile conflict guard (`409`), ordered shutdown, Kaiba `A10` gate removed | `Ported-RustNative` | `noko-app-core` (`p8-gpui-shell-navigation.md`; `Desktop.GpuiStateMachine`) |
| `p8-app-webapi.md` | Typed `/api/v1` route table, payload DTOs, synchronous `AssistantConfiguration` projection | `Ported-RustNative` | `noko-app-core` + `noko-server` (`p6-server-http-graphql.md`, `p8-gpui-shell-navigation.md`) |
| `p8-app-host-web.md` (**Retained HTTP/GraphQL Slice**: `hostweb:loopback-listener`, `hostweb:browser-csrf-profile-auth`, `hostweb:machine-apikey-graphql`, `hostweb:config-graphql-chain`, `hostweb:api-v1-routes`) | Optional loopback HTTP listener (`127.0.0.1:19091`, `ServerController`), browser `Host`/`Origin`/`X-Noko-CSRF`/`X-Noko-Profile`/`409` checks, machine-client API-key GraphQL (skipping `X-Noko-Profile`, enforcing scopes + `touch` + 25s long-held `botActivity`/`askActivity`), configuration GraphQL executor chain (incl. Bots, Ask, `botExists`, synchronous `AssistantConfiguration`), disjoint `/api/v1` app-host routes (excluding `/api/v1/pairing/redeem` and loopback local API-key routes) | `Ported-RustNative` | `noko-app-core::host_web` + `noko-server` (`p6-server-http-graphql.md`, `p8-gpui-shell-navigation.md`, `p8-gpui-plugins-agents-packaging.md`; `design-gpui-desktop.md` §2.3 & §4.8) |
| `p8-app-host-web.md` (**Replaced WebView Slice**: `hostweb:webview-asset-handler`) | In-process Wails `DesktopHandler()` WebView asset-server transport (and deleted `RielaAppWebWorkflowChat.swift` generation routes) | `Replaced-GPUI` | Direct in-process GPUI `HostCommand`/`HostEvent` over `RuntimeBridge` (`design-gpui-desktop.md` §2.3) |
| `p8-app-coverage.md` | App host route/payload/controller coverage tests | `Ported-RustNative` | `p8-gpui-shell-navigation.md`, `p9-lean-oracle-differential-tests.md` |
| `p8-desktop-shell.md`, `p8-desktop-native.md`, `p8-web-carryover.md` | Wails v3 shell, macOS/Linux native tray/fit/login item, SolidJS SPA views | `Replaced-GPUI` | `crates/desktop/noko-desktop` + `bins/noko-app` (`p8-gpui-{shell-navigation,workflow-watchdog-views,plugins-agents-packaging}.md`; `Desktop.GpuiStateMachine`) |
| `p8-desktop-packaging.md` | `Noko.app` bundle, `Info.plist` + 8 TCC descriptions, signing/notarization, DMG, `noko-app` Homebrew cask (`D14`), Linux desktop tarball | `Ported-RustNative` | `packaging/desktop/*`, `scripts/build-app-bundle.sh` (`p8-gpui-plugins-agents-packaging.md`) |
| `p9-conformance-examples.md`, `p9-conformance-test-parity.md`, `p9-containers-docs.md` | In-scope `examples/` validation & mock runs, CLI/SDL/route surface parity, `containers/` image build & exit-125 guard, carried `docs/` | `Ported-RustNative` | `p9-lean-oracle-differential-tests.md`, `p10-cutover-verification.md` |
| `p9-conformance-riela-interop.md` | 6 on-disk interop scenarios (`a`–`f`: readable `riela` stores, packages, configs, and cross-process lock exclusion verified via committed golden fixtures without invoking Swift in tests) | `Ported-RustNative` | `p9-lean-oracle-differential-tests.md`, `p10-cutover-verification.md` (`D15`/`D21` Rust-native compatibility fixtures; zero Swift execution in `cargo nextest`) |
| `px-docs.md` | Per-command user documentation (`docs/commands/<name>.md`, `docs/ai-agents.md`, `docs/README.md`), contributor docs, `D12`-clean doc surface & live-CLI-parse gate | `Ported-RustNative` | `p10-cutover-verification.md` (`noko-release-units` + doc CLI-parse gate) |
| `px-lean-rollout.md` | Lean 4 specification rollout, JSONL oracle, `proptest` + `storediff`, staleness & formal integrity gates | `Ported-RustNative` | `p9-lean-oracle-differential-tests.md` |
| `p10-completeness-audit.md`, `px-cutover.md`, `px-security-review.md`, `px-review-passes.md`, `px-live-verification.md`, `px-e2e.md`, `px-performance.md` | Automated completeness audit (`noko-audit`), cutover checklist, whole-repo security review, review passes, gated `V1`–`V10` live verification, E2E & performance verification | `Ported-RustNative` | `p10-cutover-verification.md` (`Audit.TraceabilityCompleteness`) |
| `px-owner-decisions.md` | Owner architecture decisions ledger | `Replaced-RustNative` | Superseded by `design-docs/specs/decisions.md` (`D1`–`D21`) |
| `px-swift-relocation.md` | Swift repository relocation & Go-over-Swift capture workspace transition | `Excluded` | `Excluded` (`D17`/`D19` zero-Swift Rust workspace; reference `riela` remains external read-only repo) |

> **Inventory Total across All 8 Waves (post-merge to `main`)**: **46 Rust implementation plans**, **52 substantive Lean 4 leaf modules** (`41` on `main` + `2` in Wave 8 = `43` on this branch; `+ 4` from Wave 6 + `5` from Wave 7 = `52` total) wired via 12 umbrella hub files into `formal/NokoSpec.lean`.

### 2.3 Item-Level CLI Command Surface Audit (All 35 Top-Level `noko` Subcommands & Every Leaf Command)

Every leaf subcommand declared in [command.md](command.md) §1.1, §1.2, and §4.1–§4.17 is audited at leaf granularity (each leaf receives a distinct `cli:<cmd>` ID in `testdata/audit/traceability.toml`, derived independently from `command.md` + `riela` `CLISurfaceEnumeration` + `noko-surface`):

| Top-Level Command | Item-Level Leaf Commands Audited (`command.md` §4.1–§4.17) | Disposition | Owning Plan(s) |
|---|---|---|---|
| `workflow` (31 leaves + alias) | `workflow validate`, `workflow inspect` (alias `usage`), `workflow list`, `workflow status`, `workflow register`, `workflow update`, `workflow delete`, `workflow activate`, `workflow deactivate`, `workflow consolidate`, `workflow manifest validate`, `workflow checkout`, `workflow create`, `workflow self-improve`, `workflow versions`, `workflow version show`, `workflow version diff`, `workflow restore`, `workflow definition {history,show,diff,update,update-prompt,restore,undo,redo,import,export,prune,purge-history}`, `workflow package` (alias of `package`), `workflow run` (including D18 `--stall-*` overrides) | `Ported-RustNative` | `p4-workflow-model-validate.md`, `p4-node-stall-recovery.md`, `p5-pkg-registry.md`, `p7-cli-noko-root.md` |
| `package` (17 leaves) | `package init`, `package pack`, `package validate`, `package install`, `package ci`, `package list`, `package search`, `package status`, `package update`, `package remove`, `package checkout`, `package run`, `package temp-run`, `package publish`, `package registry add`, `package registry list`, `package registry index` | `Ported-RustNative` | `p5-pkg-registry.md`, `p7-cli-noko-root.md` |
| `plugin` (11 leaves, `D20`) | `plugin install`, `plugin uninstall`, `plugin update`, `plugin link`, `plugin unlink`, `plugin enable`, `plugin disable`, `plugin list`, `plugin config-dir`, `plugin action`, `plugin log` | `Replaced-D20Plugin` | `p6-plugin-host-catalog.md`, `p7-cli-noko-root.md` |
| `node` & `rrun` (5 leaves) | `node search`, `node list`, `node install`, `node run`, `rrun` (alias of `node run`) | `Ported-RustNative` | `p6-plugin-host-catalog.md`, `p7-cli-noko-root.md` |
| `session` (15 leaves) | `session list`, `session latest`, `session progress`, `session health`, `session status`, `session continue`, `session step-runs`, `session export`, `session logs`, `session rerun`, `session resume`, `session handover`, `session reconcile`, `session monitor`, `session prune` | `Ported-RustNative` | `p4-session-store.md`, `p4-runner-core.md`, `p5-dirtxn-retention.md`, `p7-cli-noko-root.md` |
| `loop` (15 leaves) | `loop status`, `loop evidence`, `loop gates`, `loop list`, `loop history`, `loop recover`, `loop start`, `loop promote`, `loop stats`, `loop diff`, `loop findings`, `loop baseline set`, `loop baseline show`, `loop baseline clear`, `loop regress` | `Ported-RustNative` | `p4-loop-convergence.md`, `p7-cli-noko-root.md` |
| `task` (10 leaves) | `task list`, `task show`, `task run`, `task decide`, `task handover`, `task takeover`, `task answer`, `task handovers`, `task reconcile`, `task serve` | `Ported-RustNative` | `p5-work-runtime.md`, `p7-cli-noko-root.md` |
| `specialist` (9 leaves) | `specialist catalog`, `specialist catalog-refresh`, `specialist submit`, `specialist status`, `specialist cancel`, `specialist execute`, `specialist reconcile`, `specialist smoke`, `specialist serve` | `Ported-RustNative` | `p4-specialist-surface-observe.md`, `p7-cli-noko-root.md` |
| `call-step` & `workflow-call` (2 leaves) | `call-step`, `workflow-call` | `Ported-RustNative` | `p4-runner-nested-fanout.md`, `p7-cli-noko-root.md` |
| `instance` & `environment` (11 leaves) | `instance list`, `instance show`, `instance create`, `instance update`, `instance remove`, `instance reload`, `instance run`, `instance executions`, `instance cancel`, `environment status`, `environment reload` | `Ported-RustNative` | `p7-cli-noko-root.md`, `p8-gpui-shell-navigation.md` |
| `events`, `routine`, `hook` (20 leaves) | `events validate`, `events emit`, `events list`, `events replay`, `events serve` (including Webhooky relay path), `events replies`, `events schedules list`, `events schedules inspect`, `events schedules cancel`; `routine create`, `routine list`, `routine inspect`, `routine enable`, `routine disable`, `routine delete`, `routine complete`, `routine set-overlap-policy`; `hook codex`, `hook claude`, `hook cursor` | `Ported-RustNative` | `p0-foundation-cron-cliargs.md`, `p6-server-http-graphql.md`, `p7-cli-noko-root.md` |
| `serve`, `graphql`, `gql` (22 leaves) | `serve` (default), `serve status`, `serve health`, `serve overview`, `serve graphql`, `serve pairing mint`, `serve pairing list`, `serve pairing revoke`; `graphql schema`, `graphql execute`, `graphql document`, `graphql session`, `graphql inspect-session`, `graphql workflow-session`, `graphql session-health`, `graphql manager-session`, `graphql session-progress`, `graphql send-manager-message`, `graphql replay-communication`, `graphql retry-communication-delivery`, `graphql retry-communication`; `gql` (alias of `graphql`) | `Ported-RustNative` | `p6-server-http-graphql.md`, `p7-bots-pairing.md`, `p7-cli-noko-root.md` |
| `auth`, `worker`, `sandbox`, `version` (8 leaves) | `auth invite`, `auth users`, `auth revoke-user`, `auth revoke-key`; `worker` (default), `worker status`; `sandbox run`; `version` | `Ported-RustNative` | `p4-distributed-controller-worker.md`, `p6-server-http-graphql.md`, `p6-sandbox-publicweb.md`, `p7-cli-noko-root.md` |
| `memory` & `cache` (22 leaves) | `memory save`, `memory update`, `memory load`, `memory search`, `memory metadata`, `memory tags`, `memory related-ids`, `memory history`, `memory show-version`, `memory restore-version`, `memory undo`, `memory redo`, `memory retire-history`; `cache configure`, `cache put`, `cache get`, `cache keys`, `cache protect`, `cache reconcile`, `cache delete`, `cache prune`, `cache maintain` | `Ported-RustNative` | `p4-memory-history.md`, `p7-cli-noko-root.md` |
| `setup`, `voice`, `doctor`, `storage`, `gc` (8 leaves) | `setup container`; `voice listen` (macOS PCM 16 kHz WAV + JSONL; non-macOS clean `unavailable`), `voice devices` (macOS audio UIDs; non-macOS clean `unavailable`); `doctor`, `doctor storage`; `storage compact`, `storage container`; `gc` | `Ported-RustNative` | `p3-apple-macos.md` (macOS audio bridge reference), `p5-dirtxn-retention.md`, `p7-cli-noko-root.md` |
| `bot` (28 leaves) | `bot create`, `bot list`, `bot show`, `bot pause`, `bot resume`, `bot remove`, `bot update`, `bot pin`, `bot unpin`, `bot unsnooze`, `bot settle`, `bot unsettle`, `bot move`, `bot snooze`, `bot activity`, `bot answer`, `bot feedback`, `bot memory show`, `bot memory export`, `bot memory edit`, `bot memory history`, `bot memory diff`, `bot memory undo`, `bot job run`, `bot job list`, `bot suggestion list`, `bot suggestion accept`, `bot suggestion dismiss` | `Ported-RustNative` | `p7-bots-pairing.md` |
| `ask` (8 leaves) | `ask <message>`, `ask list`, `ask show`, `ask cancel`, `ask confirm`, `ask dismiss`, `ask remove`, `ask tool-server` (hidden stdio MCP server) | `Ported-RustNative` | `p7-ask-routing.md` |
| `model`, `provider`, `remote` (12 leaves) | `model list`; `provider list`, `provider show`, `provider refresh`, `provider add`, `provider update`, `provider remove`; `remote add`, `remote list`, `remote show`, `remote remove`, `remote use` | `Ported-RustNative` | `p7-bots-pairing.md` |
| **Excluded Legacy Commands (11 explicit absence items)** | `noko gateway ...` (`D12`), `riela-addon-worker` (`D14`/`D20`), `kaiba instance ...` (`D1`-`D13`), `graphql note-document` (`D1`-`D13`), `serve --note-api`, `serve --note-root`, `noko/apple-*` workflow plugins (`D16`), `package registry sync`, `workflow run --workflow-json`, `workflow run --workflow-json-file`, deprecated alias binaries (`google-documents`, `google-marketing` reader alias) | `Excluded` | `p10-cutover-verification.md` (explicit absence / exit-2 checks) |

### 2.4 Complete Workflow Engine & Runtime Features Audit

Every workflow execution, storage, orchestration, and observability feature from `riela` (`core-a.md`, `core-b.md`, `runtime-libs.md`, `delta-53f3a229.md`) and `vemna` (`p4-*`, `p5-*`, `p6-*`, `design-node-stall-recovery.md`) is explicitly mapped:

| Workflow / Runtime Feature | Upstream Source | `noko` Crate(s) | Owning Plan(s) | Lean 4 Spec Module |
|---|---|---|---|---|
| Authored & materialized workflow graph, `extends` inheritance, 3-boundary validation | `RielaCore`, `vemna/internal/workflow/*` | `noko-workflow` | `p4-workflow-model-validate.md` | `Core.WorkflowGraph`, `Core.WorkflowValidate` |
| Branch expression lexer/evaluator & sandboxed JS boolean input filters | `RielaCore`, `RielaJavaScript` | `noko-workflow`, `noko-jsengine` (`boa_engine`) | `p0-foundation-cron-cliargs.md`, `p4-workflow-model-validate.md` | `Core.WorkflowValidate` |
| Retry/backoff, 6-field cron (`chrono-tz`), event overlap (`Skip`/`CancelRunning`/`Queue`/`Concurrent`) | `RielaCore`, `RielaEvents`, `vemna/internal/{cron,routine,retry}` | `noko-retry`, `noko-cron`, `noko-routine`, `noko-events` | `p0-foundation-http-retry.md`, `p0-foundation-cron-cliargs.md`, `p7-cli-noko-root.md` | `Foundation.{Retry,Cron,Routine}` |
| Output schema validation (21 keywords, grapheme lengths, bounded regex + possessive normalization) & staged publication | `RielaCore/RuntimeOutputValidation`, `vemna/internal/{outputschema,publication}` | `noko-session`, `noko-regexpx` | `p4-session-store.md` | `Core.RunnerCore`, `Core.SessionStore` |
| Unified SQLite runtime store (gen 13), content-addressed payloads, family deletion, verified-authority discard | `RielaCore`, `vemna/internal/store/session` | `noko-store-sqlite`, `noko-sqlitex` | `p0-foundation-sqlite-process.md`, `p4-session-store.md` | `Common.Rel`, `Core.SessionStore` |
| Loop convergence, finding fingerprints, terminal corridor, review routing reconciliation, SARIF/baselines/regression | `RielaCore`, `vemna/internal/loop/*` | `noko-loop` | `p4-loop-convergence.md` | `Core.LoopPolicy`, `Core.LoopConvergence` |
| Sequential runner core, prompt-size spill guard, memory inbox/outbox, mock scenario adapter | `RielaCore`, `vemna/internal/runner/*` | `noko-runner`, `noko-memory` | `p4-runner-core.md`, `p4-memory-history.md` | `Core.RunnerCore` |
| **Built-in Node Stall Watchdog & Escalating Recovery (`D18`)** (periodic monitor, `nudge`/`rerun`, progress reset, redacted handover restart, crash-resume) | `vemna/design-node-stall-recovery.md`, `internal/runner/stall*` | `noko-workflow`, `noko-session`, `noko-runner`, `noko-desktop` | `p4-node-stall-recovery.md`, `p8-gpui-workflow-watchdog-views.md` | `Core.NodeStallWatchdog`, `Desktop.GpuiStateMachine` |
| Nested invocations (8 checkpoints, recovery fencing), cross-workflow (depth 8), dynamic workflows, fanout dependency waves & change evidence, rerun/preserved history, git finalization, operator cancel | `RielaCore`, `vemna/design-run06a.md`, `internal/runner/nested*` | `noko-runner`, `noko-workflow`, `noko-session` | `p4-runner-nested-fanout.md` | `Core.NestedFanout` |
| Distributed controller/worker leases, fencing, export-contract artifacts, stop-proof | `RielaCore`, `RielaServer`, `vemna/internal/distributed/*` | `noko-distributed`, `noko-server` | `p4-distributed-controller-worker.md`, `p6-server-http-graphql.md` | `Core.DistributedLeaseFence` |
| Specialist supervisor store, pure router, head-of-line outbox, service lease; session observe & surface catalog | `RielaCore`, `vemna/internal/{specialist,observe,surface}` | `noko-specialist`, `noko-observe`, `noko-surface` | `p4-specialist-surface-observe.md` | `Core.SpecialistStore` |
| Memory store, versioned history engine, KV/write-intent store, retrieval cache, retention & symlink-safe GC | `Packages/RielaMemory`, `RielaCore`, `vemna/internal/{memory,history,kvstore,cache,retention}` | `noko-memory`, `noko-history`, `noko-retention` | `p4-memory-history.md`, `p5-dirtxn-retention.md` (Wave 6) | `Runtime.RetentionPolicy` (Wave 6) |
| Work Runtime (intents, tasks, attempts, leases, decisions, handovers/takeovers, questions) | `RielaWork`, `vemna/impl-plans/active/p5-work-*.md` | `noko-work` | `p5-work-runtime.md` (Wave 6) | `Runtime.WorkRuntime` (Wave 6) |
| Atomic 8-phase DirTxn, mutable workflow registry, package manager (`noko-pkg-sha256-v1`, lockfiles, `.nokopkg`/`.rielapkg`) | `RielaWorkflowRegistry`, `vemna/impl-plans/active/p5-{registry,pkgmanager}-*.md` | `noko-registry`, `noko-pkgmanager` | `p5-dirtxn-retention.md`, `p5-pkg-registry.md` (Wave 6) | `Runtime.{DirTxnAtomicity,PkgRegistryResolve}` (Wave 6) |
| `D20` `herdr`-style `noko-plugin.toml` subprocess runtime, built-in runtime plugins, sandbox confinement (Seatbelt/Bwrap/OCI), public-web SSRF guard, Bots, Model Catalog, Pairing/Remotes, Ask Noko | `RielaAddons`, `RielaAdapters`, `RielaServer`, `RielaCLI`, `delta-53f3a229.md` | `noko-plugin`, `noko-adapter`, `noko-sandbox`, `noko-publicweb`, `noko-bot`, `noko-modelcatalog`, `noko-pairing`, `noko-remote`, `noko-ask` | `p6-*.md`, `p7-*.md` (Wave 7) | `Services.{PluginSystem,ServerAuthSandbox,PublicWebPolicy,BotPairingAuth,AskRouterPolicy}` (Wave 7) |

### 2.5 Complete Official Plugins & Standalone Units Audit (24 Archive Units)

| Category | Archive Units (`packaging/homebrew/units.toml`) | Binaries (`bins/`) | Wave 1 Baseline vs `W3-AMEND-01` Reconciliation |
|---|---|---|---|
| **Standalone-Only Units (4, `standalone_only = true`)** | `noko` (1), `noko-app` (1 cask), `noko-ai-agents` (1), `noko-apple` (`noko-apple`, `noko-apple-reader` + `NokoAppleNotifier.app`, `darwin-arm64` only, `D16`) | 5 binaries (4 formulas + 1 cask) | Exact match |
| **Wave 3 Official Plugins (10 dual-mode plugins)** | `noko-gmail` (5), `noko-google-analytics` (3), `noko-google-documents` (6), `noko-google-calendar` (2), `noko-google-marketing` (4), `noko-google-service` (5), `noko-google-document-ocr` (4: `reader/writer/deleter` + full), `noko-notion` (2), `noko-wrike` (3), `noko-youtube` (2: `reader` + full) | **36 binaries** (36 formulas) | Reconciles Wave 1 `architecture.md`/`command.md` (`32` binaries) with Wave 3 `W3-AMEND-01` (`+4` compile-time tier binaries: `noko-google-document-ocr-{reader,writer,deleter}` & `noko-youtube-reader`) before Phase 3/9 `units.toml` activation (`W8-REC-01`). |
| **Wave 4 Official Plugins (10 dual-mode plugins)** | `noko-x` (2), `noko-instagram` (2), `noko-meta-marketing` (4: `reader/writer/deleter/trusted-head-broker`), `noko-tiktok-business` (2), `noko-resend` (2), `noko-thread` (2), `noko-web` (1), `noko-webhooky` (1), `noko-s3` (1), `noko-anydoc` (1) | **18 binaries** (18 formulas) | Exact match |
| **Grand Total** | **24 Archive Units** | **59 Binaries (58 Formulas + 1 Cask)** (`55` in Wave 1 baseline + `4` from `W3-AMEND-01`) | Enforced by `noko-release-units` + `noko-archtest` |

### 2.6 Complete Desktop Views, Qualified Routes & Connection-Mode Audit

Every interactive view, deep-link route, and connection mode from `riela/web/src` (including `routes.ts:1-72`, `DesktopConnection.tsx`, `ServerLoginView.tsx`, `RemoteSwitcher.tsx`, `delta-53f3a229`) and `vemna/impl-plans/active/p8-web-carryover.md` maps 1:1 into `noko-desktop` (`design-gpui-desktop.md` §4), plus `D18` and `D20` native views:

- **Carried & Upgraded to Native GPUI (100% Parity)**: Workflows catalog & definitions (`#/workflows`, `#/workflows/{sourceId}/configurations/{configurationId}`), Workflow Studio (graph editor, node/placement settings, validation, Ask `draft` authoring), Run Configurations / Instances (with masked env readiness), Command Deck (`OpsDeck`, `#/ops/runs/{instanceId}/{sessionId}`), Session Detail / Run Trace / Execution Graph / Streaming Logs, Bots 5-lane board (`#/bots`, `#/bots/{botId}[?remote=<name>]`) + permission approval cards + live activity + Markdown memory editor/diff/undo + jobs + suggestions + feedback, Ask Noko collapsible drawer + 5 confirmed action cards, Tasks / Routines / Events, Models & Providers catalog, Remotes & Pairing (QR code + grants), Settings (Profiles, Appearance, Embedded HTTP Server, Distributed Workers, API Keys, Storage/GC).
- **Qualified Route Context Preserved (`riela/web/src/routes.ts:1-72`)**: `DesktopRoute` carries full qualified context rather than bare IDs: `SessionDetail { session_id, remote: Option<RemoteName>, source_id: Option<String>, configuration_id: Option<String> }` (preserving `#/runs/{sessionId}[?remote=<name>]` and `#/workflows/{sourceId}/configurations/{configurationId}/runs/{sessionId}`), `BotDetail { bot_id, remote: Option<RemoteName> }` (preserving `#/bots/{botId}[?remote=<name>]`), `WorkflowDetail { source_id, configuration_id, tab }`, and `OpsRun { instance_id, session_id }` (`p8-gpui-shell-navigation.md`). Wildcard `*` and `unverified` remote query params are rejected/filtered at route parse time.
- **Orthogonal Direct Server Connection vs. Paired-Remote Federation & Retained Host HTTP**:
  - **Direct Desktop Server Connection (`DesktopConnectionMode`, replacing `DesktopConnection.tsx` + `ServerLoginView.tsx` + Tauri `riela_remote_request` / `riela_open_passkey_login`)**: Independent top-level connection target (`LocalHost` vs `DirectServer { origin, bearer_token }`) with full passkey device exchange (`POST /api/v1/auth/device/start` returning `deviceID`, desktop-held zeroized `deviceSecret`, and 8-char confirmation `code`; bounded `1500 ms` `device/poll` and cleanup `device/cancel` sending `(deviceID, deviceSecret)`, generation-guarded bearer-token install) in `p8-gpui-shell-navigation.md` and `p8-gpui-plugins-agents-packaging.md`.
  - **Paired-Remote Federation (`ActiveRemoteFilter`, replacing `RemoteSwitcher.tsx`)**: Orthogonal federated workspace filter (`Local | Paired(RemoteName) | AllRemotes`) backed by `noko-remote` pairing grants (`p8-gpui-shell-navigation.md`, `p8-gpui-plugins-agents-packaging.md`).
  - **Retained Desktop Host HTTP/GraphQL (`p8-app-host-web.md`)**: Loopback listener (`127.0.0.1:19091`), browser `Host`/`Origin`/`X-Noko-CSRF`/`X-Noko-Profile`/`409` checks, machine-client API-key GraphQL (scope enforcement + `touch` + 25s long-held `botActivity`/`askActivity`), configuration GraphQL chain, and disjoint `/api/v1` app-host routes are retained in `noko-app-core::host_web` + `noko-server` (`p6-server-http-graphql.md`, `p8-gpui-shell-navigation.md`), whereas the in-process Wails `DesktopHandler()` WebView asset server is explicitly `Replaced-GPUI`.
- **New First-Class Native Views**: **Live Node Stall Watchdog Panel (`D18`)** (`p8-gpui-workflow-watchdog-views.md`) and **`herdr`-Style Plugins Manager (`D20`)** (`p8-gpui-plugins-agents-packaging.md`).
- **Explicitly Excluded**: Dead AppKit windows (`A9`), legacy native assistant chat (`A7`), deleted workflow-editor generation routes (`delta-53f3a229` §2.7), Kaiba panes/readiness (`A10`/`S10`).

### 2.7 Complete Lean 4 Formal Specification Coverage Across All 8 Waves (52 Leaf Modules)

| Wave | Hub File (`formal/NokoSpec/`) | Leaf Modules (`formal/NokoSpec/...`) | Count | Status at Wave 8 |
|---|---|---|---|---|
| Baseline | (root `NokoSpec.lean`) | `Common/{AssocMap,ListLemmas,Rel,WriteRetry,GoogleTokenSource,TomlSubset}` | 6 | Merged on `main` |
| Wave 1 | `Foundation.lean` | `Foundation/{Fsafe,Httpx,Retry,Flock,Cron,Routine,CliArgs}` | 7 | Merged on `main` |
| Wave 2 | `Protocol.lean`, `Agents.lean` | `Protocol/{AcpWire,AcpStateMachine,GatewayKitTier,GatewayKitGqlBudget}`, `Agents/{AgentDriverPolicy,CodexIsolatedResume}` | 6 | Merged on `main` |
| Wave 3 | `Plugins.lean`, `Plugins/{Google,Productivity}.lean` | `Plugins/Google/{GmailTier,GoogleOAuthScope,DocsCalendarMutate,MarketingServicePolicy}`, `Plugins/Productivity/{NotionTier,WrikeTier,OcrYoutubePolicy}` | 7 | Merged on `main` |
| Wave 4 | `Plugins/SocialWebApple.lean` | `Plugins/SocialWebApple/{SocialTierPolicy,WebPublicIpGuard,WebhookySecurity,S3AnydocPolicy,ApplePlatformGate}` | 5 | Merged on `main` |
| Wave 5 | `Core.lean` | `Core/{WorkflowGraph,WorkflowValidate,SessionStore,LoopPolicy,LoopConvergence,RunnerCore,NodeStallWatchdog,NestedFanout,DistributedLeaseFence,SpecialistStore}` | 10 | Merged on `main` |
| Wave 6 | `Runtime.lean` | `Runtime/{WorkRuntime,DirTxnAtomicity,RetentionPolicy,PkgRegistryResolve}` | 4 | Sibling branch `plan/wave6-work-pkg-registry` |
| Wave 7 | `Services.lean` | `Services/{PluginSystem,ServerAuthSandbox,PublicWebPolicy,BotPairingAuth,AskRouterPolicy}` | 5 | Sibling branch `plan/wave7-server-cli-bots-ask` |
| Wave 8 | `Desktop.lean`, `Audit.lean` | `Desktop/GpuiStateMachine`, `Audit/TraceabilityCompleteness` | 2 | Authored in Wave 8 |
| **Total** | **12 hub files + `NokoSpec.lean`** | **All 10 domains + `Common`** | **52** | **41 merged + 2 Wave 8 + 9 sibling waves** |

---

## 3. Consolidated Upstream Defect Remediation Ledger (`D21`)

Per binding decision `D21`, **no buggy, fragile, insecure, or poorly designed upstream behavior from `riela` or `vemna` is ported into `noko`**. Every finding (`F1`-`F11`, `P1`-`P17`, plus wave-specific defects audited across Waves 1-8) has a concrete remediation and verification owner:

### 3.1 Complete Carried `vemna` Upstream Findings (`F1`–`F11`) & All Port Hardening Items (`P1`–`P17`)

Every single item from `/Users/taco/gits/tacogips/vemna/design-docs/user-qa/qa-upstream-findings.md` (`F1`–`F11` and `P1`–`P17`) is individually mapped below (zero items omitted or collapsed) and included in `requiredDefectIds` for automated cutover gating:

| Upstream ID | Area | Upstream Finding / Port Delta (`riela` / `vemna`) | `noko` Remediated / Verified Behavior | Owning Plan / Lean Spec |
|---|---|---|---|---|
| `F1` (`U-P7-01`) | Events (Telegram, Discord) | `offsetPath` not confined to `eventRoot` (path traversal escape). | Enforce `event_root_relative` + `noko-fsafe::Root` (`O_NOFOLLOW`) across all event sources. | `p7-cli-noko-root.md` / `Foundation.Fsafe` |
| `F2` (`W4-D21-04`) | Meta Marketing writer | `graph post --apply true` bypassed Plan/Journal/SpendSafety. | Fail closed with `policyDenied` (exit 6) before credentials/HTTP; offline `--plan-out` preserved. | `p3-plugin-meta-tiktok.md` / `SocialTierPolicy.lean` |
| `F3` | AI Agents drivers | CLI vendors silently dropped images; non-OpenAI APIs skipped history; missing process timeouts. | Explicit multimodal/error handling per vendor; bounded `noko-procrun` deadlines & structured cancellation. | `p2-aiagents-core-drivers.md` / `AgentDriverPolicy.lean` |
| `F4` (`U-P4-09`, `D21-W6-01`) | Runtime SQLite store | Incompatible schema silently deleted entire runtime DB including `work_*` & specialist tables; name-based sidecar unlink ignored errors. | Fail closed on Work store (`IncompatibleSchemaGeneration`); Session store requires explicit `ExclusiveRootAuthority` + verified main-DB-then-sidecars removal + orphan-sidecar block. | `p4-session-store.md`, `p5-work-runtime.md` / `SessionStore.lean` |
| `F5` (`W4-D21-02`, `U-P7-03`) | `x-digest` plugin | Hardcoded personal account `@tacogips` default. | Require explicit account configuration; fail closed (`VALIDATION_ERROR`) if unset. | `p3-plugin-x-instagram.md`, `p6-plugin-host-catalog.md` |
| `F6` (`D21-08`) | Google Service OAuth | Missing `invalid_rapt` reauthentication error mapping. | Map `invalid_grant` + `invalid_rapt` -> `AUTH_REQUIRED` (`reauthenticationRequired: true`, `automaticRetry: false`). | `p3-plugin-gmarketing-gservice.md` / `GoogleOAuthScope.lean` |
| `F7` | ACP framing | Replied `-32600` to unaddressed `id: null` error responses (infinite ping-pong loop). | Drop unaddressed error responses by default (`DropUnaddressedError`); add 64 MiB `LineBuffer` cap. | `p1-acp-protocol.md` / `AcpWire.lean` |
| `F8` (`D21-W6-06`) | Package checksums | MD5 hashed untracked leftovers; NFD/NFC macOS/Linux divergence; symlink root hashed empty. | Primary length-prefixed `noko-pkg-sha256-v1` over NFC-normalized sorted files via pinned `noko-fsafe::Root`; reject symlink roots & duplicate NFC paths. | `p5-pkg-registry.md` / `PkgRegistryResolve.lean` |
| `F9` | Cron `PreviousOccurrence` | `America/St_Johns` 2010 fall-back DST bug answered a week early. | Timezone-projected `ZoneProjection` (`chrono-tz`) descending search over exact admissible window `[minCandidateSec, maxCandidateSec]`. | `p0-foundation-cron-cliargs.md` / `Foundation.Cron` |
| `F10` (`D21-W6-04`) | Loop & Work completion | Gate acceptance succeeded despite open blocking findings; NUL path collision; Swift overflow traps. | Fail closed (`GateNotAccepted`) on open blocking findings; saturating `i64` arithmetic; algebraic Rust enums. | `p4-loop-convergence.md`, `p5-work-runtime.md` / `LoopConvergence.lean`, `WorkRuntime.lean` |
| `F11` (`W4-D21-03`) | Instagram plugin | Accepted `literal:<value>` plaintext secrets in TOML; decoded `story_insights` as `unknown`. | Reject `literal:` secrets in production configs (require `env:`/`kinko:`); typed `StoryInsights` variant; compile-time tier crates. | `p3-plugin-x-instagram.md` / `SocialTierPolicy.lean` |
| `P1` (`U-P4-06`) | Regex engine & ReDoS | `regexp2`/ICU regex dialect divergence and backtracking ReDoS on output schema/workflow filters. | Canonical bounded `noko-regexpx` (`regex` primary + bounded `fancy-regex` with possessive normalization & `PatternMatchTimeout`). | `p0-foundation-cron-cliargs.md`, `p4-session-store.md` |
| `P2` | SQLite double-to-text rendering | SQLite 3.54 (17-digit) vs 3.51 (15-digit) `REAL -> TEXT` formatting divergence. | Intentional Rust-native parity (`D15`/`D19`): bundled `rusqlite`, explicit Rust float formatting wherever canonical digest bytes matter. | `p0-foundation-sqlite-process.md` (`noko-sqlitex` tests) |
| `P3` | Native `dlopen` add-on bundles | Upstream C-ABI `dlopen` add-on loading across Swift/Go builds. | Superseded by `D20` `herdr`-style `noko-plugin.toml` manifest + bounded subprocess runtime; `dlopen` plugins excluded (`noko-archtest` verified). | `p6-plugin-host-catalog.md` / `Services.PluginSystem` |
| `P4` | JS input filter engine | `goja` vs JavaScriptCore runtime differences in workflow boolean input filters. | Intentional cross-platform Rust engine (`D15`/`D19`): pure-Rust `boa_engine` behind `JsFilterEngine`, verified against all example/test filter vectors. | `p0-foundation-cron-cliargs.md` (`noko-jsengine` tests) |
| `P5` | Process runner kill drain | Subprocess `SIGKILL` path could hang indefinitely draining open pipes held by grandchildren. | Bounded kill-deadline output drain in `noko-procrun` (`p0-foundation-sqlite-process.md` regression tests). | `p0-foundation-sqlite-process.md` |
| `P6` | Secret redaction near non-ASCII text | Token boundaries adjacent to multibyte/CJK text must never under-redact secrets. | `noko-redact` preserves strict conservative no-under-redaction invariant on full text before any UTF-8-safe truncation. | `p0-foundation-sqlite-process.md` (`noko-redact` corpus tests) |
| `P7` | `kinko` CLI integration | `kinko` 0.1.11 exit codes + leading-`-` key and newline value injection guards. | `noko-kinko` on `noko-procrun` enforces pre-spawn key/value guards and exact `0.1.11` exit-code mapping. | `p0-foundation-sqlite-process.md` (`noko-kinko` tests) |
| `P8` | ISO-8601 / RFC 3339 date parsing | Stored dates must be strict RFC 3339 while authored workflow/third-party timestamps need bounded lenient parsing. | `noko-workflow`/`noko-session` enforce strict `chrono` RFC 3339 on persisted timestamps + explicit bounded lenient parser on authored/external inputs (`D15`). | `p4-workflow-model-validate.md`, `p4-session-store.md` |
| `P9` | HTTP write retry safety | HTTP/2 / keep-alive cancel window falsely classified dispatched writes as `NotDispatched`. | Positive-evidence `noko-httpx` returns `Unknown` after connection hand-over and on `307`/`308` mutation redirects. | `p0-foundation-http-retry.md` / `Foundation.Httpx`, `Common.WriteRetry` |
| `P10` | JS input filter budgets | Unbounded JS filter expressions could exhaust CPU/memory or ignore cancellation. | `noko-jsengine` (`boa_engine`) enforces instruction/time/expression/variable budgets plus `CancellationToken` abort. | `p0-foundation-cron-cliargs.md` |
| `P11` | SQLite cancellation & concurrency | Long busy waits / statements ignored cancellation signals. | `noko-sqlitex` wires `CancellationToken` to `sqlite3_interrupt` for both busy waits and active statements. | `p0-foundation-sqlite-process.md` |
| `P12` (`F8`, `D21-W6-06`) | Package checksums & archive limits | Untracked files, symlink roots, NFD/NFC mismatch, and unbounded zip extraction. | `noko-pkg-sha256-v1` NFC sorted hashing, symlink rejection, strict zip entry/size/compression-ratio bounds. | `p5-pkg-registry.md` / `Runtime.PkgRegistryResolve` |
| `P13` | Schema search matcher & JSON bounds | Unbounded pattern matching, non-finite numbers, deep JSON nesting, and grapheme counting divergence in ToolKit. | `noko-tool-kit` enforces 256-byte + 10-rule linear-time matcher gate + Rust `regex`, rejects non-finite numbers and `LIMIT_DEPTH = 32`, uses `unicode-segmentation` (`D15`/`D19`). | `p1-gatewaykit-graphql.md` / `Protocol.GatewayKitGqlBudget` |
| `P14` (`D21-W6-08`) | Symlink-safe GC | Retention/GC could follow symlinks outside store roots or delete unreadable subdirs unsafely. | `noko-fsafe::Root` `O_NOFOLLOW` traversal + fail-closed unreadable subdir handling. | `p5-dirtxn-retention.md` / `Runtime.RetentionPolicy` |
| `P15` | SQLite JSON subtype & persistent WAL | SQLite scalar subqueries dropped JSON subtype metadata and WAL persistence varied across stores. | `noko-sqlitex` uses explicit `json(...)` wrappers and deterministic per-store journal/WAL pragmas verified under `storediff`. | `p0-foundation-sqlite-process.md`, `p4-session-store.md` |
| `P16` | Compressed history blob codec | `flate2` vs C `zlib` raw compressed byte lengths differ while decoded history payloads match. | Intentional `D15` difference: `noko-history` decodes both codecs losslessly; parity tests assert structural payload equivalence rather than C-zlib byte sizes. | `p4-memory-history.md` |
| `P17` (`F10`, `D21-W6-04`) | Loop arithmetic overflow & duplicate step IDs | Signed integer overflow on cumulative token/cost counters and duplicate step ID handling in loop policies. | Saturating `i64` token/cost sums and deterministic `None` terminal corridor on ambiguous/duplicate step IDs. | `p4-loop-convergence.md` / `Core.LoopPolicy`, `Core.LoopConvergence` |

### 3.2 Wave-Specific Authoritative Defect Ledgers (`Wave 2` through `Wave 8`)

`noko-audit` derives Wave 2–8 `requiredDefectIds` **independently from each wave's authoritative source ledger file below** (NEVER from a hand-maintained summary table), assigning deterministic keys `W2-D21-01`..`W2-D21-10` to the 10 `D21`-ruled rows in `design-docs/specs/design-aiagents-acp.md` §6 (which carried no explicit ID column in Wave 2):

#### 3.2.1 Wave 2 Stable Defect Key Mapping (`design-docs/specs/design-aiagents-acp.md` §6, `W2-D21-01`..`W2-D21-10`)

| Stable Required ID | Source Row (`design-aiagents-acp.md` §6) | Remediated Behavior | Owning Plan & Lean Proof |
|---|---|---|---|
| `W2-D21-01` | Line 594 (`Environment variable defaults`) | Explicit `EnvMap` everywhere; zero ambient `std::env` outside `bins/*`; fail-closed canonical/legacy conflict check. | `p2-aiagents-core-drivers.md` / `Agents.AgentDriverPolicy` |
| `W2-D21-02` | Line 595 (`--permissions` + `--agent`) | Reject combined `--permissions` and `--agent` in either order with exit-2 `UsageError` before spawning. | `p2-aiagents-agent-cli-embed.md` / `Agents.AgentDriverPolicy` |
| `W2-D21-03` | Line 596 (`ACP unbounded line buffer`) | Bounded 64 MiB `LineBuffer` failing closed on overflow. | `p1-acp-protocol.md` / `Protocol.AcpWire` |
| `W2-D21-04` | Line 597 (`ACP unaddressed error responses`, cross-ref `F7`) | Drop unaddressed error responses by default (`DropUnaddressedError`). | `p1-acp-protocol.md` / `Protocol.AcpWire` |
| `W2-D21-05` | Line 601 (`GraphQL validator bugs`) | Exact typed `ResourceLimitKind`, inline object literals for `JSON`, first-wins arg dedup. | `p1-gatewaykit-graphql.md` / `Protocol.GatewayKitGqlBudget` |
| `W2-D21-06` | Line 602 (`Google OAuth client endpoints`) | Full schema + Google OAuth endpoint allowlist at registration and load; reject foreign `auth_uri`/`token_uri`. | `p1-oauth-googleauth.md` / `Plugins.Google.GoogleOAuthScope` |
| `W2-D21-07` | Line 603 (`OAuth loopback & callback validation`) | Validate path, `state`, and printable ASCII `33..=126` BEFORE HTTP 200; tolerate up to 32 stray probes. | `p1-oauth-googleauth.md` / `noko-oauth` callback tests |
| `W2-D21-08` | Line 605 (`Codex isolated --ephemeral`) | Omit shared `sessions`/`sessionIndex`/`threadWriterLocks` links whenever `--ephemeral` is set; retain links only for non-ephemeral isolated sessions. | `p2-aiagents-codex-antigravity.md` / `Agents.CodexIsolatedResume` (`ephemeral_omits_thread_storage_links`, line 80) |
| `W2-D21-09` | Line 606 (`Codex auth.json staging, coordination, & durability`) | Private `0600` regular copy staging (never symlinked), `O_NOFOLLOW` locked guarded publication, verified vendor/exclusive coordination, locked `fsync` durability before recovery cleanup. | `p2-aiagents-codex-antigravity.md` / `Agents.CodexIsolatedResume` |
| `W2-D21-10` | Line 608 (`HTTP turn & decisions POST retry`) | Enforce `Common.WriteRetry.decide`: retry ONLY on verified `BeforeSend && !bytes_written && safe_method`; zero post-transmission or response-stage replay. | `p2-aiagents-core-drivers.md` / `Common.WriteRetry` |

#### 3.2.2 Waves 3–8 Authoritative Source Ledgers (Independent `requiredDefectIds` Inputs)

| Wave & Exact ID Range | Authoritative Source Ledger File (Parsed Directly by `noko-audit`) | Domain & Proof Coverage |
|---|---|---|
| **Wave 3** (`D21-01`..`D21-12`, 12 IDs) | `design-docs/specs/design-plugins-google-productivity.md` §5 | Google & Productivity plugins (HTTP/1 non-pooled mutations, GA profile collision & `2xx`-sink `outcomeUnknown`, preflight ordering, Drive `308` validation, Calendar method-first & DNS timeout/reset precedence, `invalid_rapt`, compile-time OCR/YouTube tiers, Notion/Wrike/YouTube hardening) / `Plugins.Google.*` (4), `Plugins.Productivity.*` (3) |
| **Wave 4** (`W4-D21-01`..`W4-D21-12`, 12 IDs) | `design-docs/specs/design-plugins-social-web-apple.md` §8 | Social, Web, Webhooky, S3, Anydoc, Apple (X `\r\n`/symlink/`@tacogips`, Instagram/Thread tiers & secrets, Meta F2 & broker socket, TikTok DNS timeout, Resend `DELETE`/maps, Web SSRF direct+browser+hosted, Webhooky Rust native/close `1008`/replay store, S3 fsync, Anydoc TOCTOU/FIFO/FFI, Apple TCC & audio routing) / `Plugins.SocialWebApple.*` (5) |
| **Wave 5** (`U-P4-01`..`U-P4-10`, 10 IDs) | `design-docs/specs/design-workflow-runner.md` §12 & `design-docs/specs/design-node-stall-recovery.md` | Workflow Runner & D18 Stall Watchdog (crash-resume prompts, workspace fingerprint, UTF-8 handover slicing, task leaks, `Created` leak, `U-P4-06` regex, D12/D16/D20 surface leaks, crate storage isolation, `U-P4-09` discard guard, `U-P4-10` progress-during-failed-send) / `Core.*` (10) |
| **Wave 6** (`D21-W6-01`..`D21-W6-10`, 10 IDs) | Sibling branch `plan/wave6-work-pkg-registry:design-docs/specs/design-work-pkg-registry.md` §9 | Work, DirTxn, Retention, PkgManager, Registry (F4 discard, read-only SQLite, exact handover lookup, F10 gate, atomic install/lockfile, F8/P12 checksums, git stderr/timestamps, P14 symlink GC, workflow IDs/`dlopen`, DirTxn recovery) / `Runtime.*` (4) |
| **Wave 7** (`U-P6-01`..`U-P6-11`, `U-P7-01`..`U-P7-13`, 24 IDs) | Sibling branch `plan/wave7-server-cli-bots-ask:design-docs/specs/design-server-cli-bots-ask.md` §11 | Server, Sandbox, Plugin, CLI, Bots, Pairing, Ask (fail-closed API key default, pairing SSRF/lockout/audit, constant-time CSRF, `/note` kaiba removal, Seatbelt/Bwrap hardening, `CRielaPublicWeb`, `dlopen`, F1 offsetPath, Discord filters, 17 dead GraphQL stubs, `serve --help` exit 0, scope allowlist, Ask confirm/secret handoff, control socket portability, NUL paths, passkey buckets, `hook` stdin, bot memory/activity, paired remote anti-re-forwarding & `serverId`) / `Services.*` (5) |
| **Wave 8** (`U-P8-01`..`U-P8-04`, 4 IDs) | `design-docs/specs/design-gpui-desktop.md` §8 | GPUI Desktop & Packaging (Tauri stdio bridge removal, Wails/WebView elimination, Kaiba readiness removal, dead AppKit & deleted editor routes removal) / `Desktop.GpuiStateMachine` |

---

## 4. Lean 4 <-> Rust Verification Architecture (`p9-lean-oracle-differential-tests.md`)

### 4.1 Three-Layer Mandatory Verification Pipeline

```mermaid
flowchart LR
    SPEC["formal/NokoSpec/** (52 Lean 4 Modules, -DwarningAsError=true)"]
    AUDIT["formal/Audit.lean (Check A: #print axioms | Check B: Meta/Source implemented_by, extern, unsafe | Check C: sorry/admit tactics)"]
    ORACLE["formal/Oracle/Main.lean (noko-oracle JSONL executable)"]
    VEC["testdata/formal/*.jsonl + manifest.sha256.json (Committed Boundary Floor)"]
    HARNESS["crates/tooling/noko-formal-harness (proptest + storediff)"]
    RUST["noko Rust Crates (Pure Decision Cores + rusqlite Stores)"]

    SPEC --> AUDIT
    SPEC --> ORACLE
    ORACLE -- "generate & check staleness" --> VEC
    VEC -- "always-on cargo nextest" --> HARNESS
    ORACLE -- "NOKO_FORMAL_ORACLE=1 proptest + storediff" --> HARNESS
    HARNESS <--> RUST
```

1. **Executable Lean 4 Oracle (`formal/Oracle/Main.lean`)**:
   - Built as a Lake executable (`[[lean_exe]] name = "noko-oracle"` added in Phase 9, never shipped to end users).
   - Speaks line-delimited JSONL over stdin/stdout:
     - Request: `{"id": 1, "module": "Core.NodeStallWatchdog", "fn": "decideStallAction", "args": {...}}`
     - Reply: `{"id": 1, "ok": true, "result": ...}` or `{"id": 1, "ok": false, "error": "..."}`
   - Exact integer discipline: `Int64`/`UInt64` values requiring full precision serialize as canonical base-10 strings; map keys serialize sorted lexicographically.
   - Dispatches every modeled pure decision function across all 10 `NokoSpec` domain namespaces (`Foundation`, `Protocol`, `Agents`, `Plugins.Google`, `Plugins.Productivity`, `Plugins.SocialWebApple`, `Core`, `Runtime`, `Services`, `Desktop`, `Audit`).
2. **Two-Tier Differential Testing (`crates/tooling/noko-formal-harness`)**:
   - **Always-On Committed Vectors (`cargo nextest run`)**: Runs in every developer shell and CI runner even without Lean installed. Replays `>= 200` boundary and randomized vectors per modeled function from `testdata/formal/<namespace>.jsonl` against the corresponding Rust crate functions.
   - **Live Oracle `proptest` (`NOKO_FORMAL_ORACLE=1 cargo nextest run`, `mise run formal:test`)**: Maintains a bounded pool of persistent `noko-oracle` worker processes, runs seeded `proptest` generators (`256` cases local, `1_000` cases CI) for every modeled function, and fails immediately on any mismatch with minimal shrunk counterexample output.
   - **Relational Store Differential (`noko-formal-harness::storediff`)**: Executes deterministic `Op` sequences against BOTH a real `rusqlite` SQLite database (`noko-store-sqlite`, `noko-work`, `noko-specialist`, retained bot primitives, `noko-memory`) and the Lean `Common.Rel` oracle, projecting all SQLite tables into canonical sorted `LogicalSnapshot` maps after each operation and asserting exact agreement on error class and post-op state, plus independent migration verification (`migrate_N_to_N1`) from immutable pre-migration fixtures. `noko-memory` has no Lean model; its checks do not claim Lean differential parity.
3. **Staleness & Three-Part Formal Integrity Gates (Executable at `GATE-0` and Extended in Phase 9 `mise run formal:verify`)**:
   - **Vector Staleness Gate (Phase 9+)**: `testdata/formal/manifest.sha256.json` records SHA-256 digests of every Lean model definition, oracle codec, and vector generator; editing a Lean model without regenerating committed vectors fails `mise run formal:verify`.
   - **Check A — Strict Logical Axiom Audit (`Lean.collectAxioms`)**: Preserves the protected three-axiom allowlist `{propext, Classical.choice, Quot.sound}` from [design-lean-verification.md](design-lean-verification.md) §1 (`line 16`) without silently broadening it. Collects logical axiom dependencies of every user theorem across all `NokoSpec.*` modules and fails if `sorryAx`, any custom `axiom`, or any axiom outside `{propext, Classical.choice, Quot.sound}` appears. **Historical baseline prerequisite (`W8-REC-06`, resolved 2026-12-02)**: Three preexisting Wave 4 `bv_decide` theorems in `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean:228-264` (`ipv4_private_loopback_linklocal_cgnat_blocked`, `ipv6_loopback_ula_linklocal_doc_blocked`, `ipv4_mapped_ipv6_matches_ipv4`) currently depend on native certificate axioms (`._native.bv_decide.ax_1_6` / `._native.bv_decide.ax_1_7`), causing the strict `GATE-0` audit to exit non-zero until resolved by explicit owner-scope authorization (Section 8 `W8-REC-06`). **Explicit limitation**: `Lean.collectAxioms` / `#print axioms` checks logical proof dependencies ONLY and does **not** detect `@[implemented_by ...]` or `@[extern ...]` executable overrides (which can make `#eval` disagree with a `rfl`-proved theorem while reporting zero axioms).
   - **Check B — Executable-Replacement & Prohibited Declaration Audit (`Lean.Compiler.getImplementedBy?`, `Lean.isExtern`, `Lean.ConstantInfo.isUnsafe` + Source Scan)**: Runs the complete runnable Lean 4.36.0 environment meta-audit (embedded verbatim in Section 7 `GATE-0`) checking `Lean.Compiler.getImplementedBy? env name`, `Lean.isExtern env name`, `cinfo.isUnsafe` (`Lean.ConstantInfo.isUnsafe`), and `.axiomInfo` across every non-internal declaration under `NokoSpec` (filtering only compiler-generated inductive tag helpers `.ctorIdx` and `.ctorIdx._impl`), paired with a source scan rejecting `@\[.*(implemented_by|extern).*\]`, `^\s*(private\s+)?axiom\b`, and `^\s*unsafe\b`.
     - **Immediate `GATE-0` Executability (Before Phase 0)**: Executed directly via the complete inline `cd formal && lake env lean --stdin` script in Section 7 `GATE-0` (zero dependency on Phase 9's `formal/Audit.lean` or `noko-oracle`).
     - **Scoped Executable-Replacement Negative Fixture**: Placing `def implementation : Nat := 1; @[implemented_by implementation] def model : Nat := 0; theorem model_zero : model = 0 := rfl` inside the audited namespace (`namespace NokoSpec.AuditFixture`) yields zero axioms on `model_zero` under Check A while **exiting non-zero under Check B** (`implemented_by: NokoSpec.AuditFixture.model -> NokoSpec.AuditFixture.implementation`; exact runnable negative fixture command in Section 7 `GATE-0`).
     - **Phase 9 Extension (`formal/Audit.lean` in `p9-lean-oracle-differential-tests.md`)**: Promotes the `GATE-0` meta-verifier into a persistent Lake check covering BOTH `NokoSpec.*` AND `Oracle.*` and runs the scoped `NokoSpec.AuditFixture` negative regression test automatically in `mise run formal:verify`.
   - **Check C — Proof-Placeholder Tactic Check (`sorry` & `admit` tactics, distinguishing preexisting `Foundation.Routine.admit`)**:
     - `cd formal && lake build` with `-DwarningAsError=true` rejects ANY `sorry` or `admit` tactic in ANY module (including `Routine.lean`, because Lean 4 elaborates tactic `admit` to `sorryAx` and promotes the warning to a hard build error).
     - `formal/scripts/scan-sources.py` rejects `sorry` and `admit` tactics in every source file and fails on scanner errors. Identifiers named `admit` remain permitted.
     - The pure overlap-policy function `Foundation.Routine.admit` is an identifier, not a tactic, and is also checked by the build and Check A.

Under D25, O5 covers retained Riela interop surfaces: session and resume,
registry recovery, history snapshots, package installs, and file compatibility.
Captured fixtures carry provenance and replay offline; live capture is a manual
step requiring Riela. Superseded Ask and flat bot CRUD are outside this scope.

### 4.2 Optional Aeneas Pure-Kernel Verification Boundary

While the mandatory CI/cutover gate relies on Lean 4 proofs + JSONL oracle + `proptest` + `storediff`, `noko` defines an explicit, **opt-in** **Aeneas** (`Charon` MIR -> `Aeneas` Lean 4) verification boundary for small, zero-`unsafe`, allocation-bounded pure Rust decision kernels where direct source-to-proof equivalence adds high security assurance:

- **Admissible Aeneas Kernel Subset** (strictly pure safe Rust: no `unsafe`, no `async`/Tokio, no `dyn Trait`, no interior mutability, no I/O):
  1. `noko_fsafe::path` in `crates/foundation/noko-fsafe/src/path.rs`.
  2. `noko_httpx::dispatch` and `noko_retry::jitter` in `crates/foundation/noko-httpx/src/dispatch.rs` and `crates/foundation/noko-retry/src/jitter.rs`.
  3. Stall decisions and policy in `crates/core/noko-runner/src/stall/decision.rs` and `crates/core/noko-workflow/src/model/policy.rs`.
  4. IP guards in `crates/services/noko-publicweb/src/address.rs` and `crates/plugins/web/core/src/ssrf.rs`.
  5. Scope selection in `crates/services/noko-graphql/src/authorization.rs`.

  The exact items and current extraction limitations are recorded in `formal/aeneas/kernels.toml`.
- **Explicit Non-Aeneas Boundary**: Async Tokio orchestration, `rusqlite` / SQLite WAL durability, POSIX syscalls (`rustix`/`libc`), HTTP/TLS/GraphQL stacks (`reqwest`/`hyper`/`axum`/`async-graphql`), GPUI rendering, and macOS AppKit/Swift helpers stay outside Aeneas and are verified via `noko-formal-harness`, fault injection, and cross-platform integration suites.
- **Execution Gate**: Opt-in via `mise run formal:aeneas` (`NOKO_FORMAL_AENEAS=1`) using pinned `charon`/`aeneas` toolchain revisions; never blocks standard Rust/Lean builds when Aeneas is not installed.

---

## 5. Cutover Verification & Release Readiness (`p10-cutover-verification.md`)

### 5.1 Automated Audit Engine (`crates/tooling/noko-audit`)

`noko-audit` runs as part of `mise run check` and enforces the exact completeness predicates formally proved in `formal/NokoSpec/Audit/TraceabilityCompleteness.lean`:

1. **Pinned Source Trees (`testdata/audit/trees.json`) & Independent Required-Set Derivation** (superseded by §5.3 `D-AUDIT-NO-UPSTREAM`: the upstream part is now the committed `testdata/audit/frozen-inventory.toml`, and no upstream tree is read; the text below is historical):
   - Records read-only upstream reference commits (`riela` `53f3a229`, `vemna` HEAD, and companion tool revisions) without executing Swift or Go builds in `noko` tests.
   - **`requiredIds` and `requiredDefectIds` are NEVER hand-supplied by the caller of `cutoverReady` and NEVER derived from consolidated summary prose**.
   - **`requiredIds` independent extraction**: `noko-audit` parses pinned upstream inventories directly: `riela/Package.swift` targets, `riela` `CLISurfaceEnumeration` + `command.md` §4–§5 leaf commands (every leaf subcommand including `voice listen`, `voice devices`, etc.), `riela/web/src/routes.ts` + `RielaWebAPIRouteTable` + `DesktopConnection.tsx` + `ServerLoginView.tsx` + `RemoteSwitcher.tsx`, `vemna/design-docs/references/riela-source/*.md`, and every concrete file in `vemna/impl-plans/{active,completed}/*.md` — explicitly including retained desktop host HTTP/GraphQL capability IDs from `p8-app-host-web.md` (`hostweb:loopback-listener`, `hostweb:browser-csrf-profile-auth`, `hostweb:machine-apikey-graphql`, `hostweb:config-graphql-chain`, `hostweb:api-v1-routes`, plus `hostweb:webview-asset-handler` mapped as `replaced`).
   - **`requiredDefectIds` independent extraction**: `noko-audit` parses each authoritative defect source directly: (1) `vemna/design-docs/user-qa/qa-upstream-findings.md` (`F1`–`F11`, `P1`–`P17`), (2) every `D21`-ruled row of `design-docs/specs/design-aiagents-acp.md` §6 (`W2-D21-01`..`W2-D21-10`, including `W2-D21-08` Codex `--ephemeral` thread-storage isolation), (3) `design-docs/specs/design-plugins-google-productivity.md` §5 (`D21-01`..`D21-12`), (4) `design-docs/specs/design-plugins-social-web-apple.md` §8 (`W4-D21-01`..`W4-D21-12`), (5) `design-docs/specs/design-workflow-runner.md` §12 (`U-P4-01`..`U-P4-10`), (6) `design-docs/specs/design-work-pkg-registry.md` §9 (`D21-W6-01`..`D21-W6-10`), (7) `design-docs/specs/design-server-cli-bots-ask.md` §11 (`U-P6-01`..`U-P6-11`, `U-P7-01`..`U-P7-13`), and (8) `design-docs/specs/design-gpui-desktop.md` §8 (`U-P8-01`..`U-P8-04`). Deleting a row from `defects.toml` or omitting a bullet in any summary cannot drop its independently required ID.
2. **Machine-Checked Traceability Ledger (`testdata/audit/traceability.toml`)**:
   - Every item in `requiredIds` MUST appear **exactly once** with a valid `Disposition` (`noDuplicateRowIds` AND `exactlyOneValidRow` enforced; both missing required IDs and duplicate row IDs fail `noko-audit`).
   - Binding **"Implemented & Verified" rule**: Any row marked `ported`, `replaced`, or `remediated` MUST name existing Rust target path(s), an owning plan file, and passing `cargo nextest` test identifier(s). Any row marked `excluded` MUST carry a typed `ExclusionReason` from the closed vocabulary (`kaiba`, `monja`, `cShim`, `tauriWailsWebView`, `deadAppKit`, `deprecatedAlias`, `appleStandaloneOnlyD16`, `deadGraphqlStub`, `supersededD25`, `deferredPhase8`), as ratified by D-P10-EXCL. The last two reasons are valid only for excluded rows.
   - **Mandatory Phase 10 Negative Regression Tests**: `p10-cutover-verification.md` tests that (a) deleting a single leaf CLI row (e.g., `cli:voice devices`) fails `noko-audit`, (b) deleting a single retained desktop HTTP host capability row (e.g., `hostweb:machine-apikey-graphql`) fails `noko-audit`, (c) duplicating any `TraceRow.id` fails `noko-audit`, (d) deleting a single `P`-series defect row (e.g., `P2`) from `defects.toml` fails `noko-audit`, and (e) deleting a single wave-specific defect row (e.g., `W2-D21-08`, Codex `--ephemeral`) from `defects.toml` leaves its independently required ID uncovered and fails `noko-audit`.
3. **Defect, Gap & Drift Registers (`testdata/audit/{defects,gaps,drift}.toml`)**:
   - Every ID in `requiredDefectIds` (`F1`–`F11`, `P1`–`P17`, and Wave 2–8 D21 defects) MUST appear **exactly once** in `defects.toml` with a valid `DefectRow` (`remediationRef` and `verifierRef` non-empty; `waivedByOwner` rows must cite an explicit owner decision ID in `remediationRef` and a tracking/verification reference in `verifierRef`).
   - Cutover sign-off requires **zero missing/duplicate required trace IDs**, **zero missing/duplicate required defect IDs**, **zero open `blocker` gaps**, **zero `pending` drift entries**, **zero invalid defect rows**, and passing formal/archtest/supply-chain gates.
4. **Automated Surface & Repository Gates (`noko-archtest`, `noko-release-units`, `noko-audit`)**:
   - **CLI / GraphQL / Plugin / Route bijection**: Compares live `noko --help` tree, `async-graphql` SDL, `noko-surface` catalog, `noko-plugin.toml` manifests, and `axum` routes against committed contracts.
   - **Zero forbidden leakage**: Grep/AST gates verify zero `"gateway"` in user-facing CLI/SDL/Homebrew/UI text (`D12`), zero `kaiba`/`monja` in production/example/doc trees, zero Apple workflow plugins (`D16`), zero ambient `std::env` outside `bins/*`, exact `unsafe_code` 5-crate boundary, zero Rust source file `>= 1,000` lines, and strict D20 plugin loose coupling + compile-time tier isolation via `cargo metadata`.
   - **Release catalog bijection**: Reconciles `packaging/homebrew/units.toml` <-> `bins/*` <-> rendered formulas/cask <-> `crates/plugins/*/noko-plugin.toml` (currently 25 units, 61 binaries, 60 formulas, 1 cask; `noko-app` rule in §5.2.2).
   - **Conformance & Containers**: All in-scope `examples/` workflow bundles pass validation + deterministic mock runs; `containers/` images build and pass `exit 125` sandbox isolation checks.
   - **Cross-Platform, Supply-Chain & Privacy**: `cargo build --workspace --locked`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo nextest run --workspace --locked` green on macOS (`darwin-arm64`) and Linux (`linux-arm64`/`linux-x64`, root and non-root); `mise run audit` (`cargo audit` + `cargo deny`) clean or triaged with finite expiry; `mise run formal:verify` & `NOKO_FORMAL_ORACLE=1` green; `gitleaks` clean; Git Email Privacy Gate verified across all outgoing refs; live-verification rows (`V1`-`V10`, gated behind `NOKO_TEST_LIVE_*` under `kinko exec`) recorded with dated results or explicit owner waivers.

### 5.2 Noko 0.1.0 Cutover Repair Contract (issue `local:noko-cutover-fix/p10-cutover@55efe24`)

Scope: restore the macOS cutover gates broken on `296390a`/`55efe24`. The `noko-audit`/`noko-parity` failures caused by the missing pinned `vemna` tree are an owner decision and are excluded; those tests are not edited, skipped or faked. (Superseded by §5.3 `D-AUDIT-NO-UPSTREAM`, which removes the upstream dependency.) `crates/desktop/**` and `bins/noko-app/**` are not edited. Evidence: `target/CUTOVER-FIX/run1/*.log`.

#### 5.2.1 JSON byte stability (`D-CUTOVER-JSON-ORDER`, group A)

`gpui` turns on `serde_json/preserve_order`. Any build that includes `noko-desktop` (every `--workspace` build) therefore changes `serde_json::Map` from key-sorted to insertion order. Binding rule, to be recorded in `impl-plans/records/p7-decisions.md`:

> Canonical, digest and wire JSON bytes are identical with and without `preserve_order`, and equal to the bytes the default (feature-off) build emits today.

How to apply it:

1. **Existing idiom only.** Call `serde_json::Value::sort_all_objects()` (already used in `noko-pkg`, `noko-registry`, `noko-session`, `noko-work`, `noko-distributed`) immediately before serializing, or the crate's existing canonicalizer (for example `noko_memory::digest::canonical_json`). No new crate or shared abstraction, and no dependency or feature change.
2. **Do not sort what is not sorted today.** A typed struct serialized directly emits declaration order in both modes; sorting it would change shipped bytes. For a struct that embeds `Value`/`Map` fields, sort only those embedded values. Code that already goes through `to_value`/`json!` is sorted today and gets a whole-value sort.
3. **Goldens, fixtures and expected strings do not change.** A golden that differs is a defect in the encoder. No data migration: feature-off bytes, the only shipped ones, stay valid. A sealed record written by a feature-on development build keeps failing closed.
4. **Never loosen a comparison or integrity check** (digest, checksum, `to_vec(decoded) != bytes`, stored-text equality). Make the bytes stable and keep the exact check. The one exception is the review-stage comparison, which has no digest and also accepts legacy key order under the contract below.

Sites established by reading the code (line numbers at `55efe24`):

| Site | Defect | Required behavior |
|---|---|---|
| `crates/sdk/noko-acp/src/wire.rs:230` `encode_message` | Frame relies on sorted `Map`; doc comment says the feature is off | Sort the frame value; correct the comment |
| `crates/core/noko-pkg/src/lockfile.rs:145` `canonical_bytes` | `to_value` then `to_vec`, unsorted | Sort |
| `crates/core/noko-registry/src/wfhistory/snapshots/bundle.rs:34` `canonical`; `wfhistory/inventory.rs:201` `bundle_digest` | Manifest bytes and bundle digest change. Also the cause of `noko-formal-harness` `interop_history` | Sort both |
| `crates/core/noko-store-sqlite/src/session.rs:402,769` review stage | Stage text holds `StepExecution` with three embedded `Value` fields in insertion order; a reloaded session is canonical-sorted, so the text comparison fails: "review stage is not publisher-owned" | Use one stage encoding for the write and for the expected side of both checks: typed field order kept, embedded values sorted (rule 2). Both checks share one comparison; see the review-stage contract below |
| `crates/core/noko-gitexec/src/transport_snapshot.rs:123`, `host_identity.rs:66` | Digest over `json!` with unsorted keys | Sort; digest equals the feature-off value |
| `crates/core/noko-store-sqlite/src/definition_apply/local.rs:109-110`; `crates/services/noko-server/src/workflow_ops/apply_dispatch.rs:29` `value_hash` | SHA-256 of an unsorted payload `Value` | Sort at both ends of the commitment |
| `crates/services/noko-server/src/builtin_execution/media/custody.rs:36` `fingerprint` | Cache identity digest over unsorted `Value` | Sort |
| `crates/tooling/noko-formal-harness/src/registry.rs` `write`; specialist storediff (`storediff/specialist.rs:436`) | Snapshot generator assumes sorted maps; JSON text stored in a `CanonValue` | Sort; `registry.json` bytes must not depend on the feature |
| `crates/plugins/youtube/write/src/caption.rs:43` (and `privacy.rs`, `upload.rs`, `subscriptions.rs` in that crate) | Provider request bodies | Sort |
| `crates/plugins/wrike/core/src/executor.rs:496,579` | `project=` form JSON. `mutations::test_updateproject_with_details` was listed under group E but is this defect | Sort |
| `crates/services/noko-server/src/overview.rs:71-72`, `application.rs:746` `json_response` | HTTP body order. `overview_is_actual_status_and_unconfigured_is_unavailable` was listed under group E but is this defect | Sort |
| `src/commands/search.rs:266` | CLI `--output json` hit keys | Sort |

Review-stage contract (`check_review_stage` and the conflict check at `session.rs:770-773`):

- **Write**: new rows use the stage encoding, which equals today's feature-off bytes. A check never rewrites a stored row, including a legacy one.
- **Accept**: the stored text equals the expected stage encoding, or differs from it **only** in the order of object members, at any depth, inside the embedded `input_snapshot`, `accepted_output` and `metadata` values. The second case is a legacy row from a feature-on build: it must resume without redispatch after a reopen and must not conflict on retry.
- **Reject** (not-owned, or a conflict): an absent, malformed or incomplete row, a duplicate key at any depth, an extra field, reordered top-level fields, or any other textual difference, including whitespace, number and escape spelling. An unreadable row is a mismatch, not a new error.
- **Mechanism constraint**: do not decide by `StepExecution` or plain `Value` equality. Both silently drop duplicate keys, and the former also drops extra fields and fills in omitted ones. Compare the raw JSON structure, detecting duplicates before any map is built. The result must not depend on `preserve_order`.
- **Unchanged**: schema, receipts, transactions, publisher and claimed-session ownership, digests and sealed records.

Regression tests, all in both lanes. The legacy row is literal text with non-sorted embedded keys, stored before the check runs; generating it with the repaired writer would not reproduce the defect.

| Test | Required result |
|---|---|
| `noko-store-sqlite`, names containing `review_stage`: legacy row, `check_review_stage` after reopening the store | Owned; stored text unchanged |
| Same crate: legacy row, then save the same stage again | No conflict; stored text unchanged |
| Same crate: each reject shape above, against both checks (an absent row applies to `check_review_stage` only) | Not-owned; conflict |
| Same crate: new stage whose embedded values were built in non-sorted order | Stored text equals the fixed feature-off bytes |
| `noko-runner` `checked_publisher_receipt_survives_sqlite_reopen_and_replays`, extended so one interrupted review has a legacy stage row before the reopen | Resumes and publishes with no new dispatch; the existing foreign-stage rejection still holds |

Completeness check before editing: enumerate every production (non-test) JSON emitter that can serialize a `Value`, `Map` or `json!` value: direct `serde_json::{to_vec,to_string,to_writer,*_pretty}` and `Value::to_string`/`Display` calls, and serializers reached through wrappers (response types, request-body helpers, typed structs with embedded values). Judge the payload **at every depth**: an array or single-key object that contains or can contain a multi-key object counts, and a dynamic `Value` is assumed to. Classify each one in the implementation plan:

- **Integrity**: bytes are hashed, signed, checksummed, or compared with stored bytes. Fix all of them.
- **Wire**: bytes leave the process (provider request, HTTP/ACP/mesh response, documented CLI JSON). Fix them, preferably at the shared emitter.
- **Out of scope**: no order-sensitive map at any depth (fully typed, or every object statically has at most one key); diagnostics; bytes only re-parsed by Noko and never compared. Record, do not edit.

Verification is two lanes for each affected test: `-p <crate>` and `-p <crate> -p noko-desktop`. A passing feature-off lane alone is not evidence, because the defect cannot occur there. An Integrity site with no covering test gets one fixed-bytes or fixed-digest assertion whose expected value comes from the feature-off build.

#### 5.2.2 Release catalog (group B)

`noko-app` is exempt from the source-count check only while `bins/noko-app` does not exist. When the directory exists it is the single source, and the normal rules apply: source count exactly 1 and a directory owned by exactly one unit. Live counts become 25 units, 61 binaries, 60 formulas, 1 cask, **60** `bins/` directories (was 59) and 21 plugin manifests. Tests cover both states: live tree with the directory, and an isolated fixture with it removed, which still reconciles with 59 directories.

#### 5.2.3 Supply chain (group C)

Cause: `deny.toml` ignores `RUSTSEC-2026-0543`/`0555`, but `dependencies.md` §3.3 has no rows for them. Rows alone would then fail as `unreferenced triage`, because the gate's `cargo audit --json` reads `.cargo/audit.toml`, which hides the same two advisories.

- Add the two `accept` rows specified in [dependencies.md](dependencies.md) §3.2, carrying the approval and the `2027-03-07` expiry of `D-OWNER-1.0-RESOLUTIONS` item 6.
- In `mise-tasks/p10/supply-chain`, run the triage scan **without** audit suppressions: `cargo audit --json --no-fetch --file <repo>/Cargo.lock` from an empty temporary directory. Fail if the report's `settings.ignore` is not empty, so a user-level config cannot hide anything. This strengthens the gate: a vulnerability hidden by `.cargo/audit.toml` now needs a triage row. The preceding `mise run audit` is unchanged.
- `.cargo/audit.toml` and `deny.toml` are owner-edited and are not changed. Every existing check (exact IDs, reason, expiry, ignore set equal to accepted set, no unmatched vulnerability) stays.
- Transitive unmaintained notices in the log need no ignore: they are warnings to `cargo audit`, and `cargo deny` reports `advisories ok`.
- If the unsuppressed scan reports any other vulnerability, stop and ask the owner; do not add an acceptance.

#### 5.2.4 Formal snapshot (group D)

- The `AuditFixture`/`AuditFixturePrivate` errors are expected output: `formal/scripts/audit-fixture.sh` requires both fixtures to fail, and the run ended with `audit_violations=none`.
- `live_registry_matches_snapshot` is genuine drift, not key order: it compares typed entries, and the formal gates build without `noko-desktop`. Commit `296390a` added a fifth `Runtime.PkgRegistryResolve/resolveWorkflow` example but left `testdata/formal/registry.json` at `examples: 4`.
- Repair: build the oracle, run `noko-formal-vectors update-registry`, then `update-manifest` (the snapshot is a manifest input). The only accepted `registry.json` change is that count, 4 to 5. Any other difference stops the repair until explained.
- `tier1 replay_available_vectors` timed out at 600 s during the loaded run; treat it under §5.2.5. Do not raise the timeout.

#### 5.2.5 Remaining failures (group E)

Run each test alone (`CARGO_BUILD_JOBS=4`, `--profile low-mem`) in both lanes. Log every attempt, including failed ones, with command, exit status, log path and host load average. A failure is **repeatable** when the test fails twice in a row in the same lane; rerun once after any first failure. Apply the first matching row:

| Outcome | Disposition |
|---|---|
| Repeatable failure feature-on only, with a logged feature-off pass | Group A defect: fix under §5.2.1. Closes when both lanes pass after the fix |
| Any other repeatable failure | Deterministic: find the root cause and fix it without weakening the test, timeout or budget. Closes when both lanes pass after the fix |
| No repeatable failure, and at least one logged isolated pass in **each** lane | Closed as load flake. No change |
| Anything else (mixed results, a lane without a pass, a lane not run) | **Open.** A pass in one lane never closes the other. Rerun until a row above applies; report it as unmet if it stays open |

Starting hypotheses, to be confirmed by those runs:

- **Likely group A**: `noko-runner` `rerun_review_findings` and the two `noko` `cross_workflow::coverage` review-gate tests (review stage, §5.2.1); `noko-adapter` `git_commit_host` (gitexec digests).
- **Likely load**: `Elapsed`/`Timeout`/deadline panics in `proc_lineexchange`, `codex_driver` session, `bot_host`, `task_pool`, `noko-publicweb` page budget and `tier1`; `autonomy_serve_tests`; mesh `transport` (`WriteZero` instead of `TimedOut`).
- **Open**: the two web-collect tests (`plugin process failed`), `noko-notion-reader` `wire_tests`, `run_apple_container` positive, `noko-server` `legacy_riela_headers_are_not_honored`.

`perf_budgets` is the exception to the generic command. The benchmark is `#[ignore]`d, so a plain filter skips it, and `mise run p10:perf` builds with `--release`, which this run forbids. Per lane:

- **Binary**: an already available release `noko`, built from the commit under test with that lane's package set (`-p noko`, or `-p noko -p noko-desktop`). Record its path, SHA-256, source revision and build command. A dev binary, or one from another revision (including the baseline `296390a` build), is not evidence.
- **Run**, with `NOKO_PERF_BIN` and `NOKO_PERF_OUT` set to that lane's binary and its own report path:

  `CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true NOKO_PERF_BIN=<bin> NOKO_PERF_OUT=<report> mise exec -- cargo nextest run --profile low-mem --locked --offline -p noko [-p noko-desktop] --run-ignored only -E 'binary(perf_budgets) & test(=performance_budgets)' --test-threads 1`

- **Pass**: the log shows exactly one test executed and passed with exit 0, and the report holds complete observations within the unchanged budgets. A skipped or zero-test run is not a pass.
- **No suitable binary**: the item stays open and unverified. A fresh release build needs the owner decision in [pending-cutover-performance-evidence.md](../user-qa/pending-cutover-performance-evidence.md).

#### 5.2.6 Acceptance

| Group | Pass condition |
|---|---|
| A | Every listed test, plus the group E tests reclassified here, passes in both lanes; goldens unchanged |
| B | `cargo nextest run -p noko-release-units --test cutover_bijection` passes |
| C | `mise run p10:supply-chain` exits 0 with `.cargo/audit.toml` and `deny.toml` unchanged |
| D | `mise run formal:verify` and `NOKO_FORMAL_ORACLE=1 mise run formal:test` pass; the earlier run stopped with 51 of 260 tests unrun, so later failures are possible |
| E | Each test is closed under §5.2.5: a fix verified in both lanes, or a load flake with a logged isolated pass in each lane. An open item, or `perf_budgets` without valid binaries, does not satisfy this row |
| All | `cargo fmt --check` and per-crate `cargo clippy --all-targets --locked -- -D warnings` pass; local commit on `fix/cutover-0.1.0` after the Git Email Privacy Gate; no push |

### 5.3 Upstream-Free Audit (`D-AUDIT-NO-UPSTREAM`, owner, 2026-12-12)

Owner decision: "Noko does not need this; it is enough that Riela's features are ported to Noko and improved." The owner deleted the `vemna` checkout on purpose. This section supersedes §5.1 item 1 (pinned trees, revision pinning, source extraction) and the §5.2 sentence that excluded the `noko-audit`/`noko-parity` upstream failures. §2 and §3 stay as the historical record of the port.

#### 5.3.1 What is removed

- `testdata/audit/trees.json`, `PinnedTrees`/`TreePin`, `resolve_tree_roots`, `verify_pins`, `resolve_git`, `verify_tree_with_git`. Nothing in `noko-audit` or `noko-parity` runs `git` against, or reads files from, `vemna`, `<VEMNA_ROOT>`, `tmp/upstream`, or a pinned `riela` source tree.
- Upstream source parsers that exist only to read those trees: `inventory.rs` (`partial_vemna_inventory`, `package_targets`, `voice_commands`), the Swift action extractors in `cli.rs` (`enum_cases`, `direct_family_actions`, `nested_family_actions`, `router_names`, `other_family_actions`, `reconcile_router`, `cache_gateway_actions`, `manual_actions`), the `routes.rs` and `connections.rs` upstream parsers, the `vemna` `qa-upstream-findings.md` read, and the `noko-parity` `RielaAddons.swift` read. Parsers of noko's own `design-docs/specs/command.md` (`documented_commands`, `documented_units`, `command_cell`) stay.
- Tests that only check upstream trees: the `cli.rs` `pinned_*` modules (`manual_tests`, `tests`, `nested_tests`, `other_tests`, `router_tests`, `coverage_tests`) and `io::tests::pinned_sources_yield_all_defect_families`. A parser's non-pinned unit tests go with the parser when it is deleted.
- CLI flags: `noko-audit check` and `noko-audit skeleton` drop `--trees`, `--vemna-root` and `--search-path` (the search path only resolved `git`). `noko-parity coverage` and `noko-parity baseline verify` drop `--vemna-root`. `emit-inventory` takes `ROOT features|plugins`. The binaries use `.` as the noko root, as the removed `trees.json` `"noko": "."` did. Library code still takes the root as a parameter and reads no `std::env`.

#### 5.3.2 Frozen required inventory (`testdata/audit/frozen-inventory.toml`)

The upstream-derived part of `requiredIds` becomes a committed, reviewed artifact. It is never regenerated from upstream.

```toml
schema = 1
decision = "D-AUDIT-NO-UPSTREAM"
frozen_at = "<noko commit the snapshot was taken from>"
riela_revision = "53f3a229bb03d7950df28ec8749c1f98c2635b47"
vemna_revision = "515c89c129a340a0c0ff8cebf3b03c4577e4d6e8"
ids = ["binary:...", "cli:...", "..."]      # sorted, unique
addons = ["riela/array-batch", "..."]        # sorted, unique; feeds parity D20 reconcile
surface_cli = ["cli:...", "..."]             # sorted, unique; every baseline cli: ledger ID (DD-11)
```

- **One-time content**: `ids` is every `[[row]].id` in `testdata/audit/traceability.toml` and `testdata/audit/traceability/*.toml` at `ea2b038`, minus the IDs the live noko-side extraction derives (documented commands, documented units, `cli:version`). `addons` is every `addon:<name>` ID in `testdata/parity/inventory/plugins.toml`. The original pins move into the header as history only and are not checked against any tree.
- **Fail-closed loader** (`noko-audit` library): error on a missing file, a TOML parse error, an unknown field, `schema != 1`, `decision != "D-AUDIT-NO-UPSTREAM"`, a revision that is not 40 lowercase hex, an empty `ids` or `surface_cli`, duplicate or unsorted entries in `ids`, `addons` or `surface_cli`, or a `surface_cli` entry that does not start with `cli:`.
- **Required set**: `requiredIds = frozen.ids ∪ frozen.surface_cli ∪ live noko-side IDs`, sorted and unique. The surface check (DD-11) runs on `frozen.surface_cli` against the live documented commands. Dropping a baseline command or action from `command.md` without an exclusion therefore still fails, and its ledger row stays required.
- **Independent expected CLI surface (DD-11).** `frozen-inventory.toml` carries one more field, `surface_cli`. It holds every `cli:` ledger row ID at the `ea2b038` baseline, so it includes documented commands and the twelve `cli:workflow definition {history,show,diff,update,update-prompt,restore,undo,redo,import,export,prune,purge-history}` IDs. It is fixed at seed time and does not depend on later `command.md` edits.
  - `surface_missing` input = `frozen.surface_cli`. The documented side = the `cli:` part of `live_noko_ids` (documented commands from §4 and `cli:version`), with the existing rename map and `LEGACY_CLI_EXCLUSIONS`. A non-empty result fails with `unmapped upstream CLI commands: [...]`, which names each missing ID.
  - `<action>` rows are covered on the documented side by the existing parser: `cli.rs` `documented_commands` expands `` `workflow definition <action> <workflow>` `` (command.md §4) from the same row's `Actions:` code span and fails closed when that span is missing or malformed. Keep this expansion and its noko-only unit test `document_tests::pinned_command_document_expands_aliases_and_actions` unchanged.
  - Strictness: removing a valid action (for example `update-prompt`) from the `Actions:` span leaves the span parseable. The ID drops out of the live documented set but stays in `surface_cli`, so extraction fails and names `cli:workflow definition update-prompt`. A `surface_cli` entry that is never documented fails the same way.
  - The check stays this strict without new `LEGACY_CLI_EXCLUSIONS` entries or a warning mode. A new noko command needs no frozen edit, because the live set covers it.
  - Seed rule: `surface_cli_expected` = the `cli:` subset of the included `[[row]].id` values in `<B>` (the same fixed export as `expected`). It never reads the candidate. The `ids` and `addons` seed rules are unchanged.
  - Loader rule: `surface_cli` must be non-empty, sorted and unique, and every entry must start with `cli:`.
  - Expected seed-time result: `frozen.surface_cli == surface_cli_expected`, and zero unmapped IDs against the baseline and current `command.md`.
- **Seed equality check** (closes the freeze-omission gap; runs once, at seed time). The zero-missing audit only measures ledger coverage of the required set it receives, so an ID left out of `ids` would not show up there. A separate exact check therefore compares the candidate with a seed computed independently from the fixed `ea2b038` baseline:
  - **Fixed baseline export.** The seed inputs come from the Git object, never the working tree: `mkdir -p target/CUTOVER-FIX/run3/seed-baseline && git archive --format=tar --output=target/CUTOVER-FIX/run3/seed-baseline.tar ea2b03859149a0cd46abc4326803418ca1968ba8 testdata/audit/traceability.toml testdata/audit/traceability testdata/parity/inventory/plugins.toml design-docs/specs/command.md && tar -xf target/CUTOVER-FIX/run3/seed-baseline.tar -C target/CUTOVER-FIX/run3/seed-baseline && tar -tf target/CUTOVER-FIX/run3/seed-baseline.tar > target/CUTOVER-FIX/run3/seed-baseline.list`. Untracked or modified working-tree fragments cannot enter it. This one-time seeding step reads noko's own history, never an upstream tree. No routine gate reads Git history.
  - `expected` = the set of `[[row]].id` values in `<B>/testdata/audit/traceability.toml` and `<B>/testdata/audit/traceability/*.toml`, minus `live_noko_ids(<B>)`. Here `<B>` is the extracted export, and `live_noko_ids` parses `<B>/design-docs/specs/command.md` (documented commands, documented units, `cli:version`). `addons_expected` = every `addon:<name>` in `<B>/testdata/parity/inventory/plugins.toml`, with the prefix stripped. Neither set reads the candidate inventory.
  - Pass only when `frozen.ids == expected`, `frozen.addons == addons_expected` and `frozen.surface_cli == surface_cli_expected` (DD-11). On failure, report `missing_from_frozen` (expected but absent) and `unexpected_in_frozen` (present but not expected), each sorted.
  - **Seed-time test**: `frozen_inventory_equals_baseline_seed` in `crates/tooling/noko-audit/tests/audit_success.rs`, marked `#[ignore]`. It takes `<B>` from the `NOKO_AUDIT_SEED_BASELINE` env var; test code may read env, library code may not. It fails if the var is unset or `<B>` lacks the four inputs. Command: `NOKO_AUDIT_SEED_BASELINE=$PWD/target/CUTOVER-FIX/run3/seed-baseline CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 TMPDIR=<abs path under target/> mise exec -- cargo nextest run --profile low-mem -p noko-audit --test audit_success --run-ignored only -E 'test(frozen_inventory_equals_baseline_seed)'`. Log: `target/CUTOVER-FIX/run3/frozen-seed.log`, with exit status. The same run is repeated with an untracked `testdata/audit/traceability/zz-seed-probe.toml`, holding one valid row whose ID live extraction does not supply, present in the worktree. It must give the identical pass and empty diffs, which shows that a working-tree-only fragment cannot change the expected seed. The probe file is then deleted. Log: `target/CUTOVER-FIX/run3/frozen-seed-probe.log`.
  - **Routine tests** (not ignored; part of the `extraction` gate, whose command is unchanged) exercise the same comparison helper on controlled in-memory inputs, never on the real ledgers:
    - `frozen_seed_check_accepts_intact_seed`: equal sets pass with both diffs empty.
    - `frozen_seed_check_rejects_one_omitted_cli_id`: removing one `cli:` ID that the live set does not supply fails, with exactly that ID in `missing_from_frozen` and an empty `unexpected_in_frozen`.
    - `frozen_seed_check_rejects_extra_id`: an extra ID fails and appears in `unexpected_in_frozen`.
    - `required_workflow_definition_action_missing_from_docs` (DD-11): run `extract_required_ids` with the committed frozen inventory on a temp noko root holding a copy of `design-docs/specs/command.md`. The intact copy is Ok. A copy with only `update-prompt` removed from the `workflow definition` `Actions:` span (the ledger row is untouched) is Err, and the error names `cli:workflow definition update-prompt`. Log: `target/CUTOVER-FIX/run3/ANU-B-workflow-surface.log`.
  - The comparison helper is test code in that file. It adds nothing to the library API.
  - **After seeding, no lockstep.** Routine gates do not compare the real ledgers with the frozen inventory. A valid new ledger row needs no edit to `frozen-inventory.toml`, because extra rows are not required IDs. Deleting the ledger row of a frozen ID still fails `audit-check` (`missing_ids`), and `ledger_negative` (`missing_voice_devices`, `missing_machine_apikey`) keeps covering this. The frozen inventory itself changes only through a reviewed edit under this decision.
  - The existing zero-missing and zero-duplicate `audit-check` gate stays a separate check and is unchanged.
- **Required defects**: `F1`–`F11` and `P1`–`P17` become constants. The noko design-doc defect sources (eight files and sections, §5.1 item 1) are still parsed live, without change.
- **`noko-parity`**: `inventory::required_ids(root)` = `noko_audit::extract_required_ids(root, &frozen)` (that is, `ids ∪ surface_cli ∪ live`, the same set it consumed before) filtered by the existing `in_scope`, plus `runtime_ids` and `noko::extract` (unchanged), plus `addon:` IDs from frozen `addons` after `reconcile_d20` against `catalog/data.rs` (unchanged). In baseline `observed()`, the riela `inventory_rev` becomes the frozen `riela_revision`, not a `git rev-parse` on a pinned tree. The riela binary `source_rev` probe (`git -C ../riela`) is runtime-parity provenance for the recorded riela binary. It is not an upstream-source audit, so it is unchanged.

#### 5.3.3 What stays at full strength

Ledger parsing and fragment consistency, duplicate and missing row/defect detection, the "Implemented & Verified" target/plan/test evidence rule, waivers, gaps and drift, gate-log evidence, matrix and signoff validation, and theorem/Lean-vector correspondence all stay. `AuditSnapshot`, `cutover_ready`, `surface_missing` and the Lean model (`SourceOrigin` keeps `vemna` as a ledger label) do not change, so `formal/**`, `testdata/audit/lean-vectors.jsonl` and `theorems.toml` stay unchanged and `formal:verify` is not required.

Test re-fixturing, with no case weakened:

| Test | Disposition |
|---|---|
| `tests/support` `Fixture` | Holds the repo root and the frozen inventory instead of `PinnedTrees`; ledger copy and hash guard unchanged |
| `audit_success` (extraction gate) | Asserts that the frozen inventory plus the live IDs contain `cli:voice listen`, `cli:voice devices`, the five retained `hostweb:*` IDs and `hostweb:webview-asset-handler`, with no duplicates; the synthetic-removal case still fails; adds the three routine seed-comparison tests and the ignored seed-time test (§5.3.2) |
| `ledger_negative` | Every case kept and still red on its mutation. `missing_source_tree_is_error` becomes `missing_frozen_inventory_is_error`. `malformed_inventory_is_error` targets the frozen file (parse error, duplicate ID, unsorted, wrong `decision`). `baseline_matches_committed_registers` and `nonexistent_ported_target` are unchanged in intent |
| `ledger_io` (3 tests) | Kept; re-fixtured only |
| `noko-parity` `coverage_negative`, `coverage_filters` | Re-fixtured on `required_ids(root)`; `coverage_filters` no longer symlinks a riela tree from `vemna/tmp/upstream` |

#### 5.3.4 Gates, scripts and records

- `mise-tasks/p10/cutover`: delete the `vemna_root`/`audit_root_args` block. `audit-check` becomes `"$bin" check --ledgers testdata/audit --nextest-list "$out/nextest-list.json" --matrix testdata/audit/matrix.toml --root "$out" --head "$rev" --decisions target/IMPL-07/p7-decisions.md`, keeping the same `env HOME=... NOKO_STATE_DIR=...` prefix. `testdata/audit/matrix.toml` `audit-check.command` is updated to the byte-identical string. `signoff.toml` is unsigned, so no digest changes. Gate IDs, the `extraction` command and the other gates are unchanged.
- `scripts/lima/provision.sh` drops `--vemna` and the `vemna` sync, and `scripts/lima/README.md` matches. `scripts/p10/test-data-path-hygiene.py` drops its `trees.json`/`<VEMNA_ROOT>` handling. `crates/tooling/noko-parity/README.md` drops `--vemna-root`.
- `impl-plans/records/p7-decisions.md` records `D-AUDIT-NO-UPSTREAM` with the owner quote. `--decisions target/IMPL-07/p7-decisions.md` is not changed. It is a gitignored working copy, so standalone gate runs first copy `impl-plans/records/p7-decisions.md` to that path.

#### 5.3.5 Acceptance

| Check | Pass condition |
|---|---|
| No upstream reads | `git grep -n -E 'tacogips/vemna|\.\./vemna|VEMNA_ROOT|tmp/upstream|trees\.json' -- crates/tooling scripts mise-tasks mise.toml testdata/audit` has no hits outside the `frozen-inventory.toml` header comment and historical ledger notes |
| Tests | `CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 TMPDIR=<abs path under target/> mise exec -- cargo nextest run --profile low-mem -p noko-audit -p noko-parity` passes with no `vemna` checkout |
| Gates | `audit-suite`, `extraction`, `ledger-negative`, `theorem`, `audit-vectors`, `audit-build` and `audit-check` from `mise-tasks/p10/cutover` each exit 0 when run alone; `audit-check` reports zero missing or duplicate IDs |
| Seed equality (one-time) | The §5.3.2 `git archive` export and listing are produced (`seed-baseline.tar`, `seed-baseline.list`). The ignored `frozen_inventory_equals_baseline_seed` passes against the export with both diff lists empty (`target/CUTOVER-FIX/run3/frozen-seed.log`), and passes identically with the untracked probe fragment present (`frozen-seed-probe.log`). Each log is complete and records its exit status. Routine `-E 'test(frozen_seed_check_)'` tests pass, including the one-omitted-`cli:`-ID rejection. The `audit-check` zero-missing/zero-duplicate result is reported separately |
| Lint | `mise exec -- cargo fmt --check`; `mise exec -- cargo clippy -p noko-audit -p noko-parity --all-targets --locked -- -D warnings` |
| Size | Every touched `.rs` stays under 1,000 lines |

---

## 6. Lean 4 Formal Specification (`formal/NokoSpec/Audit/TraceabilityCompleteness.lean`)

Wired via `formal/NokoSpec/Audit.lean` and `formal/NokoSpec.lean`. Compiles cleanly under Lean 4.36.0 (`-DwarningAsError=true`), zero `sorry`, zero `admit` (avoid naming functions `admit`), Lean core + `Std` only.

### 6.1 Executable Domain Model

- `SourceOrigin := riela | vemna | both`
- `AuditCategory := subsystem | cliCommand | workflowFeature | officialPlugin | desktopView | upstreamDefect`
- `Disposition := ported | replaced | remediated | excluded`
- `ExclusionReason := kaiba | monja | cShim | tauriWailsWebView | deadAppKit | deprecatedAlias | appleStandaloneOnlyD16 | deadGraphqlStub | supersededD25 | deferredPhase8` (D-P10-EXCL; the last two reasons apply only to excluded rows)
- `TraceRow { id : String, origin : SourceOrigin, category : AuditCategory, disposition : Disposition, exclusionReason : Option ExclusionReason, rustTargets : List String, planRef : Option String, testEvidence : List String, leanSpec : Option String }`
- `DefectStatus := remediated | waivedByOwner`, `DefectRow { id, upstreamRef : String, status : DefectStatus, remediationRef, verifierRef : String }`
- `GapSeverity := blocker | major | minor`, `GapStatus := open | fixed | accepted`, `GapRow { id : String, severity : GapSeverity, status : GapStatus }`
- `DriftStatus := pending | adopted | ignored`, `DriftRow { tree : String, status : DriftStatus }`
- `AuditSnapshot { requiredIds : List String, requiredDefectIds : List String, rows : List TraceRow, defects : List DefectRow, gaps : List GapRow, drifts : List DriftRow, formalClean, archtestClean, supplyChainClean : Bool }`
- Pure decision functions:
  - `validTraceRow : TraceRow -> Bool`
  - `validDefectRow : DefectRow -> Bool` (requires non-empty `id`, `upstreamRef`, `remediationRef`, and `verifierRef`; for `waivedByOwner`, `remediationRef` carries the owner decision reference)
  - `countRowsFor (rows : List TraceRow) (reqId : String) : Nat`
  - `noDuplicateRowIds (rows : List TraceRow) : Bool` (every `r ∈ rows` has `countRowsFor rows r.id == 1`)
  - `exactlyOneValidRow (rows : List TraceRow) (reqId : String) : Bool` (`countRowsFor rows reqId == 1 && (rows.filter (fun r => r.id == reqId && validTraceRow r)).length == 1`)
  - `allRequiredCovered (requiredIds : List String) (rows : List TraceRow) : Bool` (`requiredIds.all (exactlyOneValidRow rows)`)
  - `countDefectsFor (defects : List DefectRow) (defId : String) : Nat`
  - `noDuplicateDefectIds (defects : List DefectRow) : Bool` (every `d ∈ defects` has `countDefectsFor defects d.id == 1`)
  - `exactlyOneValidDefectRow (defects : List DefectRow) (defId : String) : Bool` (`countDefectsFor defects defId == 1 && (defects.filter (fun d => d.id == defId && validDefectRow d)).length == 1`)
  - `allRequiredDefectsCovered (requiredDefectIds : List String) (defects : List DefectRow) : Bool` (`requiredDefectIds.all (exactlyOneValidDefectRow defects)`)
  - `hasOpenBlocker (gaps : List GapRow) : Bool`
  - `hasPendingDrift (drifts : List DriftRow) : Bool`
  - `cutoverReady : AuditSnapshot -> Bool` (conjunction of `noDuplicateRowIds snap.rows`, `allRequiredCovered snap.requiredIds snap.rows`, `noDuplicateDefectIds snap.defects`, `allRequiredDefectsCovered snap.requiredDefectIds snap.defects`, `snap.defects.all validDefectRow`, `!hasOpenBlocker snap.gaps`, `!hasPendingDrift snap.drifts`, `snap.formalClean`, `snap.archtestClean`, `snap.supplyChainClean`)
  - `surfaceMissing (upstream got : List String) (rename : String -> String) (excluded : List String) : List String`

### 6.2 Mandatory Substantive Theorems

1. `valid_ported_row_has_targets_plan_and_tests`: Whenever `validTraceRow r = true` and `r.disposition ≠ .excluded`, `r.rustTargets ≠ [] ∧ r.planRef.isSome = true ∧ r.testEvidence ≠ []`.
2. `valid_excluded_row_requires_reason`: Whenever `validTraceRow r = true` and `r.disposition = .excluded`, `r.exclusionReason.isSome = true`.
3. `cutover_ready_implies_unique_valid_disposition`: Whenever `cutoverReady snap = true`, for every `req ∈ snap.requiredIds`, `countRowsFor snap.rows req = 1` AND there exists `r ∈ snap.rows` with `r.id = req ∧ validTraceRow r = true` (zero omissions and zero duplicate rows).
4. `missing_required_id_prevents_cutover`: If there exists `req ∈ snap.requiredIds` with `countRowsFor snap.rows req = 0`, then `cutoverReady snap = false`.
5. `duplicate_row_id_prevents_cutover`: If there exists `r ∈ snap.rows` with `countRowsFor snap.rows r.id ≠ 1` (e.g., `>= 2`), then `cutoverReady snap = false`.
6. `missing_required_defect_prevents_cutover`: If there exists `defId ∈ snap.requiredDefectIds` with `countDefectsFor snap.defects defId = 0` (even when every present row in `snap.defects` satisfies `validDefectRow`), then `cutoverReady snap = false`.
7. `duplicate_defect_id_prevents_cutover`: If there exists `d ∈ snap.defects` with `countDefectsFor snap.defects d.id ≠ 1`, then `cutoverReady snap = false`.
8. `unresolved_defect_prevents_cutover`: If there exists `d ∈ snap.defects` with `validDefectRow d = false` (empty `remediationRef` or empty `verifierRef`), then `cutoverReady snap = false`.
9. `open_blocker_prevents_cutover`: If there exists `g ∈ snap.gaps` with `g.severity = .blocker ∧ g.status = .open`, then `cutoverReady snap = false`.
10. `pending_drift_prevents_cutover`: If there exists `d ∈ snap.drifts` with `d.status = .pending`, then `cutoverReady snap = false`.
11. `failed_gate_prevents_cutover`: If `snap.formalClean = false ∨ snap.archtestClean = false ∨ snap.supplyChainClean = false`, then `cutoverReady snap = false`.
12. `surface_diff_empty_iff_complete`: `surfaceMissing up got ren excl = [] ↔ ∀ u ∈ up, u ∈ excl ∨ ren u ∈ got`.

---

## 7. Master Execution Schedule (`impl-plans/SCHEDULE.md`) & Phase 9-10 Plan Partitioning

`impl-plans/SCHEDULE.md` sequences all 46 Rust implementation plans into dependency-ordered execution waves **after** the Global `D17`/`D21` Planning Closure Gate (merging Waves 6, 7, and 8 to `main` and verifying all 52 Lean modules):

- **Pre-Implementation Closure Gate (`GATE-0`, Runnable Before Phase 0 Using Planning-Scope Lean 4.36.0 Toolchain)**:
  1. Merge `plan/wave6-work-pkg-registry`, `plan/wave7-server-cli-bots-ask`, and `plan/wave8-gpui-schedule-cutover` to `main`, reconcile `W3-AMEND-01` (`55 -> 59` binaries), and resolve the owner-scope `W8-REC-06` baseline prerequisite below (resolved 2026-12-02).
  2. Run **Check C (Build + Proof-Placeholder & Prohibited-Attribute Source Scans)** (fails immediately on failed `cd`, failed `lake build`, forbidden match, or scanner error `>= 2`):
     ```bash
     set -euo pipefail
     cd formal
     lake build
     if grep -rnE '\bsorry\b' NokoSpec NokoSpec.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
     if rg -n --glob '!Routine.lean' '\badmit\b' NokoSpec NokoSpec.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
     if rg -n '@\[.*(implemented_by|extern).*\]|^\s*(private\s+)?axiom\b|^\s*unsafe\b' NokoSpec NokoSpec.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
     ```
  3. Run **Check A + Check B (Complete Runnable Strict `GATE-0` Lean 4.36.0 Environment Meta-Audit)**:
     ```bash
     cd formal && lake env lean --stdin <<'EOF'
     import Lean
     import NokoSpec

     open Lean in
     #eval show MetaM Unit from do
       let env ← getEnv
       let allowed : List Name := [`propext, `Classical.choice, `Quot.sound]
       let mut checked : Nat := 0
       let mut bad : Array String := #[]
       for (name, cinfo) in env.constants.map₁.toList ++ env.constants.map₂.toList do
         if name.getRoot == `NokoSpec && !name.isInternal && !name.isInternalDetail then
           let s := name.toString
           let isCtorIdx := s.endsWith ".ctorIdx" || s.endsWith ".ctorIdx._impl"
           if !isCtorIdx then
             checked := checked + 1
             if cinfo.isUnsafe then
               bad := bad.push s!"unsafe: {name}"
             if isExtern env name then
               bad := bad.push s!"extern: {name}"
             if let some impl := Compiler.getImplementedBy? env name then
               bad := bad.push s!"implemented_by: {name} -> {impl}"
             match cinfo with
             | .axiomInfo _ =>
               bad := bad.push s!"custom_axiom: {name}"
             | .thmInfo _ =>
               let axs ← collectAxioms name
               for ax in axs do
                 if !allowed.contains ax then
                   bad := bad.push s!"disallowed_axiom: {name} uses {ax}"
             | _ => pure ()
       if bad.isEmpty then
         IO.println s!"GATE-0 STRICT PASS: checked {checked} NokoSpec declarations, 0 violations"
       else
         throwError (String.intercalate "\n" bad.toList)
     EOF
     ```
     - **Historical baseline behavior prior to `W8-REC-06` resolution (resolved 2026-12-02)**: Exits **non-zero** (`exit 1`) solely on the three preexisting Wave 4 `bv_decide` theorems in `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean:228-264` (`disallowed_axiom` for `._native.bv_decide.ax_1_6` and `._native.bv_decide.ax_1_7`), with zero `sorryAx`, zero `@[implemented_by]`, zero `@[extern]`, and zero `unsafe` violations. `GATE-0` passes only after `W8-REC-06` is explicitly resolved under owner authorization.
  4. Verify **Check B Scoped Executable-Replacement Negative Fixture** (placed inside audited namespace `NokoSpec.AuditFixture`, iterating BOTH `map₁` and `map₂` identically to Step 3; MUST exit **non-zero**):
     ```bash
     cd formal && lake env lean --stdin <<'EOF'
     import Lean

     namespace NokoSpec.AuditFixture
     def implementation : Nat := 1
     @[implemented_by implementation] def model : Nat := 0
     theorem model_zero : model = 0 := rfl
     end NokoSpec.AuditFixture

     open Lean in
     #eval show MetaM Unit from do
       let env ← getEnv
       let axs ← collectAxioms `NokoSpec.AuditFixture.model_zero
       IO.println s!"Check A axioms on model_zero: {axs.toList}"
       let mut bad : Array String := #[]
       for (name, cinfo) in env.constants.map₁.toList ++ env.constants.map₂.toList do
         if name.getRoot == `NokoSpec && !name.isInternal && !name.isInternalDetail then
           let s := name.toString
           if !s.endsWith ".ctorIdx" && !s.endsWith ".ctorIdx._impl" then
             if cinfo.isUnsafe then bad := bad.push s!"unsafe: {name}"
             if isExtern env name then bad := bad.push s!"extern: {name}"
             if let some impl := Compiler.getImplementedBy? env name then
               bad := bad.push s!"implemented_by: {name} -> {impl}"
       if bad.isEmpty then
         IO.println "UNEXPECTED PASS"
       else
         throwError (String.intercalate "\n" bad.toList)
     EOF
     ```
     - **Expected outcome**: Prints `Check A axioms on model_zero: []` (confirming logical axiom audit alone misses `@[implemented_by]`) and exits **non-zero** (`exit 1`) with `implemented_by: NokoSpec.AuditFixture.model -> NokoSpec.AuditFixture.implementation`.
  5. **Phase 9 Extension (`formal/Audit.lean` in `p9-lean-oracle-differential-tests.md`)**: Keeps the pre-Phase-0 `GATE-0` audit independent of Phase 9, then promotes it in Phase 9 to `formal/Audit.lean` covering BOTH `NokoSpec.*` and `Oracle.*` (`formal/Oracle/Main.lean`) inside `mise run formal:verify`.
- **Execution Waves (`IMPL-00` through `IMPL-10`)**:
  - `Phase 0` (`IMPL-00`): Workspace scaffold, 15 Foundation crates, and release/archtest/supply-chain tooling (6 plans).
  - `Phase 1` (`IMPL-01`): Layer 1 SDK crates (`noko-acp`, `noko-tool-kit`, `noko-oauth`, `noko-google-auth`) (3 plans).
  - `Phase 2` (`IMPL-02`, parallelizable with `Phase 3`/`Phase 4`): `noko-ai-agents` + `bins/noko-ai-agents` (3 plans).
  - `Phase 3` (`IMPL-03A`, `IMPL-03B`, parallelizable with `Phase 2`/`Phase 4`): 10 Google/Productivity official plugins (5 plans) + 10 Social/Web/Webhooky/S3/Anydoc official plugins & macOS Apple CLI (6 plans).
  - `Phase 4` (`IMPL-04A`, `IMPL-04B`): Workflow model/validate, memory/history, session/store, loop convergence, runner core + D18 Stall Watchdog, nested/fanout, distributed, specialist/surface/observe (9 plans).
  - `Phase 5` (`IMPL-05`, depends on Phase 4): Work Runtime, DirTxn & Retention, Package Manager & Registry (3 plans).
  - `Phase 6` (`IMPL-06`, depends on Phases 2, 4, 5): HTTP/GraphQL/Passkeys, Sandbox/PublicWeb, `D20` `noko-plugin` & Adapters (3 plans).
  - `Phase 7` (`IMPL-07`, depends on Phases 3, 6): `noko-app-core`, `noko-events`, `bins/noko` (35 subcommands), Bots/ModelCatalog/Pairing/Remotes, Ask Noko (3 plans).
  - `Phase 8` (`IMPL-08`, depends on Phases 6, 7): Native GPUI Desktop `noko-desktop`, `bins/noko-app`, `Noko.app` cask & Linux packaging (3 plans).
  - `Phase 9` (`IMPL-09`, depends on Phases 0-8; oracle harness can start incrementally from Phase 0): Lean 4 JSONL Oracle, `noko-formal-harness` (`proptest` + `storediff`), optional Aeneas pure-kernel proofs, conformance examples, container images, Homebrew formulas/cask (`p9-lean-oracle-differential-tests.md`).
  - `Phase 10` (`IMPL-10`, depends on all): `noko-audit` completeness gate, whole-project security review, live verification (`V1`-`V10`), and final release sign-off (`p10-cutover-verification.md`).

| Plan File (`impl-plans/active/`) | Scope | Lean 4 Spec Reference |
|---|---|---|
| `p9-lean-oracle-differential-tests.md` | `formal/Oracle/Main.lean`, `formal/Audit.lean` (promoting `GATE-0`'s Check A `Lean.collectAxioms` + Check B `Lean.Compiler.getImplementedBy?`/`Lean.isExtern`/`Lean.ConstantInfo.isUnsafe` meta-check & source scan to cover `NokoSpec.*` + `Oracle.*` with the `@[implemented_by]` negative regression fixture + Check C `sorry`/`admit` tactic gate), `crates/tooling/noko-formal-harness` (`proptest` + `storediff` + staleness manifest), `testdata/formal/*.jsonl`, optional Aeneas pure-kernel bridge (`mise run formal:aeneas`), `p9-conformance-riela-interop` golden interop fixtures | All `NokoSpec.*` modules (52 total) |
| `p10-cutover-verification.md` | `crates/tooling/noko-audit`, `testdata/audit/{frozen-inventory.toml (was trees.json, §5.3),traceability.toml,defects.toml,gaps.toml,drift}.toml`, surface/D12/D16/D20/kaiba/size/unsafe gates, conformance examples, `px-docs` per-binary command docs & live CLI-parse gate, container images, Homebrew 24-unit release check, live verification (`V1`-`V10`), final sign-off | `Audit.TraceabilityCompleteness` |

---

## 8. Inline Clarifications and Cross-Wave Reconciliations

All Wave 8 reconciliations are recorded inline here (zero external Q&A files required):

1. **`W8-REC-01` — Binary/Formula Count Reconciliation (`W3-AMEND-01`)**: Protected Wave 1 `architecture.md` and `command.md` record `24` units / `55` binaries / `54` formulas / `1` cask. Wave 3 (`design-plugins-google-productivity.md` §8 `W3-AMEND-01`) introduced 4 compile-time-isolated tier executables (`noko-google-document-ocr-{reader,writer,deleter}` and `noko-youtube-reader`) while keeping full standalone CLIs, yielding **`24` units / `59` binaries / `58` formulas / `1` cask**. `GATE-0` (before Phase 0/3/9 `units.toml` activation) reconciles `architecture.md`, `command.md`, and `packaging/homebrew/units.toml` cleanly in one narrow owner-authorized patch.
2. **`W8-REC-02` — Sibling Planning Branches (`Wave 6` & `Wave 7`)**: On `plan/wave8-gpui-schedule-cutover`, `impl-plans/active/` contains merged Wave 1–5 plans (`p0-*`..`p4-*`). Phase 5 (`p5-*`, `NokoSpec.Runtime.*`) lives on sibling branch `plan/wave6-work-pkg-registry` and Phases 6–7 (`p6-*`, `p7-*`, `NokoSpec.Services.*`) live on sibling branch `plan/wave7-server-cli-bots-ask`. This audit and `SCHEDULE.md` reference those exact sibling deliverables accurately without fabricating local copies in Wave 8; merging Waves 6, 7, and 8 into `main` completes the 52-module formal gate.
3. **`W8-REC-03` — Finalized Lean 4 Namespace Map**: Reconciles preliminary sketches in Wave 1 `design-lean-verification.md` §3/§5 against the actual finalized `formal/NokoSpec/` hierarchy (`Common`, `Foundation`, `Protocol`, `Agents`, `Plugins.{Google,Productivity}`, `Plugins.SocialWebApple`, `Core`, `Runtime`, `Services`, `Desktop`, `Audit`).
4. **`W8-REC-04` — Reference Repository Directory Topology**: Confirmed read-only `/Users/taco/gits/tacogips/vemna` has `cmd/`, `internal/`, `web/`, `design-docs/`, `impl-plans/`, `formal/` (no top-level `desktop/` directory; Wails plans live in `impl-plans/active/p8-desktop-*.md` and spike notes in `internal/desktop/spike/`), and `/Users/taco/gits/tacogips/riela` hosts desktop code in `Sources/RielaApp/`, `Sources/RielaAppSupport/`, `web/`, and `web/src-tauri/`.
5. **`W8-REC-05` — Optional Aeneas Gate Disposition**: Aeneas pure-kernel verification is scoped strictly to the 5 zero-`unsafe` pure decision kernels in Section 4.2 behind an opt-in `mise run formal:aeneas` task; the mandatory release gate is `lake build` (`-DwarningAsError=true`) + Three-Part Formal Integrity Gates (runnable inline at `GATE-0` via `lake env lean --stdin` under the strict `{propext, Classical.choice, Quot.sound}` allowlist and extended in Phase 9 `formal/Audit.lean`: Check A `Lean.collectAxioms`, Check B `Lean.Compiler.getImplementedBy?`/`Lean.isExtern`/`Lean.ConstantInfo.isUnsafe` + source scan, Check C `sorry`/`admit` tactic check distinguishing preexisting `Foundation.Routine.admit`) + `noko-formal-harness` JSONL oracle + `proptest` + `storediff`.
6. **`W8-REC-06` — Strict Three-Axiom Policy & Preexisting Wave 4 `WebPublicIpGuard` `bv_decide` Prerequisite (resolved 2026-12-02)**: Protected [design-lean-verification.md](design-lean-verification.md) §1 (`line 16`) restricts theorem dependencies strictly to `{propext, Classical.choice, Quot.sound}`. On the current merged baseline, three preexisting Wave 4 theorems in `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean:228-264` (`ipv4_private_loopback_linklocal_cgnat_blocked`, `ipv6_loopback_ula_linklocal_doc_blocked`, `ipv4_mapped_ipv6_matches_ipv4`) use `bv_decide`, which emits native certificate axioms (`._native.bv_decide.ax_1_6` and `._native.bv_decide.ax_1_7`), causing the strict `GATE-0` Check A audit to exit non-zero. Because both `design-lean-verification.md` and `WebPublicIpGuard.lean` are outside Wave 8's writable scope, Wave 8 preserves the strict three-axiom allowlist unchanged and records this as an explicit **`GATE-0` owner-scope prerequisite**: before Phase 0 starts, the owner must authorize either (a) rewriting those three Wave 4 proofs without `bv_decide` so they depend strictly on `{propext, Classical.choice, Quot.sound}`, or (b) amending `design-lean-verification.md:16` with an explicit policy exception for Lean's built-in `bv_decide` SAT-certificate axioms. This historical prerequisite was resolved on 2026-12-02 by rewriting all three proofs without `bv_decide`; the strict gate passes.

---

## 9. References

- [decisions.md](decisions.md) — Binding owner decisions `D1`-`D21`
- [architecture.md](architecture.md), [command.md](command.md), [dependencies.md](dependencies.md), [design-lean-verification.md](design-lean-verification.md)
- [design-aiagents-acp.md](design-aiagents-acp.md), [design-plugins-google-productivity.md](design-plugins-google-productivity.md), [design-plugins-social-web-apple.md](design-plugins-social-web-apple.md), [design-workflow-runner.md](design-workflow-runner.md), [design-node-stall-recovery.md](design-node-stall-recovery.md), [design-gpui-desktop.md](design-gpui-desktop.md)
- Sibling-branch Wave 6 & 7 specs: `plan/wave6-work-pkg-registry:design-docs/specs/design-work-pkg-registry.md`, `plan/wave7-server-cli-bots-ask:design-docs/specs/design-server-cli-bots-ask.md`
- Read-only reference repositories: `/Users/taco/gits/tacogips/riela` (`53f3a229`) and `/Users/taco/gits/tacogips/vemna`
