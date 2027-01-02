APPROVED

# Design review: `odin/agentquota/design.md` (bounded subscription usage acquisition and normalization)

Independent design review and Lean 4 formal proof authoring for `odin/agentquota`
in Riela session `noko-agentquota-session-1`. `odin/agentquota/design.md` was
audited line by line against `docs/migration/{README,implementation-order,recovery-cases,service,replacements}.md`,
`docs/migration/{references,riela,capabilities,cli-differences,deferred,replacements,service}.tsv`,
the pinned Noko `a5e62e1` sources under `.raven/durable/evidence.zayfb42e/noko/`,
the pinned Riela `627cecc` sources under `.raven/durable/evidence.zayfb42e/riela/`,
`vendor/miko/process/{child,stop,path,env,sys_darwin}.odin`,
`vendor/miko/claude/session.odin`, `odin/flowrun/design.md`, and
`odin-package-design`. `odin/agentquota/design.md` was preserved byte-for-byte;
only reviewer-owned `odin/agentquota/design-review.md` and
`odin/agentquota/proofs/Agentquota.lean` were authored. No production code,
vendor file, CLI, service, or repository gate was modified.

## Rationale

`odin/agentquota/design.md` satisfies every functional, isolation, ownership,
normalization, admission, and verification requirement for `odin/agentquota` on
Darwin with no blocking contradictions or soundness flaws:

- **Six-route, seven-source parity and verified source map:** Independently
  verified every citation in `design.md` against the archived trees:
  - `references.tsv` rows `18` (`design-docs/specs/design-muse-acp-and-unified-usage.md`),
    `182` (`impl-plans/active/muse-04-unified-usage.md`), `184`
    (`impl-plans/active/muse-06-composition-wiring.md`), and `387`
    (`impl-plans/completed/p2-10-usage-dispatch-cli-bin.md`) match the pinned
    Noko `a5e62e1` files.
  - `crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs` lines 189–197
    register six routes (`ClaudeCode`, `Codex`, `MuseAcp`, `KiroAcp`, `Gemini`,
    `Antigravity`) across five implementations (`claude.rs`, `codex.rs`,
    `gemini.rs`, `muse.rs`, `kiro.rs`) plus `runner.rs` and the six test files
    under `tests/cli_and_usage/`. Downstream projections in
    `src/composition/mesh.rs` lines 32–61 and
    `crates/ai-agents/noko-ai-agents/src/cli/commands.rs` line 134 consume
    utilization, limit hits, and earliest reset, all preserved without coupling
    `odin/agentquota` to mesh routing, CLI, GraphQL, or `agentusage`.
  - `riela.tsv` rows `76` (`design-docs/specs/design-open-model-provider-routing.md`),
    `511` (`impl-plans/completed/open-model-provider-routing.md`), and `673`
    (`impl-plans/process-admission-deadline.md`) plus
    `Sources/RielaAdapters/LocalProcess.swift` lines 691–699, 789, 858, and 905
    match the explicit route rejection (no silent default) and double-checked
    pre-setup / pre-spawn process admission contract.
- **Alternatives and explicit replacement decisions:**
  - Replacing live vendor CLI handshakes, status-file watchers, credential-store
    reads, `--v2` retries, and transparent session fallback with a closed
    seven-pair `(route, source)` matrix over either borrowed `Reply` bytes or an
    explicit one-shot local bridge (`argv = [exe, "quota-read", route, source]`,
    stdin EOF, stdout document, `HOME` + `PATH=/usr/bin:/bin`, typed exit codes
    `10..13`) is clean, auditable, and honestly scoped without falsely claiming
    native stock vendor CLI compatibility.
  - Deliberately mapping Muse `reason: "server_sent_no_usage"` to `Missing`
    (replacing Rust `muse.rs`'s synthetic two `0%` windows) prevents fabricating
    zero utilization from absent server data.
  - Rejecting ambiguous epoch units (separating `observedAtMs`/`resetsAtMs`
    milliseconds from unsuffixed `observedAt`/`resetsAt` RFC3339 or Unix
    seconds), alias collisions, conflicting absolute/relative resets, and
    malformed sibling windows eliminates silent data loss present in the Rust
    decoders.
  - Preserving `Kiro` zero-capacity (`L = 0`) semantics (`BillingCycle` window
    forced to `100%` used / `0%` remaining / `hit = true` while `Credits.used_percent`
    retains explicit `P` or absence) maintains parity with
    `design-muse-acp-and-unified-usage.md` §3.5.5 and prevents divide-by-zero or
    false headroom.
  - Checked decimal fixed-point (`u64` millionths, `<= 10^9` whole units, up to
    6 fractional places, `u128` ratio intermediates, single half-up rounding,
    exact-ratio hit comparison) eliminates float drift and prevents rounding
    sub-100% ratios into false exhaustion.
- **Pinned `vendor/miko/process` and `odin-package-design` alignment:**
  - Single package `odin/agentquota` depending only on `base`/`core` and
    `../../vendor/miko/process`, with separate executable consumer
    `odin/agentquota/consumer`, satisfies `odin-package-design` and isolates
    quotas from Miko turn drivers, `odin/adapter`, `agentusage`, CLI, service,
    GUI, network, and credential stores.
  - Path bounds (`1..1023` UTF-8 bytes, absolute, NUL-free, no dot segments)
    match `process.PATH_MAX_BYTES` (`1024`) and `process.abs_clean`.
  - Using `process.child_init`, `process.launch` with a non-nil `Cancel_Check`
    callback immediately before `spawn_child` (which redirects stderr to
    `/dev/null` and spawns in a private process group with `POSIX_SPAWN_CLOEXEC_DEFAULT`),
    `process.close_stdin`, nonblocking `process.read_some` + `process.wait_ready`,
    non-consuming `process.inspect_exit`, and mandatory single `process.shutdown`
    (with `100` ms TERM grace, `1000` ms reap policy, residual group KILL, and
    independent `lost`/`overrun`/`reap_failed` flags) aligns 1-for-1 with
    `vendor/miko/process/{child,stop,sys_darwin}.odin` and
    `vendor/miko/claude/session.odin`.
  - Memory caps (`Reader <= 32 KiB`, `Outcome <= 4 KiB`, raw input `<= 65536`
    bytes + 1 overflow byte, single checked scratch `<= 256 KiB` wiped and freed
    on all paths) are well-proportioned with ample headroom.
- **Identity, two-slot ownership, and monotonic timing (Invariants 1–4):**
  - Strictly increasing non-wrapping `u64` serials (`Exhausted` at `max(u64)`)
    ensure stale completions cannot touch a successor even across `A -> B -> A`
    on the same account and profile generation.
  - Two independent physical slots (including revoked/superseded ones) guarantee
    `Busy` leaves `Pending` retryable and prevent any stopped or superseded slot
    from overwriting successor paths or transferring storage while borrowed.
  - Guarded unsigned `u64` timing (`now < last -> Clock_Error`,
    `now >= grant.expiry_ms -> Expired_Grant` strictly before
    `now - start >= budget -> Timeout`, no `start + budget` addition) stays
    overflow-free through `2^64 - 1` and guarantees `wait_ready` receives a
    positive `1..10` ms timeout.
- **Ledger, exclusions, recovery cases, and P6 gates:**
  - `capabilities.tsv` row `595` (subscription usage reader) and `291`
    (separate workflow usage), `cli-differences.tsv` (no subscription leaf;
    line `59` `noko provider save` conveys no quota grant), all seven
    `agent-gateway.md` entries in `replacements.tsv` (lines `116`, `117`,
    `118`, `132`, `145`, `322`, `365`) and both entries in `deferred.tsv`
    (lines `9` `bundle` and `13` `control`) are accounted for with zero
    inherited exclusions and all downstream outcomes kept explicitly open.
  - `recovery-cases.md` RC1–RC4 and `service.md`/`service.tsv` P6 citations
    (`p6-server-http-graphql.md` 903, 905–909, 969; `p6-plugin-host-catalog.md`
    722, 1162, 1171–1174, 1221) accurately separate local package checks
    (Q1–Q8) from pending CLI, authenticated loopback GraphQL, durable restart,
    and AI Usage Gauge cross-checks.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-agentquota-session-1` |
| Toolchain | Lean `4.36.0` (`arm64-apple-darwin24.6.0`), `.raven/raven lean prove` |
| Prove command | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/agentquota/proofs/Agentquota.lean` (foreground, checkout-hashed isolated run dir from `python3 -B scripts/odin_paths.py`, cleaned on exit) |
| Prove log | `.raven/agentquota-review.C2JxFGl8/prove.log` |
| Prove exit status | `0` |
| Axiom audit | `axiom audit ok: odin/agentquota/proofs/Agentquota.lean (1131 declarations, 514 theorems, only propext/Classical.choice/Quot.sound)` |
| Prior design check log | `.raven/agentquota-design.NtFicTvL` inspected (`exit=0`; independently re-verified against Rust, Riela, Miko, and TSV tables) |
| Record / check logs | `.raven/noko-agentquota-record.log` and `.raven/noko-agentquota-check.log` absent (initial design-review pass) |
| Design file SHA-256 (preserved) | `3cf25ddbbd84645a20d1d1d1fd162481b93fc6e80209ba7b84ec2db5c5edd0e2  odin/agentquota/design.md` |
| Proof file SHA-256 | `325cacc5a7a6d8a3a952e8b211c84a62a0fdb548341302012f43b1bbf9a7e748  odin/agentquota/proofs/Agentquota.lean` |
| Digest log | `.raven/agentquota-review.C2JxFGl8/digests.log` |
| Forbidden-token scan | `.raven/agentquota-review.C2JxFGl8/tokens.log` (`sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial` matched only English verb `admit` in doc comment line 156; zero forbidden constructs) |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; weakens no proof obligation) |

## Theorem coverage (`odin/agentquota/proofs/Agentquota.lean`, namespace `Agentquota`)

1. **Closed route/source matrix and `begin` admission (Invariant 1):**
   - `allRoutes_len`, `mem_allRoutes`, `mem_allSources`, `supportedPair_count`
     (6 routes, exactly 7 valid `(route, source)` pairs)
   - `gemini_antigravity_distinct_keys` (identical account/profile/source/transport
     yields distinct `Key`s across `Gemini` and `Antigravity`)
   - `admitBegin_ok_implies_valid`, `admitBegin_expired_rejected`,
     `admitBegin_max_serial_rejected` (proves full validation conjunction,
     exclusive expiry rejection, and serial exhaustion refusal without wrap)
2. **Monotonic clock, expiry precedence, and `UInt64` remaining-time guards:**
   - `sampleTimeU64_spec` (exact `UInt64` ↔ `Nat` equivalence under `start <= last`)
   - `sampleTimeU64_regression_clockError`, `sampleTimeU64_expiry_precedes_timeout`
   - `sampleTimeU64_ok_pos_and_bounded` (proves strictly positive grant and
     budget remaining times and `1 <= pollMs <= 10`, `pollMs <= min(budgetRem, grantRem)`)
   - `sampleTimeU64_max_clock_safe` (no wraparound at `2^64 - 2` / `2^64 - 1`)
3. **Checked decimal fixed-point arithmetic, complement bounds, and exact ratios:**
   - `remainingPctMicro_bounds`, `remainingPctMicro_exact_sum`,
     `remainingPctMicro_overage_zero`, `remainingPctMicro_zero_full`
   - `geminiFromFraction_rejects_gt_one`, `geminiFromFraction_spec`
     (exact complement `used + rem = 100%`, `hit <-> frac = 0 <-> used = 100%`)
   - `roundHalfUp_eq_formula` (proves overflow-safe `r >= den - r` equals
     `(2 * num + den) / (2 * den)`)
   - `ratioHit_never_rounds_into_exhaustion`, `rounding_into_exhaustion_witness`
     (proves `used < limit` never triggers a hit, with constructive witness
     `999_999_999 / 1_000_000_000` rounding to `100.000000%` while `ratioHit = false`)
   - `u128_ratio_intermediate_no_overflow`, `kiro_zero_capacity_forces_hit`,
     `claude_cents_to_usd_bound`, `claude_cents_125_witness`
4. **Checked reset conversion, dual-form agreement, and freshness:**
   - `secToMsU64_spec`, `minToSecU32_spec`, `relativeResetU64_spec`
     (exact unsigned ↔ `Nat` equivalence through `MAX_EPOCH_MS = 253402300799999`
     and `MAX_U32_MIN = 71582788` with zero overflow)
   - `reconcileReset_unknown_stays_absent`, `reconcileReset_epoch_zero_known`,
     `reconcileReset_both_must_agree`
   - `earliestReset_none_iff`, `earliestReset_is_min`
   - `classifyFreshness_future_rejected`, `classifyFreshness_session_always_stale`,
     `classifyFreshness_reset_at_or_before_receipt_stale`,
     `classifyFreshness_age_threshold`
5. **Reader and two-slot physical acquisition machine over arbitrary finite histories (Invariants 1–4):**
   - Inductive preservation: `readerInit_inv`, `readerStep_preserves_inv`,
     `readerRun_preserves_inv`
   - Fresh serials and non-wrap: `readerStep_serial_mono`, `readerRun_serial_mono`,
     `begin_denied_is_identity`, `begin_exhausted_no_wrap`, `begin_fresh_serial`
   - Core reachable bounds: `reachable_core_bounds` (unique serials, `<= 2`
     distinct physical slots, `<= 1` claim, launch, and visible commit per ticket)
   - Admission & noninterference: `launch_refused_when_revoked_or_latched`,
     `stale_actions_noninterference_current` (unconditional for any `t != current.ticket`,
     including `A -> B -> A`), `commit_preserves_other_slot`,
     `revoke_hides_immediately_and_preserves_slots`,
     `cancel_cannot_overwrite_latched_cause`
   - Visibility & error atomicity: `readView_exact_ownership`,
     `readView_wrong_ticket_superseded`, `commit_error_never_publishes_snapshot`,
     `aba_and_slot_capacity_witness`

## Non-blocking implementation notes and residual gaps

- **Shutdown policy clock vs frozen synthetic test clocks:** `vendor/miko/process/child.odin:371-384`
  loops `stopper_wait` with `sleep_ms(IDLE_SLEEP_MS)` until `policy.clock`
  advances past `grace_ms` (`100` ms) / `reap_ms` (`1000` ms). In production and
  in real-process fixture tests where the synthetic reader clock does not advance
  on its own during sleep, pass `clock = nil` in `process.Policy` (so Miko uses
  its real monotonic clock for TERM→KILL→Overrun timers) unless the test
  explicitly drives `policy.clock` concurrently.
- **Clock context lifetime:** Because `Clock` is passed to `begin` and sampled
  across `acquire`, callers must keep `Clock`'s context pointer valid until all
  concurrent `acquire` calls using that `begin` have returned (matching the
  caller-owned `Reader` join rule).
- **Duplicate `acquire` vs pending cancellation ordering:** When a `Pending`
  ticket is cancelled via `cancel`, it transitions immediately to terminal
  `Cancelled` (subsequent `acquire` returns `Cancelled`); once a ticket has been
  claimed (`Running` or settled after claim), a second `acquire` must return
  `Already_Claimed` without disturbing the first call or overwriting its latched
  cause.
- **Explicit `Reply.observed_ms` presence bit:** Represent `Reply.observed_ms`
  with an explicit boolean presence flag rather than using `0` as an absent
  sentinel so Unix epoch `0` (`1970-01-01T00:00:00Z`) remains distinguishable from
  absent observation and can be cross-checked against provider observation fields.
- **Post-admission `Unavailable` vs `Temporary` mapping:** Keep `begin` path
  checks strictly lexical (`process.abs_clean`, `1..1023` UTF-8 bytes) so an
  already-cancelled, expired, or timed-out request with an absent executable
  fails with its admission cause and zero launches. Because Darwin
  `posix_spawn` with `posix_spawn_file_actions_addchdir_np` returns `ENOENT` for
  either a missing executable or a missing `cwd`, distinguish `Unavailable`
  (missing executable) from `Temporary` (missing/unsearchable `cwd` or other
  spawn failure) only *after* pre-setup admission and `Cancel_Check` pass.
- **Claude `extra_usage.utilization` and Kiro numeric tokens:** Preserve absent
  `extra_usage.utilization` as absent (do not infer if omitted), and enforce
  strict unsigned decimal tokens (no signs, exponents, or comma grouping) across
  all decoders including Kiro text rows.
- **Specification boundary and remaining gaps:** `Agentquota.lean` proves
  mathematical admission, unsigned timing, fixed-point, timestamp/freshness, and
  two-slot state-machine invariants without new FFI. It does not verify Odin
  compilation, JSON/UTF-8/ANSI decoding, mutex synchronization, allocator OOM
  unwinding, Darwin syscalls, or `vendor/miko/process` runtime reaping. Native
  vendor CLI compatibility, Quint (`--backend rust`) modeling and external
  replay, `deps.py` import checks, debug/optimized Q1–Q8 consumer tests,
  `mise run test`, CLI/GraphQL/restart joins, and AI Usage Gauge cross-checks
  remain pending subsequent stages.
- **Approval scope:** Strictly covers `odin/agentquota/design.md` (`3cf25ddb…`)
  and `odin/agentquota/proofs/Agentquota.lean` (`325cacc5…`). Any edit to either
  file invalidates this approval and requires re-running `.raven/raven lean prove`
  and a fresh design review.
