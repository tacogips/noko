# P11 IMPL11 Media Engine Admission

**Status**: Completed
Deferred to 1.1: rootless Docker live stage/network-probe admission proof and the four-engine Lima matrix (D-OWNER-LINUX-DEFER; Linux-only code stays fail-closed).
**Design Reference**: target/IMPL-07/evidence/P11-IMPL11-DESIGN/impl11-design.json, P11-IMPL11-MEDIAB
**Created**: 2026-12-04
**Last Updated**: 2026-12-11

## Scope and deliverables

Implement the registered cgroup manager profile, fail-closed rootless Docker detection and media admission, the Lima provisioner, and Darwin configuration parity. Linux parity is assigned to P11-E5-LINUX.

| Task | Deliverables | Status |
| --- | --- | --- |
| Profile | Sandbox registry, execution arguments, tests | Completed |
| Admission | Rootless Docker identity and live media probe | Implemented, Linux verification deferred to 1.1 |
| Evidence | Provisioner, Lima four-engine matrix, parity and checks | Darwin parity done; Lima matrix deferred to 1.1 |

## Completion criteria

- [x] Profile parsing, engine validation, auto resolution and arguments tested. (evidence: crates/services/noko-sandbox/tests/container_engine_profile.rs `engine_profile_cgroup_validation`, `engine_profile_docker_rejects_cgroup_override`; crates/services/noko-sandbox/src/container_run/tool_tests.rs:122 `tool_profile_cgroup_args_and_automatic_session_resolution`; `add_cgroup_manager` tool.rs:55)
- [ ] Rootless Docker is admitted only after stage and network probes pass. (deferred to 1.1: D-OWNER-LINUX-DEFER -- probe and fail-closed admission exist in crates/services/noko-sandbox/src/container_run/linux.rs and rootless_detection.rs with Linux-only tests `fake_engine_accepts_verified_rootless_probe` / `fake_engine_rejects_invalid_rootless_contexts_and_matches_exact_security_name` (tool_tests.rs, cfg(target_os = "linux")); the live Lima rootless proof failed closed and is not re-run for 1.0)
- [ ] Four engine matrix and selected parity case pass with provenance. (deferred to 1.1: D-OWNER-LINUX-DEFER for the Lima four-engine matrix; the Darwin parity case feat-impl11-mediab-engine-profile-invalid is Pass in parity run 1796899154136421000-47328 (target/IMPL-07/evidence/P11-E6-SIGNOFF/parity-run-macos-3.log))
- [x] Required tests, lint, format and architecture checks pass. (evidence: D-FINAL-HEAD-NEXTEST 8827/8827 (target/IMPL-07/evidence/FINAL-HEAD/nextest-workspace.log, EXIT_STATUS=0) plus the final fmt/clippy/archtest/lake gates)

## Progress log

### 2026-12-04

Provisioned a rootless Docker service in the isolated Lima guest; implementation and verification in progress.

### 2026-12-04 verification

The profile and composition changes compile; the focused sandbox tests, clippy, formatting, and architecture checks passed. The transferred Linux binary passed the rootful Podman, rootless Podman, and rootful Docker media suites. Rootless Docker identity was detected, but admission remains denied because the live network-isolation proof is not implemented; its matrix run failed. See `target/IMPL-07/evidence/P11-IMPL11-MEDIAB/` for command logs and statuses. Darwin parity is pending its release build.

Darwin parity returned a nominal pass, but fixture directory permissions prevent the case from reaching config validation. The finding is recorded in `target/IMPL-07/evidence/P11-IMPL11-MEDIAB/e5-mismatches.md`; this criterion remains incomplete.

### 2026-12-04 review repair

Docker tool execution now probes security options regardless of socket path and runs a live rootless isolation probe before admission. The Lima probe failed closed: the guest rejected the container's systemd cgroup operation with interactive authentication required. The scratch media image also lacks the shell used by the probe. The other three engine suites passed; rootless Docker admission remains unproven. Host tests cover cgroup arguments and detection, and Linux fake-engine rejection tests passed on Lima. Parity now deliberately reports a mismatch until the runner preserves private fixture directory modes and supports the diagnostic contract. Evidence is under `target/IMPL-07/evidence/P11-IMPL11-MEDIAB/`.

### Session: 2026-12-11 (bookkeeping reconciliation)

Reconciled against code, tests and decision records. DONE 2, SUPERSEDED 0, DEFERRED-1.1 2 (Linux rootless Docker proof and Lima matrix, D-OWNER-LINUX-DEFER), OPEN 0. The fixture permission defect that blocked the Darwin case is fixed (crates/tooling/noko-parity/src/fixture.rs preserves modes; case now Pass). Status set to Completed.
