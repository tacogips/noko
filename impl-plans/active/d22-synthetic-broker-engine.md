# D22 Synthetic Broker Engine Implementation Plan

**Status**: In Progress  
**Design Reference**: `design-docs/specs/decisions.md` D22; `impl-plans/active/p6-sandbox-publicweb.md` D22 engine-visible staging; `target/IMPL-06/phase6-regression-audit/d22-engine-astra-design-42106ec/events.jsonl`  
**Created**: 2026-12-01  
**Last Updated**: 2026-12-02

## Scope

Implement the ordered synthetic engine authority, broker custody, durable lifecycle and recovery slices. Native engine and mount qualification is separate. Preserve existing concurrent work and fail closed when evidence is insufficient.

## Tasks

1. **Engine authority**: validate host-configured local engine identity, connection and generation using typed values and synthetic socket tests.
2. **Broker handoff**: retain descriptor-bound grant and verify ordered bindings before create; scope attempt authority to the authenticated executor.
3. **Durable lifecycle**: serialize exact create, inspected identity, start, cancellation and settlement; preserve charge when completion is uncertain.
4. **Recovery and verification**: reconcile durable state under exclusive custody; test crashes, dropped replies and cancellation races without external providers.

## Completion Criteria

- [x] Engine peer and generation authenticated before mutation. Disposition: Peer and generation authentication: native checkpoint `target/d20-d22-engine-acceptance-fixture/`; current-tree engine catalog in P6C-09d manifest step 5.
- [x] Broker-owned grant is wired to exact engine operations. Disposition: Broker grant and exact operations: native engine fixture `target/d20-d22-engine-acceptance-fixture/`; P6C-09d manifest steps 3–5.
- [x] Create and start are fenced and exact identity persisted before start. Disposition: Create/start fencing and identity: `target/d20-d22-engine-acceptance-fixture/` and P6C-09d lost-create tests in manifest step 3.
- [x] Cancellation, settlement and restart recovery retain uncertain attempts. Disposition: Cancellation and recovery: `target/d22-orphan-stage-proof/final-native-sandbox.log` and P6C-09d reopen logs in manifest step 4.
- [ ] Synthetic adversarial tests pass with locked offline Rust 1.100. Disposition: OPEN: native tests passed in P6C-09d; the complete synthetic adversarial suite has not been established by the cited subset. Local `mise exec -- rustc -V` reports Rust 1.100.0 in `target/IMPL-06/p6-closeout/P6C-11d/rustc-version.log`; this does not establish the toolchain used for the earlier guest binaries.

## Progress Log

### Session: 2026-12-01

Implementation in progress. Existing custody records explicitly do not prove engine authority or settlement. Concurrent changes in runner, browser, GraphQL and custody are being preserved.

- Added host-configured generation and full container ID types and local socket peer/path admission. API negotiation, durable generation continuity and production executor integration remain open.
- Added durable cancellation and single-start markers around a serialized submission callback. This is a conservative partial fence, not proof of inspection, engine completion, exact removal or stage retirement.
- Split custody tests to maintain the Rust source size limit. Linux-only synthetic tests require execution on a suitable Linux host; cross-compilation alone is not execution.
- Added a one-shot create callback that revalidates ordered descriptor bindings and retains the grant. It is a broker primitive only; no authenticated engine executor currently calls it.

### Session: 2026-12-01 (executor continuation)

- Added an authenticated, API-negotiated Docker transport with exact full-ID inspection and bounded response parsing. The transport rejects chunked responses and exposes no mutation operations.
- Added a grant-owning attempt wrapper bound to the broker connection's UID and PID, with durable cancellation. Its holder can invoke cancellation; existing lower-level custody APIs do not enforce the wrapper as an exclusive authorization boundary.
- Corrected Linux Clippy warnings on portable `stat` casts. Actual create/start/removal, settlement, stage retirement, restart reconciliation, and adversarial lifecycle tests remain open. Native Linux execution and engine qualification remain separate.

### Session: 2026-12-01 (fenced mutation continuation)

- Added a one-shot stopped create using the authenticated Docker transport, verified grant paths and rights, immutable image ID, and a restricted configuration. The full returned ID is persisted before inspection and start; an inspected identity is required to enable the start submission. Existing journal gates reject replay and retain the charge on error or a lost response.
- Added a synthetic Unix-socket transport fixture covering actual create and start HTTP requests and a dropped create reply. It is Linux-only and tests transport, not the full grant-backed lifecycle; Linux ARM64 tests were cross-checked but not executed on the macOS host. No native engine or privileged mount was used.
- Full public lifecycle fixture, caller-equivalent group validation, complete configuration and attempt ownership inspection, durable recovery and exact removal/absence settlement remain open. The new slice is not integrated into production dispatch and must not be treated as production qualification.
- Added a Linux-only public executor lifecycle fixture with real durable journal and descriptor-binding checks and an authenticated synthetic engine. A test-only path witness replaces the privileged mount. The fixture covers lost create and start replies, ID persistence, one-shot submissions and retained charge after reopening. It cross-compiles but has not run on this macOS host; it skips root credentials.

### Session: 2026-12-01 (exact removal continuation)

- Added a one-shot removal marker bound to the current reservation, host-configured engine generation and persisted full container ID. The authenticated executor inspects that exact ID, requires an acknowledged DELETE, then inspects the same ID for a 404 before writing an absence marker. An ambiguous start or removal remains fenced; replay cannot submit a second removal.
- Absence recording does not retire mounts or release the journal reservation. Recovery after restart and reconciliation of lost mutations remain unimplemented; host-supplied generation continuity and engine trust are prerequisites, not established by the marker. Production dispatch and native engine/mount qualification remain open.
- Added synthetic coverage for acknowledged removal, lost reply, identity and generation mismatch, a still-present container, replay and journal reopening. Linux ARM64 test code passed locked offline Clippy with warnings denied (exit 0, `target/d22-removal-verification/linux-clippy-final.log`); the Linux-only tests were cross-compiled, not executed. Host sandbox library tests passed (48 tests, exit 0, `target/d22-removal-verification/host-tests.log`). No real daemon or privileged mount was used.

### Session: 2026-12-01 (retirement continuation)

- Added exact live witness retirement after durable authenticated engine absence, and restart reconciliation using the protected root and authenticated host generation. Every reserved stage must be absent and the stage directory synced before a permanent release tombstone reclaims capacity; tombstones retain all names and prevent reuse. Any surviving stage, mismatched generation or incomplete journal remains charged.
- Recovery cannot reconstruct a lost mount witness; a stage still present after restart is quarantined for manual resolution. The host remains responsible for authenticating endpoint configuration and rotating the engine generation when its store changes. Production dispatch and native mount and engine qualification remain open.
- Added a synthetic reopen, partial retirement, wrong generation, replay and release test. Linux ARM64 test code passed locked offline Clippy (exit 0, `target/d22-retirement-verification/clippy.log`); these Linux-only tests were cross-compiled, not executed on this macOS host. Host sandbox library tests passed (48 tests, exit 0, `target/d22-retirement-verification/host-tests.log`).

### Session: 2026-12-01 (retirement review fixes)

- Restricted low-level mutation authority, enforced create-before-container marker ordering, bound the requested group to the admitted peer, and allowed exact-ID removal and live retry after uncertain engine replies.
- Preserved stage cleanup witnesses on retirement failure and published durable records through synced pending files with no-replace renames. Existing torn final records remain a journal-wide limitation.
- Principal liveness, reconciliation of a lost create reply, and restart recovery of an interrupted removal remain open. Linux-only synthetic tests require native Linux execution; cross-compilation does not establish runtime correctness.

### Session: 2026-12-01 (restart removal continuation)

- Added authenticated restart reconciliation for an already fenced exact-ID removal. It checks the protected journal, pending records, full container ID and host generation, and records absence only after an acknowledged exact-ID DELETE and exact-ID 404 inspection. Ambiguous responses retain the reservation. Existing stage retirement remains a separate operation.
- Lost create replies remain unresolved: previously submitted create requests contain no durable attempt-bound identifier, so a restart cannot safely identify a unique result. These attempts remain charged. New attempt-bound create identification and end-to-end synthetic engine restart fixtures are still required; no claim of production qualification is made.
- Linux ARM64 test code passed locked offline Clippy (exit 0, `target/d22-reconcile-worker/clippy-final.log`). This cross-compilation did not execute Linux-only tests on this macOS host; native Linux execution and real engine/mount qualification remain open.

- Added a synthetic journal reopen test for wrong generation, ambiguous removal and exact-ID success. It was cross-compiled but not run on this macOS host. Host sandbox library tests passed (exit 0, `target/d22-reconcile-worker/host-tests.log`); those host tests exclude Linux-only custody code.

### Session: 2026-12-01 (create intent continuation)

- Persisted the complete create JSON body in a protected, attempt- and engine-bound journal record after the create fence and before the engine request. Publication uses the existing synced pending-file and no-replace rename protocol; a publication failure prevents submission and retains custody. A synthetic lost-reply fixture checks the record after journal reopening.
- Discovery and reconciliation of lost create replies remain unimplemented. The journal authenticates the locally recorded request under its existing trusted-owner assumptions; it does not establish container ownership or prove that a discovered container's effective configuration matches that request. Docker inspection expands image and daemon defaults, so a complete supported comparison policy and synthetic tests are still needed. Existing uncertain attempts remain charged, and exact-ID removal recovery remains separate.
- Linux ARM64 test code passed locked offline Clippy (exit 0, `target/d22-create-intent-check/linux-clippy.log`); Linux-only tests were cross-compiled, not executed on this macOS host.

### Session: 2026-12-01 (lost-create reconciliation)

- Added a protected version 2 typed create specification with a random 128-bit name and attempt labels, recorded engine profile, and publication before the named create request. Legacy version 1 and unidentified requests remain charged. Unknown or changed engine profiles, by-name 404, ambiguous label results, and unsupported effective configurations do not authorize removal.
- Recovery authenticates name lookup, the unique attempt-label result, and a fresh full-ID inspection, compares the supported effective configuration and mount bindings, then records cancellation and exact container/removal markers and delegates to existing exact-ID settlement. Recovery adopts only for removal. The same strict inspection is used before normal start. An interrupted marker sequence remains charged and may require operator attention.
- Added synthetic reopen success, mount-source mismatch, name 404, ambiguous or mismatched labels, profile change and legacy-record fixtures, plus configuration rejection cases for identity, state, privileges, capabilities, security options, binds, IPC and mounts. Linux ARM64 test code passed locked offline `cargo check` (exit 0, `target/IMPL-06/d22-reconcile-implementation/check-linux-4.log`); the fixtures have not executed on this macOS host. Native Linux execution, real Docker/Podman qualification, broader adversarial cases and production integration remain open. No daemon or privileged mount was used.
- Final post-modification checks: host nextest passed 75 tests (exit 0, `target/d22-lost-create-verification/host-nextest.log`); Linux ARM64 test code passed locked offline Clippy (exit 0, `target/d22-lost-create-verification/linux-clippy-final.log`); formatting check passed (exit 0, `target/d22-lost-create-verification/fmt-final.log`). The final fixture additions are Linux-only and were cross-compiled rather than executed.

### Session: 2026-12-01 (server local cancellation regression)

- Added a server catalog composition entry point that retains the same SQLite execution provider installed in HTTP. A synthetic Seatbelt native adapter supplied through the host's ordinary monitored route holds admission while running. After an HTTP `stopSession` rejection for an untrusted principal, the trusted library owner-control call uses the stored session ID and matching owner, observes cancellation with `ConfirmedStopped` evidence, and verifies the lifecycle remains unfenced and admission becomes available again. This is a synthetic process-runner witness, not a real sandbox process or native OCI engine qualification.
- Independent locked offline checks passed: focused test (1 passed, exit 0, `target/d22-server-cancellation-verification/check-agent-focused-final.log`), full native HTTP suite (6 passed, exit 0, `target/d22-server-cancellation-verification/check-agent-full.log`), scoped formatting (exit 0, `target/d22-server-cancellation-verification/check-agent-format.log`), and touched Rust file line limits (exit 0, `target/d22-server-cancellation-verification/check-agent-lines.log`). A separate unverified-custody fixture was not added because dropping that lifecycle sets a process-wide fail-stop and would affect other tests; isolated-process coverage remains open.

### Session: 2026-12-01 (helper control transport)

- Added a bounded connected Unix seqpacket channel around an already authorized scoped attempt. It checks the grant's exact peer credentials and socket type, rejects truncated frames and ancillary descriptors, limits commands, and closes on malformed input or reply failure. The host still supplies the qualified engine and descriptor-backed stage bindings; protocol messages cannot select commands, paths, images, or engines. Cancellation and settlement continue through the existing journal and custody state machine.
- Synthetic frame and lifecycle fixtures compile for Linux ARM64; locked offline strict Clippy passed (exit 0, `target/d22-helper-transport/clippy-final.log`). These Linux-only fixtures were cross-compiled, not executed on this macOS host. Workload arguments and environment, stdio, exit observation, a production helper listener and lifecycle, and native Linux engine and mount qualification remain open; default denial remains necessary. Cancellation before creation still retains the reservation without an absence proof.

### Session: 2026-12-01 (qualified workload continuation)

- Bound a host-supplied argv and environment to the durable create specification and effective container inspection. Added exact-ID exited-state observation with bounded Docker multiplexed output and a helper protocol for bounded output reads. Cancellation can request the existing exact-container settlement and stage retirement sequence; ambiguity remains charged.
- This is partial: the trusted listener and concrete Native broker port are not implemented, and complete CommandSpec translation and an end-to-end synthetic success fixture remain open. Docker chunked log responses are unsupported. Linux-only tests were cross-compiled, not executed; no native engine qualification is claimed.

### Session: 2026-12-01 (bounded log framing)

- Added bounded, strict HTTP chunk decoding only for the Docker logs request, with rejection of ambiguous framing, extensions, trailers, malformed chunks and oversized output. This does not change custody or enable dispatch.
- A production listener and concrete Native port remain unimplemented: registration, descriptor grant provisioning, full command and stdin translation, cancellation and retention of failed retirement witnesses still need an integrated design and synthetic end-to-end verification. Native Linux execution and engine qualification remain open.

### Session: 2026-12-01 (host stage provisioning prerequisite)

- Added a host-owned provisioning bundle that retains the grant, pinned stage root, and source descriptors while rechecking the journal reservation, exact peer tuple, root identity, ordered slot rights, and descriptor identities. Validation failure preserves the owned witnesses, and dropping the bundle does not settle the durable reservation. A synthetic fixture covers same-attempt validation, peer/root/descriptor mismatch, and retained charge.
- This does not create or connect a helper session. `ScopedAttempt::new` currently consumes the grant on engine negotiation or intent-publication failure, and `HelperChannel::new` consumes the session on admission failure; safe integration requires ownership-preserving fallible constructors and an externally retained or otherwise non-self-referential binding lifetime. The host still needs trusted configuration, descriptor transfer, qualified engine and root provisioning, connected peer-bound helper lifecycle, Native dispatch, and verified teardown. Existing uncertain retirement remains fenced. Linux-only synthetic fixtures require native execution; cross-compilation alone does not prove runtime behavior.

### 2026-12-01 — current sandbox verification

- The independent offline host run passed all 77 sandbox tests. Strict all-target Linux ARM64 Clippy passed. See `target/p6-d22-current-host-nextest.log` and `target/p6-d22-current-linux-clippy.log`. Linux-only test code was compiled but native Linux execution remains open.
- Native composition still needs ownership-preserving helper construction under the admitted stage root. A failed peer or engine check must retain the original grant, descriptors and any already-recorded intent for recovery. The configured helper listener and real-engine qualification follow that integration.

### Session: 2026-12-01 (owned helper handoff)

- Connected admitted host provisioning to a scoped attempt through a separately owned stage witness, allowing helper sessions to borrow descriptor bindings without self-reference. Failed attempt and channel setup return their owned grant or session and socket. Intent preparation accepts only the exact existing engine intent; uncertainty continues to retain admission custody.
- Added Linux-only synthetic linked lifecycle coverage for engine setup retry, invalid socket recovery, helper transport and uncertain retirement, and exact versus mismatched intent. Locked offline host library nextest passed 50 tests; strict Linux ARM64 library/test Clippy, scoped formatting and touched-file line checks passed (all exit 0; complete logs under `target/d22-owned-helper-independent/`). Linux fixtures were cross-compiled, not executed on this macOS host.
- Trusted production listener and descriptor transfer, Native dispatch integration, native Linux lifecycle execution, and real engine and mount qualification remain open.

### Session: 2026-12-01 (admitted descriptor ownership)

- Added `Lease::stage_owned` to duplicate the exact admitted descriptors before staging and return a `HostStageProvision` with the grant, pinned root and peer. Descriptor duplication failure returns the original lease; a staging failure retains descriptor copies and cleanup witnesses. A synthetic denial test checks the descriptor identity and retained journal charge.
- Locked offline Linux ARM64 sandbox library and test Clippy passed (exit 0, `target/d22-owned-stage-handoff/clippy-final.log`). The Linux-only test was cross-compiled, not executed.
- This is a prerequisite only. The Native port remains unimplemented: trusted registration and receipt, per-execution provisioning and workload/launch matching, a peer-bound control channel, cancellation and witness retention still require integrated lifecycle design and synthetic execution. Native Linux execution and real engine and mount qualification remain separate.

The Linux adapter broker fixture now reads and verifies a complete bounded HTTP header before responding. Strict Linux ARM64 Clippy passed for both the adapter and sandbox with the Zig cross compiler. Native Linux execution remains open. See `target/p6-d22-combined-linux-clippy-fixed.log`.

### Session: 2026-12-01 (Native working directory and limits)

- Bound the approved command and validated container policy to the host resource ceilings in the workload. Create requests now set the policy working directory, memory, equal memory-swap ceiling, CPU and PID limits; exact effective inspect values are required before start. Legacy or mismatched workload records remain charged. Synthetic fixtures cover create values, unsupported or missing inspection values, and retained custody during recovery.
- Commands supplying stdin are rejected until Native stdin handling is implemented. Deadline and progress handling, concrete adapter wiring, native Linux execution, and real engine qualification remain separate. Linux-only fixtures were cross-compiled rather than executed on this host. Independent verification results are recorded under `target/d22-native-port/verification/`.

### Session: 2026-12-01 (bounded helper stdin)

- The qualified workload records bounded stdin presence and length without persisting the bytes. The authenticated engine path attaches once to the inspected container ID, sends the approved bytes and half-closes for EOF; uncertain delivery retains custody. Synthetic fixtures cover input limits, inspection, exact bytes and EOF, and malformed or oversized upgrade headers.
- Linux-only fixtures require native execution. Integrated helper stdin and cleanup coverage, concrete Native adapter wiring, deadline and progress handling, and real-engine qualification remain open.

### Session: 2026-12-01 (concrete Native port assessment)

- Reviewed the Native port, host-owned stage grant, authenticated helper channel, custody and exact engine executor. No executable adapter port was added: the existing helper runs engine operations synchronously, its per-socket timeouts do not enforce the Native absolute deadline, and cancellation cannot interrupt an in-flight operation while preserving cleanup witnesses. Observation is post-exit rather than streaming, and output limit failures do not carry Native truncation evidence. The finite polling and output-read budgets also require an explicit compatible protocol. Wrapping the existing grant in an always-denying adapter would not provide a usable integration.
- The remaining seam is a host-supplied exact grant bound to the selected target, command, policy, descriptor stages and authenticated peer, together with a helper/executor lifecycle that supports interruptible deadline and cancellation, Native-compatible stdin, live progress and bounded output/truncation, and verified exact removal and stage retirement. Missing or mismatched grants must fail closed. Synthetic end-to-end execution, native Linux execution and real engine/mount qualification remain open; cross-compilation alone is not runtime evidence.
- Existing host Native baseline: 15 tests passed (exit 0, `target/d22-concrete-native-port/host-native-nextest.log`); host strict Clippy passed (exit 0, `target/d22-concrete-native-port/host-clippy.log`). Linux ARM64 strict Clippy cross-check passed using local Zig (exit 0, `target/d22-concrete-native-port/linux-clippy-zig-retry.log`). Initial cross-check attempts failed because cross GCC was unavailable and then due to a Zig target flag mismatch; their logs are retained in the same directory. No Linux runtime or real-engine test was run.

### Session: 2026-12-01 (interruptible engine I/O)

- Added a shared absolute monotonic execution deadline and cancellation signal to authenticated engine connections, request reads and writes, including stdin attachment. Socket waits periodically observe cancellation and cannot renew the absolute deadline. A busy nonblocking connection fails closed. Interrupted mutation submissions retain their durable custody; a separate bounded authenticated exact-removal and retirement witness remains available after execution interruption.
- Synthetic fixtures cover withheld create responses under cancellation and deadline, retained journal custody, slow response deadline enforcement, and exact removal after interruption. Host sandbox library nextest passed 50 tests (exit 0, `target/d22-interruptible-engine-io/host-nextest.log`); Linux ARM64 strict Clippy passed (exit 0, `target/d22-interruptible-engine-io/linux-clippy.log`); scoped formatting passed (exit 0, `target/d22-interruptible-engine-io/format.log`). Linux-only fixtures were cross-compiled, not executed on this host.
- Public Native wiring, live progress and truncation evidence, native Linux execution, and real engine and mount qualification remain open. Lost or uncertain mutations are not settled by disconnect alone.

### Session: 2026-12-01 (authenticated output continuation)

- Added an exact-container authenticated live attach stream with incremental multiplexed stdout/stderr progress, bounded capture and truncation evidence. Helper polling returns ordered fragments before exit without replaying final logs; malformed or partial frames fail closed, and cancellation/deadline remain enforced. Synthetic stream and framing fixtures cover cap crossing and interruption.
- Host sandbox library nextest passed 50 tests; ARM64 Linux strict Clippy, scoped formatting and source line limits passed (exit 0, complete commands and logs under `target/d22-broker-output-progress/check-agent-*`). Linux-only fixtures were cross-compiled, not executed. No real engine was used.
- A concrete Native port still must consume ordered progress, implement line callbacks and result mapping, and connect cancellation to the independent engine control. Native Linux execution and real-engine qualification remain open. Workspace-wide formatting was inadvertently run during implementation; existing unrelated edits were not reverted because their prior state could not be distinguished safely.

### Session: 2026-12-01 (trusted Native grant prerequisite)

- Added a host-owned Native grant binding the resolved pinned target, engine configuration, approved workload and ordered validated mount destinations to the staged descriptor identities and access rights. Construction failure returns the stage provision for recovery; request mismatches fail closed. Added synthetic mismatch, ownership-retention and output capture boundary fixtures.
- The concrete Native broker and normal server provisioning remain open. An owned worker must bridge runtime cancellation to engine control and preserve the provision, unresolved attempt and retirement witnesses on every failure; helper failure paths currently cannot return all of that authority for quarantine and verified settlement. Lost-create reconciliation remains necessary when no exact container ID is known. Synthetic exact-path acceptance, Linux runtime execution, and real engine/mount qualification remain open. Linux-only fixtures have been cross-compiled, not executed on this host.

### Session: 2026-12-01 (owned Native broker worker)

- Added a one-shot `LinuxBrokerPort` implementation that validates the host-bound grant against the exact target, engine authority, approved command, policy, and limits. Its owned blocking worker translates caller cancellation or future drop into engine I/O cancellation, forwards ordered output and line callbacks, and returns `ConfirmedStopped` only after exact removal and stage retirement. Ambiguous outcomes retain provision, attempt, or retirement witnesses for host recovery; port-drop quarantine has an explicit trusted recovery accessor.
- Added an Arc-owned engine configuration path for `ScopedAttempt` and ownership-preserving stage provisioning. The existing Linux synthetic exact-engine fixture now exercises the owned attempt and preserves the provision on failed setup before retry. The fixture does not execute the adapter broker route; a synthetic adapter-route acceptance, cancellation, callback, and cleanup test remains open.
- The callback execution is protected against panic while the attempt and witness remain owned, but an unexpected panic inside the consuming sandbox setup constructor could still lose the provision. Lost-create reconciliation where no exact container ID is known remains open. Normal server grant provisioning, native Linux execution in the existing guest, and real engine and privileged mount qualification remain open; cross-compilation is not runtime evidence.
- Locked offline Linux ARM64 strict Clippy for the adapter and sandbox passed before the final callback ordering and quarantine accessor edits (exit 0, `target/d20-d22-native-owned-worker/worker-linux-clippy-final.log`). Final independent verification and the cross-compiled guest test artifact are pending; see the verification logs under `target/d20-d22-native-owned-worker/` for completed outcomes.

- The coordinator ran the owned-worker sandbox artifact in the isolated ARM64 Linux guest. All 106 enabled library tests passed, with two explicit Bubblewrap probes excluded from that run. See `target/d20-d22-native-owned-worker/coordinator-sandbox-native.log`. This includes the synthetic exact engine lifecycle. The adapter and trusted server routes still require their own native acceptance.

- The ARM64 adapter test harness linked after using Zig's ELF archiver and ran in the isolated Linux guest. The explicit broker and selected-target test passed. The broader suite exposed a fixture that selects Seatbelt unconditionally and can wait indefinitely for a runner that never starts on Linux. See `target/p6-isolated-linux-runtime/adapter-native-broker-filter.log` and `adapter-native.log`. Adapter fixture portability and trusted server provisioning are tracked in separate active runs.

### Session: 2026-12-01 (server broker composition)

- Added trusted per-node Linux broker configuration to production server composition. Each execution draws a fresh host-enqueued owned grant and authenticated principal; the host-supplied target must match before the queue entry is removed, and the owned port revalidates the exact grant, engine, workload, and policy. Duplicate broker objects across node IDs and unknown node bindings are rejected. Unused or failed authority remains owned by the existing recovery quarantine.
- Verification remains incomplete: the sandbox synthetic grant constructor and synthetic staging root are private test-only APIs in `mount_broker::custody::tests`; a server/GraphQL integration test cannot currently create such a grant through public APIs without real privileged mount staging. An exact synthetic fixture must expose a narrowly scoped test-support boundary or run a trusted Linux staging fixture, then exercise both selected default and concrete targets, mismatch, cancellation, replay, and settlement through production composition. No real-engine or mount qualification is claimed.
- Deadline/cancellation seam: `NativeAdapter::run_linux_broker` calls blocking `DockerEngine::connect` in a separate `spawn_blocking` prequalification and awaits it before entering the owned port, without propagating the command deadline or cancellation. `OwnedLinuxBrokerPort::execute` also calls `validate_sandbox_policy` and `HostNativeGrant::validate_request` synchronously before starting its controlled worker; these include filesystem policy checks. These operations can delay cancellation or deadline handling outside the owned worker. Move qualification and validation into the controlled worker, or provide equivalent bounded and cancellation-aware APIs, before claiming end-to-end deadline guarantees.

- Lean now models the broker's shutdown decision. The proof requires a matching engine generation, container identity and stage lease, acknowledged removal, observed exact absence, and retired stages. An unobserved removal cannot release custody. The strict Lean build passed all 164 jobs. See `target/p6-d22-exact-shutdown-lean.log`.

### Session: 2026-12-01 (native service acceptance continuation)

- Exposed registration of a real host-selected directory descriptor for trusted administrative provisioning. Added a Linux-only protected-stage prerequisite fixture using an exact non-root peer and descriptor transfer; its ARM64 harness linked, but it has not run natively. Invocation and complete check logs are under `target/d20-d22-real-service-engine/`.
- Moved engine prequalification under deadline/cancellation control and policy/grant validation into the custody-owning worker. A blocked filesystem check may outlive the caller while retaining its grant; shutdown remains unverified until custody is settled. Host checks and Linux ARM64 cross-checks passed; see the same evidence directory.
- Full production service-to-real-engine acceptance, default and concrete selection, output and mount assertions, cancellation, exact removal, and stage retirement remain unverified. Native execution requires the coordinator's isolated Linux guest.

### Session: 2026-12-01 (Native prequalification deadline)

- Bounded engine prequalification by the existing command's monotonic deadline and request cancellation, including cancellation on caller drop. Rechecked both before owned port dispatch, including after lifecycle lock acquisition. Added an adjacent synthetic withheld-version fixture for expiry, cancellation, and caller abandonment with exact zero port dispatch.
- Linux runtime execution of the new fixture remains unverified on this host. The separate synchronous owned-port validation deadline seam noted above remains open; this change does not establish end-to-end deadline guarantees.
- Offline Linux library check and strict Clippy passed; Linux test-target Clippy is blocked by existing errors in the separately owned native test files. Host test filtering selected zero Linux-only tests. Complete logs and exit statuses are under `target/d20-d22-broker-preflight-deadline/`.

- The native ARM64 registered-principal fixture passed with UID 65534, a protected stage, and real descriptor transfer and retirement in private mount and network namespaces. The fixture establishes the staging prerequisite for the service acceptance. See `target/d20-d22-real-service-engine/coordinator-native-stage.log`.

- The final ARM64 adapter library rerun passed all 52 enabled tests on native Linux, including abort, cancellation and deadline during engine prequalification. Two child-only quarantine cases were invoked by their enabled parent tests. Test isolation now uses exact subprocess selectors and needs no ambient environment marker. The architecture suite passed all 28 tests. See `target/d20-native-adapter-linux-final/coordinator-native-retry.log` and `target/p6-archtest-after-smoke-boundary.log`.
- The coordinator executed the earlier writable-stage fixture in the isolated ARM64 guest: one test passed, exit 0, `target/d20-d22-real-service-engine/coordinator-native-stage-v2.log`. The later host-grant binding addition cross-linked successfully but has not been executed natively (`check-agent-stage-build-v3.log`). Neither run exercises a service or engine.

- Both updated registered-principal fixtures passed on native ARM64. The latest exercises production policy and host grant validation with a synthetic resolved default as well as descriptor transfer and stage retirement. The executable's SHA-256 matched before transfer and in the guest. See `target/d20-d22-real-service-engine/coordinator-native-stage-v3.log`.

### Session: 2026-12-01 (Podman bound lifecycle continuation)

- Added an authenticated Podman path through exact image inspection, durable init, independently acquired and pinned mounted VFS rootfs and per-container storage paths, OCI policy verification and digest recheck immediately before the durable one-shot start. Exact removal requires both native and compatibility inspect absence, mounted-ID absence and disappearance of the pinned rootfs and storage paths. Uncertain effects retain custody; interrupted Podman recovery remains conservative.
- Split executor transport tests into a submodule. Added focused image and mounted-map rejection tests. Linux ARM64 library and test targets passed strict Clippy; host library nextest passed 50 tests; scoped formatting passed (exit 0, logs under `target/d22-lifecycle-session-verification/`). Linux-only tests were cross-compiled, not executed. The coordinator must run the real service/Podman fixture before claiming acceptance.
- Added a direct reference to the already locked `sha2` 0.11.2. Cached sha2 and its digest and cpufeatures dependencies have no build scripts. Offline advisory audit could not run because the local database is absent (exit 1, `target/d22-podman-dependency-audit-offline.log`).

### Session: 2026-12-01 (Podman restart reconciliation assessment)

- Restart reconciliation remains open. The Podman path witness is currently held only in memory, while the live removal callback can submit DELETE before checking that the witness exists. The existing init digest does not persist the independently discovered VFS root or the identities of the storage directories. Reopened Podman removal therefore remains denied; older records and interruptions before acquisition must remain charged when their exact storage scope cannot be reconstructed.
- Implementation must durably bind the exact attempt, engine generation, container ID, authenticated store identities, independently discovered VFS root and per-container storage identities before deletion. Journal validation and pending-record handling must recognize the new record without weakening existing provenance. Reconciliation must authenticate the configured engine and store, reject identity or digest mismatches, and prove native and compatibility absence, mounted-map absence and descriptor-relative symlink-rejecting storage absence before recording absence. A lost create response without an exact ID requires a separate proof. Stage retirement must continue to require its own witnesses.
- No Rust implementation or runtime verification was completed in this assessment. The source inspection completed with exit 0 (`target/d22-podman-restart-reconciliation/inspection.log`); it is not a test result. The prior real Podman adapter acceptance is recorded at `target/d20-d22-engine-acceptance-fixture/coordinator-podman-current.log` and does not verify restart reconciliation.

### Session: 2026-12-01 (Podman durable init paths)

- The Podman init witness now publishes the verified OCI digest and cleanup-path identities in one durable record before start. Legacy digest-only records remain readable, and the production callback obtains the snapshot from its pinned storage and path witness. Added focused journal roundtrip and legacy parsing coverage.
- Locked offline Linux ARM64 library and test targets passed check and strict Clippy; host library nextest passed 50 tests. Logs: `target/d22-durable-init-verification/`. Linux-only tests were cross-compiled, not executed. Reopened removal, native execution and real-engine qualification remain open.

### 2026-12-02 — P6C-11 disposition

Native lifecycle evidence is recorded under `target/d20-d22-engine-acceptance-fixture/`, `target/d22-orphan-stage-proof/`, and `target/IMPL-06/p6-closeout/P6C-09d/EVIDENCE-MANIFEST.md`. Linux parity passed under default umask 0002; individual criteria above retain their precise dispositions.
