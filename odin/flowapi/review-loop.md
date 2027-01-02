# Review Loop: `odin/flowapi` (`noko workflow serve`)

**Verdict: APPROVED (`approved: true`)**

All acceptance criteria (A1–A9), design invariants (I1–I6), formal verification obligations (Lean P/B/R and Quint Q), package-boundary constraints, Rust reference parity documentation, and previous review findings are satisfied and genuinely verified in `.raven/noko-flowapi-check.log` (run `check.fq2akb0d`, completed `2026-12-15 17:11:43`, strictly after the latest source edit at `17:04:24`).

---

## Resolution of Previous Review Finding

- **Previous Blocking Finding #1 (A2 JSON escape coverage) — RESOLVED:**
  - `odin/flowapi/flowapi_test.odin:312-317` (`snapshot_escapes_decoys_implicit_and_forward`) now constructs literal six-byte `\uXXXX` escapes via `ESC_U :: "\x5cu"` in structural keys (`\u0069d`, `n\u006fdes`, `i\u0064`, `st\u0065ps`, `node\u0049d`, `entry\u0053tepId`), node/step/entry/transition IDs and references (`\u0077`, `\u0041`, `\u0042`, `s\u0031`, `s\u0032`, `\u0073\u0032`), and opaque string escapes (`\"`, `\\`, `\n`, `\u00e9`).
  - `odin/flowapi/flowapi_budget_test.odin:76-92` (`snapshot_explicit_limits_exact_and_one_over`) now builds literal `"\x5cu0061"` repeated `fg.MAX_ID_BYTES` (128 decoded / 768 encoded bytes, accepted) and `fg.MAX_ID_BYTES + 1` (129 decoded / 774 encoded bytes, rejected), exercising `decode_string` (`odin/flowapi/snapshot.odin:182-216`) and `skip_string` backslash handling end to end.
  - Raw-byte inspection of both files confirmed literal `\\x5cu` Odin escapes on disk, and all 34 tests compiled and passed with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` in `check.fq2akb0d`.
- **Previous Non-Blocking Tightening — RESOLVED:**
  - `odin/flowapi/flowapi_budget_test.odin:306` (`budget_depth_boundary`) now asserts `testing.expect_value(t, p.outcome, gql.Outcome.Data)` at depth 12.
  - `odin/flowapi/flowapi_test.odin:760-775` (`service_execute_unwinds_on_allocation_failure`) now asserts `succeeded`, `saw_oom`, `st == .Out_Of_Memory`, and `inj.live == 0` across all 300 injection points.
  - `odin/flowapi/implementation.md:125` now accurately documents `u64(ov.i)`.

---

## Verified Evidence Inspected

Grounded in direct inspection of `odin/flowapi/*`, `odin/cmd/noko/main.odin`, `odin/flowgraph/project.odin`, `.raven/noko-flowapi-reference` (`3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`: `crates/sdk/noko-tool-kit/src/graphql/{mod,runtime,projection}.rs` and `crates/services/noko-server/src/workflow_ops.rs`), `.raven/noko-flowapi-check.log`, `.raven/noko-flowapi/check.fq2akb0d/*.log`, file modification timestamps, and raw bytes of the escape test fixtures.

### Full Check Summary (`.raven/noko-flowapi-check.log`, run `check.fq2akb0d`)

| Stage | Status | Evidence |
| --- | --- | --- |
| Design & Lean audit | PASS | `sh scripts/verify-design.sh flowapi` (`01-verify-design.log`, 23.4s) and `recheck` exited 0. `design.md` (`a7f67045…`), `design-review.md` (`APPROVED`), and `proofs/Flowapi.lean` (`05ea5052…`) unchanged; 182 declarations, 120 theorems, only `propext`/`Classical.choice`/`Quot.sound`. |
| Scope & package boundaries | PASS | Working-tree diff touches only `odin/cmd/noko/main.odin` (+6 lines, exact `workflow serve` prefix branch before existing dispatch) and `odin/flowapi/`. All 4 submodules and `mise.toml` are untouched. `deps.py` (`02-deps-library.log`, `03-deps-cli.log`) confirms `odin/flowapi` imports only `odin/flowgraph` and `vendor/odin-graphql/graphql{,/transport}` with zero forbidden subtrees. `otool -L` (`43`, `47`) links only Apple system libraries. |
| Compile & vet | PASS | `odin check` with `-vet` passed on `odin/flowapi`, `odin/flowapi/consumer`, and `odin/flowapi/replay` (`04`–`06`). |
| Unit tests (debug & speed) | PASS | 34 tests passed in standalone run (391.6ms), `07-odin-test-debug.log` (2.08s), and `08-odin-test-speed.log` (217.4ms) with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`; 0 leaks, 0 bad frees. Covers P/B/R vs 128-bit reference, session traces, route grammar, A2 fixture + real `\uXXXX` escapes + opaque decoys + implicit/forward refs + exact/one-over limits (nodes, steps, transitions, plain & escaped ID bytes, depth, 1 MiB), A3 projection/rejection with 0 resolver calls on preflight failure, A4 credentials/Host/ASCII-only folding/foreign principal/differential redaction, A5 boundaries (body 32768/32769, document 8192/8193, depth 12/13, aliases 32/33, fragment expansions 32/33, root fields 8/9 + 776-node ceiling, response bytes 65536/65537, empty lists, multi-page concatenation over 33/70/1024 edges), and A6 lifetime + OOM injection. |
| External consumer (A6) | PASS | `consumer-debug` (`10`) and `consumer-speed` (`12`) exited 0 (`flowapi consumer ok`) with 0 leaks across input/token overwrite, stack/heap churn, repeated nested-list queries, post-destroy response lifetime, credential denial, and full construction (`1..=400`) + execution (`1..=600`) OOM injection asserting `exec_done`, `saw_oom`, and `.Out_Of_Memory`. |
| Quint model & ITF replay + A9 | PASS | Quint 0.35.0 `--backend rust` (`13`–`17`): typecheck clean, 9 named `*_run` traces passed, 1,000-sample / 60-step `safe` invariant check passed (1466ms, 0 violations), 100 simulated traces generated (seed `12345`). External `replay` passed 9 named (`19`) and 100 simulated (`20`) traces with `leaks=0 bad_frees=0`. All 8 negative controls (`21`–`28`: `used`, `releaseEvents`, `phase`, `accepted`, double-release, marker `op`, marker `phase`, out-of-range `cap`) exited 1 at expected `STATE_MISMATCH`/`DECODE` assertions without leaking `SYNTHETIC-FLOWAPI-MARKER`; `replay-restored` (`29`) exited 0. |
| Lean native comparison + A9 | PASS | Fresh `.raven/raven lean bindings` (`30`) matched checked-in `odin/flowapi/lean_native/flowapi_raven.gen.odin` byte-for-byte. `31-lean-native-run.log` passed 217,697 comparisons against `decide.odin` (whose pure procedures are called directly by `service.odin` and `session.odin`). All 3 mutants (`page_end`: 60 mismatches, `double_release`: 1 mismatch, `post_state`: 9,261 mismatches; `32`–`37`) built (exit 0) and exited 1 at their intended `MISMATCH` assertions. |
| Offline CLI (A1) & existing commands | PASS | `stage_cli` passed in both debug and speed builds (help, closed stdout/stderr, 13 invalid usage forms, 12 malformed stdin secrets, directory/FIFO/symlink/absent/invalid JSON/limit files, unchanged `workflow inspect` and `workflow --help`). Existing `flowgraph` (76), `pdfcli` (947), and `aicli` (571) suites all passed against both `noko-debug` and `noko-speed` (`40`–`42`, `44`–`46`). |
| Loopback transport (A3, A4, A7) | PASS | Ran by default against `noko-speed` with 0 failures: loopback `127.0.0.1` binding and announcement, projection/variables/aliases/fragments/skip, invalid operations, transport 400/401/404/405/413/415 with separate parsed JSON error-envelope checks, HTTP `HEADER_BLOCK_MAX` (16384/16385) and `body_bytes` (32768/32769), auth failures + Host enforcement + valid-after-invalid, pipelining, disconnects during body and response (RST), 5 queued simultaneous clients, slow client, replace/delete file after readiness, 64-slot exhaustion (exit 0, listener gone), `--once` (valid/denied/malformed/wrong-method/aborted), incomplete body (5s -> 400 + recovery), request/workflow canary scans, SIGINT (130) & SIGTERM (143) while idle and busy with client EOF/reset and listener gone, and closed stdout (`announce`, exit 1). |
| Slow termination (A8) | PASS | Ran by default against `noko-speed` with 0 failures (~128s combined wall-clock time from `47-linked-libraries-speed.log` at `17:08:51` to `summary.log` at `17:10:59`): 8s drip-header and drip-body watchdogs (exit 124, client EOF/reset, listener gone), 5s idle-header timeout (HTTP 400 + alive), 60s idle expiry (exit 124, listener gone), 10s blocked stdin (empty & full record without EOF -> exit 124, empty stdout), and 10s blocked stdout reader (`--help` & `announce` -> exit 124). |

---

## Proof Correspondence, Concurrency, Leaks, and Rust Parity

- **Proof correspondence:** `decide.odin` matches `Flowapi.lean` guard-for-guard (`page_accepted/start/count`, `slot_can_reserve/next_used`, `release_permit/next_owned`) and is the single implementation used by `service.odin` (with sign-preserving `u64(ov.i)`/`u64(lv.i)` before comparison), `session.odin`, and `host_darwin.odin`. `flowapi.qnt` matches `session.odin` across all 10 actions and 7 phases.
- **Concurrency & host lifecycle:** Serial execution with kernel backlog (`transport.listen(0)`), explicit `127.0.0.1` IPv4 verification, `install_signals` (`transmute(uintptr)` + `SIG_SETMASK` unblock) and `STARTUP_NS` armed before any stdout/stderr writes, `CALL_NS` armed before `session_begin`, async-signal-safe `_exit` handlers (124/130/143), and orderly `run_close` draining listener then service via `Session`.
- **Memory & secrecy:** `Impl` is heap-allocated once at its final address with embedded schema arrays and `context.allocator` bound around `gql.mount`; resolver slices are allocated exclusively from the explicit `arena` with checked OOM unwinding; token and input staging buffers are explicitly zeroed via `mem.zero_explicit`; only fixed numeric rows and literal diagnostic codes survive into `Snapshot`.
- **Rust parity (`3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`):** Responsibilities delegated to `vendor/odin-graphql` (`lexer`/`ast`/`parser`/`validator`/`coerce`/`runtime`/`projection`) and deliberately excluded Rust capabilities (catalog loading, concurrent async resolvers, published resolver messages, schema printer, mutations/subscriptions, plugin fallback, workflow execution, `workflow_ops.rs` private/create/improve ops, registry, SQLite, providers, nested workflows, remote fetches, query-selected paths) are accurately documented in `design.md` and `implementation.md`.

---

## Non-Blocking Observations (No Repair Required)

1. `odin/flowapi/flowapi_budget_test.odin:93-101` contains a benign redundant test block repeating the unescaped 129-byte `'a'` rejection with a `"129 escaped id bytes"` label immediately after the genuine `"\x5cu0061"` 129-byte test at lines 85–92.
2. `odin/flowapi/implementation.md` and `odin/flowapi/tests.md` were last edited at `17:04` (in a non-executing session before the coordinator's `17:05–17:11` verification run) and therefore still note `"rerun pending"` / `"not run"`; `.raven/noko-flowapi-check.log` (`check.fq2akb0d`) now supplies the complete passing verification record for the current tree.
