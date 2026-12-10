# P11 IMPL11 Media Engine Admission

**Status**: In Progress
**Design Reference**: target/IMPL-07/evidence/P11-IMPL11-DESIGN/impl11-design.json, P11-IMPL11-MEDIAB
**Created**: 2026-12-04
**Last Updated**: 2026-12-04

## Scope and deliverables

Implement the registered cgroup manager profile, fail-closed rootless Docker detection and media admission, the Lima provisioner, and Darwin configuration parity. Linux parity is assigned to P11-E5-LINUX.

| Task | Deliverables | Status |
| --- | --- | --- |
| Profile | Sandbox registry, execution arguments, tests | In progress |
| Admission | Rootless Docker identity and live media probe | In progress |
| Evidence | Provisioner, Lima four-engine matrix, parity and checks | In progress |

## Completion criteria

- [ ] Profile parsing, engine validation, auto resolution and arguments tested.
- [ ] Rootless Docker is admitted only after stage and network probes pass.
- [ ] Four engine matrix and selected parity case pass with provenance.
- [ ] Required tests, lint, format and architecture checks pass.

## Progress log

### 2026-12-04

Provisioned a rootless Docker service in the isolated Lima guest; implementation and verification in progress.

### 2026-12-04 verification

The profile and composition changes compile; the focused sandbox tests, clippy, formatting, and architecture checks passed. The transferred Linux binary passed the rootful Podman, rootless Podman, and rootful Docker media suites. Rootless Docker identity was detected, but admission remains denied because the live network-isolation proof is not implemented; its matrix run failed. See `target/IMPL-07/evidence/P11-IMPL11-MEDIAB/` for command logs and statuses. Darwin parity is pending its release build.

Darwin parity returned a nominal pass, but fixture directory permissions prevent the case from reaching config validation. The finding is recorded in `target/IMPL-07/evidence/P11-IMPL11-MEDIAB/e5-mismatches.md`; this criterion remains incomplete.

### 2026-12-04 review repair

Docker tool execution now probes security options regardless of socket path and runs a live rootless isolation probe before admission. The Lima probe failed closed: the guest rejected the container's systemd cgroup operation with interactive authentication required. The scratch media image also lacks the shell used by the probe. The other three engine suites passed; rootless Docker admission remains unproven. Host tests cover cgroup arguments and detection, and Linux fake-engine rejection tests passed on Lima. Parity now deliberately reports a mismatch until the runner preserves private fixture directory modes and supports the diagnostic contract. Evidence is under `target/IMPL-07/evidence/P11-IMPL11-MEDIAB/`.
