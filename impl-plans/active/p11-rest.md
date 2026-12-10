# P11-REST implementation plan

**Status**: In Progress  
**Created**: 2026-12-03  
**Last Updated**: 2026-12-03  
**Design Reference**: [specialist serve](../../design-docs/specs/design-specialist-serve.md), [dispositions](../../design-docs/specs/design-p11-rest-dispositions.md)

## Scope and dependencies

Implement the approved leftovers, while keeping the 44 upstream-blocked cells outside Phase 11. No third-party crates; external API tests use mocks. Library code does not read process environment. Keep Rust files below 1,000 lines. The detailed slice prompts, write sets and verification contracts are in `target/IMPL-07/evidence/P11-REST-DESIGN/design.json`. External prerequisites named below are owned by their respective slices. Source modules and concrete signatures are determined against the existing interfaces by each implementation slice; no speculative APIs are mandated here.

## Subtasks and status

### P11-REST-DOCS

**Status**: Completed  
**Depends on**: None  
**Parallelizable**: Yes, subject to disjoint write sets and dependencies  
**Deliverables**: `design-docs/specs/design-specialist-serve.md`, `design-docs/specs/design-p11-rest-dispositions.md`, `impl-plans/active/p11-rest.md`

Read-only sources: /Users/taco/gits/tacogips/riela at HEAD 1ef4e014, which is Riela 0.3.13. Relevant files: Sources/RielaCLI/SpecialistTransport.swift, SpecialistCommandRunner+Service.swift, SpecialistCommandConfiguration.swift, SpecialistCommands.swift:55-125 and 805-915, TerminalRetentionExecutor.swift, and Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:140-175 and 440-485. Follow .claude/skills/design-doc/SKILL.md and .claude/skills/impl-plan/SKILL.md. Do not use the upstream product term in user-facing prose; refer to the Wrike writer tool.

- [x] Design, dispositions and plan are recorded and documentation checks pass.

### P11-REST-WIRE

**Status**: Not Started  
**Depends on**: P11-CAP-CATALOG, P11-CAP-GDOCS-WIRE, P11-IMPL11-CLOSE, P11-PLUG-GA-ADMIN, P11-PLUG-GMAIL-CLI, P11-PLUG-GMAIL-JOURNAL, GATE: last P11-PDF-* slice that edits Cargo.lock or the workspace-hack  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `crates/plugins/instagram/webhook/Cargo.toml`, `crates/plugins/instagram/cli-reader/Cargo.toml`, `crates/plugins/instagram/cli-writer/Cargo.toml`, `crates/plugins/web/cli/Cargo.toml`, `crates/plugins/web/learn/Cargo.toml`, `bins/noko-web/Cargo.toml`, `crates/plugins/resend/model/Cargo.toml`, `crates/plugins/resend/write/Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-workspace-hack/`

Context: target/IMPL-07/evidence/P11-REST-DOCS and design-docs/specs/design-p11-rest-dispositions.md. This is the ONLY P11-REST slice that may edit Cargo.toml, Cargo.lock or the workspace-hack. Add internal path dependencies only; no new third-party crates.

- [ ] Link internal dependencies, gate Instagram subscription writes, regenerate and verify the workspace dependency lock; add no third-party dependencies.
- [ ] Implement the full `P11-REST-WIRE` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-SPEC-TRANSPORT

**Status**: Completed  
**Depends on**: P11-REST-DOCS  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `src/commands/work/specialist/transport.rs`, `src/commands/work/specialist/transport/`, `crates/core/noko-specialist/src/`, `crates/core/noko-specialist/tests/`

Implement the transport half of design-docs/specs/design-specialist-serve.md. That design mirrors Riela 0.3.13 SpecialistTransport.swift and SpecialistCommands.swift:805-915; read them in /Users/taco/gits/tacogips/riela.

- [x] Persist durable recipients, event IDs and tracker mappings; implement Matrix intake/delivery, retry and uncertain outcomes with mock transport.
- [x] Implement the full `P11-REST-SPEC-TRANSPORT` contract and update affected plan progress.
- [x] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

Progress 2026-12-03: Store fencing and tracker events were strengthened and an HTTPS transport adapter added. The adapter uses existing HTTP foundation dependencies through reexports; all seven required checks passed; see `target/IMPL-07/evidence/P11-REST-SPEC-TRANSPORT/`.

### P11-REST-SPEC-SERVE

**Status**: In Progress  
**Depends on**: P11-REST-SPEC-TRANSPORT  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `src/commands/work/specialist.rs`, `src/commands/work/specialist/execution.rs`, `src/commands/work/specialist/serve.rs`, `src/commands/work/specialist/serve/`, `src/commands/work/specialist/reconcile.rs`, `tests/cli_specialist_serve.rs`, `tests/cli_work_specialist.rs`, `testdata/parity/features/rest-specialist/`, `testdata/parity/expected/feat-rest-specialist-*`, `testdata/parity/differences/rest-specialist.toml`

Replace the fail-closed live path at src/commands/work/specialist/execution.rs:251-253 with the lane service from design-specialist-serve.md. That design mirrors Riela SpecialistCommandRunner+Service.swift.

- [ ] Implement lease, four supervised lanes, ordered once mode, cancellation, reconciliation modes, CLI help and fixture parity.
- [ ] Implement the full `P11-REST-SPEC-SERVE` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

Progress 2026-12-03: Implemented the lease, service structure, reconciliation modes, transport review fixes and initial parity fixtures. Full Matrix work routing and continuation handling remain incomplete. Required local tests, release smoke and selected parity cases passed; area coverage remains blocked by existing inventory references and a stale companion baseline. Evidence is in `target/IMPL-07/evidence/P11-REST-SPEC-SERVE/`.

Repair 2026-12-03: Matrix work is routed through persisted continuations using the serve workflow and specialist configuration. The store has no distinct persisted capacity-wait or clarification continuation states; the continuation lane retries persisted unrouted work when routing options are supplied. Injected transport tests cover intake through execution and delivery, cursor resume, and lane failure redaction. Fresh CLI, library, clippy, format, architecture and release smoke checks pass. The parity runner does not support `run --area`; area coverage currently fails on D20 catalog reconciliation.

Review repair 2026-12-03: Renew the service lease throughout one-shot passes and add regression coverage for slow execution, cancellation and orphaned dispatch fencing. Add CLI coverage for successful reconciliation and invalid numeric arguments. Verification evidence is recorded under `target/IMPL-07/evidence/P11-REST-SPEC-SERVE/`; area coverage remains subject to the catalog reconciliation gate.

### P11-REST-SPEC-TRACKER

**Status**: Completed  
**Depends on**: P11-REST-SPEC-SERVE, P11-CAP-WRIKE-CLI  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `src/commands/work/specialist/tracker.rs`, `src/commands/work/specialist/tracker/`, `tests/cli_specialist_tracker.rs`

Implement the tracker hook trait that P11-REST-SPEC-TRANSPORT defined. Mirror Riela Sources/RielaCLI/SpecialistWrikeGatewayAdapter.swift, but run the approved noko-wrike-writer and noko-wrike-reader binaries. Resolve them through the approved plugin binary directory that P11-FIX-PLUGIN-BINDIR introduced; reuse its resolver and never search PATH. Spawn with noko-procrun: argv only, explicit env from the Composition EnvMap, bounded output and a deadline.

- [x] Use approved writer and reader binaries for lifecycle updates and correlation-marker recovery without blind retries.
- [x] Implement the full `P11-REST-SPEC-TRACKER` contract and update affected plan progress.
- [x] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.


Progress 2026-12-03: Implemented the tracker hook, worker wiring and fake-binary reconciliation tests. The targeted tests, strict clippy, format, architecture and wording checks passed; evidence is under `target/IMPL-07/evidence/P11-REST-SPEC-TRACKER/`.

### P11-REST-BLOCKED-GUARD

**Status**: Not Started  
**Depends on**: P11-CAP-CATALOG, P11-REST-DOCS  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `tests/surface_upstream_blocked.rs`

Decision D-P11-REST-UPSTREAM-BLOCKED is in design-docs/specs/design-p11-rest-dispositions.md. Add the root integration test tests/surface_upstream_blocked.rs. It uses the noko_surface catalog API, which is already a root dependency, so no manifest edits are needed.

- [ ] Assert all 44 documented cells remain non-implemented and detect new generically blocked cells.
- [ ] Implement the full `P11-REST-BLOCKED-GUARD` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-IG-WEBHOOK

**Status**: Not Started  
**Depends on**: P11-REST-WIRE  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `crates/plugins/instagram/webhook/src/`, `crates/plugins/instagram/webhook/tests/`, `crates/plugins/instagram/core/src/config.rs`, `crates/plugins/instagram/cli/src/`, `crates/plugins/instagram/cli-reader/src/`, `crates/plugins/instagram/cli-reader/tests/`, `crates/plugins/instagram/cli-writer/src/`, `crates/plugins/instagram/cli-writer/tests/`, `bins/noko-instagram-reader/tests/`, `bins/noko-instagram-writer/tests/`, `impl-plans/active/p3b-04-plugin-instagram.md`

Wire the never-linked noko-plugin-instagram-webhook crate per plan p3b-04:38-39 and the upstream CLI. The upstream reference is the read-only `/Users/taco/gits/tacogips/vemna/tmp/upstream/instagram-gateway/Sources/InstagramGatewayCLI/InstagramGatewayCLI.swift:289-302,540-556,575-600`.

- [ ] Expose decode, signature verification and list to reader; gate subscribe and delete to writer.
- [ ] Implement the full `P11-REST-IG-WEBHOOK` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-X-STREAM

**Status**: Not Started  
**Depends on**: None  
**Parallelizable**: Yes, subject to disjoint write sets and dependencies  
**Deliverables**: `crates/plugins/x/read/src/stream.rs`, `crates/plugins/x/read/src/stream/`, `crates/plugins/x/read/src/lib.rs`, `crates/plugins/x/read/tests/stream.rs`, `crates/plugins/x/cli/src/lib.rs`, `bins/noko-x-reader/src/main.rs`, `bins/noko-x-reader/src/stream.rs`, `bins/noko-x-reader/src/tests.rs`

Plan p3b-03-plugin-x.md:39,46,56-57 requires `stream sample|filtered`. They hit /2/tweets/sample/stream and /2/tweets/search/stream.

- [ ] Stream sample and filtered events incrementally with bounds, reconnect and NDJSON output.
- [ ] Implement the full `P11-REST-X-STREAM` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-X-UPLOAD

**Status**: Not Started  
**Depends on**: P11-REST-X-STREAM  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `crates/plugins/x/write/src/upload.rs`, `crates/plugins/x/write/src/upload/`, `crates/plugins/x/write/src/attachments.rs`, `crates/plugins/x/write/src/media.rs`, `crates/plugins/x/write/src/oauth1.rs`, `crates/plugins/x/write/tests/upload.rs`, `impl-plans/active/p3b-03-plugin-x.md`

x/write/src/upload.rs::upload_chunked and read_bounded are unused. Meanwhile attachments.rs (upload_inner, around line 115), media.rs and oauth1.rs:160-330 each carry their own INIT/APPEND/FINALIZE loop. Decision D-P11-REST-DEADCODE: make upload.rs the single engine.

- [ ] Consolidate chunked uploads for bearer and OAuth1 paths and bound processing-status polling.
- [ ] Implement the full `P11-REST-X-UPLOAD` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-WEB-LLM

**Status**: Not Started  
**Depends on**: P11-REST-WIRE  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `crates/plugins/web/llm/src/`, `crates/plugins/web/llm/tests/`, `crates/plugins/web/core/src/`, `crates/plugins/web/cli/src/`, `crates/plugins/web/cli/tests/`, `crates/plugins/web/learn/src/`, `crates/plugins/web/learn/tests/`, `bins/noko-web/src/`, `bins/noko-web/tests/`, `impl-plans/active/p3b-09-plugin-web.md`

Wire configured LLM modes and vendor/model overrides through the web CLI and learning paths.

- [ ] Wire configured ACP, command and HTTP modes with validated vendor/model overrides and injected secrets.
- [ ] Implement the full `P11-REST-WEB-LLM` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-RESEND-MODEL

**Status**: Not Started  
**Depends on**: P11-REST-WIRE  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `crates/plugins/resend/model/src/`, `crates/plugins/resend/model/tests/`, `crates/plugins/resend/write/src/`, `crates/plugins/resend/write/tests/`, `impl-plans/active/p3b-07-plugin-resend.md`

Plan p3b-07:37-38 and :83 require typed serde models that keep user maps (headers, variables, properties, automation config) byte-for-byte, plus verbatim RawValue stdout passthrough. Today resend/model (58 lines) is unlinked.

- [ ] Preserve user maps and unrecognized fields in typed writer payloads and preserve raw response output.
- [ ] Implement the full `P11-REST-RESEND-MODEL` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-TIKTOK-PIN

**Status**: Not Started  
**Depends on**: None  
**Parallelizable**: Yes, subject to disjoint write sets and dependencies  
**Deliverables**: `crates/plugins/tiktok-business/cli-writer/tests/scope.rs`, `crates/plugins/tiktok-business/cli-reader/tests/scope.rs`, `impl-plans/active/p3b-06-plugin-tiktok-business.md`

Decision D-P11-REST-TIKTOK-SCOPE: the writer's 3 POST operations (campaigns.status.update, adgroups.status.update, ads.status.update) are the complete, deliberate scope. Sources: plan p3b-06 §2 item 3; vemna design-docs/specs/design-run13.md:165 ('3 POST writer operations'); manifest crates/plugins/tiktok-business/noko-plugin.toml.

- [ ] Pin exactly three writer POST operations and six reader GET operations.
- [ ] Implement the full `P11-REST-TIKTOK-PIN` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-RETENTION-MSG

**Status**: Not Started  
**Depends on**: None  
**Parallelizable**: Yes, subject to disjoint write sets and dependencies  
**Deliverables**: `crates/core/noko-retention/src/`, `crates/core/noko-retention/tests/`

Replace the MessageOnly errors at executor.rs:87,131 and executor_family.rs:61,94 with a real implementation that mirrors Riela 0.3.13 Sources/RielaCLI/TerminalRetentionExecutor.swift:95-260 and Sources/RielaCore/TerminalRetentionPlan.swift. Stay consistent with formal/NokoSpec/Runtime/RetentionPolicy.lean (MessageTombstone, canWriteMessageRow); do not edit Lean.

- [ ] Implement message-only policy, locking, tombstones, orphan handling, reporting and dry-run behavior.
- [ ] Implement the full `P11-REST-RETENTION-MSG` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-RETENTION-GC

**Status**: Not Started  
**Depends on**: P11-REST-RETENTION-MSG  
**Parallelizable**: After dependencies and with disjoint write sets  
**Deliverables**: `src/commands/maintenance/gc.rs`, `src/commands/maintenance/gc/`, `src/commands/session/resume.rs`, `tests/cli_gc_retention.rs`

Upstream `riela gc --help` (Riela 0.3.13) applies the runtime retention policy. Defaults: results and logs older than 30 days; messages follow results; no byte cap. It accepts --scope (default all), --working-dir, --session-store, --dry-run, --results-max-age-days, --results-max-total-bytes, --messages-max-age-days, --messages-max-total-bytes, --logs-max-age-days, --logs-max-total-bytes and --output text|json.

- [ ] Expose retention flags and upstream defaults, including scope and dry-run, and test output and resume behavior.
- [ ] Implement the full `P11-REST-RETENTION-GC` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

### P11-REST-WF-STRICT

**Status**: Not Started  
**Depends on**: None  
**Parallelizable**: Yes, subject to disjoint write sets and dependencies  
**Deliverables**: `crates/core/noko-workflow/src/validate.rs`, `crates/core/noko-workflow/src/validate/`, `crates/core/noko-workflow/tests/validate_upstream_keys.rs`

Decision D-P11-REST-STRICT-KEYS: strict unknown-key rejection is permanent per design-workflow-runner.md:172 (strict objects for nodes, steps, sessionPolicy, nodeRef, inputFilters, memories, retry, and so on). Riela's Codable decoding silently ignores unknown keys; that is an intentional difference, already reflected in testdata/parity/differences/workflow.toml.

- [ ] Accept every upstream-decoded workflow key, retain strict unknown-key rejection and fix diagnostics.
- [ ] Implement the full `P11-REST-WF-STRICT` contract and update affected plan progress.
- [ ] Cover required behavior with mock or deterministic tests; satisfy the slice evidence and verification contract.

## Completion criteria

- [ ] All implementation subtasks and their explicit dependency gates are complete.
- [ ] Locked offline named nextest and strict clippy pass for touched crates; required parity and slice-specific checks have complete logs.
- [ ] The architect corrects reconcile flag placement in the command specification.
- [ ] Each session updates this progress log; archive this plan only after all criteria pass.

## Progress log

### Session: 2026-12-03

**Completed**: P11-REST-DOCS design and implementation plan.  
**In progress**: Remaining implementation slices.  
**Blockers**: External dependency gates as listed above.  
**Notes**: The command specification correction remains assigned to the architect.
