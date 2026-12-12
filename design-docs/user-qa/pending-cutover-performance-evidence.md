# Cutover Performance Evidence (`perf_budgets`)

**Status**: Pending Decision

**Created**: 2026-12-11

**Category**: Verification

## Decision Needed

How should the failed `perf_budgets` gate be verified after the Noko 0.1.0 cutover repair, given that the run may not use `--release`?

## Background

- `performance_budgets` measures a release `noko` binary. Only a binary built from the repaired commit is valid evidence, so binaries built before the repair cannot be used.
- The repair run's scope forbids release builds. Without a decision, this one group E item stays open and unverified. The rest of the repair can proceed.
- The baseline failure (`target/CUTOVER-FIX/run1/perf.log`) was recorded at a host load average of about 125. The log does not name the failed budget.

## Alternatives

- **A (recommended)**: Authorize two release builds after the repair is committed, on a quiet host: `cargo build --release --locked --offline -p noko`, and the same with `-p noko-desktop` added. Copy each binary before building the next.
- **B**: The owner builds and supplies both binaries.
- **C**: Leave the gate unverified in this run, and rerun `mise run p10:perf` at release time.

## Impact

Group E acceptance in [design-verification-cutover.md](../specs/design-verification-cutover.md) §5.2.5 and §5.2.6. Budgets, benchmark and task do not change under any option.
