APPROVED

# Design review: `odin/flowapi/design.md` (`noko workflow serve`)

Independent design review and Lean 4 proof authoring for `odin/flowapi`
(Riela session `noko-flowapi-session-25`). Only reviewer-owned files
(`odin/flowapi/proofs/Flowapi.lean` and `odin/flowapi/design-review.md`) were
created; `odin/flowapi/design.md`, submodules, CLI, and other packages were left
untouched.

## Rationale

`odin/flowapi/design.md` satisfies every task requirement, matches the pinned
`vendor/odin-graphql` engine and transport, reuses `odin/flowgraph` cleanly,
preserves existing CLI commands, and specifies bounded resources, explicit
lifetimes, and verifiable formal obligations without contradictions:

- **CLI isolation and preservation:** Branching on the exact prefix
  `args[1] == "workflow" && args[2] == "serve"` in `odin/cmd/noko/main.odin`
  before `flowgraph.process_main` preserves `noko workflow --help`,
  `noko workflow inspect FILE`, `noko pdf`, `noko ai`, `--version`, and the
  exact `DISCOVERY` suffix asserted by `odin/pdfcli/tests/check.py` and
  `odin/aicli/tests/check.py`. Usage/help exits cleanly with zero secret reads,
  file opens, or binds.
- **Immutable bounded snapshot and secrecy (I1, I2):** Single nonblocking
  `O_NOFOLLOW | O_CLOEXEC | O_NOCTTY` open + `fstat` regular-file and Darwin
  local-volume (`fstatfs` `MNT_LOCAL`) checks + `MAX_INPUT_BYTES + 1` bounded
  read, validated first through `flowgraph.inspect_bytes`, followed by a bounded
  structural cursor over the same bytes and `flowgraph.analyzer_init/load/pivot/report`
  byte-for-byte cross-check against `inspect_bytes`. All source bytes, decoded
  IDs, analyzer state, and scratch are freed before publication; only fixed
  numeric rows, counts, and literal diagnostic codes (`UNREACHABLE`, `CYCLIC`)
  survive. Hand verification of A2's fixture confirms node counts `[1,2,0]`,
  step bindings `[1,0,1]`, entry `1`, edges `[(1,0),(1,0),(0,0),(2,2)]`,
  unreachable `[2]`, cyclic `[0,2]`, 3 diagnostics, and the example query
  output (`m.dependencyCount = 4`, two links `(1,0)`).
- **GraphQL engine, transport, and authority alignment (I3, I4):** Verified
  against `vendor/odin-graphql/graphql/{types,budget,mount,ctx,plan,coerce,json,execute,lifecycle}.odin`
  and `transport/transport.odin`:
  - The 5-root Query-only schema (`metadata`, `nodes`, `steps`, `dependencies`,
    `diagnostics`) and 5 object types satisfy `mount.odin` validation using
    static `ty_nn` and `ty_nn_list_nn_items` wrappers and zero mutations.
  - All 13 `gql.Limits` values pass `validate_limits` (`> 0`, `<= MAX_LIMIT`,
    `depth = 12 <= 256`, `response_bytes = 65536 >= 512`), and
    `transport.HEADER_BLOCK_MAX` is `16384`.
  - `execute.odin` authorizes all planned roots across all operations (including
    `@skip`-ped roots) before any resolver runs; `ctx.odin` restores
    `c.arena.backing` during callbacks, justifying the explicit requirement to
    allocate all resolver slices from the explicit `arena` parameter.
  - `transport.listen(0)` binds `127.0.0.1` with backlog 16; `serve_one` checks
    framing, target `/graphql`, `POST`, `application/json`, and `body_bytes`
    before calling `identify`, where exact 64-byte constant-time `Bearer` token
    validation and numeric `Host: 127.0.0.1:PORT` enforcement return HTTP 401
    before engine execution. The design accurately notes that initial header
    reads may already buffer leading body bytes (`leftover` in `transport.odin`)
    and that rejection-write failures are ignored by the pin.
- **Reference comparison (`3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`):**
  Verified against `.raven/noko-flowapi-reference/crates/sdk/noko-tool-kit/src/graphql/{mod,runtime,projection}.rs`
  and `crates/services/noko-server/src/workflow_ops.rs`. Responsibilities
  delegated to `vendor/odin-graphql` and deliberately excluded Rust capabilities
  (catalog loading, concurrent async resolvers, published resolver messages,
  schema printer, mutations/subscriptions, plugin fallback, workflow execution,
  create/register/run, improve/context/apply, registry, SQLite, providers,
  nested workflows, remote fetches, and query-selected paths) are accurately
  documented.
- **Ownership, budgets, and termination (I5, I6):** Heap-allocating `Service`
  once at its final address with embedded schema arrays avoids dangling
  interior pointers across `gql.mount` borrows. Using a checked Darwin
  `ITIMER_REAL` + `SIGALRM`/`SIGINT`/`SIGTERM` watchdog with async-signal-safe
  `_exit` (124/130/143) properly bounds startup (10s), total run (60s), blocked
  writes, idle waits, and drip-traffic calls (8s) that bypass `transport.odin`'s
  unchecked 5-second per-I/O socket timeouts, while distinguishing hard kernel
  teardown from orderly `R` release (`listener` then `service`).
- **Design-stage check log:** Inspected `.raven/flowapi-design.F3rj2I0G/check.log`
  (exit 0), confirming Odin `dev-2026-12-nightly:709b1cf` built and ran the A2
  fixture against `flowgraph.inspect_bytes`. Neither
  `.raven/noko-flowapi/co-proof.log`, `.raven/noko-flowapi-record.log`, nor
  `.raven/noko-flowapi-check.log` existed in this checkout.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Prove command | `mise exec -- .raven/raven lean prove odin/flowapi/proofs/Flowapi.lean` (foreground, isolated run dir from `python3 -B scripts/odin_paths.py`) |
| Prove log | `.raven/flowapi-review.8Oxrhxsg/prove.log` |
| Prove exit status | `0` |
| Axiom audit | `axiom audit ok: odin/flowapi/proofs/Flowapi.lean (182 declarations, 120 theorems, only propext/Classical.choice/Quot.sound)` |
| Bindings check command | `mise exec -- .raven/raven lean bindings odin/flowapi/proofs/Flowapi.lean` (written to scratch `.raven/flowapi-review.8Oxrhxsg/bindings.odin`) |
| Bindings log | `.raven/flowapi-review.8Oxrhxsg/bindings.log` |
| Bindings exit status | `0` (all 7 `raven_flowapi_*` exports matched Lean elaborated types and emitted C prototypes) |
| Proof file SHA-256 | `05ea50521a63faa84f8c199020c6bc0e9d16a6ea1739846cd1782485165dad03  odin/flowapi/proofs/Flowapi.lean` |
| Design file SHA-256 | `a7f670458b0725a13c562cfc508e0b9c5536d43bcdd64d131196a23d5b327fb7  odin/flowapi/design.md` |
| Forbidden-token scan | `grep -nHwE 'sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial' odin/flowapi/proofs/Flowapi.lean` matched only the header comment on line 30. |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; changes no proof obligation). |

## Theorem coverage (`odin/flowapi/proofs/Flowapi.lean`, namespace `Flowapi`)

1. **P — Bounded pagination and raw-bit `Int64`/`UInt64` boundary:**
   - `pageAccepted_iff`, `pageAccepted_false_iff`, `page_rejected`,
     `page_invalid_n`, `page_past_end`, `page_invalid_limit`,
     `page_high_bit_rejected`
   - `int64_nonneg_toUInt64`, `int64_neg_toUInt64_ge`,
     `pageAccepted_rejects_neg_offset`, `pageAccepted_rejects_neg_limit`,
     `pageAccepted_int64_iff` (proves raw two's-complement `UInt64` bit
     comparison rejects all negative `Int64` inputs before narrowing,
     subtraction, or addition)
   - `pageStart_accepted`, `pageCount_accepted_toNat`, `page_exact_full`,
     `page_exact_truncation`, `page_slice_bounds`, `page_safe_narrowing`
     (proves no underflow, no `UInt64` overflow, `start + count <= n <= 1024`,
     `count <= 32`, and exact value preservation when narrowing to `UInt32` or
     `Int32`)
   - `page_at_end`, `page_progress`, `pageTraverse_spec`,
     `pageTraverse_complete` (inductive completeness theorem showing repeated
     pagination from `0` partitions `[0, n)` with exact total count `n`)
2. **B — Finite transport slot reservation:**
   - `slotCanReserve_iff`, `slotCanReserve_false_iff`, `slot_invalid_cap`,
     `slotNextUsed_accepted`, `slotNextUsed_refused`,
     `slotNextUsed_preserves_le`
   - `slot_exhausted_permanent`, `slotReserveRun_spec`, `slot_once_bound`
     (inductive bounded-success and permanent-exhaustion proofs for arbitrary
     attempt counts and `--once` at `cap = 1`)
3. **R — Orderly single-owner resource release and drain order:**
   - `releasePermit_iff`, `release_preserves_during_borrow`,
     `release_preserves_unless_stopped`, `release_idempotent`,
     `release_monotone_owned`
   - `releaseSeq_unowned`, `releaseSeq_at_most_one` (at most one release event
     over arbitrary sequences without reacquisition)
   - `drainStep_preserves_order`, `drain_normal_two_step`,
     `drain_startup_rollback` (proves `listenerOwned -> serviceOwned`
     preservation, listener-before-service drain, and single-step service
     rollback when listener was never acquired)
4. **Schema and budget headroom:**
   - `diagnostic_count_bound` (`nu + nc <= 255 <= 256 <= 1024`)
   - `schema_result_nodes_headroom` (`pageResultNodes c <= 97`,
     `roots * pageResultNodes c <= 776 <= 2048`)
   - `schema_projected_nodes_headroom` (total projected nodes `<= 1800 <= 4096`
     for `roots <= 8`, `aliases <= 32`)
5. **Scalar C ABI exports (7 verified exports):**
   - `raven_flowapi_page_accepted`, `raven_flowapi_page_start`,
     `raven_flowapi_page_count`
   - `raven_flowapi_slot_can_reserve`, `raven_flowapi_slot_next_used`
   - `raven_flowapi_release_permit`, `raven_flowapi_release_next_owned`

## Residual assumptions and implementation notes

- **Budget reachability note (A5):** Because `schema_result_nodes_headroom` and
  `schema_projected_nodes_headroom` prove that any valid query on this schema
  produces at most `776` result nodes (`8` roots x `97` nodes per 32-row page)
  and at most `1800` projected nodes, `result_nodes = 2048` and
  `projected_nodes = 4096` serve as defense-in-depth headroom above the schema
  maximum. A5 tests should exercise the reachable 8-root/776-node success
  ceiling and the `root_fields = 8` rejection boundary alongside directly
  triggerable `HEADER_BLOCK_MAX` (16384), `body_bytes` (32768), `depth` (12),
  `aliases` (32), `fragment_expansions` (32), and `response_bytes` (65536 via
  long aliases on a 32-row page) limits.
- **Mount allocator binding (A6):** `vendor/odin-graphql/graphql/mount.odin`
  initializes its validation `Req_Arena` from `context.allocator` rather than an
  explicit parameter. `Service` construction must bind `context.allocator` to
  the caller-supplied allocator around `gql.mount` so A6 OOM injection exercises
  mount failure unwinding.
- **Darwin ABI details:** On 64-bit macOS, `struct timeval` has
  `tv_sec: i64` and `tv_usec: i32` (with 4 bytes trailing padding), `O_NOFOLLOW`
  is `0x0100`, and `MNT_LOCAL` in `fstatfs` `f_flags` is `0x1000`.
- **Proof boundary:** Lean verifies the mathematical definitions and scalar C
  ABI exports in `Flowapi.lean`, not Odin compilation, native pointer stability,
  allocator cleanup, Darwin syscalls/signals/timers, kernel reclamation on hard
  exit, JSON cursor equivalence with `flowgraph/project.odin`, or vendor engine
  internals. Those remain verified by native Lean-vs-Odin comparison tests,
  independent Quint 0.35.0 (`--backend rust`) simulation and ITF replay,
  allocation-failure tests, and coordinator synthetic loopback tests (A1–A9).
- **Approval scope:** Applies strictly to `odin/flowapi/design.md`
  (`a7f67045…`) and `odin/flowapi/proofs/Flowapi.lean` (`05ea5052…`). Any change
  to either file requires re-running `.raven/raven lean prove` and re-review.
