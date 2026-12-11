# Phase 9 Lean Oracle and Differential Tests Implementation Plan

**Status**: Completed  
Deferred to 1.1: O4 opt-in Aeneas kernel extraction and its optional gate (D-P9-AENEAS-DEFER; Aeneas tool limits, post-1.0 track).  
**Design Reference**: `design-docs/specs/design-verification-cutover.md` §§4, 7; `design-docs/specs/design-lean-verification.md`; D15 and D21  
**Created / Last Updated**: 2026-11-28 / 2026-12-11

## Scope and dependencies

Implement the dev/CI oracle and differential harness after GATE-0 and incrementally as models and Rust counterparts become available; complete coverage depends on Phases 0–7 and their retained runtime contracts. Production code, Lean wiring, and GATE-0 owner decisions belong to their respective plans. Do not ship the oracle in release artifacts. Ordinary Rust tests require neither Lean nor Swift nor Go.

| Task | Deliverable | Depends on | Status |
|---|---|---|---|
| O1 | `formal/Oracle/Main.lean`, Lake executable | model modules | Complete: 818/818 coverage |
| O2 | `formal/Audit.lean`, audit fixture, `formal:verify` | GATE-0, O1 | Complete: formal:verify green |
| O3 | `crates/tooling/noko-formal-harness`, `testdata/formal/` | O1 and Rust decision/store APIs | In Progress: adapters and vectors remain |
| O4 | opt-in `formal:aeneas` bridge | pure kernels | In Progress: extraction limitations remain |
| O5 | `testdata/golden/interop/`, Rust replay tests | upstream captures and stores | In Progress: capture and replay exist; full gate pending |
| O6 | matrix and CI verification | O1–O5 | In Progress: gates pending |

## O1: JSONL oracle

Add `[[lean_exe]] name = "noko-oracle"` to `formal/lakefile.toml`. Read one JSON request per line and emit exactly one response on stdout, preserving the request id; diagnostics go to stderr. Unknown module/function, malformed arguments and decoding errors produce structured errors without corrupting subsequent requests. Dispatch the modeled pure functions for the applicable shipped contracts. Desktop and D25-superseded Ask, flat bot CRUD and pairing/forwarding proofs are outside required differential coverage. Use canonical base-10 strings for full-precision signed and unsigned 64-bit values and lexicographically sorted map keys; reject noncanonical or out-of-range encodings.

```rust
pub struct OracleRequest { pub id: u64, pub module: String, pub function: String, pub args: serde_json::Value }
pub enum OracleReply { Ok { id: u64, result: serde_json::Value }, Err { id: u64, error: String } }
pub fn encode_request(request: &OracleRequest) -> Result<String, OracleError>;
pub fn decode_reply(line: &str) -> Result<OracleReply, OracleError>;
```

Wire `function` as JSON `fn`; replies use `{ "id": 1, "ok": true, "result": ... }` or `{ "id": 1, "ok": false, "error": "..." }`. Arguments are named objects, with `argN` for anonymous binders; `--registry` lists argument names. Keep codecs and function registry exhaustive, with a Lean environment coverage check against models rather than a hand-selected sample.

## O2: formal integrity promotion

Normalize private declaration names and include them in the audit; exercise private axioms and theorems with a separate negative fixture. Promote the pre-Phase-0 inline GATE-0 verifier to `formal/Audit.lean` and `mise run formal:verify`, retaining the independently runnable GATE-0 check. Enumerate `env.constants.map₁.toList ++ env.constants.map₂.toList` for both `NokoSpec.*` and `Oracle.*`.

- Check A uses `Lean.collectAxioms` on each user theorem; allow only `{propext, Classical.choice, Quot.sound}`. W8-REC-06 remains an owner-scope GATE-0 prerequisite; never expand the allowlist to conceal its three preexisting `bv_decide` dependencies.
- Check B checks `Lean.Compiler.getImplementedBy?`, `Lean.isExtern`, `Lean.ConstantInfo.isUnsafe`, and `.axiomInfo` for non-internal declarations, excluding only compiler tag helpers `.ctorIdx` and `.ctorIdx._impl`; source scans reject `@[implemented_by]`, `@[extern]`, custom `axiom`, and `unsafe` declarations. Include a separate audited `NokoSpec.AuditFixture` negative regression: `model_zero` has `[]` Check A axioms, but Check B must exit nonzero and report `implemented_by: NokoSpec.AuditFixture.model -> NokoSpec.AuditFixture.implementation`. Isolate the intentionally prohibited fixture from the normal passing audit and assert both its exit and diagnostic.
- Check C runs `lake build` with `-DwarningAsError=true`, then fail-fast `set -euo pipefail` source scans. No-match must return exactly 1; matches and scanner errors fail. Scan `sorry` everywhere and `admit` outside the preexisting `Foundation/Routine.lean` pure function. The build and Check A still reject tactic use there; new modules cannot define an `admit` function.

## O3: two-tier harness and relational differential

```rust
pub struct LogicalSnapshot { pub tables: std::collections::BTreeMap<String, Vec<LogicalRow>> }
pub struct Vector { pub request: OracleRequest, pub expected: OracleReply }
pub fn replay_vectors(path: &std::path::Path) -> Result<(), HarnessError>;
pub fn compare_ops(ops: &[Op], store: &mut dyn StoreAdapter, oracle: &mut dyn RelOracle) -> Result<(), HarnessError>;
pub fn verify_manifest(path: &std::path::Path) -> Result<(), HarnessError>;
```

Tier 1: `testdata/formal/<namespace>.jsonl` commits at least 200 boundary and seeded randomized vectors per modeled function; every `cargo nextest run` replays them without Lean. Record generator seed and provenance. Tier 2: with `NOKO_FORMAL_ORACLE=1`, a bounded persistent worker pool runs seeded `proptest` against the live executable, 256 cases locally and 1,000 in CI; report seed, function, and minimal shrunk counterexample. Worker failures, timeouts, malformed responses and id mismatches fail rather than silently falling back.

`storediff` executes deterministic `Op` sequences against real rusqlite SQLite stores `noko-store-sqlite`, `noko-work`, `noko-specialist`, retained Bot primitives, and `noko-memory`, and Lean `Common.Rel`. Compare error class and sorted canonical table snapshots after each operation, including failed operations; test `migrate_N_to_N1` independently from immutable pre-migration fixtures. `testdata/formal/manifest.sha256.json` hashes all Lean models, oracle codecs and vector generators; `formal:verify` fails on changed, missing or extra tracked inputs until regeneration updates vectors and manifest together. Avoid unstable row ordering and integer precision loss.

## O4: optional Aeneas boundary

`NOKO_FORMAL_AENEAS=1 mise run formal:aeneas` uses pinned Charon and Aeneas revisions for five allocation-bounded pure kernel groups: `noko-fsafe::lexical`; `noko-httpx::classify` plus `noko-retry::backoff`; `noko-runner::watchdog_policy`; `noko-publicweb::ip_guard`; `noko-server::scope_policy`. Require safe, synchronous code with no IO, dynamic dispatch or interior mutability; compare extracted functions with Lean models. Async orchestration, SQLite, syscalls, networking and GPUI are outside this boundary. Missing optional tools never block standard builds; an explicitly enabled run fails if unavailable or mismatched.

## O5: p9-conformance-riela-interop

Commit normalized captured transcripts, baseline provenance and immutable reverse fixtures under `testdata/golden/interop/`; never hand-edit capture results. Cover (a) session SQLite status/progress, WAL/SHM, schema and JSON subtype with generations 12/13 reverse fixtures; (b) suspended and killed-mid-step resume both ways; (c) registry recovery at each transaction boundary with tree digest comparison; (d) history snapshot and compressed blob digest verification; (e) `riela-lock.json` single, dependency and archive package installs with byte equality; (f) bidirectional schema, definition, registry, distributed file, session lock exclusion for retained surfaces, recording mechanism, mode, path and unobservable cases. Capture both directions where applicable and verify deterministic normalization and provenance. Rust replay tests do not invoke Swift or Go; live interop belongs to the live gate.

## O6: test matrix and verification

| Area | Required assertions |
|---|---|
| JSONL | round trip, sorted keys, i64/u64 extremes, malformed input, unknown dispatch and worker recovery |
| Integrity | Check A strict allowlist, Check B fixture rejection and diagnostic, Check C scan error and placeholder rejection; matrix test checks script availability, while `ci:formal` executes its assertions |
| Differential | vector floor for every function, seeded live cases and shrinking, worker bound and crash handling, stale manifest failure |
| Stores | operation error/state parity after each step, deterministic ordering and immutable migration fixtures |
| Interop | scenarios a–f and provenance; no Swift/Go/Lean needed for committed replay |
| Aeneas | all five kernels when enabled; absence does not block standard suite |

Future implementation verification (run from repository root; nextest uses quiet settings):

```sh
CARGO_TERM_QUIET=true cargo build --workspace --locked
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-formal-harness --locked
mise run formal:verify
NOKO_FORMAL_ORACLE=1 mise run formal:test
NOKO_FORMAL_AENEAS=1 mise run formal:aeneas
```

## Completion criteria

- [x] O1–O3 cover the applicable modeled functions, audit checks, vector floor and staleness; required differential and migration tests pass. (evidence: `target/IMPL-07/evidence/P11-FX-GATES/formal-verify-r5.log` VERIFY-SUMMARY coverage_missing_modules=none audit_violations=none manifest_stale=false registry_drift=false EXIT_STATUS=0; live oracle `formal-test-ci-r5.log` (`NOKO_FORMAL_CASES=1000`) 260/260 passed; storediff divergences ratified in D-P11-GATES-DIV-RATIFY p7-decisions.md:1642; P9-O3-CLOSE accepted (lane accepted list); final lake build EXIT 0 in `target/IMPL-07/evidence/FINAL-HEAD/lake.log`)
- [ ] O4 optional boundary and O5 six fixture scenarios satisfy the matrix. (evidence for O5: `testdata/golden/interop/{a-session,b-resume,c-registry,d-history,e-package,f-filecompat}` replayed by `crates/tooling/noko-formal-harness/tests/interop_*.rs` (registry phase replays `registry_recovers_*` no longer ignored), `crates/core/noko-store-sqlite/tests/riela_gen13.rs`, `crates/core/noko-runner/src/runner/execution/tests/riela_resume.rs`; P9-O5-C accepted p7-decisions.md:668) (deferred to 1.1: O4 Aeneas extraction is an opt-in post-1.0 track, D-P9-AENEAS-DEFER p7-decisions.md:651 and P9-O4-B p7-decisions.md:653)
- [ ] O6 required CI gates pass; optional gate passes when explicitly enabled. (required gates done, see sub-items) (deferred to 1.1: the optional Aeneas gate, D-P9-AENEAS-DEFER p7-decisions.md:651)
  - [x] Matrix inventory and formal CI tasks are present.
  - [x] Integrity self-test rejects injected placeholders, scanner error, executable replacement and axiom dependency (`target/IMPL-07/evidence/P9-O6/integrity-selftest.log`).
  - [x] Formal coverage, live differential, standard test, harness, clippy and architecture checks pass (`target/IMPL-07/evidence/P9-O6/`). (evidence: `target/IMPL-07/evidence/P11-FX-GATES/formal-verify-r5.log` and `formal-test-ci-r5.log` EXIT 0; `target/IMPL-07/evidence/FINAL-HEAD/{clippy,archtest,lake}.log` EXIT 0 (D-FINAL-HEAD-GATES p7-decisions.md:1763); workspace nextest 8827/8827, which includes noko-formal-harness (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772))
  - [ ] Opted-in Aeneas extraction passes (`target/IMPL-07/evidence/P9-O6/aeneas.log`). (deferred to 1.1: Aeneas cannot translate the noko_fsafe str-pattern/FnOnce signatures; the bridge stays opt-in and post-1.0, D-P9-AENEAS-DEFER p7-decisions.md:651, P9-O4-B p7-decisions.md:653)

## Progress Log

### 2026-12-02: P9-O1-INFRA evaluator migration
Moved the proved bounded retry evaluator to `Oracle/Groups/Foundation/Eval.lean` and reused it in saturation dispatch. The strict request parser, codec derivation, registration and coverage infrastructure remain incomplete; O1 and O2 are not complete.

### 2026-12-02: P9-O1-INFRA partial repair
A proved bounded backoff evaluator removes the large-exponent rejection, but the requested registry migration, strict parser, codec classes and deriving, coverage framework and exclusions remain incomplete. The verification summary now identifies missing modules. The obsolete Python coverage script was removed.

### 2026-12-02: P9-O1-INFRA partial
Private-name audit and negative fixture implemented; the protocol specification and verification wrapper were updated. The Lean coverage command, strict parser, codec derivation, registry and examples remain outstanding. The initial model build encountered a concurrent WebPublicIpGuard edit; a subsequent formal verification build passed. Coverage inventory remains unavailable until Oracle.Coverage exists.

### 2026-11-28
Plan authored for Phase 9; implementation and its verification remain future work after GATE-0.

### 2026-12-02: P9-O1-INFRA-4 partial progress
Added group registry skeletons, initial explicit Common codecs, and a preliminary environment-based coverage checker. The smoke checks examples and registry and uses a dedicated line reader with a 120-second timeout. O1 and O2 remain in progress: complete Common codecs and registrations, exclusions, coverage classification tests and validation, and registry JSONL metadata before treating coverage as authoritative.

### 2026-12-02: P9-O1-INFRA-4 review repair
Wired group registries into the table, validated exclusion metadata and targets, filtered additional generated declarations, and wrote the sorted coverage inventory. O1/O2 remain in progress: Common codecs and 28 eligible Common registrations are still missing; `formal:verify` therefore fails. Registry JSONL and protocol replay for every example remain outstanding.

### 2026-12-02: O1/O2 closeout

Oracle coverage is 818/818 and `formal:verify` passes; the three W8-REC-06 proofs were reproved without `bv_decide`, preserving the axiom allowlist. Evidence: `target/IMPL-07/evidence/P7-90/coverage.log` and `formal-verify.log`. Earlier partial-progress entries are historical. O3–O6 remain separate.

### Session: 2026-12-05 — P9-PLUGLEAN-CLOSE

The plugin closeout inventory records the current per-crate modules, listed entries, vectors, and theorem counts in `target/IMPL-07/evidence/P9-PLUGLEAN-CLOSE/plugin-coverage.md`. Divergence source references and open findings are in `target/IMPL-07/evidence/P9-PLUGLEAN-CLOSE/divergences.md`; unresolved hook decisions are in `target/IMPL-07/evidence/P9-PLUGLEAN-CLOSE/needs-hook.md`. The ledger still contains todo and residual rows, and hook decisions remain unresolved, so closeout is not complete. Verification and regeneration results are recorded separately in the closeout evidence directory.

### Session: 2026-12-06 — P9-O6 closeout

Added the matrix inventory, offline CI tasks, and isolated integrity self-test.
O3–O6 remain in progress until the required gates and outstanding coverage pass;
the plan remains active. Verification logs and final exit statuses are under
`target/IMPL-07/evidence/P9-O6/`. The integrity self-test passed; consult the
individual gate logs for current failures, including optional Aeneas limitations.

Review repair: the integrity self-test now verifies clean scanner baselines and
the specific `forbidden sorry` and `forbidden admit` diagnostics. The self-test
and formatting checks pass. Shared and isolated build retries and their exit
statuses are recorded in the same evidence directory; coverage and opted-in
Aeneas remain pending on their respective owners.
The wrapper-bypassed isolated harness passed all 252 tests, including both
matrix tests (`harness-direct.log`), and strict clippy passed (`clippy-direct.log`).
`archtest-direct.log` records three failures caused by an EnvIsolation violation
in `crates/plugins/instagram/core/src/transport.rs`, outside this slice. The
standard and formal CI test task retries still fail in the shared wrapper setup
with the `quote` compilation error; see `test.log` and `formal-test-ci.log`.

### Session: 2026-12-11 (bookkeeping reconciliation)
Checked the 5 unchecked criteria against code, evidence and `impl-plans/records/p7-decisions.md`. Result: 2 DONE (O1–O3; O6 required gates), 0 SUPERSEDED, 3 DEFERRED-1.1 (O4/O5 parent, which is deferred only for O4 Aeneas while O5 is done; the O6 parent for its optional gate; the opted-in Aeneas sub-item), 0 OPEN. The O1–O6 task table above is historical.
