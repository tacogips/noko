# P11 IMPL11 CSRF Implementation Plan

**Status**: Completed  
**Design Reference**: [Server request security](../../design-docs/specs/design-server-cli-bots-ask.md), request security gate; D-P11-IMPL11  
**Created**: 2026-12-04  
**Last Updated**: 2026-12-11

Implement a per-process secret, deliver it via the same-origin web bootstrap, and require it on browser mutations while preserving native bearer access.

## Tasks

| Task | Deliverables | Status | Dependencies |
|---|---|---|---|
| Token and delivery | serve composition, server assets and configuration | Completed | None |
| Security tests | server CSRF tests and CLI integration | Completed | Token and delivery |
| Parity | CSRF HTTP case, expected output, difference overlay | Completed | None |
| Verification | scoped tests, lint, format, architecture and parity evidence | Completed | All above |

## Completion Criteria

- [x] Generate and zeroize 32 random bytes per process; deliver only via same-origin bootstrap. (evidence: `mint_csrf_token` crates/services/noko-server/src/lib.rs:40 (Zeroizing [0u8; 32] from ring SystemRandom), `ServerAdmission` Drop zeroize lib.rs:57; meta injection crates/services/noko-server/src/assets.rs:139; tests `csrf_tokens_are_random_lowercase_hex`, `csrf_asset_bootstrap_and_head` in crates/services/noko-server/tests/csrf.rs)
- [x] Browser mutations require the token; both header names work; native clients remain unaffected. (evidence: `x-noko-csrf`/`x-riela-csrf` lib.rs:361-363; tests `csrf_http_application_browser_and_bearer_gate` (tests/csrf.rs:210), `browser_gate_requires_exact_origin_csrf_and_json` (src/tests.rs:145); P11-E5F-IMPL11 items.md 'CSRF bearer mutation FIXED+TEST', csrf-gate-repair-nextest.log; D-P11-IMPL11-ACCEPT)
- [x] Verify process uniqueness and absence from logs. (evidence: tests/cli_serve.rs:531 `csrf_token_bootstrap_protects_browser_mutations_and_is_process_local` (assert_ne across processes, stderr and logs scan); crates/tooling/noko-parity/tests/csrf_redaction.rs `bootstrap_token_is_usable_but_never_persisted`)
- [x] Record parity behavior and all requested checks with complete logs. (evidence: feat-impl11-csrf-browser-mutation Pass in parity run 1796899154136421000-47328 (target/IMPL-07/evidence/P11-E6-SIGNOFF/parity-run-macos-3.log); shared console probe disposition DIFF-P11-FINAL-CSRF-PROBE in testdata/parity/differences/p11-fx-parity-final.toml; D-FINAL-HEAD-NEXTEST 8827/8827 (target/IMPL-07/evidence/FINAL-HEAD/nextest-workspace.log, EXIT_STATUS=0) plus the final fmt/clippy/archtest/lake gates)

## Progress Log

### Session: 2026-12-04
Implementation and parity work started in separate file sets. Verification follows the final edits.

### Session: 2026-12-04 verification
Token generation, index delivery, zeroization, and CLI coverage were implemented. The existing server CSRF test, server compilation, scoped format check, architecture tests, hakari verification, and touched-file size check passed. CLI tests and clippy were blocked by concurrent mesh compilation errors; the parity release build failed on concurrent orchestration compilation errors. See `target/IMPL-07/evidence/P11-IMPL11-CSRF/` for complete logs. Rerun the blocked checks and parity after those errors are resolved; the browser process test and parity remain unverified.

### Session: 2026-12-11 (bookkeeping reconciliation)

Reconciled against code, tests and decision records. DONE 4, SUPERSEDED 0, DEFERRED-1.1 0, OPEN 0. The earlier blocked CLI/clippy/parity checks were superseded by the P11-E5F-IMPL11 security repair (D-P11-IMPL11-ACCEPT), the final workspace gate and the E6 parity run. Status set to Completed.
