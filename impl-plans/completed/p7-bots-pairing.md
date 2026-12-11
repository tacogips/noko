# Phase 7 Bot Primitives, Model Catalog and Scope Policy

**Status**: Completed (B3/B4/B6 superseded by D25; archive move to `impl-plans/completed/` pending)
**Design Reference**: [Server and CLI design §§6–7, 9, 11–12](../../design-docs/specs/design-server-cli-bots-ask.md), [decisions D1–D25](../../design-docs/specs/decisions.md), [bot-drone orchestration](../../design-docs/specs/design-bot-drone-orchestration.md), [Tailcat P2P mesh](../../design-docs/specs/design-distributed-tailcat-p2p.md)
**Created**: 2026-11-28  
**Last Updated**: 2026-12-11

> **D25 Scope Trim**: Under binding ruling **D25**, legacy `riela` `rp1.` pairing (`noko-pairing` B3/B4) and paired-remote GraphQL forwarding (`noko-remote` B6) are **superseded and pruned** in favor of Tailcat peer authentication and unidirectional Main-to-Sub delegation (`design-distributed-tailcat-p2p.md` + `design-bot-drone-orchestration.md`). Implement ONLY the reusable building blocks: `noko-modelcatalog` (`B2`), `ScopePolicy` (`B5`), and their tests (`B7`). B1 belongs to the Phase 7 extension waves (formerly IMPL-12), not core.

Implement the model catalog and exhaustive scope policy over the retained Phase 6 schema. Topic and Drone persistence and public orchestration routes belong to the D25 design.

## Tasks and dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|---|---|---|---|---|
| B1 (P7-E10/P7-E11) | Bot store, journal, board and memory (reusable primitives for Main Bot / Topics / Drones) | Foundation, session store | Yes | Deferred to Phase 7 extension waves |
| B2 | Model catalog (`noko-modelcatalog`) | Independent of B1 | Yes | Complete |
| B3 | ~~Pairing address, identity and code lifecycle~~ | — | — | **SUPERSEDED (D25)** |
| B4 | ~~Audit, activation and recovery (`rp1.` pairing)~~ | — | — | **SUPERSEDED (D25)** |
| B5 | Scope policy and SDL bijection (over retained in-scope roots) | Phase 6 executable schema | Yes | Complete |
| B6 | ~~Remote registry, routing and identity (`noko-remote`)~~ | — | — | **SUPERSEDED (D25)** |
| B7 (P7-E11 for B1) | Cross-process fault tests and integration (for B2 and B5 only) | B2, B5 | No | Catalog and retained scope covered; remaining fault tests unverified |

B1, bot jobs, suggestions, and bot-specific interfaces and tests below belong to the extension waves and are retained as reference, not core B7 acceptance. AMB-01 is not ratified as written; the owner scope override supersedes it; B1 is in Phase 7 extension waves.

## Modules and interfaces

```text
crates/services/noko-bot/src/{lib,store,activity,board,memory,jobs,suggestions}.rs
crates/services/noko-modelcatalog/src/{lib,registry,probe}.rs
```

Signatures specify the intended public boundaries; identifiers and error types are domain types defined in their respective modules, not complete implementations.

```rust
pub struct BotRecord { pub id: BotId, pub slug: String, pub paused: bool }
pub trait BotStore: Send + Sync {
    async fn get(&self, id: BotId) -> Result<Option<BotRecord>, BotError>;
    async fn delete(&self, id: BotId, force: bool) -> Result<(), BotError>;
}
pub trait ActivityJournal: Send + Sync {
    async fn append(&self, event: ActivityEvent) -> Result<Sequence, BotError>;
    async fn read(&self, query: ActivityQuery) -> Result<Vec<ActivityEvent>, BotError>;
    async fn resolve_request(&self, id: RequestId, decision: Decision, correlation_id: Option<String>) -> Result<(), BotError>;
}
pub struct ActivityQuery { pub after_sequence: i64, pub limit: usize, pub wait_ms: u64 }
pub enum BoardLane { NeedsYou, InProgress, Waiting, Planned, Closed }
pub trait BoardProjector { fn project(&self, events: &[ActivityEvent]) -> Board; }
pub trait BotMemory { fn decode(&self, markdown: &str) -> Result<Memory, BotError>; fn encode(&self, memory: &Memory) -> Result<String, BotError>; }
pub trait BotJobs { async fn run(&self, bot: BotId, job: JobKind, period_key: &str) -> Result<(), BotError>; }
pub enum JobKind { Upkeep, LookAround }
pub trait SuggestionStore { async fn decide(&self, id: SuggestionId, decision: SuggestionDecision) -> Result<(), BotError>; }
pub trait ProviderRegistry: Send + Sync {
    async fn save(&self, instance: ProviderInstance) -> Result<(), CatalogError>;
    async fn remove(&self, id: ProviderId) -> Result<(), CatalogError>;
    async fn refresh(&self) -> Result<(), CatalogError>;
    async fn catalog(&self) -> Result<ModelCatalogPayload, CatalogError>;
    async fn providers(&self) -> Result<ProviderListPayload, CatalogError>;
    async fn provider(&self, id: ProviderId) -> Result<ProviderPayload, CatalogError>;
}
pub trait ProviderProbe { async fn availability(&self, instance: &ProviderInstance) -> Result<Availability, CatalogError>; }
```

Bot slugs normalize and truncate to 63 bytes, then trim trailing `-`; never produce invalid or empty slugs. Delete rejects bots with running sessions unless `--force`. The journal/reducer imposes a hard total `trim_tool_calls` cap including nonterminal calls; persisted `state_json` cannot grow without bound. Clamp `botActivity` `afterSequence >= 0`, `limit` to 1–500 (default 200), `waitMs` to 0–25,000. Resolve permission requests once, atomically, only while pending and unexpired. The five-lane board uses a strict total `item_lt`, with pinned strictly before unpinned and deterministic tie breakers. The audited Markdown memory codec uses `bot-<id>`. Upkeep cannot wipe all of 1–3 notes; look-around enforces read-only capabilities statically. Jobs use a durable period-key idempotency ledger; suggestions have an explicit lifecycle with atomic decision. Journal sequence starts at 1, retains at most 2,000 events per session and deterministically truncates event text at 8,192 UTF-8 bytes; the reducer retains at most 200 tool calls and never downgrades terminal status. Board ordering is pinned descending, manual order ascending (unset last), last activity descending, then item ID and kind ascending; retain at most 20 closed items and settle virtually after seven days. Memory limits are 4,000 bytes per entry, 500 entries, 16,000 prompt bytes and 50 history entries; only User/Correction authority changes Instructions, with audit and pending-intent reconciliation. Upkeep also prevents removing over 50% when at least four notes exist; catch up at most 30 missed periods oldest first. Provider probes are passive, report availability/authentication without initiating interactive login; expose `saveProviderInstance`, `removeProviderInstance`, `refreshProviders`, `modelCatalog`, `providers`, `provider`. Populate `BotOrigin` on provider items and optional top-level origin in each provider-list, provider, and model-catalog payload, including empty results. Validate provider IDs and environment names per design §6.3, reject reserved backend IDs and custom model `default`; merge default, manifest, reported and custom sources deterministically, with reported labels/options winning; delete stale reports when driver changes. Project session families, work, active routines and accepted unstarted suggestions into exactly one lane. Look-around sets a read-only sandbox, zero permission wait and strips API keys; reject mutating workflows statically. Suggestions transition Open to Accepted to Started, or Open to Dismissed.

Scope policy covers every executable root for every shipped profile and rejects unknown roots. Derive counts from the retained schema.

## Test matrix and pitfalls

| Area | Required assertions |
|---|---|
| Bots | Slug truncation, running delete/force, nonterminal tool-call cap, activity clamps, race and expiry on request resolution; pinned total-order laws and tie breaks; memory roundtrip/audit; 1–3 notes protected, read-only look-around, period replay, suggestion decisions. |
| Catalog | Save/remove/refresh/probe without login, all origin-bearing shapes including empty lists. |
| Scope | SDL exact bijection and counts, introspection, unknown root denial, each root in multi-root documents and absence of superseded roots. |

Exercise cross-process journal, permission-resolution and job replay behavior.

## Lean traceability and verification

Trace board ordering to the reusable lemmas in `BotPairingAuth.lean` and retained authorization to `ServerAuthSandbox.lean`. Check the latter against the D25-filtered executable inventory. Historic pairing and forwarding lemmas carry no Phase 7 acceptance requirement.

```bash
CARGO_TERM_QUIET=true cargo test -p noko-bot -p noko-modelcatalog
CARGO_TERM_QUIET=true cargo clippy -p noko-bot -p noko-modelcatalog --all-targets -- -D warnings
cd formal && lake env lean -DwarningAsError=true NokoSpec/Services/ServerAuthSandbox.lean
```

## Completion criteria

- [x] B2 catalog and B5 retained scope policy are implemented and tested (P7-04, P7-09 and P7-11g evidence below).
- [x] Verify remaining B7 fault-test coverage and B1 extension delivery. (evidence: B1 delivered in crates/services/noko-bot/src/{store,activity,board,memory,jobs,suggestions,requests}.rs with tests/{store_slug,activity,board,memory,jobs,suggestions,requests}.rs; B7 fault tests in noko-bot tests/cross_process.rs `cross_process_journal_sequences_unique`, `cross_process_request_resolves_once`, `cross_process_job_runs_once`, `killed_writer_leaves_consistent_db`; P7-E90-A bot nextest 50 passed, target/IMPL-07/evidence/P7-E90-A/check-agent-bot-nextest-repair.log)
- [x] Test matrix, SDL bijection, cross-process fault and crash tests pass. (evidence: noko-graphql tests/retained_scope_policy.rs `every_profile_field_has_scope` (SDL roots -> scope and policy roots -> scope), `no_superseded_root_in_any_profile`, `unknown_root_denied`, `multi_root_document_denied_if_any_insufficient`; noko-bot tests/cross_process.rs incl. SIGKILL crash test `killed_writer_leaves_consistent_db`; noko-modelcatalog tests/instance_validation.rs; workspace nextest 8827/8827 on final HEAD 4931d43, impl-plans/records/p7-decisions.md:1772 D-FINAL-HEAD-NEXTEST)
- [x] Workspace clippy and nextest pass (`target/IMPL-07/evidence/P7-90-FIX1/workspace-clippy.log` and `workspace-nextest-retry.log`; 65 tests skipped); retained scope Lean evidence is in `target/IMPL-07/evidence/P7-09/`.
- [ ] Archive after remaining criteria are established. (administrative only: all implementation criteria are now established; the move to impl-plans/completed/ was intentionally not performed in the 2026-12-11 bookkeeping pass)

## Progress log

### Session: 2026-11-28
Plan authored; Rust implementation has not started. Dependencies and subsequent integration remain future work.

## 2026-12-02 evidence reconciliation

B2: `target/IMPL-07/evidence/P7-04/nextest.log` records 16 passing catalog tests. B5 and the retained-scope portion of B7: `target/IMPL-07/evidence/P7-09/lean.log`, `P7-09/axioms.log`, `crates/services/noko-graphql/tests/retained_scope_policy.rs`, and `P7-11g/nextest.log` cover the retained policy. The broader fault-test criterion remains open pending specific evidence. Phase 7 core gates are in `P7-90/` and `P7-90-FIX1/`. Deferred to IMPL-11: GitRemoteRef synchronization, remote multi-client Main Bot access, non-CLI escalation channels, and declarative Sub tool setup. Lindera awaits an approved vendored dictionary.

## Phase 7 extension mapping (2026-12-04)

**B1**: P7-E10/P7-E11, **B7**: P7-E11 for B1. Composition belongs to the root package: `src/composition/{drones,bots,mesh,stores,relevance}.rs`. Extension implementation and the P7-E90 gate remain pending.

## P7-E90-IMPL progress (2026-12-04)

E90 implementation review leaves bot activity retention and injected-clock carry-overs open pending implementation and targeted verification. Static scan evidence: `target/IMPL-07/evidence/P7-E90-IMPL/static.log`. The quiescent P7-E90-GATE is separate and remains pending.

The unused `noko-flock` dependency was removed. Targeted bot nextest and strict clippy passed; see `target/IMPL-07/evidence/P7-E90-IMPL/bot-dependency-nextest.log` and `bot-dependency-clippy.log`.

## P7-E90-A progress (2026-12-04)

Activity retention and field bounds, injected-clock waits, job ordering, board and memory assertions, and a migration hash pin were added. Bot nextest passed 50 tests, and strict clippy and format checks passed; see `target/IMPL-07/evidence/P7-E90-A/check-agent-bot-nextest-repair.log`, `check-agent-bot-clippy-repair.log`, and `check-agent-bot-fmt-repair.log`, all exit 0. The separate E90 gate remains pending.

## P7-E90-GATE progress (2026-12-04)

The quiescent gate checks passed, including workspace build, strict Clippy, locked offline nextest, extension and merge-gate tests, Hakari, audit, architecture, static checks, and both 20-run stress checks. Formal verification and formal registry, manifest, and replay checks passed after scoped coverage exclusions; see `target/IMPL-07/P7-E90/formal-review-repair-final.log` and `formal-registry-manifest-replay-verified.log`. Evidence and remaining follow-ups are recorded in `target/IMPL-07/nonblocking.md`; this gate does not complete outstanding feature or cross-platform parity work.

### Session: 2026-12-11 (bookkeeping reconciliation)

Reconciled every unchecked criterion. Code is identical to final HEAD 4931d43 (workspace nextest 8827/8827, D-FINAL-HEAD-NEXTEST).

- DONE (2): B1 delivery and B7 fault coverage (noko-bot crate and tests/cross_process.rs); test matrix, SDL scope coverage and crash tests.
- Administrative (1): the archive criterion is left unchecked because this pass does not move files; no implementation work remains.
- SUPERSEDED: 0 checkboxes (B3/B4/B6 were already marked SUPERSEDED (D25) in the task table). DEFERRED: 0. OPEN: 0.
