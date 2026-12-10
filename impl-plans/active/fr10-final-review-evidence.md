# Final Review 1.0: Consolidated Evidence Report and Full Workspace Gates Plan

**Status**: Ready
**Plan ID**: `fr10-final-review-evidence`
**Wave**: 4
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§4.2)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

After all Waves 1–3 implementation plans complete, execute the full workspace verification gates on macOS arm64, audit all touched `.rs` file line counts and read-only guardrails, and produce the authoritative final review report at `target/IMPL-07/evidence/FINAL-REVIEW/final-review.md` summarizing every carried item (`CR-01`..`CR-09`) and independent finding (`FR-01`..`FR-23`, with `FR-15a` and `FR-15b` distinct) by severity and disposition.

### Non-Goals & Guardrails
- Do NOT modify any Rust source files in this plan (if a workspace gate uncovers a failure, report it cleanly for serial reconciliation/repair rather than making untracked source edits outside `writePaths`).
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- HOME safety: isolate `HOME` and `NOKO_STATE_DIR` under `target/IMPL-07/tmp/final-review/gates/` for all gate commands.
- External network is forbidden. Comply with D12 user-facing terminology rules and include no private email addresses in any output or report.

## 2. Ownership and Dependencies

- **Depends On**: `fr10-cli-commands-specialist-tui`, `fr10-plugins-network-and-bounds`, `fr10-services-stores-orchestrator`, `fr10-services-mesh`, `fr10-ai-agents-acp-external`, `fr10-plugins-apple`
- **Dependents**: None (terminal Wave 4 plan)
- **Write Paths**:
  - `impl-plans/active/fr10-final-review-evidence.md`
  - `target/IMPL-07/evidence/FINAL-REVIEW/final-review.md`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Scope | Deliverables | Status |
|---|---|---|---|
| T1 | Full workspace gates | `target/IMPL-07/evidence/FINAL-REVIEW/gate-{fmt,clippy,nextest-workspace,archtest,lake-build}.log` | NOT_STARTED |
| T2 | Guardrail & line-count audit | `target/IMPL-07/evidence/FINAL-REVIEW/gate-guardrails.log` | NOT_STARTED |
| T3 | Final review report | `target/IMPL-07/evidence/FINAL-REVIEW/final-review.md` | NOT_STARTED |

### T1: Execute and Record All Five Required Workspace Gates
Run each gate in foreground from the repository root with isolated `HOME`/`NOKO_STATE_DIR`, recording exact command line, full output, and `EXIT_STATUS=<n>` in each log file:
1. `CARGO_TERM_QUIET=true mise exec -- cargo fmt --all -- --check` -> `target/IMPL-07/evidence/FINAL-REVIEW/gate-fmt.log` (`EXIT_STATUS=0`)
2. `CARGO_TERM_QUIET=true mise exec -- cargo clippy --workspace --all-targets --locked --offline -- -D warnings` -> `target/IMPL-07/evidence/FINAL-REVIEW/gate-clippy.log` (`EXIT_STATUS=0`)
3. `HOME="$PWD/target/IMPL-07/tmp/final-review/gates/home" NOKO_STATE_DIR="$PWD/target/IMPL-07/tmp/final-review/gates/state" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --workspace --locked --offline` -> `target/IMPL-07/evidence/FINAL-REVIEW/gate-nextest-workspace.log` (`EXIT_STATUS=0`)
4. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-archtest` -> `target/IMPL-07/evidence/FINAL-REVIEW/gate-archtest.log` (`EXIT_STATUS=0`)
5. `(cd formal && mise exec -- lake build)` -> `target/IMPL-07/evidence/FINAL-REVIEW/gate-lake-build.log` (`EXIT_STATUS=0`)

### T2: Touched-File Line-Count and Read-Only Guardrail Audit
Record in `target/IMPL-07/evidence/FINAL-REVIEW/gate-guardrails.log`:
- Verify every modified/added `.rs` file in `git status --porcelain` has `< 1000` lines (`wc -l`).
- Verify zero modifications to `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, and `impl-plans/records/p7-decisions.md` (beyond pre-existing unstaged baseline diff).
- Verify `git diff --check` exits `0`.
- Verify `target/IMPL-07/evidence/FINAL-REVIEW/fr-15-baseline.log` (`EXIT_STATUS=134`) and `cr-09-baseline.log` (`EXIT_STATUS=101`) + `cr-09-repaired.log` (`EXIT_STATUS=0`) exist and are complete.

### T3: Author `target/IMPL-07/evidence/FINAL-REVIEW/final-review.md`
Include:
1. Summary matrix by severity (`critical`, `high`, `medium`, `low`) and status (`fixed`, `not-a-defect`, `deferred-1.1`).
2. Complete entry for every carried residual item (`CR-01`..`CR-09`, noting `CR-07` as `not-a-defect` with `calendar.rs:22-23,28-29,119,124,180-182` evidence and `CR-09` with red/green `rustc --release -D unused-mut` logs) and every independent finding (`FR-01`..`FR-23`, with `FR-15a` as `deferred-1.1` linking `fr-15-baseline.log` and `FR-15b` as `fixed`): severity, status, exact `file:line`, red-test failure reference, green-test pass reference, and log path.
3. Full workspace gate table with exact commands, log paths, and `EXIT_STATUS=0` outcomes.

## 4. Verification Commands and Evidence

- All five gates in T1 exit `0` with complete logs under `target/IMPL-07/evidence/FINAL-REVIEW/`.
- Guardrail & file-size audit in T2 exits `0`.
- `test -s target/IMPL-07/evidence/FINAL-REVIEW/final-review.md` exits `0` and contains every ID `CR-01`..`CR-09` and `FR-01`..`FR-23` (including `FR-15a`, `FR-15b`).

## 5. Completion Criteria

- [ ] All 5 workspace gates pass (`EXIT_STATUS=0`) with complete logs recorded.
- [ ] All touched `.rs` files confirmed `< 1000` lines and all read-only guardrails verified clean.
- [ ] `target/IMPL-07/evidence/FINAL-REVIEW/final-review.md` complete with every finding's severity, status, red/green references, and log pointers.
- [ ] Progress log updated below.

## 6. Progress Log

- _Pending implementation._
