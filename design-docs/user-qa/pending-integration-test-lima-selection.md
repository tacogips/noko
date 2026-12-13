# Lima Privileged Selector After Root `noko` Test Consolidation

**Status**: Resolved (Option A Approved)

**Created**: 2026-12-13

**Resolved**: 2026-12-13 (Owner approved Option A: narrow `scripts/lima/linux-verify.sh:24` to exclude `test(/^cli_bundle_container_command::real_engine_runs_/)` and authorized `scripts/lima/linux-verify.sh` in `inttests-01-noko` `writePaths`.)

**Category**: Verification / Scope Amendment

## Decision Needed

Approve a narrow scope amendment to `scripts/lima/linux-verify.sh:24` so consolidating `tests/cli_bundle_container_command.rs` into `tests/integration/main.rs` preserves the existing Lima privileged test selection without breaking `privileged-user` / `privileged-root` runs.

## Background

- Before consolidation, the five `#[ignore = "needs a local container engine"]` tests in `tests/cli_bundle_container_command.rs:493-519` have binary name `cli_bundle_container_command` and test names `real_engine_runs_*`:
  - `real_engine_runs_a_bundle_directory`
  - `real_engine_runs_an_installed_package`
  - `real_engine_runs_a_relative_working_directory`
  - `real_engine_runs_a_caller_its_callee_and_a_rerun`
  - `real_engine_runs_a_claimed_task`
- None of those five names match `scripts/lima/linux-verify.sh:24`'s `filter` (`test(/ignored|bwrap|podman|container|.../) | binary(/mount_stage_native|d22_podman_authority/)`), so the current Lima privileged lane selects **0** of them.
- Moving `tests/cli_bundle_container_command.rs` into `tests/integration/main.rs` prefixes all five test names with `cli_bundle_container_command::`, which deterministically matches `test(/container/)` and increases privileged selection from **0** to **5**.
- `tests/bundle_command_support/mod.rs:71-77` (`Engine::real()`) panics immediately when either `NOKO_E2E_CONTAINER_RUNTIME` or `NOKO_E2E_CONTAINER_IMAGE` is unset. `scripts/lima/linux-verify.sh:27` forwards only `NOKO_D22_*` and `NOKO_TEST_OCI_STAGE_ROOT` (omitting both `NOKO_E2E_CONTAINER_*` variables), so a normal Lima privileged run will panic before any container test body executes even when Podman is available.

## Alternatives

- **Option A (Recommended)**: Authorize a narrow amendment to `scripts/lima/linux-verify.sh:24` appending `& not test(/^cli_bundle_container_command::real_engine_runs_/)` (or integrating `test(/^cli_bundle_container_command::real_engine_runs_/)` into the existing `& not (...)` clause). This preserves:
  - All five ignored tests and their `NOKO_E2E_CONTAINER_RUNTIME` / `NOKO_E2E_CONTAINER_IMAGE` contract unchanged.
  - Direct selection via `cargo nextest list -p noko --test integration --run-ignored only -E 'test(/^cli_bundle_container_command::real_engine_runs_/)'` (returns all 5 tests).
  - Exact pre-consolidation privileged selection (returns 0 from this group while preserving all adjacent privileged selections and skip/count checks).
- **Option B**: Extend `scripts/lima/linux-verify.sh` and the Lima guest fixture provisioning to configure and forward `NOKO_E2E_CONTAINER_RUNTIME` and `NOKO_E2E_CONTAINER_IMAGE` for both user and root lanes. (Broader infrastructure change beyond test binary consolidation.)
- **Option C**: Keep `tests/cli_bundle_container_command.rs` as a fifth standalone root test binary outside `tests/integration/main.rs`. (Conflicts with the Step 1 constraint keeping ONLY the four cutover gate binaries standalone at `./tests/`.)

## Required Post-Approval Verification

After the approved amendment is applied in the root `noko` consolidation plan:

```bash
bash -n scripts/lima/linux-verify.sh
mise exec -- cargo nextest list -p noko --test integration --run-ignored only -E 'test(/^cli_bundle_container_command::real_engine_runs_/)'
lima_filter=$(sed -n "s/^filter='\(.*\)'$/\1/p" scripts/lima/linux-verify.sh) && test -n "$lima_filter" && mise exec -- cargo nextest list -p noko --test integration --run-ignored only -E "($lima_filter) & test(/^cli_bundle_container_command::real_engine_runs_/)"
```

Expected outcomes (on Linux guest / matching target):
- `bash -n scripts/lima/linux-verify.sh` exits 0.
- Direct selection lists all 5 `cli_bundle_container_command::real_engine_runs_*` tests.
- Intersected Lima privileged filter lists 0 tests from this group while leaving adjacent privileged selections intact.

## Impact

Gates the root `noko` consolidation plan in [design-integration-test-consolidation.md](../specs/design-integration-test-consolidation.md). The other 7 crate consolidation plans (`noko-registry`, `noko-runner`, `noko-pkg`, `noko-ai-agents`, `noko-adapter`, `noko-server`, `noko-graphql`) and `noko-publicweb` are unaffected.
