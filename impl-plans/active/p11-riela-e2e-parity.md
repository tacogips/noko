# Phase 11 Riela End-to-End Parity Implementation Plan

**Status**: Planning  
**Design Reference**: [Verification and cutover](../../design-docs/specs/design-verification-cutover.md), §§2, 4–6. [Server, plugin host, and CLI](../../design-docs/specs/design-server-cli-bots-ask.md), §§2, 4–8. [Workflow and runner](../../design-docs/specs/design-workflow-runner.md).  
**Created / Last Updated**: 2026-12-01

## Scope and prerequisites

Verify every in-scope Noko feature and official plugin end to end against a pinned Riela build. Compare observable behavior through the shipped CLI, daemon, API, workflow, and plugin entry points. Use the completed Phase 7 CLI and plugin milestone and applicable Phase 9 and 10 evidence as inputs. The Phase 8 desktop app is a separate project. Include HTTP, GraphQL, and other host features that Noko ships independently of a desktop.

Phase 9 supplies model-level differential tests and interoperability fixtures. Phase 10 supplies inventories and release evidence. Phase 11 uses those inputs to compare the behavior of the two running products.

## Tasks and dependencies

| Task | Deliverable | Depends on | Parallelizable | Status |
|---|---|---|---|---|
| E1 | Inventory, baseline pins, and coverage checks under testdata/parity/ | Phase 7 closeout, applicable Phase 9–10 artifacts | No | NOT_STARTED |
| E2 | Dual-product child-process harness and comparator under crates/tooling/noko-parity/ | E1 case and evidence contracts | Yes, with E3 and E4 fixture authoring | NOT_STARTED |
| E3 | Feature scenarios under testdata/parity/features/ | E1 feature inventory, E2 harness for execution | Yes | NOT_STARTED |
| E4 | Plugin scenarios under testdata/parity/plugins/ | E1 plugin inventory, E2 harness for execution | Yes | NOT_STARTED |
| E5 | Differential fixes, regressions, and Lean updates where required | Mismatches or model gaps from E2–E4 | Yes, across independent owners | NOT_STARTED |
| E6 | Run matrix, machine-readable evidence, and parity sign-off | E1–E5 | No | MACOS_DONE_OWNER_PENDING (macOS arm64 matrix, report and summary complete; coverage gate exit 1 on 337 residual rows; Linux deferred to 1.1; owner sign-off pending) |

## E1 · Baselines and coverage

Pin source revisions and binary digests for Noko and Riela, plus platform, toolchain, fixture revision, and companion binaries where Riela delegates to them. Independently derive the required inventory from shipped CLI and API surfaces, executable workflow routes, upstream descriptors, Noko manifests, and release units. Use Phase 10’s traceability to map names. Reconcile all 66 built-ins and 29 retained external descriptors from the D20 design baseline. Enumerate every shipped package’s distinct actions, commands, and lifecycle hooks, with standalone tools as separate targets. A manifest entry needs an executed case.

Each row identifies upstream and Noko entry points, supported platforms, required scenarios, and a comparison rule. A Noko-only feature needs a Noko E2E test against its accepted contract. An intentionally different or absent behavior requires a decision reference, a concrete reason, and a test for the expected Noko behavior. Missing mappings, unapproved differences, duplicate IDs, stale baselines, and unverified cases fail coverage.

The owner selected local ACP for Cursor and native TypeSafe/Jev support. Verify the Cursor ACP subprocess and typed decision API. OpenCode is deferred. Record any difference in the pinned Riela binary, and use the accepted Noko contract for capabilities that Riela does not ship.

D25 is the decision reference for legacy Ask, flat multi-bot CRUD, HTTP polling worker, pairing and remote forwarding. Test retired entry-point absence. When Main Bot, Topic, Drone or Tailcat functionality ships, verify its Noko contract with native scenarios.

## E2 · Execution and comparison

Run real binaries in isolated temporary homes with separate state and logs. Use the same synthetic inputs, fixture clocks, provider mock scripts, and fault schedules. Record exit status, stdout and stderr contracts, API results, event order, persisted state, artifacts, subprocess effects, and outbound request traces where applicable. Define normalization per field for ephemeral IDs, timestamps, paths, ports, or ordering the contract leaves unspecified. Preserve meaningful ordering, error classifications, state transitions, and side-effect counts. Regenerate comparison fixtures from the pinned products and retain provenance.

Representative public contracts for the development harness:

~~~rust
pub trait ProductRunner {
    fn run_case(&self, target: &PinnedProduct, case: &ParityCase)
        -> Result<CaseEvidence, ParityError>;
}

pub trait EvidenceComparator {
    fn compare(&self, case: &ParityCase, riela: &CaseEvidence, noko: &CaseEvidence)
        -> Result<ParityVerdict, ParityError>;
}
~~~

## E3 and E4 · Scenario matrix

| Surface | Required observable cases |
|---|---|
| Retained CLI, daemon, API, auth, and provider catalog | Normal invocation, invalid input, auth and scope failures, session and API responses, streaming and events, restart and shutdown |
| Workflow, sessions, storage, scheduling, and runtime | Dispatch, state and outputs, loops, nested execution and fanout, retries, cancellation, timeout, crash and resume, handover, concurrency, package and registry operations, retention, and D22 container selection |
| Built-ins and external plugins | Workflow dispatch and supported direct commands, installed manifest resolution and lifecycle, argument and output schema, read/write/admin authority, provider status and pagination, retry and cancellation, denied effects, and persistent or remote side effects |
| Cursor ACP | Synthetic subprocess negotiation, text, denial, cancellation and custody through the shipped route; compare the pinned upstream baseline, or test the Noko contract if absent. OpenCode is deferred. |
| TypeSafe/Jev | Mock typed decision requests, all four primitives, errors and cancellation; compare pinned upstream behavior or record the Noko-only contract. Live smoke is opt-in. |
| Fanout failure-policy redesign (P6C-D2) | Deferred to IMPL-07 (owner-ratified 2026-12-02); after redesign, compare failure policies, concurrency, item expansion, dependencies, projection, external fanout and durable recovery. D25 permits a clean redesign; document intentional differences from pinned Riela. |
| Media playback and durability (P6C-D5) | After IMPL-11, compare playback, expiry and durable media outcomes using synthetic fixtures; record any D25-related contract differences against the pinned baseline. |
| Platform and tool integrations | Supported release platforms, standalone tools, native inputs and outputs, default and concrete containers, and platform-specific behavior or explicit denial |

For Git Publish Branch, compare both the remote ref and the local tracking configuration. Riela revision `53f3a229` uses `--set-upstream` when it creates a branch. The current Noko transport runs in an isolated repository, so the parity case must verify whether a subsequent Push can use the resulting tracking state and record any contract decision. [Riela reference](../../../riela/Sources/RielaCLI/ProductionNodeAdapter+GitPublishBranch.swift)

Default runs use synthetic data and local mock servers for every external API dependency, including chat and private-message surfaces. Compare outgoing requests and resulting writes against the mocks. Any smoke that genuinely requires a live service uses a separate explicit opt-in with dedicated fixtures and least-privilege credentials. Live responses, private payloads, and credentials stay out of committed fixtures. Required live cases need recorded results.

## E5 · Mismatches and Lean

Classify each difference against pinned upstream behavior and the owning Noko contract. Fix unintended differences in the owning implementation, add a regression, and rerun both products. For a difference that reveals a modeled policy or state-transition gap, update the authoritative Lean definitions and theorems, link the Rust predicate and paired scenario, and run mise run formal:verify plus the applicable Phase 9 differential tests. Retain E2E checks for real process, network, filesystem, or platform behavior. Record any owner decision required to resolve a discrepancy.

## Completion criteria

- [ ] Every required feature and plugin action maps to an executed passing comparison or an explicit, tested contractual difference. The coverage gate detects missing or duplicate rows and fails on unverified required cases. (E6 2026-12-10: gate detects and FAILS: 337 rows without scenarios, 184 failing verdicts, 173 unapproved differences; owner ratification pending.)
- [ ] Pinned products run the matrix on their supported platforms. (E6: 1.0 supports macOS arm64 non-root only; the macOS arm64 matrix is complete. Linux is deferred to 1.1, D-OWNER-LINUX-DEFER.) Fixtures are reproducible and contain only synthetic or explicitly approved non-private data.
- [ ] Every unintended mismatch has a fix and paired regression. Required live checks have separate recorded results.
- [x] Lean updates, the formal build, and applicable Lean/Rust differential checks pass. The report links case IDs, binary revisions, verdicts, and evidence.
- [ ] A clean checkout can regenerate the parity report. The gate fails on stale baselines or unresolved mismatches.

## Progress log

### 2026-12-01

Added Phase 11 to the roadmap. Implementation follows the CLI and plugin milestone and the applicable Phase 9–10 work.

### 2026-12-10 (P11-E6-SIGNOFF, rerun 1)

Serialized macOS arm64 run `target/parity/runs/1796881648812598000-10000` against pinned Riela 1ef4e014: Pass 311, IntendedDifference 203, Mismatch 180, Inconclusive 20 (previous full run: Mismatch 317). All 200 non-pass cases carry a recorded disposition. `parity:coverage --run` exits 1 (337 rows without a scenario, 184 failing verdicts, 173 unapproved differences); sign-off is NOT granted. The report regenerates byte-identically. Matrix and summary: `testdata/parity/report/`. Record: 504 of 506 cases recorded; `feat-console-csrf-probe` and `feat-container-execution-apple` are documented limitations (DIFF-P11-FINAL-CSRF-PROBE, DIFF-P11-FINAL-NO-ENGINE). Lean (`lake build`, `formal:verify`) pass; cargo-audit 0 vulnerabilities; cargo-deny fails only on the owner-pending chrono/chrono-tz notices; no mock-provider feature in any release bin; Linux x64 cross build exit 0 (Tier 2). Linux arm64 non-root on Lima: build passes; strict clippy exposed one Linux-only lint (fixed in noko-orchestrator sandbox.rs plus two test-only cfg fixes in noko-mesh and noko); the nextest run did not finish inside the budget (guest linking over sshfs takes about 80 minutes for the workspace). Evidence: `target/IMPL-07/evidence/P11-E6-SIGNOFF/`.

Linux guest follow-ups (same session): containers-verify on the re-provisioned guest: rootless media image build passes; the rootful build fails (apt in the rootful build cannot reach snapshot.debian.org; root variants are waived for 1.0), so the positive control and cases a-d did not run, and the run was stopped by the time budget while the guest built `noko`. Not done in this budget: guest nextest completion, lima-containers/lima-guest gates, Linux plugin execution tests, D-P11-MEDIA-LINUX, D-P11-SANDBOX-RUN-LINUX (explicit-writes container admission). The privacy grep initially found the local OS user name in recorded Riela expected files (actor id); it was scrubbed to `<user>` and the affected cases re-ran with unchanged verdicts.

### 2026-12-10 (P11-E6-SIGNOFF, rerun 2, macOS only)

D-OWNER-LINUX-DEFER: Linux verification, the explicit-writes container mode and the Linux media and plugin gates are deferred to 1.1 and listed in SUMMARY.md under "Deferred to 1.1 (Linux)". Rebuilt on the final tree: release build (`release-build-5.log`), `parity:build-noko`, tier and mock assertions all exit 0. Fresh full macOS run `target/parity/runs/1796899154136421000-47328`: Pass 311, IntendedDifference 203, Mismatch 180, Inconclusive 20 (same as before; noko binary sha256 eef82300 unchanged). `testdata/parity/report/matrix.json` is that run's matrix with only the OS user id scrubbed to `<user>`; regeneration is byte-identical (`report-reproducibility.log`). Privacy scan clean after the scrub (`privacy-grep-3.log`). `dependency-intake.md` re-verified against `HEAD:Cargo.lock` (43 added, 9 changed incl. the 6 serde-bump crates). SUMMARY.md now lists the ratified differences by class (`differences-by-class.md`), the 337 residual rows (`residual-rows.md`), the readiness check (0 open blockers; 42 open major, 571 open minor), and the owner-pending items. Docs state macOS arm64 only with Linux planned for 1.1. `parity:coverage --run` exits 1 on the owner-gated residual rows; cargo-deny exits 1 only on the owner-pending chrono notices.
