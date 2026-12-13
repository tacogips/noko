# Design Notes

This document contains research findings, investigations, and miscellaneous design notes.

## Overview

Notable items that do not fit into architecture or client categories.

---

## Sections

### Noko 1.0 (macOS arm64) Final Review and Repair

See [design-final-review-1-0.md](design-final-review-1-0.md) for the independent final review of baseline `8630375` (`local:noko-1.0-final-review@8630375`), disposition of all 9 carried residual items (`CR-01`..`CR-09`), 23 confirmed findings (`FR-01`..`FR-23`), repair boundaries, and verification evidence requirements.

### Integration Test Binary Consolidation (`0.1.0`)

See [design-integration-test-consolidation.md](design-integration-test-consolidation.md) for the consolidation of 351 of 355 standalone integration test files (`tests/*.rs`) across the 8 heaviest workspace crates into per-crate `tests/integration/main.rs` binaries (retaining the 4 standalone root cutover gates and 4 pre-existing multi-file binaries), the `noko-publicweb` debug-mode deadline relaxation, and final-wave `testdata/audit/traceability/*.toml` synchronization.

---
