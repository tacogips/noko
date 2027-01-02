APPROVED

# Design review: `odin/flowplan/design.md` (`odin/flowplan`, R1 compiler)

Independent design re-review and Lean 4 specification proof verification for
`odin/flowplan` in Riela session `noko-flowplan-session-1` (round 2).
`odin/flowplan/design.md`
(`2e9df6f25f501a62e0dfc441e4e2e2c640bc5ed2ccba08fc36e113a585b24d13`) was audited
against `docs/migration/runtime.md` (R1),
`odin/flowrun/{design.md,plan.odin,machine.odin,run.odin,types.odin,decide.odin}`,
`odin/flowgraph/{scan,project,analyzer,types}.odin`, `.raven/reference/`, and
all four findings from round 1. `.raven/noko-flowplan-record.log` and
`.raven/noko-flowplan-check.log` are absent. No implementation files, gates,
or other packages were modified; only reviewer-owned
`odin/flowplan/design-review.md` and `odin/flowplan/proofs/Flowplan.lean`
were written.

## Resolution of round 1 findings

1. **Parameterized `prefix` input projection (Lines 61, 63, 122):** Resolved.
   `noko-plan-1` now explicitly accepts `{"param": name}` in `literal.text`,
   `equals`, each fanout item, `constant.value`, `prefix.value`, and advisory
   recovery text, with Phase 3 resolving both projection values to pool spans
   before Phase 4 measures decoded byte lengths and projection bounds.
2. **Workflow `requires` union vs whole-node replacement (Lines 60, 62, 122):**
   Resolved. Workflow-level `requires` are unioned oldest-first and cannot be
   removed by descendants, while whole-record node replacement supersedes the
   old node's `requires`, role, and agent permission requirement so only
   effective nodes contribute node-level requirements (with workflow
   dependencies collected first, then effective node dependencies in dense
   node order, preserving first origin).
3. **Phase 3–4 diagnostic codes and precedence (Lines 91–99, 123):** Resolved.
   - Phase 3.1 checks binding count (`Count_Limit` at `bindings`) and total
     external name+value bytes (`Limit` at first exceeding field) immediately
     after schema validation, before definition indexing and inheritance.
   - Phase 3.3 assigns exact root aggregate codes (`Missing_Field` for absent
     merged `entryStepId`, `Count_Limit` for empty effective `nodes`, then
     `Count_Limit` for empty effective `steps`), while a present unknown entry
     ID yields `Missing_Entry` in Phase 4.
   - Phase 4.1 explicitly rejects any `input` member on a non-agent step
     (including `{"kind":"incoming"}`) using the final resolved node kind with
     `Unsupported`, strictly preceding `Cycle` (4.2), `Unreachable` (4.2),
     `Projection_Limit` (4.3), and `Invalid_Policy` (4.3).
4. **Capability-shape diagnostics in `admit` and required `driver` callbacks
   (Lines 100–104, 124):** Resolved.
   - `admit(p, caps)` returns `Internal` on nil/zero/released/invalid handles,
     then validates `caps` shape in exact order: `caps.dependencies` count > 64
     (`Count_Limit`), invalid ID syntax (`Invalid_Id`), duplicate dependency
     IDs including unused ones (`Duplicate_Id` with first occurrence as related
     location), and unknown bits in `caps.roles` (`Usage`; only compute,
     assistant, and reviewer bits defined), before checking roles,
     dependencies, and Agent permission (`Denied`).
   - `local.execute` matches `flowrun.run` preflight ordering (handle/run ID/
     `driver.now_ms` as `Internal`, deadline/caller budget as `Usage` before
     applying `maxIssues`, repeated `admit`, missing grant for `agents > 0` as
     `Denied`, and validation of any supplied grant as `Usage`), then requires
     `driver.start` and `driver.join` only when `agents > 0` (`Internal` at
     first missing callback), keeping both optional for `agents == 0` and
     `wait`/`cancelled` always optional.

## Rationale

`odin/flowplan/design.md` satisfies every R1 requirement in
`docs/migration/runtime.md` and the authoring contract with no internal
contradictions:

- **Headless boundary and real `flowrun.run` scheduler:** `odin/flowplan`
  imports only Odin `base`/`core` (memory, strings, UTF-8, SHA-256) with no
  `flowgraph`, `flowrun`, IO, environment, or vendor/Miko dependencies.
  `flowplan/local` constructs an invocation-scoped checked ABI `flowrun.Plan`
  view (with bounded bridge pool `<= 9,994,240` bytes and checked allocations)
  and invokes the real `flowrun.run` directly—no fake scheduler. Projections
  run in `Host.start`, advisory fallback runs in completion handling via
  `flowplan.recover` before `flowrun.job_complete`, and explicit `maxIssues`
  cycles rely on `flowrun/machine.odin`'s finite `used <= limit` and monotone
  `wave.id = t.serial`.
- **Single bounded parser, dense ownership, and redacted diagnostics:** One
  iterative strict JSON parser with a 64-frame stack and 65,536-token tape
  (48 bytes/token, `3,145,728 < 8 MiB`), distinct `u32` typed indices, sole
  plan ownership with zeroing on release, deterministic SHA-256 revision and
  length-prefixed big-endian `u32` instance digests, and whitelisted enum/index
  diagnostic paths (130 segments covering `1 + 2 * 64`) that never emit input
  keys, values, IDs, prompts, grants, or secrets.
- **Closed language and failure precedence:** Two explicit closed field masks
  (`noko-local-v1` and `noko-plan-1`) preserve all valid finite `flowrun`
  workflows while rejecting unknown, duplicate, null, or unimplemented fields
  even on replaced rows and unused branches, with a deterministic first-failure
  precedence across Phases 1–6.
- **Independent executable consumer and verification plan:** The external
  consumer compares all finite examples, failure precedence, extensions, and
  adversarial limits against the real `flowrun.plan_compile` and `flowrun.run`
  with poisoned inputs, allocation-failure injection, secret canary scans,
  Quint/ITF replay with semantic negative controls, and dependency checks.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-flowplan-session-1` (round 2) |
| Design file SHA-256 | `2e9df6f25f501a62e0dfc441e4e2e2c640bc5ed2ccba08fc36e113a585b24d13  odin/flowplan/design.md` |
| Proof file SHA-256 | `f1a228f890b37eda08c3f3bd7df47c65702373f0a1b5898d74ef343e644f9e44  odin/flowplan/proofs/Flowplan.lean` |
| Design gate check | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" sh scripts/verify-design.sh flowplan check` (foreground, isolated checkout-hashed scratch cleaned on exit) |
| Audit log | `.raven/noko-flowplan-design-review-r2.log` (`exit=0`) |
| Axiom audit | `axiom audit ok: odin/flowplan/proofs/Flowplan.lean (478 declarations, 184 theorems, only propext/Classical.choice/Quot.sound)` |
| Forbidden-token scan | Zero occurrences in code (`sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial` matched only header comment line 33) |
| Record / check logs | `.raven/noko-flowplan-record.log` and `.raven/noko-flowplan-check.log` absent |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; weakens no proof obligation) |

## Theorem coverage (`odin/flowplan/proofs/Flowplan.lean`, namespace `Flowplan`)

1. **Hard inclusive bounds and memory budget arithmetic:**
   - `binding_bytes_budget_exact` (`64 * (128 + 4096) = 270,336`)
   - `total_memory_budget_fits_u32` (`12,853,248 < 2^32`)
   - `token_tape_fits_temp_limit` (`65,536 * 48 < 8 MiB`)
   - `bridge_pool_fits_u32` (`9,994,240 < 2^32`)
   - `diag_segments_cover_max_depth` (`1 + 2 * 64 <= 130`)
2. **Checked `UInt32` span reservation:**
   - `reserveSpan_isSome_iff` (exact iff room condition `used <= cap ∧ count <= cap - used`)
   - `reserveSpan_some_spec` (exact `(used, count)`, no `UInt32` wrap `< 2^32`, `used <= cap` preserved)
   - `reserveSpan_none_unchanged`, `reserveSpan_insufficient_none` (unchanged pool on refusal)
   - `reserveSpan_disjoint_sequential`, `reserveSeq_preserves_inv`
3. **Unique resolution in duplicate-free namespaces and slot-preserving replacement:**
   - `resolveIdx_some_spec`, `resolveIdx_none_iff`, `resolveIdx_isSome_iff`
   - `resolveIdx_unique_of_nodup` (`ids[i]? = some target ↔ resolveIdx ids target = some i`)
   - `resolveIdx_injective` (`i = j ↔ a = b`)
   - `upsertRecord_preserves_nodup_and_slots` (whole-record replacement preserves `Nodup` and existing dense indices)
4. **Branch exclusivity, coverage, and declaration-order independence:**
   - `normalizeBranch_comm` (`normalizeBranch e1 e2 = normalizeBranch e2 e1`)
   - `normalizeBranch_some_distinct`, `normalizeBranch_rejects_two_equals`,
     `normalizeBranch_rejects_two_otherwise`, `normalizeBranch_rejects_coincident`
   - `branch_exclusive_and_exhaustive`, `routeBranch_exact`, `routeBranch_order_independent`
5. **Whole-set admission monotonicity and denial on missing requirements:**
   - `capsWellFormed_iff`, `admitPlan_ok_iff`
   - `admitPlan_monotone` (monotone over well-formed capability supersets)
   - `admitPlan_anti_monotone_req`
   - `admitPlan_wellFormed_ok_or_denied`
   - `admitPlan_denied_missing_role`, `admitPlan_denied_missing_dep`,
     `admitPlan_denied_missing_agent`, `admitPlan_malformed_never_ok`
   - `unionDeps_preserves_base`, `unionDeps_mem_iff` (workflow `requires` non-weakening)
6. **Capped issue count and `UInt32` prefix projection arithmetic:**
   - `effectiveIssueLimit_bounds` (`1 <= eff <= caller`, `eff <= ceiling <= 256`, `eff = min(caller, ceiling)`)
   - `effectiveIssueLimit_caller_checked_first` (invalid caller budget rejected before authored ceiling)
   - `effectiveIssueLimit_monotone`, `prefixFits_iff`
7. **Executable Lean/Odin boundary vectors (kernel-reduced via `decide`):**
   - `vector_span_boundaries`, `vector_namespace_and_upsert`,
     `vector_branch_routing`, `vector_admission_boundaries`,
     `vector_limits_and_projection`

## Residual assumptions

- **Specification boundary:** `Flowplan.lean` proves arithmetic bounds,
  `UInt32` span reservation and projection cap guards, duplicate-free dense
  resolution and slot-preserving replacement, branch normalization/routing
  exclusivity and order independence, whole-set admission monotonicity and
  denial, and capped issue count bounds without FFI. It does not prove strict
  UTF-8/JSON lexing, allocator unwinding or zeroing, SHA-256 digest
  implementation, Kahn cycle detection / BFS reachability, or ABI bridge
  equivalence with `flowrun.run`. Those obligations must be verified in
  implementation via checked/optimized native tests, Quint/ITF replay with
  negative controls, allocation-failure injection, and the real-runner
  external consumer.
- **Approval scope:** Strictly covers `odin/flowplan/design.md` (`2e9df6f2…`)
  and `odin/flowplan/proofs/Flowplan.lean` (`f1a228f8…`). Any subsequent edit
  invalidates this approval and requires re-verification.
