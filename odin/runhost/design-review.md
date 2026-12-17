APPROVED

# Design review: `odin/runhost/design.md` (durable local workflow commands on Darwin)

Independent design review and Lean 4 formal proof verification for
`odin/runhost` in Riela session `noko-runhost-session-6`.

`odin/runhost/design.md` was independently audited against
`AGENTS.md`, `.agents/skills/odin-package-design/SKILL.md`,
`odin/cmd/noko/main.odin`, `odin/flowgraph/run.odin`,
`odin/flowrun/{design.md,types.odin,decide.odin,cli.odin,host_darwin.odin,run.odin,machine.odin}`,
`odin/runstate/{admission.odin,journal.odin,rebuild.odin,transition.odin}`,
`odin/runstore/{types.odin,ownership.odin,recovery.odin,validate_append.odin,acquire_darwin.odin,create_darwin.odin,append_darwin.odin,inspect_darwin.odin,rebuild_darwin.odin,recover_darwin.odin,resolve_darwin.odin,replay.odin,codec.odin,reserve_darwin.odin,name_darwin.odin,open_run_darwin.odin}`,
`docs/migration/{README,runtime,implementation-order,recovery-cases,service,replacements,assignments}.md`,
`docs/migration/{references,riela,capabilities,cli-differences,deferred,replacements,service,assignments,issues}.tsv`,
the pinned Noko `a5e62e1` sources under `.raven/durable/evidence.9sl63on6/noko/`,
the pinned Riela `627cecc` sources under `.raven/durable/evidence.9sl63on6/riela/`,
`.raven/noko-runhost-session-6-design.log`, `.raven/noko-runhost-session-6-ledger.log`,
and `scripts/verify-design.sh`.
No prior `odin/runhost/design-review.md`, `odin/runhost/proofs/Runhost.lean`,
`.raven/noko-runhost-check.log`, or `.raven/noko-runhost-record.log` existed on
entry. No production code, `odin/runstate`, `odin/runstore`, `odin/flowrun`,
`odin/cmd/noko`, vendor files, gates, or git state were modified during this
review step.

## Rationale

`odin/runhost/design.md` specifies a sound, bounded, implementable local
durable coordinator wiring `odin/runstate`, `odin/runstore`, and `odin/flowrun`
into `noko workflow run --store ...`, `status`, `cancel`, and `resume`, with no
blocking contradictions or safety holes:

- **Strict CLI boundary and standalone preservation:**
  `odin/cmd/noko/main.odin` branches on `workflow run` with leading `--store`
  and the three new verbs `workflow status`, `workflow cancel`, and
  `workflow resume` before the existing `flowgraph` fallback (verified against
  `odin/flowgraph/run.odin`, which accepts only `--help` and `inspect PATH`).
  `workflow run --help`, every `workflow run` without leading `--store`
  (including malformed standalone tails), `serve`, `inspect`, `pdf`, `ai`, and
  discovery remain untouched on their existing paths.
- **Exact `runstate` and `runstore` contract alignment:**
  - Every state transition goes through `rs.prepare` and `st.append` /
    `st.recover` / `st.create`, with no forked scheduler or state model.
  - Reopened live heads enforce the `st.recover` takeover fence, while clock
    continuity loss (`kern.bootsessionuuid` mismatch or clock failure) uses the
    exact recovery-fence exception `rs.Stop(Clock_Lost)` through `st.append`
    verified at `odin/runstore/append_darwin.odin:49` (folding concurrent
    `sample.cancel = true` into `.Cancelled` via `rs.decide_priority`).
  - Pre-start ownership verification calls `st.inspect` + `st.compare_head`
    (verified in `odin/runstore/inspect_darwin.odin` not to invalidate a live
    cursor on success) immediately before `consume_start`.
  - Reopen sequence (`decode binding` -> `st.inspect` -> verify & recompile
    `source` -> `st.rebuild` with inspected checkpoint) preserves verified
    structural metadata (`st.Summary`) for explicit structural fallback when
    source or `r-*` result blobs fail, without ever treating structural-only
    state as executable.
- **Cryptographic binding and disjoint storage namespaces:**
  - `h-IDHEX` (host metadata, frozen `source`, 232-byte `NOKOHST1` `binding`,
    monotonic empty `cancel` marker, and 66-byte `r-<sha256>` agent result
    files) stays strictly disjoint from `runstore`'s `IDHEX` and `owner.lock`.
    Neither directory is ever reused or deleted.
  - Folding `grant_fingerprint`, `boot_uuid`, `limit`, `start_ms`, `deadline_ms`,
    and `stall_ms` into `header.identity.policy` (127-byte fixed preimage)
    cryptographically binds boot continuity and launcher policy into the sealed
    journal header so tampering with `binding` fails policy verification against
    the selected journal.
  - Agent result filenames hash the 140-byte canonical `(key, ref)` tuple;
    exclusive creation (`O_CREAT | O_EXCL`) with full Darwin barriers prevents
    collisions, and `Result_Reader` validates key identity, bounds, metadata,
    exact EOF, `fr.text_valid`, and digest.
- **Safe `flowrun` reuse without standalone scheduler coupling:**
  - Sharing `fr.Host` and `agent_job` through a thin `Effect_Pool` over
    existing nonmoving `Job` storage keeps `agent_job` as the sole caller of
    `adapter.run_claude_step` with fresh per-job `adapter.Authorization`,
    `Claude_Code`, `Deny_All`, `NoTools`, and scoped `HOME`/`PATH`, while never
    calling `fr.run`, `issue_ready`, or standalone `settle`.
  - Adding one explicit durable worker evidence bit (true only on verified
    adapter success with complete cleanup) ensures every unverified post-start
    outcome maps to `rs.Outcome.Lost` -> `Uncertain` / `Ambiguous`, while
    definite `start = false` before worker creation maps honestly to
    `Complete/Internal`.
- **Pure fencing decisions and monotonic live cancellation:**
  - Exposing `consume_start` (one-use launch right minted only from a newly
    acknowledged `Dispatch`, marked spent before returning `true`, discarded on
    refusal/revocation) and `matches_reply` (requiring spent start, matching
    owner/slot generation, key, dispatch revision, pending reply, and live
    `Dispatched` active entry) cleanly separates pure replayable decisions from
    OS handles and threads.
  - Busy `cancel` places an empty 0600 `h-IDHEX/cancel` marker only after
    verifying `binding` and matching `IDHEX` directory existence, carries no
    journal write authority, never signals by PID, and retries acquisition up
    to `50 x 20 ms`.
- **Resource bounds, lifetimes, and offline process fixtures:**
  - Bounded memory (`1 MiB` source, two `<= 512 KiB` `rs.Workspace` buffers,
    two nonmoving job slots with `196,633`-byte input and `4,096`-byte output
    buffers, at most `256` agent blobs), explicit allocators and physical join
    before releasing any borrowed storage, and fixtures A–G exercise debug and
    release `odin/cmd/noko` offline against scripted Claude processes.

## Archived reference mapping, alternatives, and replacement decisions

Archived plan statuses and checkboxes were inspected as historical evidence
only, never as completion claims or executable instructions. All cited paths
were verified directly under `.raven/durable/evidence.9sl63on6/`.

### Noko `a5e62e1` (`docs/migration/references.tsv` -> `.raven/durable/evidence.9sl63on6/noko/`)

- **`references.tsv:140` (`impl-plans/active/d39-10-cli-run-session-task-commands.md`),
  `references.tsv:282` (`impl-plans/active/p4-session-store.md`),
  `src/commands/session/resume.rs`, `crates/core/noko-session/src/{claim,publication}.rs`,
  `crates/core/noko-store-sqlite/src/{tx,journal}.rs`:**
  - *Evidence:* Separates session claims from publication with atomic
    expected-generation CAS and single-session resume semantics inside SQLite.
  - *Replacement decision:* Replaces SQLite transactions and `session` command
    spellings with `odin/runstore`'s exclusive local journal, `h-IDHEX` pinned
    binding/source/results, and `noko workflow {run --store,status,cancel,resume}`.
  - *Observable outcome / remaining gap:* Fixtures B and C verify single owner,
    takeover attempt replacement, and atomic receipt advancement; session
    families, continue/rerun, and export remain open downstream.
- **`references.tsv:281` (`impl-plans/active/p4-runner-nested-fanout.md`),
  `crates/core/noko-session/src/local_fanout.rs`,
  `crates/core/noko-runner/src/runner/execution/{claimed_launch,local_fanout_settlement,recovery}.rs`:**
  - *Evidence:* `claimed_launch.rs` pins validated definitions against snapshot
    drift; `recovery.rs` keeps claimed orphans ambiguous while distinguishing
    unclaimed rows and preserving prior charges.
  - *Replacement decision:* Recompiles only pinned `h-IDHEX/source`, replaces
    only `Reserved` work on takeover without charging another ticket, retains
    accepted siblings, and freezes any `Dispatched` work as `Uncertain`.
  - *Observable outcome / remaining gap:* Fixture D verifies width-1/width-2
    local fanout, reverse completion, crash/resume retaining accepted sibling,
    and dispatched-sibling ambiguity; nested and external child workflows
    remain open.
- **`references.tsv:19` (`design-docs/specs/design-node-stall-recovery.md`),
  `references.tsv:279` (`impl-plans/active/p4-node-stall-recovery.md`):**
  - *Evidence:* Separates timeout, stall, and unknown-outcome semantics;
    automatic nudges and handover restarts can multiply external effects.
  - *Replacement decision:* Preserves explicit timeout/stall/ambiguous terminal
    causes with `stall_ms = 0` in this driver (no progress stream), nonrenewable
    deadlines, and zero automatic nudges or retries.
  - *Observable outcome / remaining gap:* Fixture F verifies nonrenewal, exact
    expiry, clock regression, and boot change; progress streaming, redacted
    handover, and watchdogs remain open.

### Riela `627cecc` (`docs/migration/riela.tsv` -> `.raven/durable/evidence.9sl63on6/riela/`)

- **`riela.tsv:125` (`design-docs/specs/design-work-runtime-consolidation.md:74-86`),
  `riela.tsv:670` (`impl-plans/fresh-run-identity-hydration.md`),
  `Sources/RielaCore/SQLiteWorkflowRuntimePersistenceStore+SessionFamily.swift`:**
  - *Evidence:* Distinguishes durable reservations from launches and prevents
    ID reuse without scanning every prior session.
  - *Replacement decision:* Uses exclusive `h-IDHEX` + `IDHEX` permanent
    directory reservations and separate `Reserve` vs `Dispatch` commits.
  - *Observable outcome / remaining gap:* Fixtures B and F verify actual start
    counts and zero reads of unrelated prior runs; session-family enumeration
    and chat outbox remain open.
- **`riela.tsv:44` (`design-docs/specs/design-fanout-dependency-waves-and-change-evidence.md`),
  `riela.tsv:390` (`impl-plans/completed/bounded-fanout-join-workflow-execution.md`),
  `Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift`:**
  - *Evidence:* Preflights fanout branches before launch and gathers results in
    authored order under bounded concurrency.
  - *Replacement decision:* Retains `flowrun`'s whole-plan preflight, bounded
    width-1/width-2 waves, and ordered compact JSON join through `runstate`.
  - *Observable outcome / remaining gap:* Fixture D covers local ordered waves;
    dependency waves, failed-branch repair, and Git change evidence remain open.
- **`riela.tsv:120` (`design-docs/specs/design-wall-clock-deadlines.md`),
  `Sources/RielaCore/DeterministicWorkflowRunner+Recovery.swift`:**
  - *Evidence:* Separates resume (continuing the original run and returning
    frozen terminal evidence when already finished) from rerun derivation, and
    tracks sleep-inclusive elapsed deadlines.
  - *Replacement decision:* Uses Darwin continuous elapsed milliseconds pinned
    to `kern.bootsessionuuid`, fails closed with `Stop(Clock_Lost)` when boot
    continuity is lost, and never renews deadlines or derives reruns on `resume`.
  - *Observable outcome / remaining gap:* Fixture F checks suspend, boot
    change, regression, and exact expiry; derived reruns remain open.

## Parity, triage, exclusions, recovery cases, and P6 service gates

- **Parity (`capabilities.tsv`, `cli-differences.tsv`, `deferred.tsv`):**
  - `capabilities.tsv` rows `166–168` (`cli:session continue/rerun/resume`),
    `186` (`cli:workflow run`), `250–252, 257` (`cli:session status/progress/health/reconcile`),
    `587`, `696`, `1492`, `1500` were verified directly. `runhost` addresses
    local durable `workflow run --store`, `status`, `cancel`, `resume`, and
    local fanout (fixtures A–F); `continue`, `rerun`, `progress`, `health`,
    `reconcile`, and full session history remain open.
  - `cli-differences.tsv` rows `51, 53–56` (`noko gql inspect-session`,
    `session`, `session-health`, `session-progress`, `workflow-session`) remain
    open pending service discovery and CLI/GraphQL parity checks.
- **Triage and issue ledger (`assignments.md`, `assignments.tsv`, `issues.tsv`):**
  - Verified `assignments.tsv` rows `4, 30, 46, 56, 74, 203, 211–213, 242–246`
    and `issues.tsv` entries `GAP-KV-01/03`, `GAP-CACHE-04/08/09`,
    `GAP-P705C-01/03/04` (gaps.toml `738/754/762`), `GAP-FANOUT-01..04`
    (`10/18/26/34`), and `GAP-FANOUTDEFERRAL-01` (`6637`).
  - `GAP-KV-*` and `GAP-CACHE-*` remain with their owning store/cache
    consumers; `GAP-P705C-01/03/04` inform pinned-fd writes, policy-vs-IO
    classification, and contention diagnostics in Fixture F; `GAP-FANOUT-01..04`
    retain local `invalid_plan` with zero dispatch in Fixture A while GraphQL
    step/reason parity stays open; `GAP-FANOUTDEFERRAL-01` stays open until Git
    fanout lands. No journey is closed in this stage.
- **Historical exclusions (`replacements.md`, `replacements.tsv`, `deferred.tsv`):**
  All 5 relevant IDs were verified verbatim with zero inherited exclusions and
  every row explicitly open pending passing consumer fixtures:
  1. `vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions`
     (`replacements.tsv:104`, gate `workflow`) — `runhost` A/F pin history;
     catalog/GraphQL fanout reload and revision comparison remain open.
  2. `vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve`
     (`replacements.tsv:106`, gate `workflow`) — `runhost` A/B run/resume after
     file edit; shared validation, catalog versions, and self-improve remain open.
  3. `vemna-feature:core-b.md:Detail: workflow model and validation (components 7-11)`
     (`replacements.tsv:139`, gate `workflow`) — `flowrun`/`runhost` A reject
     invalid graphs pre-launch; shared compiler and cross-surface diagnostics
     remain open.
  4. `vemna-feature:app-web.md:S6. Instance reload, cancel and execution projection`
     (`deferred.tsv:27` `lifecycle`, `assignments.tsv:56` `observe`) — CLI E
     races cancel vs success; web reload and authenticated projection after
     restart remain open.
  5. `desktop:run-detail` (`deferred.tsv:28` `lifecycle`) — desktop reopen and
     display of uncertain keys without relaunch remains open.
- **Recovery cases (`docs/migration/recovery-cases.md`, RC1–RC7):**
  - **RC1:** Existing package checks (`runstore/{reserve,inspect,replay}_test.odin`)
    cover permanent names and damaged history; pending CLI Fixture F tests
    isolated third launch with zero prior reads and refusal on damaged
    reservations; catalog pruning and index rebuild stay open.
  - **RC2:** Existing package checks (`runstate/takeover_test.odin`,
    `runstore/fanout_reverse_test.odin`) cover replacement and ordered
    acceptance; pending CLI A/B/D reject unsupported questions and preserve
    siblings; suspended question waiting and CLI/service answer consumption
    stay open.
  - **RC3:** Existing package checks (`runstate/admission_test.odin`,
    `runstate/consumer/clock.odin`) cover progress/expiry; pending CLI B/C/F
    reject late/ambiguous retry; redacted smaller-prompt retry, usage
    accounting, and watchdogs stay open.
  - **RC4:** Existing package check (`runstore/ownership_test.odin`) covers
    local exclusivity; pending CLI B races competing owners; timer occurrence
    transfer, supersession receipts, and remote leases stay open.
  - **RC5:** Existing package checks (`runstate/cuts_test.odin`,
    `runstore/{cuts,recovery}_test.odin`) cover interrupted proposals and
    uncertain selection; pending CLI C/E/F test real process kill, cancel, and
    elapsed budget; connector partial writes, retry-after, and reconciliation
    stay open.
  - **RC6:** Existing package checks (`runstate/rebuild_test.odin`,
    `runstore/replay_test.odin`) cover bound replay; pending CLI A/B/C test
    resume without re-running accepted work; timed-out read retries, derived
    provenance, and cross-surface reuse stay open.
  - **RC7:** Existing package check (`runstate/revocation_test.odin`) covers
    fencing only; review publication, finding convergence, and approval
    invalidation remain with review consumers. None of RC1–RC7 closes here.
- **P6 service gates (`docs/migration/service.md`, `service.tsv`):**
  - `service.tsv:63` (`impl-plans/active/p6-server-http-graphql.md:903`,
    `dispatch` gate): verified lines `905–909` (owned ingress & capacity before
    Start) and `969–971` (P6C-11 citation corrections). Aligns with pre-start
    reservation, physical custody through drain, and Fixtures B/E.
  - `service.tsv:111` (`impl-plans/active/p6-plugin-host-catalog.md:1162`,
    `dispatch` gate): verified lines `1171–1174` (durable Gather trusted stop
    vs uncertain-stop refusal) and `1221–1223` (P6C-11e gate reconciliation).
    Aligns with Fixtures C/D distinguishing `Unlaunched` vs `Uncertain`.
  - `service.tsv:77,91,101,102,109` (`impl-plans/active/p6-plugin-host-catalog.md`
    lines `392, 518, 581, 625, 751`, `records` gate): inform pinned handles,
    sync faults, and contention in Fixture F.
  - **Coverage boundary:** Package tests and proofs in `odin/runstate`,
    `odin/runstore`, and `odin/runhost` are distinct from pending end-to-end
    CLI fixtures A–G, authenticated GraphQL control, service owner restart,
    catalog, provider, replay, and release gates.

## Non-blocking implementation notes

These details do not contradict `odin/runhost/design.md` and should be honored
during implementation (Terra):

1. **Pass `cancel = nil` to `st.append` / `st.recover` when committing a
   linearized record (especially `.Cancelled` / `.Stop` / `Clock_Lost`):**
   `odin/runstore/append_darwin.odin:107` aborts publication with `.Cancelled`
   whenever `cancel(cancel_ctx)` returns `true`. Passing a live signal/marker
   callback into `st.append` or `st.recover` while committing a `.Cancelled`
   (or other terminal) record would prevent cancellation from ever committing.
   Linearize races at the boundary sample and commit with `cancel = nil` so
   signals arriving during publication are handled at the next boundary, as
   specified in lines 229–231.
2. **Maintain exact `(sample, command, record)` consistency on resample after
   staging:** `odin/runstore/validate_append.odin:20-21` recomputes
   `rs.prepare(..., sample, command, scratch)` and checks `decision.record ==
   record` (including `record.now_ms`). After staging an agent `r-<hash>` blob
   for `(sample1, cmd, record1)`, if the post-staging resample at `sample2`
   sees a stop (`cancel`, `clock_lost`, expiry, or regression), re-propose
   `Poll` or `Stop(Clock_Lost)` with empty payload and leave the staged blob
   inert. If no stop won at `sample2`, either commit `(sample1, cmd, record1)`
   or re-propose `(sample2, cmd)` to get `record2` and reuse the already-staged
   `r-<hash>` without staging a second time (which would collide on `O_EXCL`).
3. **`fr.decide` suffix edge cases and canonical decimal `--run-id`:**
   - Reject `req.help == true` returned by `fr.decide` on the durable `run`
     suffix (e.g., `noko workflow run --store ROOT --run-id 1 --help` must be
     `.Usage`; only `run --store --help` and sole `--help` on `status`/`cancel`/`resume`
     print help).
   - Enforce canonical unsigned decimal `1..max(u64)` for `--run-id` (rejecting
     leading zeros like `"01"`, which `fr.parse_decimal` currently accepts).
   - On `resume --store ROOT --run-id ID [GRANT]`, reject `--max-steps`,
     `--deadline-ms`, `--help`, and positional operands before invoking
     `fr.decide` with a fixed dummy operand.
4. **Grant enforcement on `resume`, safety-only recovery, and local steps:**
   - Reject an unnecessary grant on durable agent-free plans and reject a
     mismatched grant on nonterminal `resume` of an agent plan (never replace
     a reservation on omission or mismatch).
   - Permit grant-free safety-only recovery on a nonterminal agent plan if and
     only if `clock_lost` is true or `rs.decide_priority(head.header,
     head.last_ms, active, sample, clock_lost, recovering = true).priority !=
     .Proceed`, guaranteeing a terminal record with zero reservation
     replacements and zero launches.
   - `Literal`, `Pass`, and `Fail` steps still commit `Dispatch` followed by
     `Complete` (`Success` with empty payload for `Literal`/`Pass`, `Failed`
     with empty payload for `Fail`), without requiring a `fr.Grant` on
     agent-free plans.
5. **`flowrun` `Effect_Pool` context separation and continuous Darwin clock:**
   - `odin/flowrun/host_darwin.odin:351` currently casts `job.owner.host.ctx`
     to `^Real_Ctx`. When exposing `Effect_Pool` in `odin/flowrun`, separate
     the worker allocator context from the clock callback/context so `runhost`
     can share its Darwin continuous clock (`clock_gettime(CLOCK_MONOTONIC_RAW,
     &ts)` with checked conversion) and test fake clocks with `runner_remaining`
     without breaking standalone `flowrun`.
   - Clear the new durable `verified` bit on `Job` whenever `job_complete`
     rejects oversize (`len(data) > MAX_TEXT_BYTES`) or non-`Ok` status, and
     require `verified && status == .Ok && fr.text_valid(data)` before
     proposing `rs.Outcome.Success`.
6. **Canonical JSON encoding and buffer wiping:**
   - Emit only committed receipts (`disposition != .Absent`) in ascending
     serial order (`0 ..< used`); emit `decisive: null` when
     `terminal.decisive.ticket.serial == 0` and `sink: null` when
     `terminal.sink.size == 0`; encode every unsigned integer (including key
     elements and output size) as a decimal string.
   - Zero the borrowed `dst` slice inside `Result_Reader` on any failure
     (`Bad_Result`, `Policy`, `IO`) before returning.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-runhost-session-6` |
| Toolchain | Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0` |
| Prior logs inspected | `.raven/noko-runhost-session-6-design.log` (exit `0`), `.raven/noko-runhost-session-6-ledger.log` (exit `0`); `.raven/noko-runhost-check.log` and `.raven/noko-runhost-record.log` absent (initial review) |
| Prove command | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/runhost/proofs/Runhost.lean` (foreground, isolated run dir from `python3 -B scripts/odin_paths.py`, cleaned on exit) |
| Prove log | `.raven/runhost-review/prove.log` |
| Prove exit status | `0` |
| Axiom audit | `axiom audit ok: odin/runhost/proofs/Runhost.lean (843 declarations, 384 theorems, only propext/Classical.choice/Quot.sound)` |
| Forbidden-token scan | `.raven/runhost-review/tokens.log` (`sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial`: 0 matches) |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; weakens no proof obligation) |
| Design file SHA-256 | `936eb3b8ad3330301a0f723e11517e109f0261ef8c8cba432e52853c6df788d7  odin/runhost/design.md` |
| Proof file SHA-256 | `d0ba03ebb35a7abb970fe78e1e0206f0c8ecd45a3d18eee3e81a4743ce076d7f  odin/runhost/proofs/Runhost.lean` |
| Digest log | `.raven/runhost-review/digests.log` |

## Theorem coverage (`odin/runhost/proofs/Runhost.lean`, namespace `Runhost`)

1. **Canonical format bounds and checked non-wrapping `UInt64` arithmetic:**
   - `format_sizes_exact` (`BINDING_PREFIX_BYTES = 200`, `BINDING_BYTES = 232`,
     `POLICY_INPUT_BYTES = 127`, `RESULT_HASH_INPUT_BYTES = 140`,
     `RESULT_FILENAME_BYTES = 66`, `MAX_JOINED_BYTES = 196633`).
   - `checkedDecimalStepU64_some_iff` (`--run-id` decimal overflow guard before
     multiply/add), `checkedNextGenU64_some_iff`, `checkedNextGenU64_nonzero`
     (non-wrapping monotonic slot generations), `checkedTimespecToMsU64_some_iff`
     (checked Darwin `timespec` -> milliseconds conversion).
   - `remainingMsU64_some_iff`, `remainingMsU64_bounds`,
     `remainingMsU64_regression_none`, `remainingMsU64_expiry_eq_none`,
     `remainingMsU64_no_renewal` (guarded subtraction-only remaining time,
     exact expiry equality, regression rejection, `UInt64.max` safety, no
     renewal).
2. **Pure coordinator decisions (`consumeStart`, `matchesReply`, `decideBoundaryStop`):**
   - `consumeStart_marks_spent`, `consumeStart_double_consume_false`,
     `consumeStart_true_iff`, `consumeStart_false_on_cancel`,
     `consumeStart_false_on_clock_lost`, `consumeStart_false_on_expired`,
     `consumeStart_false_on_missing_grant`,
     `consumeStart_false_on_lost_ownership`, `consumeStart_false_on_terminal`.
   - `matchesReply_true_iff`, `matchesReply_false_on_wrong_owner`,
     `matchesReply_false_on_wrong_slotGen`, `matchesReply_false_on_wrong_key`,
     `matchesReply_false_on_wrong_dispatchRev`,
     `matchesReply_false_on_terminal`.
   - `cancel_priority_over_all`, `clock_or_expiry_priority_over_recovery`,
     `recovery_dispatched_ambiguous`.
3. **Inductive coordinator-store-worker safety (`HostInv` over `hostTrace`):**
   - `initHost_inv`, `hostStep_preserves_inv`, `hostTrace_preserves_inv`.
   - `only_acknowledged_dispatch_adds_right` (only a matching acknowledged
     `Dispatch` under a live, recovered, nonterminal owner adds a pending
     `StartRight`).
   - `trace_starts_sound` (`consumedKeys.Nodup`, every physical start has a
     unique earlier acknowledged `Dispatch`, and
     `consumedKeys.length ≤ committedDispatches.length`),
     `consumedKeys_monotone_step`, `consumedKeys_monotone_trace`,
     `start_removes_right`.
   - `revokeOrCrash_clears_rights`, `reopen_clears_rights`,
     `process_boundary_preserves_no_rights`.
   - `recover_mints_no_rights`, `recover_never_requeues_effected`,
     `recover_freezes_dispatched_uncertain`.
   - `stale_deliverSuccess_stutters`, `stale_deliverLost_stutters`.
   - `terminal_absorbing_step`, `terminal_absorbing_trace`,
     `uncertainty_excludes_retry`.
   - `cancel_priority_on_boundaryStop`, `cancel_priority_on_recover`,
     `cancel_priority_on_deliverSuccess`.
4. **Nonvacuous executable witnesses:**
   - `witness_start_and_accept_sink` (full `reserve -> dispatch -> start ->
     deliverSuccess` sink completion).
   - `witness_crash_after_dispatch_freezes_uncertain` (crash after `Dispatch`
     -> reopen/recover freezes `Ambiguous` with uncertain key and zero starts;
     late delivery stutters).
   - `witness_crash_after_reserve_replaces_and_fences_stale` (crash after
     `Reserve` -> reopen/recover replaces attempt `1` with `2`, fences stale
     attempt-`1` reply, accepts attempt-`2` reply).
   - `witness_remaining_and_u64_boundaries` (`UInt64.max`, exact expiry
     equality, regression, zero/over-max deadline, generation saturation, and
     `UInt64.max` decimal boundary).

## Specification boundary and remaining work

- **Premises outside Lean:** Reviewed `odin/runstate` and `odin/runstore`
  contracts, Darwin filesystem barriers (`fsync`/`F_FULLFSYNC`/`renameat`),
  `kern.bootsessionuuid` and continuous clock syscalls, SHA-256 collision
  resistance, Odin compiler/memory/allocator/thread safety, and Miko/Claude
  adapter process behavior are explicit premises outside the Lean proof and
  must be independently verified by Quint (`--backend rust`), external Odin
  ITF replay with semantic negative controls, `deps.py`, and offline Darwin
  process fixtures A–G.
- **Approval scope:** Strictly covers `odin/runhost/design.md` (`936eb3b8…`),
  `odin/runhost/design-review.md`, and `odin/runhost/proofs/Runhost.lean`
  (`d0ba03eb…`) for `noko-runhost-session-6`. Any subsequent change to
  `design.md` or `Runhost.lean` invalidates this approval and requires
  re-proving and fresh independent review. Implementation (`odin/runhost`,
  `odin/flowrun`, `odin/cmd/noko`), Quint modeling, fixtures A–G,
  `scripts/verify-design.sh runhost record`, `mise run test`, and final review
  remain pending the subsequent workflow stages.
