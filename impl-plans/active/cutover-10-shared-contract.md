# CUTOVER-10: Shared Contract for Plans 10A to 10L

**Status**: Ready
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2
**Created**: 2026-12-11

Binding for every CUTOVER-10 plan. This is not a dispatchable plan; workers read
it and never edit it.

## JSON rule D-CUTOVER-JSON-ORDER

Canonical, digest and wire JSON bytes are identical with and without
`serde_json/preserve_order`, and equal to today's feature-off bytes. `gpui`
turns the feature on whenever `noko-desktop` is in the same cargo invocation.

- Fix idiom: call `serde_json::Value::sort_all_objects()` immediately before
  serializing. Imitate `crates/core/noko-pkg/src/installed_receipt.rs:canonical`
  or `crates/core/noko-session/src/local_fanout.rs:227`. No new dependency,
  crate, trait or feature. A small private helper per crate is allowed when
  three or more sites in that crate need it.
- A payload built through `json!`, `to_value` or a `Value`/`Map` gets a
  whole-value sort. A typed struct serialized directly keeps declaration order:
  sort only its embedded `Value`/`Map` fields, never `to_value` the struct.
- Classify each candidate at every depth. **Integrity** (hashed, signed,
  checksummed, or compared with stored bytes): fix. **Wire** (leaves the process:
  provider request, HTTP/ACP/mesh response, documented CLI JSON): fix.
  **Out** (fully typed; every object has at most one key; size checks and budget
  counters; diagnostics; only re-parsed by Noko and never compared): no edit.
  A `Value` of unknown shape counts as order-sensitive.
- The lists in the plans come from a source search and are not a proof of
  completeness. Also search your crates for wrapper emitters (response types,
  `.json(..)` helpers, `Display` of a `Value`, typed structs with embedded
  values) and classify what you find.
- Never edit goldens, fixtures or expected strings. Never loosen a digest,
  checksum or stored-byte comparison. Rows already written feature-on keep
  failing closed (only the review-stage contract of plan 10A differs).
- An Integrity site with no covering test gets one fixed-bytes or fixed-digest
  assertion, with the expected value taken from the feature-off lane. The input
  must insert keys in non-sorted order.

## Worker rules

- All plans of one wave run at once in this one directory and branch. Edit only
  the plan's `writePaths`: the files named in its Tasks and Test cases, plus the
  plan file itself (progress log only). The dispatch entry holds the exact list.
- Read each file immediately before editing it. Record its hash before and after,
  plus a one-line intent, in the progress log. If a file changed unexpectedly,
  stop editing it and log the drift.
- If a needed edit is outside `writePaths`, do not make it. Log it under
  "Amendment requests" with file, symbol and reason; serial reconciliation
  assigns it.
- Another plan may leave a crate briefly uncompilable. On a compile error in a
  file you do not own, wait and rerun; never repair it yourself.
- No worktrees, commits, pushes or other git writes. Do not edit
  `impl-plans/README.md`, `Cargo.lock`, any `Cargo.toml`, `.cargo/audit.toml`,
  `deny.toml`, `crates/desktop`, `bins/noko-app`, `crates/tooling/noko-audit`,
  `crates/tooling/noko-parity`, or anything in the vemna tree.
- Do not run `cargo fmt`, or `rustfmt` with a file argument: both also rewrite
  child modules that other plans own. Check formatting through stdin
  (`mise exec -- rustfmt --edition <crate edition> < <file>`) and edit by hand.
  Serial reconciliation runs the broad format.
- Every `.rs` file stays under 1,000 lines. Library code does not read
  `std::env`. English only, no emojis, no email addresses, no secrets.
- Foreground commands only (no `&`, `nohup`, `setsid`). Keep the exit status and
  a complete log under `target/CUTOVER-FIX/impl/<planId>/` (git-ignored).
- No `--workspace` tests, no `--release`. Do not set `CARGO_HOME`,
  `CARGO_TARGET_DIR` or `CARGO_BUILD_BUILD_DIR`. A fix round reruns only the
  tests that failed.

## Verification lanes

Run each test in both lanes. Feature-off success alone is not evidence.

```
off: CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --profile low-mem --locked --offline -p <crate> -E 'test(<name>)'
on:  the same, with -p noko-desktop added and -E 'package(<crate>) & test(<name>)'
```

Expected: exit 0 and at least one test run. Lint per touched crate:
`CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true mise exec -- cargo clippy --locked --offline -p <crate> --all-targets -- -D warnings`, exit 0.

## Invariants

Goldens and fixtures byte-identical; schemas, receipts, transactions, ownership
and public APIs unchanged; no test, timeout or budget weakened.

## Execution order

- Wave 1, all at once: 10A, 10B, 10C, 10D, 10E, 10F, 10G, 10H, 10I, 10J, 10K.
- Wave 2, after 10A to 10K: 10L.
- Serial reconciliation: amendment requests, broad format, `impl-plans/README.md`,
  the cutover gates of design section 5.2.6, plan archiving, the Git Email Privacy
  Gate, one local commit. No push.
