# Wave 8 Child Plan: Phase 9-10 Plans for Lean Oracle/Differential Tests & Cutover Verification

**Plan ID**: `wave8-p9-p10-plans-oracle-cutover`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Depends On**: None
**Design References**: `design-docs/specs/design-verification-cutover.md` (§1–§8), `design-docs/specs/design-lean-verification.md`, `design-docs/specs/decisions.md` (D12, D14, D15, D16, D17, D19, D20, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, portable, idiomatic Rust Phase 9–10 implementation plan documents:
1. `impl-plans/completed/p9-lean-oracle-differential-tests.md`
2. `impl-plans/completed/p10-cutover-verification.md`

These plans translate `design-docs/specs/design-verification-cutover.md` into executable Phase 9 and Phase 10 contracts: the Lean 4 <-> Rust JSONL oracle (`formal/Oracle/Main.lean`), `formal/Audit.lean` extending the `GATE-0` strict three-part formal integrity checks to `Oracle.*` (with the `NokoSpec.AuditFixture` `@[implemented_by]` negative regression test), `crates/tooling/noko-formal-harness` (`proptest` + `storediff` + committed vector floor + SHA-256 staleness manifest), the opt-in Aeneas 5-kernel boundary (`mise run formal:aeneas`), `p9-conformance-riela-interop` zero-Swift golden fixtures, `crates/tooling/noko-audit` with independent `requiredIds` and `requiredDefectIds` extraction, all five Phase 10 omission/duplicate negative regression tests, `px-docs` per-binary command documentation + live CLI-parse gate, and the final cutover sign-off gate.

### Reference Sources to Imitate / Trace (Read-Only)
- Plan style and conciseness: `impl-plans/active/p4-node-stall-recovery.md` and `impl-plans/active/p0-release-supply-chain.md` (keep each plan under 400 lines; hard cap < 1,000 lines; pin signatures and data shapes only, NO full Rust or Lean function bodies).
- Accepted design specs: `design-docs/specs/design-verification-cutover.md` (§1–§8), `design-docs/specs/design-lean-verification.md`.
- Read-only upstream references: `/Users/taco/gits/tacogips/vemna/impl-plans/active/{p9-conformance-examples,p9-conformance-riela-interop,p9-conformance-test-parity,p9-containers-docs,p10-completeness-audit,px-cutover,px-docs,px-e2e,px-lean-rollout,px-live-verification,px-performance,px-security-review}.md`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or `crates/`, or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `impl-plans/SCHEDULE.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT silently broaden the protected three-axiom allowlist (`{propext, Classical.choice, Quot.sound}` from `design-lean-verification.md:16`); preserve `W8-REC-06` as an explicit `GATE-0` owner-scope prerequisite.
- Do NOT invoke Swift or Go compilers/binaries inside `cargo nextest`.
- Write in English with zero emojis and zero private emails. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/completed/p9-lean-oracle-differential-tests.md`
Must specify subtasks (`O1`–`O6`), exact file paths, JSONL/Rust/Lean interface shapes, invariants, pitfalls, test matrix, and verification commands covering:
1. **Executable Lean 4 JSONL Oracle (`formal/Oracle/Main.lean`) (`O1`)**:
   - Lake executable `[[lean_exe]] name = "noko-oracle"` (dev/CI only, never shipped in release archives).
   - Line-delimited JSONL protocol (`{"id", "module", "fn", "args"}` -> `{"id", "ok": true, "result"}` | `{"id", "ok": false, "error"}`), base-10 string serialization for full-precision `Int64`/`UInt64`, lexicographically sorted map keys, dispatching every modeled pure decision function across all 10 `NokoSpec` namespaces (`Foundation`, `Protocol`, `Agents`, `Plugins.{Google,Productivity,SocialWebApple}`, `Core`, `Runtime`, `Services`, `Desktop`, `Audit` — 52 leaf modules).
2. **Formal Integrity Promotion (`formal/Audit.lean`) (`O2`)**:
   - Promotes the pre-Phase-0 `GATE-0` runnable `lake env lean --stdin` audit into `formal/Audit.lean` wired into `mise run formal:verify`, covering BOTH `NokoSpec.*` AND `Oracle.*` across `env.constants.map₁.toList ++ env.constants.map₂.toList`:
     - **Check A**: Strict `Lean.collectAxioms` allowlist (`{propext, Classical.choice, Quot.sound}`; respects `W8-REC-06` owner disposition).
     - **Check B**: `Lean.Compiler.getImplementedBy?`, `Lean.isExtern`, `Lean.ConstantInfo.isUnsafe`, `.axiomInfo` (excluding only `.ctorIdx`/`.ctorIdx._impl`) + source scan rejecting `@[implemented_by]`/`@[extern]`/`axiom`/`unsafe`, PLUS the automated `NokoSpec.AuditFixture` negative regression test (`model_zero` reports `[]` under Check A while Check B exits non-zero on `implemented_by: NokoSpec.AuditFixture.model -> NokoSpec.AuditFixture.implementation`).
     - **Check C**: Fail-fast `set -euo pipefail` `lake build` (`-DwarningAsError=true`) + `rc=1` no-match scans for `sorry` across the tree and `admit` outside preexisting `NokoSpec/Foundation/Routine.lean:65` pure function `def admit`.
3. **Two-Tier Differential Harness & `storediff` (`crates/tooling/noko-formal-harness`) (`O3`)**:
   - **Tier 1 (Always-On Committed Vectors)**: `testdata/formal/<namespace>.jsonl` (`>= 200` boundary + randomized vectors per modeled function) replayed in every `cargo nextest run` even without Lean installed.
   - **Tier 2 (Live Oracle `proptest`, `NOKO_FORMAL_ORACLE=1`)**: Bounded persistent `noko-oracle` worker pool running seeded `proptest` (`256` local, `1_000` CI) with shrunk counterexamples on mismatch.
   - **Relational `storediff`**: Runs deterministic `Op` sequences against real `rusqlite` SQLite stores (`noko-store-sqlite`, `noko-work`, `noko-specialist`, `noko-bot`, `noko-ask`, `noko-memory`) and `Common.Rel` oracle, projecting tables into canonical sorted `LogicalSnapshot` maps, plus immutable pre-migration fixture tests (`migrate_N_to_N1`).
   - **Vector Staleness Gate**: `testdata/formal/manifest.sha256.json` hashing Lean models, oracle codecs, and vector generators so un-regenerated edits fail `mise run formal:verify`.
4. **Opt-In Aeneas Pure-Kernel Verification Bridge (`mise run formal:aeneas`) (`O4`)**:
   - Strictly scoped to the 5 zero-`unsafe`, zero-`async`, allocation-bounded pure kernels (`noko-fsafe::lexical`, `noko-httpx::classify` + `noko-retry::backoff`, `noko-runner::watchdog_policy`, `noko-publicweb::ip_guard`, `noko-server::scope_policy`) behind opt-in `NOKO_FORMAL_AENEAS=1` with pinned `charon`/`aeneas` revisions; never blocks standard builds when absent.
5. **Zero-Swift Riela Interop Golden Fixtures (`p9-conformance-riela-interop`) (`O5`)**:
   - Committed golden fixtures covering all 6 interop scenarios (`a`–`f`: readable `riela` stores, packages, configs, and cross-process lock exclusion under `D15`/`D21`), verified strictly in Rust tests without invoking Swift.
6. **Test Matrix & Verification Commands (`O6`)**:
   - Cases for JSONL round-trip & `i64`/`u64` precision, stale manifest failure, `NokoSpec.AuditFixture` Check B rejection, `proptest` counterexample shrinking, `storediff` error/state parity, interop fixtures `a`–`f`, and optional Aeneas kernel check.

### Deliverable 2: `impl-plans/completed/p10-cutover-verification.md`
Must specify subtasks (`C1`–`C6`), exact file paths (`crates/tooling/noko-audit/`, `testdata/audit/`, `docs/`), exact Rust signatures mirroring `formal/NokoSpec/Audit/TraceabilityCompleteness.lean`, invariants, pitfalls, test matrix, and verification commands covering:
1. **Automated Completeness Audit Engine (`crates/tooling/noko-audit`) (`C1`)**:
   - Data model & pure decision functions mirroring `TraceabilityCompleteness.lean` 1:1: `SourceOrigin`, `AuditCategory`, `Disposition`, `ExclusionReason` (8-variant closed enum), `TraceRow`, `DefectRow`, `GapRow`, `DriftRow`, `AuditSnapshot { required_ids, required_defect_ids, rows, defects, gaps, drifts, formal_clean, archtest_clean, supply_chain_clean }`, `valid_trace_row`, `valid_defect_row`, `no_duplicate_row_ids`, `exactly_one_valid_row`, `all_required_covered`, `no_duplicate_defect_ids`, `exactly_one_valid_defect_row`, `all_required_defects_covered`, `cutover_ready`, `surface_missing`.
   - **Independent Required-Set Extraction (Never Caller-Supplied, Never From Summaries)**:
     - `testdata/audit/trees.json` pinning read-only upstream commits (`riela` `53f3a229`, `vemna` HEAD).
     - `extract_required_ids`: parses `riela/Package.swift`, `riela` CLI surface + `command.md` §4–§5 leaf commands (every leaf including `voice listen`, `voice devices`), `riela/web/src/routes.ts` + `DesktopConnection.tsx` + `ServerLoginView.tsx` + `RemoteSwitcher.tsx`, `vemna/design-docs/references/riela-source/*.md`, and concrete `vemna/impl-plans/{active,completed}/*.md` including retained `p8-app-host-web` capability IDs (`hostweb:loopback-listener`, `hostweb:browser-csrf-profile-auth`, `hostweb:machine-apikey-graphql`, `hostweb:config-graphql-chain`, `hostweb:api-v1-routes`, `hostweb:webview-asset-handler`).
     - `extract_required_defect_ids`: parses directly from (1) `vemna/design-docs/user-qa/qa-upstream-findings.md` (`F1`–`F11`, `P1`–`P17`), (2) `design-aiagents-acp.md` §6 (`W2-D21-01`..`W2-D21-10`, including `W2-D21-08` Codex `--ephemeral`), (3) `design-plugins-google-productivity.md` §5 (`D21-01`..`D21-12`), (4) `design-plugins-social-web-apple.md` §8 (`W4-D21-01`..`W4-D21-12`), (5) `design-workflow-runner.md` §12 (`U-P4-01`..`U-P4-10`), (6) `design-work-pkg-registry.md` §9 (`D21-W6-01`..`D21-W6-10`), (7) `design-server-cli-bots-ask.md` §11 (`U-P6-01`..`U-P6-11`, `U-P7-01`..`U-P7-13`), and (8) `design-gpui-desktop.md` §8 (`U-P8-01`..`U-P8-04`).
2. **Machine-Checked Ledgers & Mandatory Negative Regression Tests (`testdata/audit/*.toml`) (`C2`)**:
   - `traceability.toml`, `defects.toml`, `gaps.toml`, `drift.toml` obeying the "Implemented & Verified" rule and zero open blockers / zero pending drift.
   - **5 Mandatory Negative Regression Tests**: (a) deleting `cli:voice devices` fails `noko-audit`, (b) deleting `hostweb:machine-apikey-graphql` fails `noko-audit`, (c) duplicating any `TraceRow.id` fails `noko-audit`, (d) deleting `P2` from `defects.toml` fails `noko-audit`, (e) deleting `W2-D21-08` (Codex `--ephemeral`) from `defects.toml` leaves its independently required ID uncovered and fails `noko-audit`.
3. **Repository Surface, Policy & Release Bijection Gates (`C3`)**:
   - Live `noko --help` tree / `async-graphql` SDL / `noko-surface` / `noko-plugin.toml` / `axum` routes bijection; explicit exit-2 absence tests for all 11 excluded legacy commands (`command.md` §1.2).
   - Zero `"gateway"` in user-facing CLI/SDL/Homebrew/UI/docs (`D12`), zero `kaiba`/`monja`, zero Apple workflow plugins (`D16`), zero ambient `std::env` outside `bins/*`, 5-crate `unsafe_code` ceiling, zero Rust file `>= 1,000` lines, D20 plugin loose coupling & compile-time tier isolation via `cargo metadata`.
   - 24-unit / 59-binary / 58-formula / 1-cask (`W3-AMEND-01` reconciled) release catalog bijection (`noko-release-units`).
4. **Conformance Examples, Containers & `px-docs` User/Contributor Documentation Gate (`C4`)**:
   - All in-scope `examples/` workflow bundles pass validation + deterministic mock runs; `containers/` images build and pass `exit 125` isolation checks.
   - `px-docs`: `docs/commands/<name>.md` for every binary in `units.toml`, `docs/ai-agents.md`, `docs/README.md`, contributor docs, `D12`-clean doc grep, and automated doc-CLI-parse gate verifying every documented command parses against live `noko`.
5. **Cross-Platform CI, Security, Supply-Chain, Privacy, Performance & Live Verification (`V1`–`V10`) (`C5`)**:
   - `cargo build/clippy/nextest --workspace --locked` green on macOS (`darwin-arm64`) and Linux (`linux-arm64`/`linux-x64`, root and non-root); `mise run audit` (`cargo audit` + `cargo deny`); `mise run formal:verify` & `NOKO_FORMAL_ORACLE=1`; `gitleaks` + Git Email Privacy Gate across all outgoing refs; E2E & performance budgets; gated live verification rows `V1`–`V10` (`NOKO_TEST_LIVE_*` under `kinko exec`) recorded with dated results or explicit owner waivers; final cutover sign-off checklist.
6. **Test Matrix & Lean Traceability (`C6`)**:
   - Cross-reference `formal/NokoSpec/Audit/TraceabilityCompleteness.lean` (all 12 theorems).

---

## Parallel Execution and Edit Safety Protocol
- Read the latest `design-docs/specs/design-verification-cutover.md` freshly before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `impl-plans/completed/p9-lean-oracle-differential-tests.md`
  - `impl-plans/completed/p10-cutover-verification.md`
  - `impl-plans/active/wave8-p9-p10-plans-oracle-cutover.md`
- `sharedPaths`: `[]`, `artifactRoots`: `[]`.

---

## Verification Commands and Required Evidence

```bash
set -euo pipefail
test -s impl-plans/completed/p9-lean-oracle-differential-tests.md
test -s impl-plans/completed/p10-cutover-verification.md
for f in impl-plans/completed/p9-lean-oracle-differential-tests.md impl-plans/completed/p10-cutover-verification.md; do
  lines=$(wc -l < "$f")
  echo "$f: $lines lines"
  test "$lines" -lt 1000
done
rg -n 'noko-oracle|formal/Audit\.lean|Lean\.ConstantInfo\.isUnsafe|NokoSpec\.AuditFixture|storediff|NOKO_FORMAL_ORACLE|formal:aeneas|p9-conformance-riela-interop' impl-plans/completed/p9-lean-oracle-differential-tests.md
rg -n 'noko-audit|required_ids|required_defect_ids|hostweb:machine-apikey-graphql|W2-D21-08|cli:voice devices|px-docs|W3-AMEND-01|TraceabilityCompleteness\.lean' impl-plans/completed/p10-cutover-verification.md
```
Expected evidence: both plan files exist and are non-empty, each `< 1000` lines (target `< 400` lines), and all `rg` contract checks exit `0`.

---

## Completion Criteria
- [x] `impl-plans/completed/p9-lean-oracle-differential-tests.md` written covering JSONL oracle, `formal/Audit.lean` + `NokoSpec.AuditFixture`, `noko-formal-harness` (`proptest` + `storediff` + staleness), opt-in Aeneas 5-kernel boundary, zero-Swift interop fixtures, and test matrix.
- [x] `impl-plans/completed/p10-cutover-verification.md` written covering `noko-audit`, independent `required_ids` / `required_defect_ids` derivation, all 5 negative regression tests, surface/D12/D16/D20/release gates, `px-docs` gate, cross-platform/security/live verification, and `TraceabilityCompleteness.lean` traceability.
- [x] Verification commands pass with exit status `0` and both files under 1,000 lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored the Phase 9 oracle/differential plan and Phase 10 cutover audit plan; checked their scope, line limits and required terms.
**Tasks In Progress**: Formal review and downstream integration.
**Blockers**: None for this child plan. Phase 9/10 execution remains future work after GATE-0.
