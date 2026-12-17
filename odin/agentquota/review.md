# Noko `agentquota` implementation review (`odin/agentquota`)

## Verdict: APPROVED

Independent full-source audit, reference cross-checking against Noko `a5e62e1` and Riela `627cecc`, inspection of the fresh `.raven/noko-agentquota-check.log` gate run (`verify-attempt-5-exec-123`, Riela session `noko-agentquota-session-2`), and foreground adversarial verification probes (`.raven/agentquota-review3.gMUuP4Pu/`) confirm that all six blocking defects (**B1–B6**) and all three non-blocking items (**N1–N3**) from the prior review have been resolved with zero remaining blocking defects, zero disconnected models, zero no-op checks, and zero regressions.

No production source, test, proof, Quint model, vendor file, or repository gate was modified by this review; only `odin/agentquota/review.md` was updated, and all independent probe artifacts live under `.raven/agentquota-review3.gMUuP4Pu/`.

---

## Resolution of Prior Review Findings

| ID | Prior Defect | Verified Resolution |
|---|---|---|
| **B1** | Incomplete Q1–Q8 public consumer and process-lifecycle acceptance coverage | Resolved. Added separately compiled `odin/agentquota/consumer/race` driven by `odin/agentquota/tests/races.py` in `check.py` (both `-o:none` and `-o:speed`), covering 18 foreground process and two-thread concurrency cases: `switch`, `late-failure`, `same`, `aba`, `cancel`, `expiry` (exact equality over timeout), `timeout`, `stream`, `pre-expiry`, `pre-timeout`, `pre-cancel`, `final-expiry`, `final-timeout` (sample #5 inside Miko's final `Cancel_Check` callback), `oversize` (65,537 B), `exact` (65,536 B), `fragment`, `pipe` (descendant holding stdout + `Residual_Kill` group elimination), and `early-eof`, with exact `argv`, `cwd`, `HOME`, `PATH=/usr/bin:/bin`, absent `PROBE_SECRET`, stdin EOF, stderr canary non-leakage, `SIGTERM` ignored -> `SIGKILL` escalation, launch count fencing (`0` vs `1`), and `os.killpg` group elimination. Expanded `consumer/main.odin` assertions for Claude, Gemini/Antigravity, and Codex/Session across both `.Response` and `.Process` transports plus all 5 failure exit codes (`10, 11, 12, 13, 42`). |
| **B2** | Codex decoder accepted competing source shapes and silently dropped exhausted windows | Resolved in `odin/agentquota/decode_codex.odin:17-19,53-70`. Rejects root `"rate_limit"` / `"primary_window"` / `"secondary_window"` on `.Session`, rejects root and nested `"primary"` / `"secondary"` on `.Wham`, and rejects opposite-source window field names in `codex_window`. Covered by `test_review_decoder_regressions` and `test_codex_mixed_window_names_with_credits` in `odin/agentquota/review_regression_test.odin`. |
| **B3** | Codex decoder rejected valid JSON with leading whitespace | Resolved in `odin/agentquota/decode_codex.odin:41` (`if !json_document(data)`). Covered by `test_review_decoder_regressions`. |
| **B4** | Process I/O loop unconditionally slept `wait_ready` after EOF | Resolved in `odin/agentquota/process.odin:114-123` (`continue` immediately on `.Progress` and `.Eof` to resample `inspect_exit` without sleeping). Empirically verified on a compiled native bridge in `.raven/agentquota-review3.gMUuP4Pu/timing.log` (`3.77–4.75 ms` end-to-end with zero spurious 5 ms sleep). |
| **B5** | Kiro header parser rejected pipe-delimited plan-tier suffix (`\| Pro`) | Resolved in `odin/agentquota/decode_kiro.odin:49-54` (accepts end-of-line or whitespace-separated `\|` delimiter while rejecting unseparated trailing junk like `2025-01-01junk`). Covered by `test_review_decoder_regressions`. |
| **B6** | Out-of-range `Route`/`Source` enum values returned `.Unsupported` instead of `.Invalid` | Resolved in `odin/agentquota/reader.odin:79` (`k.route <= .Invalid \|\| k.route > .Kiro \|\| k.source <= .Invalid \|\| k.source > .Text`). Covered by `test_review_invalid_enum_bounds`. |
| **N1** | Muse `windowDurationMins: null` returned `.Malformed` | Resolved in `odin/agentquota/decode_muse.odin:61` (treats `null` as absent, using defaults `300`/`10080`). Covered by `test_review_decoder_regressions`. |
| **N2** | Kiro 1024-byte CRLF line boundary counted `\r` | Resolved in `odin/agentquota/decode_kiro.odin:26-28` (`\r` handled before `raw += 1`). Covered by `test_kiro_public_crlf_content_boundary` in `odin/agentquota/kiro_independent_test.odin`. |
| **N3** | Compile-time size bounds assertions | Resolved via `#assert(size_of(Reader) <= 32768)` and `#assert(size_of(Outcome) <= 4096)` in `odin/agentquota/reader.odin:132-133`, and `#assert(size_of(Process_Scratch) <= 262144)` in `odin/agentquota/process.odin:159`. |

---

## Verification Evidence

### Reviewed Artifacts & Digests
- `odin/agentquota/design.md`: `3cf25ddbbd84645a20d1d1d1fd162481b93fc6e80209ba7b84ec2db5c5edd0e2` (matches `design-review.md` and `.raven/agentquota.w5ma7wbc/inputs.json`)
- `odin/agentquota/design-review.md`: `a0de1a812200789ea9efc7e12242689726c23310369bc45773a539fdbcd270e1`
- `odin/agentquota/proofs/Agentquota.lean`: `325cacc5a7a6d8a3a952e8b211c84a62a0fdb548341302012f43b1bbf9a7e748`
- All `61/61` file SHA-256 digests in `.raven/agentquota.w5ma7wbc/inputs.json` match the workspace (`0` mismatches).
- `git status --short` confirms all changes are scoped exclusively to `odin/agentquota/` (zero vendor, gate, or other-package edits).

### Fresh Verify-Step Gate Log (`.raven/noko-agentquota-check.log`)
- `sh scripts/verify-design.sh agentquota recheck` (start and end): exit `0`, `axiom audit ok: odin/agentquota/proofs/Agentquota.lean (1131 declarations, 514 theorems, only propext/Classical.choice/Quot.sound)`, all three digests `OK`.
- `odin test odin/agentquota -vet -o:none` & `-o:speed` (`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `ODIN_TEST_THREADS=1`): `64/64` tests passed in `23.575ms` and `16.255ms`, exit `0`.
- `.raven/raven quint check odin/agentquota/model.qnt`: exit `0`.
- `quint test odin/agentquota/model.qnt --backend rust --match _run$`: `5/5` passing (`overlap_run`, `expiry_run`, `cancel_run`, `revoke_run`, `invalid_run`), exit `0`.
- `.raven/raven quint test odin/agentquota/model.qnt safe 1000 60 12345`: `No violation found`, `Replayed 1000 traces (agentquota) leaks=0 bad_frees=0` (`.raven/traces.0817482548`), exit `0`.
- `python -B odin/agentquota/check.py` (`.raven/quota-check.ug4w08b0`): exit `0`:
  - Lean `Agentquota.lean` + `tests/Admission.lean` oracle vs Odin `tests/admission`: `1,008/1,008` decisions matched in both `-o:none` and `-o:speed`.
  - `consumer-none` & `consumer-speed`: 7 route/source pairs × 2 public transports + 5 process failures rejecting plausible stdout.
  - `race-none` & `race-speed`: `18/18` foreground process and concurrent supersession fixtures passed.
  - `allocation-none` & `allocation-speed`: injected OOM allocation failure (`Out_Of_Memory` with `1` allocation attempt) and pre-setup expiry (`Expired_Grant` with `0` allocations).
  - `deps.py` on `odin/agentquota`, `odin/agentquota/consumer`, and `odin/agentquota/consumer/race`: exact transitive deps `{odin/agentquota, vendor/miko/process}` (plus entry dir); zero imports of `vendor/miko/agent`, `vendor/raven`, `odin/adapter`, `odin/flowapi`, `odin/cmd`, or `agentusage`.
  - `tests/replay_controls.py` (`.raven/quota-controls.cd4j952y`): all 3 pristine/mutated/restored controls (`route`, `expiry`, `stale`) passed with exact `STATE_MISMATCH` step and field assertions.
- `mise run build:noko`: exit `0`.

### Independent Foreground Review Probes (`.raven/agentquota-review3.gMUuP4Pu/`)

| Check | Command / Scope | Exit | Complete Log | Observed Result |
|---|---|---:|---|---|
| Design & proof re-audit | `sh scripts/verify-design.sh agentquota check` | `0` | `.raven/agentquota-review3.gMUuP4Pu/design-check.log` | `axiom audit ok` (`1131` declarations, `514` theorems, standard axioms only); digests `OK`. |
| Adversarial public-API & boundary probes | Compiled Odin probe (`probe.odin`, `-vet -o:none`) | `0` | `.raven/agentquota-review3.gMUuP4Pu/results.log` | Tracking allocator balanced (`total_allocs=2, leaks=0, bad_frees=0`); open descriptors stable (`fd_before=4 == fd_after=4`, `fd0=4 == fd1=4`); `u64` max clock (`before_max=Ok`, `at_max=Expired_Grant`); JSON token limit (`tok256=Ok`, `tok257=Malformed`); Claude price-metadata invariance (`same=true`); Gemini cross-grant denial (`Denied`), disabled sibling + RFC3339 offset equivalence (`Ok`, `Seven_Day`, `61000`); Muse RFC3339 `observedAt`/`resetsAt` (`Ok`, `obs=1000`, `reset=2000`). |
| Native fast-bridge latency probe (B4) | Compiled C bridge (`fast_bridge`) via `timing_probe.odin` | `0` | `.raven/agentquota-review3.gMUuP4Pu/timing.log` | `10/10` `Ok` with `3.77–4.75 ms` minimum end-to-end latency (confirms elimination of post-EOF `wait_ready` sleep). |

---

## Findings

### Blocking Findings
None.

### Non-Blocking Observations (Follow-Up Polish Only)
1. **Descriptor-count stability and `final-cancel` in `consumer/race` (`odin/agentquota/consumer/race/main.odin`, `odin/agentquota/tests/races.py`)**: Our independent probe confirmed descriptor stability (`fd0=4 == fd1=4`) across process runs, and `final-expiry`/`final-timeout` already exercise Miko's `Cancel_Check` callback at sample #5 (`process_cancelled` checks `.Cancelled` before clock sampling). Adding an explicit `probe_open_descriptors()` assertion around `consumer/race` and a `final-cancel` case would further tighten Q7 regression coverage.
2. **Per-field assertions and additional Q1/Q3/Q8 unit vectors (`odin/agentquota/consumer/main.odin`, `odin/agentquota/*_test.odin`)**: `consumer/main.odin` asserts complete field projections for Claude, Gemini/Antigravity, and Codex/Session, while Codex/Wham credits, Muse observation/duration, and Kiro billing-cycle/credit fields are asserted in the package tests rather than `consumer/main.odin`. Similarly, Claude price-metadata invariance, Gemini disabled-sibling + offset equivalence + cross-grant denial, Muse RFC3339 timestamps, 256-vs-257 JSON tokens, and `u64` clock maxima all passed in our independent foreground probe (`.raven/agentquota-review3.gMUuP4Pu/results.log`) and can be promoted into permanent unit tests in a future polish pass.
3. **`core:os` import in `process.odin` and historical status headers (`odin/agentquota/process.odin:4,90`, `implementation.md`, `tests.md`)**: `process.odin:90` uses `os.exists` (verified zero temporary allocations) to distinguish missing `executable` (`.Unavailable`) from missing `cwd` (`.Temporary`) on Darwin `ENOENT`; replacing it with `vendor/miko/process` `file_type`/`is_searchable_dir` would remove the `core:os` import. `implementation.md` and `tests.md` retain chronological retry-stage headings ("stage open") and record the sandbox-denied `AF_UNIX` bind in unrelated `odin/pdfcli/tests/check.py:248` during `mise run test`.

---

## Source Map, Ledger, Recovery Cases, and P6 Service Accounting

Independently verified against `.raven/durable/evidence.coml7r_q/noko/` (Noko `a5e62e1`), `.raven/durable/evidence.coml7r_q/riela/` (Riela `627cecc`), and `docs/migration/{references,riela,capabilities,cli-differences,deferred,replacements,assignments,issues,service}.tsv`:

- **References, alternatives, and replacement decisions**:
  - `references.tsv` rows `18` (`design-docs/specs/design-muse-acp-and-unified-usage.md`), `182` (`impl-plans/active/muse-04-unified-usage.md`), `184` (`impl-plans/active/muse-06-composition-wiring.md`), and `387` (`impl-plans/completed/p2-10-usage-dispatch-cli-bin.md`), plus Rust `crates/ai-agents/noko-ai-agents/src/utilities/usage/{mod,claude,codex,gemini,muse,kiro,runner}.rs` (6 registered routes across 5 implementations at `mod.rs:189-197`).
  - `riela.tsv` rows `76` (`design-docs/specs/design-open-model-provider-routing.md`), `511` (`impl-plans/completed/open-model-provider-routing.md`), and `673` (`impl-plans/process-admission-deadline.md`), plus `Sources/RielaAdapters/LocalProcess.swift`.
  - Replacement decision preserved: host-supplied bounded `Reply` bytes or explicit host-authorized one-shot local bridge (`argv = [exe, "quota-read", route, source]`, `HOME` + `PATH=/usr/bin:/bin`, stdin EOF, typed exit codes `10..13`) replaces live vendor CLI probing, `--v2` retry, status-file watchers, credential-store reads, and transparent stale session fallback. Muse `server_sent_no_usage` deliberately maps to `.Missing` instead of synthetic zero windows. Native vendor CLI compatibility and live providers remain outside scope and unverified.
- **Capabilities, CLI differences, assignments, issues**:
  - `capabilities.tsv:595` (`vemna-feature:agent-gateway.md:10. Subscription usage reader`) now has approved package/consumer evidence in `odin/agentquota`, while remaining **open** at the end-to-end journey level until CLI, service, and restart joins land; row `291` (workflow usage) is separate.
  - `cli-differences.tsv` has no subscription usage leaf; row `59` (`noko provider save`) confers no quota grant.
  - `assignments.tsv` has no unclassified triage rows for subscription quota; `issues.tsv` contains no subscription-quota-specific closure items.
- **Exclusions (`replacements.tsv` / `deferred.tsv`) — zero inherited, downstream outcomes remain open**:
  - `vemna-feature:agent-gateway.md:15. Tests (Tests)` (`replacements.tsv:145`) -> `odin/agentquota/consumer` + `consumer/race` cover local Q1–Q8; R4 provider stream/cancel/charge remains open.
  - `vemna-feature:agent-gateway.md:16. Conformance tooling (scripts)` (`replacements.tsv:322`) -> `tests/replay_controls.py` (`route` control) + `tests/admission` cover local conformance; R4 unavailable model rejection remains open.
  - `vemna-feature:agent-gateway.md:18. Documentation and project meta (not ported as code)` (`replacements.tsv:116`) -> registry audit against `mod.rs:189-197` verified for all 6 routes; doc-only entries have no runtime operation.
  - `vemna-feature:agent-gateway.md:Risks and hard parts` (`replacements.tsv:117`) -> `consumer/race` (`cancel`, `expiry`, `timeout`, `stream`, `pipe`, `early-eof`, `switch`, `aba`) covers local process cleanup; host/service contention remains open.
  - `vemna-feature:agent-gateway.md:Surprises found while reading` (`replacements.tsv:118`) -> Q4/Q5 no-data (`.Missing`) and zero-capacity (`0/0` hit + preserved explicit/absent credit percent) verified.
  - `vemna-feature:agent-gateway.md:Pinned revision versus sibling checkout` (`replacements.tsv:132`) -> pinned Q3 Gemini/Antigravity vectors verified; sibling AI Usage Gauge unit/reset comparison remains pending.
  - `vemna-reference:agent-gateway.md` (`replacements.tsv:365`) -> broader gateway evidence remains open.
  - `vemna-feature:agent-gateway.md:14. CLI (...)` (`deferred.tsv:13`, `control`) -> pending CLI two-poll reset and discovery join.
  - `vemna-feature:agent-gateway.md:17. Packaging and release (...)` (`deferred.tsv:9`, `bundle`) -> pending installation/packaging join.
- **Recovery cases (`recovery-cases.md`)**:
  - `RC3` (late-result rejection & redaction) and `RC4` (ownership transfer fencing) have verified package, Quint/replay, and concurrent foreground process (`consumer/race`) coverage for local quota acquisition; oversized handovers, timer ownership transfer, and durable restart remain pending downstream lanes. `RC1` and `RC2` have no local quota transition. No RC closes in this package stage.
- **P6 Service gates (`service.md` / `service.tsv`)**:
  - `impl-plans/active/p6-server-http-graphql.md`: historical line `903` precedes owned ingress `905–909` and correction `969`.
  - `impl-plans/active/p6-plugin-host-catalog.md`: historical line `1162` precedes durable Gather recovery `1171–1174` and correction `1221`; line `722` (pricing) is outside quota reads.
  - Approval of `odin/agentquota` covers the bounded decoder, two-slot ownership/settlement state machine, Lean proof, Quint model/replay, and offline public consumer/process contract only. CLI, authenticated loopback GraphQL, two-poll reset straddling, unchanged per-turn ledger (`agentusage`), AI Usage Gauge cross-check, and restart recovery remain separate open joins.
