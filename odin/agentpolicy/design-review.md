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
