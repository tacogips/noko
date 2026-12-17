APPROVED

# Design review: `odin/agentpolicy/design.md` (R4 agent policy and single-turn consumer)

Independent design review and Lean 4 formal proof authoring for `odin/agentpolicy`
in Riela session `noko-agentpolicy-session-1`. `odin/agentpolicy/design.md` was
audited line by line against `docs/migration/runtime.md` (R4), the local Rust
reference snapshot (`.raven/reference/crates/{ai-agents,services/noko-adapter}`),
Riela references (`.raven/reference/Sources/RielaAdapters`), and the pinned
`vendor/miko/{agent,claude,codex,process,wire}` implementation. Only
reviewer-owned `odin/agentpolicy/design-review.md` and
`odin/agentpolicy/proofs/Agentpolicy.lean` were authored; `odin/agentpolicy/design.md`,
`odin/adapter`, `odin/flowrun`, `vendor/miko`, CLI commands, and repository gates
remain untouched.

## Rationale

`odin/agentpolicy/design.md` satisfies every functional, authorization,
lifecycle, accounting, resource-bound, package-ownership, and verification
requirement of R4 on macOS (Darwin, Odin `dev-2026-12`) with no blocking
contradictions or safety flaws:

- **Complete 14-vendor inventory and Riela/Rust boundary parity:** Independently
  verified all 14 `Vendor` variants and canonical IDs against
  `.raven/reference/crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and
  `vendor/miko/agent/catalog.odin` (`claude-code`, `codex`, `cursor`,
  `cursor-acp`, `kiro-acp`, `opencode-acp`, `muse-acp`, `pi-rpc`, `antigravity`,
  `cursor-api`, `openai`, `anthropic`, `gemini`, `openrouter`), the 6
  subscription usage providers and exact `UsageSource` sets in
  `utilities/usage/{mod,claude,codex,kiro,muse,gemini}.rs` (`ClaudeCode`: CLI
  stdio/OAuth; `Codex`: CLI stdio/OAuth/session fallback; `KiroAcp`: CLI text;
  `MuseAcp`/`Antigravity`/`Gemini`: CLI JSON), `AgentGatewayNodeAdapter.swift`
  `gatewayVendor` mappings, and `noko-adapter/src/agent_routes.rs`
  (`CursorCliAgent → CursorAcp`, `Cursor → CursorSdk` with no substitution).
  Historical catalog flags (`supports_mcp`, `supports_models`, `supports_usage`,
  `supports_transcription`) are cleanly separated from executable rights, and
  `Decision_Provider { Unspecified, TypeSafe, OpenRouter }` is preserved
  independently of `Vendor` with no silent downgrade to JSON prompting.
- **Explicit authority separation and fail-closed intersection (I1):**
  `capabilities(id)`, pure allocation-free `resolve(request, policy, launcher,
  workspace, limits) → (Route, Reason)`, trusted single-use `issue(route,
  host_serial) → (Grant, Reason)`, and `worker.execute` keep selection,
  authority issuance, and execution strictly separate. Admission enforces the
  stated precedence order (`Missing_Authority` → `Duplicate` → `Stale` →
  `Invalid_Request` → `Unknown_Vendor` → `Unsupported_Decision` →
  `Unsupported_Fetch` → `Unsupported_Transport` → `Unsupported_Feature` →
  `Denied` → `Invalid_Input` → `Stale`), checks lengths before content
  comparison to prevent unbounded scans on oversized equal-length inputs, and
  forbids clamping, fallback, or ambient discovery.
- **Pinned `vendor/miko` alignment without copying Miko or `odin/adapter`:**
  Verified every runtime parameter against `vendor/miko/{agent,claude,codex,process,wire}`:
  - Package split obeys `odin-package-design`: pure `odin/agentpolicy` imports
    only `base`/`core` and `vendor/miko/agent`; `odin/agentpolicy/replay`
    imports only `odin/agentpolicy`; `odin/agentpolicy/worker` composes
    `odin/agentpolicy` with `vendor/miko/{agent,codex,claude,wire}` without
    touching `odin/adapter`, `odin/cmd`, `odin/flowrun`, SQLite, or network.
  - `agent.run_turn` is invoked once with `agent.AGENT_PROTOCOL_VERSION`,
    `retry.max_attempts = 1` (overriding `default_config`'s `2`), `NoTools`,
    `permissions = .None`, and no separate `open`/`prompt`/`interrupt`/`close`
    calls.
  - Prompt cap (`1..65536` bytes) has worst-case 6x JSON expansion (`393,216`
    bytes) plus Claude's 81-byte envelope or Codex's `turn/start` envelope +
    128-byte model + 115-byte `Approved` schema (`< 394,300` bytes), fitting
    strictly inside the `1,048,576`-byte (`1 MiB`) `max_frame_bytes` and
    `8,388,608`-byte (`8 MiB`) `max_turn_bytes`/`max_session_bytes` caps, which
    in turn satisfy both `claude.resolve_options` and `codex.resolve_options`.
  - Path bounds (`1..1023` bytes, absolute, nonroot, clean components, `HOME`
    strictly below `cwd`, disjoint `CODEX_HOME` strictly below `cwd` for Codex,
    `CODEX_HOME` forbidden for Claude, `PATH=/usr/bin:/bin` + `HOME` for Claude)
    satisfy `process.PATH_MAX_BYTES` (`1024`), `process.abs_clean`,
    `process.under`, `claude/options.odin`, and `codex/options.odin`.
  - Monotonic clock sampling (`now < last` regression, `now - start >= deadline`
    with guarded `u64` subtraction, positive remaining `1..300,000` ms +
    `1,000` ms driver backstop `1,001..301,000` ms ≤ `86,400,000` ms
    `MAX_TIME_MS`) prevents wrap even at `max(u64)` and never passes `0` to
    Miko driver options.
  - Structured `Approved` output schema is single-line valid JSON matching
    `codex.validate_turn`, and `wire.json_parse` in a temporary `wire.Wipe_Arena`
    rejects escaped duplicate keys, trailing junk, fences, and extra fields
    while mapping `.Memory` to `Out_Of_Memory` and wiping temporary buffers.
- **Single-use grant, run lifecycle, terminal evidence, and zero-IO accounting
  (I2–I5):** Reserving `Grant` (`Fresh → Held`) after pure `resolve` + binding
  comparison and strictly before any user callback (clock, cancel poll, sink, or
  Miko) guarantees nonmatching calls cannot spend the real owner's grant while
  reentry sees `Duplicate`. `Run` (`Held → Running → Stopping → Done`) enforces
  single-owner full `Attempt + serial` tickets, zero charge on prelaunch stop,
  at-most-once dispatch/charge, first-cause latching, independent retention of
  primary and close `agent.Error_Kind` plus `cleanup_failed` and conservative
  unresolved-dispatch flagging, strict `end_turn` + valid output + clean close +
  continued authority + valid accounting for publication, and absorbing `Done`.
  Turn `agent.Usage` rejects unknown presence bits and nonfinite/negative
  present cost while zeroing unused storage; `assess(vendor, source, snapshot,
  now_s, ttl_s)` keeps `Unsupported`, `Unavailable`, `Unauthorized`,
  `Token_Expired`, `Stale`, `Expired`, `Invalid_Usage`, and measured zero
  (`10,000` bps remaining) strictly distinct without IO.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-agentpolicy-session-1` |
| Toolchain | Lean `4.36.0` (`arm64-apple-darwin24.6.0`), `.raven/raven lean prove` |
| Prove command | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/agentpolicy/proofs/Agentpolicy.lean` (foreground, checkout-hashed isolated run dir from `python3 -B scripts/odin_paths.py`, cleaned on exit) |
| Prove log | `.raven/agentpolicy-review/prove.log` |
| Prove exit status | `0` |
| Axiom audit | `axiom audit ok: odin/agentpolicy/proofs/Agentpolicy.lean (1684 declarations, 687 theorems, only propext/Classical.choice/Quot.sound)` |
| Record / check logs | `.raven/noko-agentpolicy-record.log` and `.raven/noko-agentpolicy-check.log` absent (first design-review pass) |
| Prior inventory log | `.raven/noko-agentpolicy-design-inventory-r2.log` inspected (`exit=0`; independently verified against Rust, Miko, and Riela sources) |
| Design file SHA-256 (preserved) | `87687cb355cbce818e7db38d30636bc96c2c4fcb54420fd1fdd86140ac3e578a  odin/agentpolicy/design.md` |
| Proof file SHA-256 | `695c1839777b93967caddd8e58a50ada526083deeed5165339ff73887d227df9  odin/agentpolicy/proofs/Agentpolicy.lean` |
| Digest log | `.raven/agentpolicy-review/digests.log` |
| Forbidden-token scan | `.raven/agentpolicy-review/tokens.log` (`sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial` matched only header comment line 41) |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; weakens no proof obligation) |

## Theorem coverage (`odin/agentpolicy/proofs/Agentpolicy.lean`, namespace `Agentpolicy`)

1. **Vendor catalog & authority intersection (Invariant 1):**
   - `allVendors_len`, `mem_allVendors`, `enabled_vendors_count`,
     `blocked_vendors_count`, `transportEnabled_iff`,
     `outputSupported_implies_enabled`, `approved_only_codex`,
     `usage_provider_count`, `usage_providers_exact`
   - `resolve_ok_implies_intersection`: proves admission implies every
     capability, consent, nonzero revision, identity/model/launcher/workspace
     match, `trustedProfile`, workspace isolation/launch/read flags, operation
     and output masks across policy/launcher/workspace, input validity, global
     maxima, and all three ceiling bounds simultaneously
   - `blocked_vendor_never_admitted`, `decision_never_admitted`,
     `fetch_never_admitted`, `missing_consent_never_admitted`,
     `missing_trusted_profile_never_admitted`,
     `missing_workspace_right_never_admitted`, `missing_mask_bit_never_admitted`,
     `excess_limit_never_admitted`, `claude_approved_never_admitted`
2. **Checked increments, prompt/frame headroom, and `UInt64` clock arithmetic:**
   - `checkedAddNat_reject_unchanged`, `checkedAddNat_le_cap`,
     `checkedAddU64_spec`, `checkedAddU32_spec` (exact `UInt64`/`UInt32` ↔ `Nat`
     equivalence over full `[0, 2^64 - 1]` and `[0, 2^32 - 1]` ranges)
   - `checkedFold_le`, `checkedFold_eq`, `stream_fold_bounded` (arbitrary finite
     event/byte streams never exceed configured caps)
   - `prompt_worst_case_fits_frame` (`6 * promptLen + 1024 < 1_048_576` for all
     `promptLen <= 65_536`)
   - `sampleClockU64_regression_none`, `sampleClockU64_expired_none`,
     `sampleClockU64_spec` (`1 <= rem <= deadline <= 300_000`, backstop in
     `1_001..301_000 <= 86_400_000`, never `0`, no wrap),
     `sampleClockU64_max_clock_safe` (safe at `2^64 - 1`)
3. **Grant & Run lifecycle machine and publication conjunction (Invariants 2–5):**
   - `init_inv`, `step_caps_const`, `trace_caps_const`, `step_grant_monotone`,
     `trace_grant_monotone`, `step_preserves_inv`, `trace_preserves_inv`
   - `begin_nonfresh_identity`, `dispatch_after_launch_identity`,
     `prelaunch_stop_zero_charge` (one-use grant, at-most-once dispatch, zero
     charge on prelaunch stop)
   - `wrong_ticket_is_identity`, `stopping_blocks_progress_and_second_stop`,
     `finish_before_return_rejected`, `done_absorbing_step`,
     `done_absorbing_trace` (single-owner ticket equality, first-cause latching,
     drain/return precondition, absorbing terminal state)
   - `classify_ok_iff` (exact iff publication conjunction: no latched stop, no
     final sampled stop, `attempts = 1`, `primaryErr = none`, `closeErr = none`,
     `stopClass = endTurn`, `outputValid = true`, `usageValid = true`)
   - `primary_and_close_both_survive`, `reachable_safety` (combined reachable
     bounds, publication conjunction, zero output/usage on failure)
4. **Subscription usage freshness and window arithmetic (`assess`, Invariant 5):**
   - `windowRemainingBps_bounds`, `windowRemainingBps_zero_measured`,
     `windowRemainingBps_full_or_hit`, `windowActive_none_not_expired`,
     `windowActive_le_excluded`
   - `ageU64_no_wrap`, `isFreshU64_iff` (full `UInt64` timestamp subtraction
     safety)
   - `minRemainingList_none_iff`, `minRemainingList_le_mem`,
     `minRemainingList_le_max`, `minRemainingList_zero_of_hit`
   - `assess_zero_ttl_invalid`, `assess_unsupported_pair`,
     `assess_absent_unavailable`, `assess_future_capture_invalid`,
     `assess_window_overflow_invalid`, `assess_ttl_expired`,
     `assess_fresh_source_limit_hit_forces_zero`,
     `assess_credits_only_no_percentage`, `assess_measured_zero_gives_10000`

## Residual assumptions and implementation notes

- **Specification boundary:** `Agentpolicy.lean` proves mathematical
  authority-intersection implications, `UInt64`/`UInt32` checked-increment and
  clock/freshness arithmetic, Grant/Run lifecycle invariants over arbitrary
  finite traces, settlement classification, and subscription assessment rules
  without new FFI. It does not prove Odin compilation, atomic memory ordering,
  pointer stability, allocator OOM unwinding, strict UTF-8/JSON decoding,
  Darwin syscalls/process-group reaping, or pinned `vendor/miko` runtime
  behavior. Those properties must be verified at implementation via Quint
  (`--backend rust`), external Odin ITF replay with semantic negative controls,
  `deps.py` transitive import checks, debug/optimized native allocator-tracking
  tests, and isolated offline synthetic-executable driver tests.
- **`Decision` requests with `TypeSafe`:** Because `design.md` step 2 requires
  a valid canonical vendor ID from the 14-vendor catalog for all operations
  before returning `Unsupported_Decision`, callers constructing `TypeSafe`
  decision requests under this R4 contract must still supply a valid canonical
  vendor ID (e.g., an enabled turn vendor or `openrouter`) to observe
  `Unsupported_Decision` rather than `Invalid_Request`/`Unknown_Vendor`. When
  `TypeSafe` is enabled in a later increment, the vendor-ID requirement should
  be scoped to vendor-backed operations only.
- **Disjoint `HOME` and `CODEX_HOME` & anti-forgery:** Implementation should
  enforce path disjointness symmetrically on component boundaries
  (`!under(home, codex_home) && !under(codex_home, home)`) in addition to both
  lying strictly below `cwd`, and attach a private admission marker to `Route`
  and `Grant` so `issue` and `begin` reject caller-forged structs even before
  `worker.execute`'s full `resolve` recomputation.
- **`stream_bytes` vs `ResponseSnapshot` deliveries:** Because `design.md`
  requires `result_bytes <= stream_bytes` and counts every Miko delivery
  (including Claude's final `ResponseSnapshot` and `turn_close_warning` when
  close fails after success), callers expecting both deltas and a final
  snapshot of full `result_bytes` must provision `stream_bytes >= 2 * result_bytes`
  (or larger when `ThinkingDelta`/`Warning` events are expected).
- **Approval scope:** Strictly covers `odin/agentpolicy/design.md`
  (`87687cb3…`) and `odin/agentpolicy/proofs/Agentpolicy.lean` (`695c1839…`).
  Any modification to either file invalidates this approval and requires
  re-running `.raven/raven lean prove` and a renewed design review.

## Session 2 re-review and migration ledger cross-checks (`noko-agentpolicy-session-2`)

Following session rotation into `noko-agentpolicy-session-2`, `odin/agentpolicy/design.md`
(`87687cb355cbce818e7db38d30636bc96c2c4fcb54420fd1fdd86140ac3e578a`) and
`odin/agentpolicy/proofs/Agentpolicy.lean`
(`695c1839777b93967caddd8e58a50ada526083deeed5165339ff73887d227df9`) were verified
unchanged and independently re-audited against the durable evidence trees under
`.raven/durable/evidence.6pu_ekhj/noko/` and `.raven/durable/evidence.6pu_ekhj/riela/`,
pinned `vendor/miko/{agent,claude,codex,wire}`, prior logs, and the migration ledger.

### Fresh verification and prior retry logs

- **Lean proof re-verification:** `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/agentpolicy/proofs/Agentpolicy.lean`
  (checkout-hashed isolated scratch via `python3 -B scripts/odin_paths.py`, cleaned on exit)
  exited `0`; complete log: `.raven/agentpolicy-review-s2/prove.log`
  (`axiom audit ok: odin/agentpolicy/proofs/Agentpolicy.lean (1684 declarations, 687 theorems, only propext/Classical.choice/Quot.sound)`).
  Zero `sorry`, `admit`, `axiom`, `native_decide`, `implemented_by`, `extern`, `unsafe`,
  `opaque`, or `partial` tokens exist in `Agentpolicy.lean` (only the header comment at line 41).
- **Prior `.raven/noko-agentpolicy-record.log`:** Passed (`axiom audit ok`, all three files `OK`);
  no proof compilation failures.
- **Prior `.raven/noko-agentpolicy-check.log` and `implementation.md` / `tests.md`:**
  `verify-design.sh agentpolicy recheck` exited `0`; `odin test odin/agentpolicy` passed 46
  tests in both `-o:none` and `-o:speed` with `-vet` and `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`;
  `.raven/raven quint check odin/agentpolicy/model.qnt` exited `1` because `model.qnt` does not
  yet exist. Implementation remains incomplete (`odin/agentpolicy/worker` closed Miko switch,
  return/output validation, `model.qnt`, external replay, fixture integration, and negative
  controls are still pending for Terra). Neither `design.md` nor `Agentpolicy.lean` required
  modification.

### Evidence mapping (`references.tsv` and `riela.tsv`)

| Index / Source path | Inspected durable path | Decision, alternatives & observable outcome |
|---|---|---|
| `references.tsv`: `design-docs/specs/design-aiagents-acp.md`, `design-docs/specs/design-muse-acp-and-unified-usage.md`, `impl-plans/active/p6-acp-agents-typed-providers.md`, `impl-plans/active/muse-03..07` | `.raven/durable/evidence.6pu_ekhj/noko/crates/ai-agents/noko-ai-agents/src/{core/vendor.rs,utilities/usage/mod.rs}` and `crates/services/noko-adapter/src/agent_routes.rs` | Retained exact 14-vendor catalog (`Vendor::ALL`) and 6 subscription usage providers (`ClaudeCode`, `Codex`, `KiroAcp`, `MuseAcp`, `Antigravity`, `Gemini`) from final Rust sources rather than earlier 9/13-vendor plan counts. Alternatives: porting Rust `noko-adapter` or duplicating `odin/adapter` (rejected to avoid a parallel Miko copy and keep `odin/adapter` intact). Only `claude-code` (`text`) and `codex` (`text`, `approved`) execute in R4; the other 12 transports, `Decision` (`TypeSafe`/`OpenRouter`), and `Subscription_Fetch` fail closed with typed reasons before launch. |
| `riela.tsv`: `design-docs/specs/design-open-model-provider-routing.md`, `design-docs/specs/design-agent-prompt-overflow-guard.md`, `impl-plans/completed/prompt-overflow-guard-04-failure-kind-consumers.md` (lines 94–111) | `.raven/durable/evidence.6pu_ekhj/riela/Sources/RielaAdapters/{AgentGatewayNodeAdapter.swift,AgentGatewayACPV2Turn.swift,GatewayTurnLifetime.swift}` | Separated vendor identity from transport choice and rejected unknown routing/feature fields instead of silently defaulting. Preserved `AgentGatewayACPV2Turn` distinction between accepted, progress updates, and explicit terminal stop evidence, and `GatewayTurnLifetime` synchronous drain-through-shutdown semantics inside `vendor/miko` + `worker.execute`. Alternative: exposing open `Session_Config` or generic stdio worker (rejected). |

### Ledger cross-checks (`capabilities.tsv`, `cli-differences.tsv`, `deferred.tsv`, `replacements.tsv`)

- **`capabilities.tsv` (`agents` route, 100 rows: 62 ported, 19 replaced, 19 excluded):**
  Every row starts unverified in Odin. This design covers only the headless R4 policy,
  grant/lifecycle/accounting contract, and `odin/agentpolicy/worker` single-turn Miko consumer
  for `claude-code` and `codex`. Multi-vendor ACP/Pi/HTTP execution, model listing, transcription,
  typed decisions, and subscription IO remain explicitly blocked and open for later increments.
- **`cli-differences.tsv` (`agents` / provider leaves):** `noko provider save` (`agents`) and
  `noko model show` (`triage`) are CLI/catalog surfaces outside `odin/agentpolicy`; they remain
  pending downstream CLI/service integration.
- **`deferred.tsv` (`agents`-routed Phase 8 rows):**
  `vemna-feature:agent-gateway.md:14. CLI (...)` (`control`),
  `vemna-feature:agent-gateway.md:17. Packaging and release (...)` (`bundle`), and
  `vemna-feature:app-web.md:S8. Web API projection, route table, console GraphQL provider` (`service`)
  remain deferred outside this package.
- **`replacements.tsv` (`provider` gate, 9 excluded IDs — no exclusion inherited):**
  - `vemna-feature:agent-gateway.md:15. Tests (\`Tests\`)` and `16. Conformance tooling (\`scripts\`)`:
    consumer is `odin/agentpolicy/worker` + external replay/fixture suite; fixtures are local
    synthetic Claude/Codex executables plus Quint/ITF replay; **unresolved** until Terra implements
    `worker`, `model.qnt`, and passing offline fixture/replay checks.
  - `vemna-feature:delta-53f3a229.md:3.4 RielaCLI and RielaServer: model/provider catalog, pairing, remotes (14 + 5 files)`,
    `2.4 Model and provider catalog (Models view)`, and `Models view`:
    consumer is future catalog/CLI/GraphQL/UI surfaces (not `odin/agentpolicy`); **unresolved**
    pending downstream R1/R6/surface stages.
  - `vemna-feature:gateways-c.md:1. Package manifest`, `Package manifest`,
    `Credential environment variables (names only)`, and `Platform notes`:
    package/platform notes are replaced by explicit `vendor/miko/agent` catalog + host-owned
    `Launcher`/`Workspace` contracts with no ambient credential/env discovery; consumer verification
    for HTTP credential env boundaries remains **unresolved** pending future HTTP provider increments.

### Recovery cases (`docs/migration/recovery-cases.md`)

- **Applicable ID: `RC3` (Prompt overflow during stall recovery).**
  - *Current package checks (design/proof level; native worker still pending):* `design.md` enforces
    a bounded local prompt cap (`1..65536` bytes, worst-case 6x JSON expansion proven `< 1 MiB`
    frame in `prompt_worst_case_fits_frame`), rejects oversized prompts at admission before any
    driver launch (`Invalid_Input`, zero launches/charges), separates local admission rejection,
    elapsed deadline (`Timeout`), explicit provider failure (`Driver_Failed`/`Refused`/`Truncated`),
    and uncertain provider effects (`unknown_outcome`/conservative `unresolved`), prohibits prompt
    echoing in receipts/logs, and accounts each dispatched turn at most once with unreported usage
    distinct from measured zero.
  - *Pending consumer tests (outside this package):* `codexturn` redacted handover assembly and
    provider overflow fixtures, `runstate`/`runhost` heartbeat-only/fenced-attempt/explicit-retry
    lifecycle tests, and `agentusage` duplicate/out-of-order terminal event replay remain open
    downstream.
- **`RC1`, `RC2`, `RC4`:** Owned by `runstore`/`catalog`/`runstate`/`runhost` and future
  scheduler/remote lanes; kept outside `odin/agentpolicy`.

### P6 service and plugin gates (`docs/migration/service.md` and `service.tsv`)

- **Directly applicable `dispatch` line — `impl-plans/active/p6-plugin-host-catalog.md:325`**
  (historical `agent host close failed` remained unclassified because the recorded error omitted
  the underlying close outcome; later closeout reconciliation at `:1221` confirmed the gap stayed
  open for IMPL-07): `design.md` and `Agentpolicy.lean` (`primary_and_close_both_survive`,
  `classify_ok_iff`) eliminate this failure mode by recording primary and close `agent.Error_Kind`
  independently alongside `cleanup_failed`, blocking publication on close failure, and
  conservatively marking charged non-OK or uncertain outcomes unresolved. *Package tests* will
  exercise slow/unclean child teardown and dual primary+close error injection in `odin/agentpolicy`;
  durable reconciliation across restart remains pending downstream.
- **Boundary-adjacent `dispatch` lines — `impl-plans/active/p6-server-http-graphql.md:594, 649, 814, 825, 903`**
  (later corrections at `:905` owned catalog Work ingress and `:969` P6C-11 citation corrections)
  and **`impl-plans/active/p6-plugin-host-catalog.md:1162`** (later corrections at `:1171` Array
  Gather durable recovery and `:1221` P6C-11e gate reconciliation): `odin/agentpolicy` contributes
  single-writer final-authority linearization before settlement, single-use grant consumption, and
  typed route binding (`worker.execute` package tests pending Terra); durable SQLite claims,
  CLI/GraphQL entry parity, multi-owner contention, and crash-restart reconciliation remain
  explicitly pending in `runstate`/`runstore`/`runhost` and R6 service stages.
- **`provider` gate lines (`p6-plugin-host-catalog.md:196, 331–387, 719–742`):** Connector-specific
  (chat reply, X, Gmail, Notion, index collection, live AI pricing/generation/transcription) and
  stored-token expiry; outside R4 `odin/agentpolicy` scope and explicitly open downstream.
