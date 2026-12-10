# Phase 6 Closeout Ledger

**Status**: In Progress
**Design Reference**: [Verification and cutover](../../design-docs/specs/design-verification-cutover.md); [D25](../../design-docs/specs/decisions.md); closeout design in `target/IMPL-06/p6-closeout-design/`.
**Created / Last Updated**: 2026-12-01

## Classification and dependencies

(a) means done with evidence at the cited checkpoint; (b) names the merge slice responsible for the remaining work; (c) is a ratified deferral (2026-12-02: owner rulings, plus architect ratification under the owner's standing autonomy directive for the residual mappings below). The final gate depends on the repair lanes and P6C-01 through P6C-11; the combined workspace gate passed as recorded below.

| Gap or delivered capability | Classification and evidence or owner |
|---|---|
| D25 retired public surface, retained admission | (a) `target/d25-cleanup/coordinator-server-graphql-rerun.log`: 341 passed, exit 0. |
| Cursor ACP and TypeSafe client/CLI, mock coverage and model | (a) `target/cursor-acp-protocol-review/agent-tests.log`, `target/typesafe-review-closure/tests.log`, `target/p6-typesafe-exact-request-model.log`. |
| Audio Segments and Video Frames catalog paths | (a) `target/d25-cleanup/coordinator-server-graphql-rerun.log`; synthetic tools. |
| Podman reopened recovery and orphan stage retirement | (a) prior native checkpoint: `target/d22-orphan-stage-proof/final-native-sandbox.log`; current-tree reopen and orphan reconciliation passed in `target/IMPL-06/p6-closeout/P6C-09d/podman-real_podman_reopen_{before_remove,after_interrupted_init,after_exit}.log`. |
| Nonempty local fanout and authenticated Array Gather | (a) prior end-to-end coverage in `target/d25-cleanup/coordinator-server-graphql-rerun.log`; P6C-01 completed fail-closed admission for unsupported declarations. |
| Fanout unsupported-field admission before source effects | (a) `target/IMPL-06/p6-closeout/P6C-01/runner.log`, `server-gather.log`, `adapter-gather.log`. |
| Catalog coverage for adapter-backed IDs and remaining host reachability | (a) Slice checkpoints: `target/IMPL-06/p6-closeout/P6C-02b/`, `P6C-03/`, `P6C-03b/`, `P6C-04b/`, `P6C-05/`, `P6C-06w/`, `P6C-06b/`, `P6C-07b/server-nextest.log`, `P6C-07c/server-nextest.log`. P6C-15 `catalog-tests.log` failed `maintenance_is_confined_to_its_owner`; subsequent owner binding and gate preparation are evidenced by P6C-16e, P6C-17 and P6C-17b. Residual catalog adjudication is recorded in the catalog plan. |
| ElevenLabs and VoiceVox catalog-driver coverage | (a) `target/IMPL-06/p6-closeout/P6C-08b/tests.log`, exit 0. |
| Current-tree Linux broker, platform rejection, privileged fixtures and FFmpeg | (a) `target/IMPL-06/p6-closeout/P6C-09d/EVIDENCE-MANIFEST.md`: default-umask parity, real Docker and Podman, reopen, lost-create, Bubblewrap 0.13.1 and non-root FFmpeg passed. Apple bind rejection: `target/IMPL-06/p6-closeout/P6C-17/apple-container-guest.log` and P6C-17b. The manifest retains limitations on its own Apple test and prior orphan attribution. |
| Server, ACP, ledger and Phase 11 bookkeeping | (a) `target/IMPL-06/p6-closeout/P6C-10/`; server plan retains separately identified open items. |
| Catalog, sandbox, media, D22, schedule and plan index bookkeeping | (a) P6C-11 through P6C-11e: item-by-item catalog adjudication recorded in the catalog plan; residual owners ratified below. |
| Combined workspace verification | (a) P6C-12b workspace gate passed; see the results below. |
| Durable chat receipt liveness and Apple capture custody repairs | (a) Repair entries are retained in the server and media plans; per-slice evidence is recorded there. |
| Production Apple Container workflow admission | (c) IMPL-07, P6C-D1: retain fail-closed refusal until lifecycle and confinement integration is proven. |
| Fanout failure policies, concurrency, item expansion, dependencies, output inclusion and external fanout | (c) P6C-D2: Deferred to IMPL-07 (owner-ratified 2026-12-02); P6C-01 completed fail-closed admission. AMB-07 admits concurrency above 1 only when every branch target is read-only. Write ownership and change tracking remain IMPL-11 (P7-D5). |
| Production chat-reply connectors | (c) IMPL-07, P6C-D3: host composition and provider connectors are not yet provisioned. |
| Server operator-config Cursor launcher provisioning and TypeSafe workflow registration | (c) IMPL-07, P6C-D4: production composition root is pending; trusted embedding and standalone Cursor configuration exist. |
| Media durability residuals, expiry and playback | (c) IMPL-11, P6C-D5: complete and compare the remaining lifecycle and playback contracts. |
| Catalog provider parity, live-smoke policy, host wiring, fanout and workflow-operation documentation | (c) IMPL-07 (ratified 2026-12-02). Individual historical entries and their specific gaps remain in `p6-plugin-host-catalog.md`. |
| Catalog cache, KV, memory and descriptor-bound security and parity residuals | (c) IMPL-11 (ratified 2026-12-02). These include unresolved security guarantees and are not closed by passing workspace tests; see the catalog entries. |
| Lean theorem-to-test mapping | (c) IMPL-09 (ratified 2026-12-02), together with independent formal and integration review. |
| Independent formal and integration review | (c) IMPL-09, for review-only historical items; implementation blockers remain separately identified in the server plan. |

## Waivers

Live provider smokes remain opt-in; default tests use mocks and synthetic data. `target/IMPL-06/p6-closeout/P6C-09d/EVIDENCE-MANIFEST.md` records passing non-root FFmpeg and root refusal by policy; pinned-container ffmpeg/ffprobe is deferred to IMPL-07. Bubblewrap 0.13.1 passed and the earlier waiver is withdrawn. Linux sandbox and admission parity passed for root, nobody and the login user under default umask 0002. The P6C-09d manifest records limitations in its Apple server test and attribution of a prior orphan service; P6C-17 and P6C-17b supply subsequent typed bind-time Apple rejection evidence.

P6C-16e, P6C-17 and P6C-17b approved owner binding: OwnerRoot is per authenticated owner, ownerless launches fail closed, routine storage is lazy, ActivatorRejection is redacted and eventRoot was removed. An opaque AuthenticatedOwner minted from an authenticated ExecutionPrincipal is deferred to P7-3 after P6C-16c, 16d and 16e; runtime owner isolation is enforced. P6C-17 and P6C-17b report 408 unused dependencies removed, Hakari regenerated and verified using `/Users/taco/gits/tacogips/noko/.mise/cache/cargo/bin/cargo-hakari`, strict macOS and Linux clippy passing with Linux `--keep-going`, and clean fmt.

## Workspace gate

| Gate | Exit | Complete log |
|---|---:|---|
| fmt | 0 | `target/IMPL-06/p6-closeout/P6C-12b/fmt.log` |
| hakari | 0 | `target/IMPL-06/p6-closeout/P6C-12b/hakari.log` |
| build | 0 | `target/IMPL-06/p6-closeout/P6C-12b/build.log` |
| clippy | 0 | `target/IMPL-06/p6-closeout/P6C-12b/clippy.log` |
| linux-clippy | 0 | `target/IMPL-06/p6-closeout/P6C-12b/linux-clippy.log` |
| nextest | 0 | `target/IMPL-06/p6-closeout/P6C-12b/nextest.log` |
| handover | 0 | `target/IMPL-06/p6-closeout/P6C-12b/handover.log` |
| test-api | 0 | `target/IMPL-06/p6-closeout/P6C-12b/test-api.log` |
| archtest | 0 | `target/IMPL-06/p6-closeout/P6C-12b/archtest.log` |
| formal | 0 | `target/IMPL-06/p6-closeout/P6C-12b/formal.log` |
| audit | 0 | `target/IMPL-06/p6-closeout/P6C-12b/audit.log` |
| loc | 0 | `target/IMPL-06/p6-closeout/P6C-12b/loc.log` |
| guest-build | 0 | `target/IMPL-06/p6-closeout/P6C-12b/guest-build.log` |
| guest-copy | 0 | `target/IMPL-06/p6-closeout/P6C-12b/guest-copy.log` |
| guest-test | 0 | `target/IMPL-06/p6-closeout/P6C-12b/guest-test.log` |
| guest-cleanup | 0 | `target/IMPL-06/p6-closeout/P6C-12b/guest-cleanup.log` |
| skip-inventory | 0 | `target/IMPL-06/p6-closeout/P6C-12b/skip-inventory.log` |


Workspace Nextest passed 3,781 tests; 60 skipped tests were classified, including seven child-process fixtures asserted by their parents (`target/IMPL-06/p6-closeout/P6C-12b/skipped.log`). The architecture gate is defined by `mise run archtest`, not an unqualified package invocation. Audit accepted the documented RUSTSEC-2023-0071 verification-only ignore; yanked sha2 0.11.2 replacement is tracked for P7-00 online dependency intake. These results precede the P6C-11e test-only edit; its targeted checks are recorded separately.

## Progress log

### 2026-12-01 — P6C-10

Recorded the closeout classification and dependencies. P6C-11 owns later evidence updates and the schedule/index changes.

### 2026-12-02 — P6C-11 evidence and decisions

P6C-01, 02b, 03/03b, 04/04b, 05, 06w/06b, 07/07b/07c, 08/08b, 10, 13, 14/14b and 15 have slice evidence under `target/IMPL-06/p6-closeout/<ID>/` and Riela runs under `target/IMPL-06/p6c-p6c-<id>/`. These are checkpoints, not a combined-tree gate. P6C-15 media tests and Clippy passed, but its catalog-tests.log and all four retries exited 100; superseded by the P6C-12b full-workspace nextest pass. Some earlier slice attempts failed and must not be treated as passing solely from directory existence. Both repair runs finished with exit 0 and wrote their plan entries. P6C-12 failed; P6C-12b passed every gate.

P6C-D1–D4 are assigned to IMPL-07; P6C-D2 excludes write_ownership and change_tracking, which are assigned to IMPL-11; P6C-D5, cancel-after-attempt-file custody and a distinct VoiceVox credential error are IMPL-11. Media custody is content-addressed and identical requests may be reused across nodes; VoiceVox credentials are rejected at grant validation. Durable built-in stores are isolated by authenticated owner and fail closed without one; the legacy shared layout is intentionally unreachable in unreleased Phase 6. Routine deactivation requires a default-deny grant. Execution-time failures persist sessions; launch denials persist nothing. P6C-16e and P6C-17 resolve routine storage binding and error disclosure as recorded above. Built-in authority comes from the catalog grant; `caller_ceiling` is a host-scope ceiling for manifest plugins and a per-ID allow-list for privileged built-ins. Server plan items :794, :795 and :817 are deferred to P7-3. Container FFmpeg is the Phase 7 D36 decision (planned as D26).

### 2026-12-02 — P6C-11e adjudication

P6C-12b passed the workspace gate. Historical gate failures are reconciled against its logs. Catalog security and parity gaps are mapped to ratified owners above; a passing gate does not establish their missing guarantees. Ratified residual owners (2026-12-02): sandbox browser prelaunch handoff, active reaping and power-loss guarantees -> IMPL-11 (security residuals); D22 complete synthetic adversarial suite and earlier guest toolchain attribution -> IMPL-09 (verification gates; the current-tree Linux run in P6C-09d records rustc 1.100 via P6C-11d/rustc-version.log); server generation-claim, fenced-write and recovery integration entries -> IMPL-07 P7-3 with :794/:795/:817; typed AuthenticatedOwner -> IMPL-07 P7-3; yanked sha2 0.11.2 -> IMPL-07 P7-00 dependency intake. IMPL-06 is complete for merge with these deferrals.
