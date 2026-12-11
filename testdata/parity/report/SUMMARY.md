# Parity sign-off report (P11-E6-SIGNOFF, macOS arm64, 1.0)

Status: the coverage gate still FAILS (exit 1) on the owner-gated residual parity rows. Sign-off is not granted by this run; it is reported for the owner. Nothing here was suppressed, waived or ratified by this slice.

Scope (D-OWNER-LINUX-DEFER): 1.0 supports macOS arm64 non-root only. Linux verification is deferred to 1.1 (see the last section).

## Run

- Run directory: `target/parity/runs/1796899154136421000-47328` (macOS arm64, `darwin-arm64`, `--jobs 4`), run after the final release build and `parity:build-noko`.
- Pinned Riela: revision `1ef4e014f076884356fb6bab608ac72bef31b64c`, sha256 `ad9472310ac1621e1bda92936e6be8615b9403438acbe721bb0f9e730123faec`.
- Noko: git revision `8c991eee909223a2ff85a12359b1fe52cda0476f` plus the dirty working tree, release binary sha256 `eef82300b86639f47270934f21208c7c396ad6f640002de0be482f8dfac23871` (built by `mise run parity:build-noko`, log `parity-build-noko-5.log`).
- `matrix.json` in this directory has 714 case entries (case ID, platform, revisions and digests, verdict, comparisons, step differences, evidence paths, difference IDs). It is the run's `matrix.json` with exactly one transformation: the local OS user id inside the Riela-recorded actor id is replaced by `<user>` (Riela resolves the OS user itself, so the harness output cannot avoid it). `report-reproducibility.log` shows that `noko-parity report <run>` regenerates the run `matrix.json` and `SUMMARY.md` byte-identically (sha256 unchanged across a rerun) and that the scrubbed output is byte-identical to the committed file (sha256 `e77f2a83a1e88ebc7409ed068ebc5dc7395d175ef14211a3d2ac8a70f0d1c156`).
- Baseline: `parity:baseline verify` passed.
- Record: 506 two-product cases were re-recorded against the pinned Riela case by case, so one failing case cannot abort the rest. 504 recorded. Two are documented limitations with no Riela record: `feat-console-csrf-probe` (the pinned Riela page has no `noko-csrf` meta tag, so the shared prior-step token cannot resolve; ledger `DIFF-P11-FINAL-CSRF-PROBE`, covered by `feat-impl11-csrf-browser-mutation`) and `feat-container-execution-apple` (no Apple container engine reachable on this host; ledger `DIFF-P11-FINAL-NO-ENGINE`).
- Privacy: `privacy-grep-3.log` (after the final run and matrix scrub) is clean for the private email pattern (including `%40`), `/Users/<user>` and the OS user id over all of `testdata/parity`, binary files included. The 8 `feat-surface-workflow-definition-*.riela.json` expected files and the `runtime-message-log.sqlite` fixture carry no OS user id (0 matches).

## Verdicts (macOS arm64)

| verdict | cases |
|---|---|
| Pass | 311 |
| IntendedDifference | 203 |
| Proposed | 0 |
| Mismatch | 180 |
| Inconclusive | 20 |

Every one of the 200 Mismatch/Inconclusive cases carries a recorded disposition in `testdata/parity/differences/` (none is undisposed): d15-rust-native 167, upstream-absent 21, d25-clean-break 7, platform-denial 4, d21-remediation 1. Under D-P11-RATIFY and D-P11-PARITY-CLOSE these are listed, not ratified as passes: the dispositions record `exit_class = "not-applicable"` and do not turn the verdict into a pass.

## Ratified parity differences by class (D-P11-RATIFY final)

289 records, 0 PROPOSED. The full list (every record ID under its class and reason) is in `differences-by-class.md` next to this file.

| class | records | meaning (reason) |
|---|---|---|
| upstream-absent | 133 | Riela has no equivalent surface (no plugin lifecycle or installed-command CLI, no ACP worker, usage-only output, or no outbound counterpart to compare); Noko supports the behavior. Includes test-evidence limits where the pinned upstream CLI cannot be redirected to a loopback mock. |
| d15-rust-native | 95 | Rust-native output shape, error text or platform instructions differ; no Riela-parsed artifact changes (D-P11-RIELA-COMPAT exception holds) |
| d21-remediation | 27 | fail-closed remediation (for example git authority off by default, a non-null providerProxy rejected) |
| d25-superseded | 12 | D25 retired the command family (for example `ask`) |
| impl11-deferred | 12 | unverified because no container engine is reachable on this host (rerun when an engine is available) |
| platform-denial | 5 | Noko refuses on this platform (media tools before Apple Container admission) |
| d25-clean-break | 4 | retired command exits 2 with a retirement message |
| phase8-skipped | 1 | GPUI desktop application skipped by owner decision |

## Residual parity rows (D-P11-PARITY-CLOSE)

Parity scenario authoring was closed by D-P11-PARITY-CLOSE; 337 inventory rows still reference a scenario that does not exist (not 1.0 blockers by that decision): addon 98, surface 56, webapi 40, cli 27, trace 26, subsystem 26, unit 24, binary 15, runtime 14, tool 6, hostweb 5. Every row is listed in `residual-rows.md` next to this file. They are the reason `parity:coverage --run` exits 1.

## Coverage gate (`parity:coverage --run`, exit 1)

Log: `target/IMPL-07/evidence/P11-E6-SIGNOFF/parity-coverage-run-3.log` (948 rows, 1182 required IDs). Failures: the 337 residual rows above; cases with missing evidence or Riela provenance because of those absent scenarios; the 200 non-pass verdicts; and differences recorded but not ratified as IntendedDifference ("test not executed"). The gate cannot be cleared by this slice without authoring scenarios (closed by D-P11-PARITY-CLOSE) or owner ratification. Compared with the previous full run the Mismatch count is 180 (was 317).

## Readiness check

- `target/IMPL-07/evidence/P10-GAP-RECONCILE/remaining-blockers.md` listed 3 open blockers (GAP-P713B-01 provider proxy credential routing, GAP-BATCH20261203-19 Apple calendar source filter, GAP-P730C-03 noko-tasks retitle lost update). All three are resolved by P11-FX-BLOCKERS and are `status = "fixed"` in `testdata/audit/gaps.toml`.
- `testdata/audit/gaps.toml` has 833 gaps and 0 open blockers. Blockers: 125 fixed, 27 accepted. Non-blocker gaps by severity: major 42 open, 11 accepted, 56 fixed; minor 571 open, 1 fixed. So the remaining non-blocker gaps are 42 open major and 571 open minor.
- Release build of the workspace (`cargo build --release --locked --offline --workspace --bins`): exit 0 (`release-build-5.log`, after all Rust edits). `parity:build-noko`: exit 0 (`parity-build-noko-5.log`).
- Tier assertion: reader bins carry no write/admin/delete crates or features (`tier-assert-5.log`, exit 0). Mock assertion: no plugin bin and not `noko` enables a mock-provider feature (`mock-assert-5.log`, exit 0).
- Dependency intake (D-OWNER-LOCK-BASELINE): `dependency-intake.md` is regenerated against `HEAD:Cargo.lock`: 43 added and 9 changed crates with license, build.rs and proc-macro columns, including the 6 D-P11-SERDE-BUMP crates (ecdsa, p521, serde, serde_core, serde_derive (proc-macro), serde_json).
- Lean: `cd formal && mise exec -- lake build` exit 0 with mise's lake (`which lake` = the mise lean4 4.36.0 install; `lake-build.log`); `mise run formal:verify` passes (`formal-verify.log`).
- cargo-audit: exit 0, 0 vulnerabilities, two owner-pending warnings (`cargo-audit-5.log`). cargo-deny: exit 1, `advisories FAILED` only for those same two notices; bans, licenses and sources ok (`cargo-deny-5.log`). No suppression was added.
- Live smokes V1-V10 are waived for 1.0 and were not run.

## Owner-pending items (reported, not fixed)

- gitleaks allowlist rules (path-specific entries for the synthetic fixtures and generators named in the p7-decisions.md "OWNER DECISION NEEDED" record, plus excluding `target/`); no allowlist was added.
- RUSTSEC-2026-0543 (chrono, unmaintained) and RUSTSEC-2026-0555 (chrono-tz, unmaintained): maintenance notices, not vulnerabilities; the cargo-deny advisories check stays red until the owner decides. No ignore was added.
- The V1-V10 live-smoke waiver for 1.0 (owner resolution D-OWNER-1.0-RESOLUTIONS); recorded as waived, not run.
- Ratification of the recorded differences and of the 337 residual parity rows as the 1.0 matrix, and sign-off of the matrix itself.

## Deferred to 1.1 (Linux)

Per D-OWNER-LINUX-DEFER, 1.0 supports macOS arm64 non-root only. None of the following was run in this pass, and none blocks the 1.0 sign-off. Existing Linux logs under `target/IMPL-07/evidence/P11-E6-SIGNOFF/` are informational only (`linux-aarch64-nonroot/`, `linux-containers/`, `containers-verify.log`, `linux-x64-build-3.log`, `linux-x64-build.log`, `linux-nonroot-driver*.log`, `lima-provision*.log`, `lima-start.log`).

- Linux arm64 non-root build, strict clippy, nextest and parity run on the Lima guest (D-OWNER-PLATFORM-MATRIX).
- Linux x64 cross-build (Tier 2) rerun: the last log (`linux-x64-build-3.log`, exit 0) predates the final tree and is not part of the sign-off.
- containers-verify, lima-containers and lima-guest gates; Linux plugin execution tests (pin_linux_executable, /proc/self/fd execution inside bubblewrap, binary swap after verification).
- D-P11-MEDIA-LINUX (media container test, `plug-other-b2-media-detect`, `plug-addon-riela-video-frames-85e6495d` on a real engine, binding-error assertion hardening) and D-P11-SANDBOX-RUN-LINUX (`cli_sandbox_run`, bubblewrap explicit writes, explicit-writes container admission). `noko sandbox run --backend container` stays fail-closed (exit 125) in 1.0.
- Linux root/D22 fixture runs (waived for 1.0).
