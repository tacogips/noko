# Phase 10 Cutover Verification Implementation Plan

**Status**: Completed  
Deferred to 1.1: Linux platform verification, including root/non-root runs, the Linux container gate and the exit-125 isolation cases (D-OWNER-LINUX-DEFER).  
**Design Reference**: `design-docs/specs/design-verification-cutover.md` §§3–7; `design-docs/specs/decisions.md` D12, D14–D21  
**Created**: 2026-11-28  
**Last Updated**: 2026-12-11

## Scope and dependencies

Trace conflicts superseded by D25 as intentional differences. Exclude Phase 8 and legacy Ask, flat bot CRUD, HTTP polling workers and pairing/forwarding from release acceptance.

After GATE-0, Phases 0–7 and applicable Phase 9 gates, establish machine-checked zero-omission traceability, release readiness and owner sign-off. `formal/NokoSpec/Audit/TraceabilityCompleteness.lean` is supplied by the Wave 8 Lean plan; do not substitute this audit for real integration, security or live tests. Upstream references are read-only. Missing inputs or stale tree pins fail closed.

| Task | Deliverables | Depends on | Status |
|---|---|---|---|
| C1 | `crates/tooling/noko-audit/`, `testdata/audit/trees.json` | Lean audit model, pinned sources | NOT_STARTED |
| C2 | `testdata/audit/{traceability,defects,gaps,drift}.toml` and regressions | C1, implementation evidence | IN_PROGRESS |
| C3 | `noko-archtest`, `noko-release-units` gates | implemented surfaces and release catalog | IN_PROGRESS |
| C4 | `examples/`, `containers/`, `docs/` and px-docs gate | CLI and packaging | IN_PROGRESS |
| C5 | platform, security, performance and live evidence | C1–C4, Phase 9 | IN_PROGRESS |
| C6 | Lean traceability, matrix and sign-off | C1–C5 | IN_PROGRESS |

## C1: independent completeness engine

In `crates/tooling/noko-audit/src/` define types and pure functions corresponding 1:1 to the Lean model, with serialization adapters in separate IO code. `cutover_ready` accepts only an internally assembled snapshot: the public audit entry point obtains both required sets independently from verified source trees, never from callers, `traceability.toml`, `defects.toml`, or summary prose.

```rust
pub enum SourceOrigin { Riela, Vemna, Both }
pub enum AuditCategory { Subsystem, CliCommand, WorkflowFeature, OfficialPlugin, DesktopView, UpstreamDefect }
pub enum Disposition { Ported, Replaced, Remediated, Excluded }
pub enum ExclusionReason { Kaiba, Monja, CShim, TauriWailsWebView, DeadAppKit, DeprecatedAlias, AppleStandaloneOnlyD16, DeadGraphqlStub }
pub enum DefectStatus { Remediated, WaivedByOwner }
pub enum GapSeverity { Blocker, Major, Minor }
pub enum GapStatus { Open, Fixed, Accepted }
pub enum DriftStatus { Pending, Adopted, Ignored }
pub struct TraceRow { pub id: String, pub origin: SourceOrigin, pub category: AuditCategory, pub disposition: Disposition, pub exclusion_reason: Option<ExclusionReason>, pub rust_targets: Vec<String>, pub plan_ref: Option<String>, pub test_evidence: Vec<String>, pub lean_spec: Option<String> }
pub struct DefectRow { pub id: String, pub upstream_ref: String, pub status: DefectStatus, pub remediation_ref: String, pub verifier_ref: String }
pub struct GapRow { pub id: String, pub severity: GapSeverity, pub status: GapStatus }
pub struct DriftRow { pub tree: String, pub status: DriftStatus }
pub struct AuditSnapshot { pub required_ids: Vec<String>, pub required_defect_ids: Vec<String>, pub rows: Vec<TraceRow>, pub defects: Vec<DefectRow>, pub gaps: Vec<GapRow>, pub drifts: Vec<DriftRow>, pub formal_clean: bool, pub archtest_clean: bool, pub supply_chain_clean: bool }
pub fn valid_trace_row(row: &TraceRow) -> bool;
pub fn valid_defect_row(row: &DefectRow) -> bool;
pub fn count_rows_for(rows: &[TraceRow], id: &str) -> usize;
pub fn no_duplicate_row_ids(rows: &[TraceRow]) -> bool;
pub fn exactly_one_valid_row(rows: &[TraceRow], id: &str) -> bool;
pub fn all_required_covered(required: &[String], rows: &[TraceRow]) -> bool;
pub fn count_defects_for(defects: &[DefectRow], id: &str) -> usize;
pub fn no_duplicate_defect_ids(defects: &[DefectRow]) -> bool;
pub fn exactly_one_valid_defect_row(defects: &[DefectRow], id: &str) -> bool;
pub fn all_required_defects_covered(required: &[String], defects: &[DefectRow]) -> bool;
pub fn has_open_blocker(gaps: &[GapRow]) -> bool;
pub fn has_pending_drift(drifts: &[DriftRow]) -> bool;
pub fn cutover_ready(snapshot: &AuditSnapshot) -> bool;
pub fn surface_missing(upstream: &[String], got: &[String], rename: &dyn Fn(&str) -> String, excluded: &[String]) -> Vec<String>;
pub fn extract_required_ids(trees: &PinnedTrees) -> Result<Vec<String>, AuditError>;
pub fn extract_required_defect_ids(trees: &PinnedTrees) -> Result<Vec<String>, AuditError>;
pub fn audit(trees: &PinnedTrees, ledgers: &Ledgers, gates: &GateEvidence) -> Result<AuditReport, AuditError>;
```

`testdata/audit/trees.json` pins riela `53f3a229`, the concrete vemna HEAD used for inventory, and companion tool revisions. Verify revisions and source availability before extraction; parse errors, missing files and drift fail instead of returning an empty set. Derive `required_ids` from `riela/Package.swift`, CLI surface enumeration and `command.md` §§4–5 leaf commands (including `voice listen` and `voice devices`), `riela/web/src/routes.ts`, `RielaWebAPIRouteTable`, `DesktopConnection.tsx`, `ServerLoginView.tsx`, `RemoteSwitcher.tsx`, `vemna/design-docs/references/riela-source/*.md`, and all concrete `vemna/impl-plans/{active,completed}/*.md`. Explicitly inventory `hostweb:loopback-listener`, `hostweb:browser-csrf-profile-auth`, `hostweb:machine-apikey-graphql`, `hostweb:config-graphql-chain`, `hostweb:api-v1-routes`, and `hostweb:webview-asset-handler` (the last is replaced).

Derive `required_defect_ids` directly from these authoritative sources, not consolidated summaries:

| Source | Required IDs |
|---|---|
| `vemna/design-docs/user-qa/qa-upstream-findings.md` | F1–F11, P1–P17 |
| `design-docs/specs/design-aiagents-acp.md` §6 | W2-D21-01–W2-D21-10, including W2-D21-08 |
| `design-docs/specs/design-plugins-google-productivity.md` §5 | D21-01–D21-12 |
| `design-docs/specs/design-plugins-social-web-apple.md` §8 | W4-D21-01–W4-D21-12 |
| `design-docs/specs/design-workflow-runner.md` §12 | U-P4-01–U-P4-10 |
| `design-docs/specs/design-work-pkg-registry.md` §9 | D21-W6-01–D21-W6-10 |
| `design-docs/specs/design-server-cli-bots-ask.md` §11 | U-P6-01–U-P6-11, U-P7-01–U-P7-13 |

## C2: ledgers and negative regressions

`testdata/audit/traceability.toml` contains exactly one valid row per required ID, with no duplicate IDs. Ported, replaced and remediated rows require existing Rust targets, an owning plan and passing nextest identifiers; excluded rows require one of the eight typed reasons. `defects.toml` requires exactly one valid row per independently required defect, nonempty upstream, remediation and verifier references, and an owner decision reference for any waiver. `gaps.toml` permits no open blocker; `drift.toml` permits no pending drift. All defect rows must be valid, and formal, archtest and supply-chain evidence must be clean for cutover.

In isolated temporary copies of complete passing ledgers, assert `noko-audit` fails and identifies the affected ID for each separate mutation: (1) delete `cli:voice devices`; (2) delete `hostweb:machine-apikey-graphql`; (3) duplicate a `TraceRow.id`; (4) delete `P2`; (5) delete `W2-D21-08` and assert it remains in independently extracted required defects. Also test duplicate defects, invalid waivers, open blocker, pending drift, failed gates, malformed inventories and missing source trees. Never mutate the authoritative ledger during negative tests.

## C3: surface, policy and release gates

Compare live `noko --help` tree, `async-graphql` SDL, `noko-surface`, `noko-plugin.toml` and `axum` routes against committed contracts; verify the 11 excluded legacy commands in `command.md` §1.2 each exit 2. Check D12 zero gateway terminology in user-facing CLI/SDL/Homebrew/UI/docs, zero kaiba/monja in production/example/doc trees, D16 no Apple workflow plugins, no ambient `std::env` outside `bins/*`, exact five-crate unsafe ceiling, and no Rust source file of 1,000 lines or more. Use `cargo metadata` to check D20 plugin loose coupling and compile-time tier isolation; exercise linked-plugin update disabled, unlink preserving source and pinned executable immutability.

`noko-release-units` enforces a bijection across the approved in-scope release units, binaries, rendered formulas and plugin manifests. Record the reconciled counts from the active release catalog. The Phase 8 desktop cask is outside Noko cutover acceptance.

## C4: examples, containers and px-docs

Validate and run every in-scope `examples/` bundle with deterministic mocks. Build `containers/` images and verify isolation failures return exit 125. Provide `docs/commands/<name>.md` for every binary in `units.toml`, `docs/ai-agents.md`, `docs/README.md` and contributor documentation. The px-docs gate checks catalog-to-document bijection, extracts every documented command and parses it against the live `noko` CLI, and scans user-facing docs for D12 leakage. A stale, undocumented or unparseable command fails the gate.

## C5: platform, security and live verification

Run locked workspace build, clippy and nextest on macOS darwin-arm64 and Linux arm64/x64, including root and non-root Linux. Run formal verification and live oracle differential suite, `mise run audit` (cargo audit and cargo deny; findings clean or explicitly triaged with finite expiry), `gitleaks`, and the Git Email Privacy Gate over all outgoing refs. Record E2E and performance budgets and their observed results. Run live cases under least-privilege `kinko exec` with `NOKO_TEST_LIVE_*` gates; record date, revision, command, observed result and owner waiver where explicitly granted. A skip is not a pass.

| Live case | Required evidence |
|---|---|
| V1 | gcloud login via inherited terminal |
| V2 | Codex live turn, private home, MCP and tool policy |
| V3 | one call per HTTP vendor |
| V4 | each unit's existing token/login/read |
| V5 | Telegram, Discord and Slack event sources |
| V6 | Homebrew install and operation |
| V7 | signing and notarization |
| V8 | Linux root/non-root, archive and sandbox |
| V9 | Apple standalone tools and permissions, with D16 no workflow plugin |
| V10 | running riela interoperability and riela-built images |

## C6: formal correspondence, matrix and sign-off

Trace Rust predicates and tests to all 12 theorems in `formal/NokoSpec/Audit/TraceabilityCompleteness.lean`: `valid_ported_row_has_targets_plan_and_tests`, `valid_excluded_row_requires_reason`, `cutover_ready_implies_unique_valid_disposition`, `missing_required_id_prevents_cutover`, `duplicate_row_id_prevents_cutover`, `missing_required_defect_prevents_cutover`, `duplicate_defect_id_prevents_cutover`, `unresolved_defect_prevents_cutover`, `open_blocker_prevents_cutover`, `pending_drift_prevents_cutover`, `failed_gate_prevents_cutover`, and `surface_diff_empty_iff_complete`. Compare boundary cases and generated inputs with the Phase 9 oracle; the proof does not establish that the source extractors are complete, so test them independently against pinned inventories.

| Area | Acceptance |
|---|---|
| Extraction | complete leaf and host capability inventories, eight defect sources, fail closed on drift |
| Ledgers | all five targeted omission/duplicate regressions fail; valid baseline passes |
| Policy | CLI/SDL/routes and D12/D16/D20, 11 exit-2 exclusions, release bijection |
| Documentation | every binary documented, all documented commands parse, examples and containers pass |
| Release | platform, formal, supply chain, privacy, security, performance and V1–V10 evidence or owner waivers |

Future verification from repository root on each applicable platform:

```sh
CARGO_TERM_QUIET=true cargo build --workspace --locked
CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets --locked -- -D warnings
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked
mise run formal:verify
NOKO_FORMAL_ORACLE=1 mise run formal:test
mise run audit
mise run check
```

`mise run check` must invoke the implemented audit, policy, release and px-docs gates; retain individual gate logs and negative-test results. Record dated owner sign-off only after the matrix is satisfied and all required waivers are explicitly approved.

## Completion criteria

- [x] C1–C2 independent source extraction and complete ledgers pass, including all five negative regressions. (evidence: `crates/tooling/noko-audit/` (`extract_required_ids`, `audit`); negative tests `crates/tooling/noko-audit/tests/ledger_negative.rs` `missing_voice_devices`, `missing_machine_apikey`, `duplicate_row_across_fragments`, `missing_p2`, `missing_wave2_defect_still_required`, plus duplicate defect, invalid waiver, open blocker, pending drift, failed gates, malformed inventory and missing tree; `target/IMPL-07/evidence/P10-GAP-RECONCILE/report.json` missing_ids=0, missing_defect_ids=0, duplicates/invalid=0, pending_drift=0; the last 3 open blockers fixed per D-P11-BLOCKERS-ACCEPT, p7-decisions.md:1668; P10-C2-NEG accepted p7-decisions.md:851; workspace nextest 8827/8827 D-FINAL-HEAD-NEXTEST p7-decisions.md:1772)
- [ ] C3–C4 surface, policy, release, conformance, container and documentation gates pass. (evidence for the macOS 1.0 scope: P10-C3-CLI-POLICY, P10-C3-SURFACE-CONTRACTS, P10-C3-RELEASE-BIJECTION, P10-C3-POLICY-SCAN, P10-C4-EXAMPLES, P10-C4-DOCS-UNITS and P10-C4-PXDOCS accepted (p7-decisions.md:670-689); archtest 40/40 and px-docs passing in `target/IMPL-07/evidence/FINAL-HEAD/archtest.log` and D-P11-GATES-TIMEOUT p7-decisions.md:1639) (deferred to 1.1: the container gate (containers-verify, exit-125 isolation cases) was accepted only as pending-environment (P10-C4-CONTAINERS, p7-decisions.md:697) and all Linux container verification is deferred by D-OWNER-LINUX-DEFER, p7-decisions.md:1683)
- [ ] C5–C6 platform, security, live and formal evidence and owner sign-off complete. (evidence for the macOS 1.0 scope: P10-C5-MACOS-PLATFORM (p7-decisions.md:839), final fmt/clippy/archtest/lake on HEAD (D-FINAL-HEAD-GATES p7-decisions.md:1763) and nextest 8827/8827 (p7-decisions.md:1772); P10-C6-THEOREM-TRACE-R maps all 12 theorems (p7-decisions.md:781); P10-C6-MATRIX (p7-decisions.md:857); cargo-audit 0 vulnerabilities and the chrono/chrono-tz notices plus gitleaks allowlist accepted, with owner 1.0 sign-off, in D-OWNER-1-0-SIGNOFF p7-decisions.md:1765; V1-V10 live smokes waived by D-OWNER-1.0-RESOLUTIONS item 7, p7-decisions.md:1013. Note: `testdata/audit/signoff.toml` is still blank; the sign-off exists only in the decision record) (deferred to 1.1: Linux arm64/x64 and root/non-root platform runs (D-OWNER-LINUX-DEFER, p7-decisions.md:1683))

## Progress Log

### 2026-11-28
Plan authored for Phase 10; implementation and release verification remain future work after GATE-0 and prior phases.

### 2026-12-06
C2–C6 have implementation evidence in progress; final current-revision gate results and owner sign-off remain pending. The cutover runner records per-gate evidence and fails closed when evidence is missing or stale.

The 2026-12-06 cutover run failed: the shared build cache produced E0463 errors, ledger omissions remain, formal coverage is incomplete, the Lima guest lock was held, and security and live evidence remain outstanding. See `target/IMPL-07/evidence/P10-C6-MATRIX/matrix-report.txt` and `findings.md`. Focused matrix, Lean-vector and theorem tests passed in an isolated build; this does not establish cutover readiness.

### Session: 2026-12-11 (bookkeeping reconciliation)
Checked the 3 unchecked criteria against code, evidence and `impl-plans/records/p7-decisions.md`. Result: 1 DONE (C1–C2), 0 SUPERSEDED, 2 DEFERRED-1.1 (the Linux container gate in C3–C4 and Linux platform runs in C5–C6; the macOS 1.0 parts of both are done), 0 OPEN. The owner signed off on 1.0 for macOS arm64 (D-OWNER-1-0-SIGNOFF). `testdata/audit/signoff.toml` is still blank, so `noko-audit matrix` cannot report a recorded sign-off. The C1–C6 task table above is historical.
