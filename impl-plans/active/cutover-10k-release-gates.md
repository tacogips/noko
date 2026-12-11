# CUTOVER-10K: Release Catalog, Supply Chain and Decision Record

**Status**: Ready
**Plan ID**: IMPL-10K
**Design Reference**: design-docs/specs/design-verification-cutover.md, sections 5.2.1 to 5.2.3; design-docs/specs/dependencies.md, section 3.2
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

Group B: `noko-app` is exempt from the release catalog's source-count check even
though `bins/noko-app` now exists, so `live_catalog_has_expected_counts` fails.
Group C: the supply-chain gate fails because two owner-approved advisories have no
triage rows, and rows alone would fail because `.cargo/audit.toml` hides the same
advisories from the gate's scan. This plan also records D-CUTOVER-JSON-ORDER.

**Non-goals**: do not edit `.cargo/audit.toml`, `deny.toml`, `bins/noko-app` or
`packaging/homebrew/units.toml`. `mise run audit` is unchanged.

## Tasks

### TASK-1: Catalog exemption

`crates/tooling/noko-release-units/src/bijection.rs:15,111-117`: the `noko-app`
exemption applies only while `bins/noko-app` is absent (that is, not in
`bins_dirs`). When the directory exists the normal rules apply: exactly one
source, owned by exactly one unit. Keep the constant and its shape.

`crates/tooling/noko-release-units/tests/cutover_bijection.rs:57`: the expected
tuple becomes `(25, 61, 60, 1, 60, 21)`. Add one fixture test, imitating the
file's existing fixture helper. Design section 5.1 already states these counts.

### TASK-2: Unsuppressed triage scan

`mise-tasks/p10/supply-chain` (embedded Python, :37):

- Resolve the repository `Cargo.lock` to an absolute path first. Run
  `cargo audit --json --no-fetch --file <that path>` with `cwd` set to a fresh
  empty temporary directory that is removed afterwards, so `.cargo/audit.toml` is
  not found.
- After parsing, fail if the report's `settings.ignore` is non-empty, or if
  `settings` is missing.
- Keep every existing check and the preceding `mise run audit`.

Pitfall: `cargo` itself must still resolve from the temporary directory (mise
tool activation is directory-based). Verify; if it does not, resolve the `cargo`
executable path before changing `cwd`.

### TASK-3: Triage rows

`design-docs/specs/dependencies.md` section 3.3: replace the placeholder row with
two six-column rows, values as specified in section 3.2:

- `chrono 0.4.45`, `RUSTSEC-2026-0543`, `yes`, `accept`, "unmaintained notice with
  no upgrade; `jiff` migration in 1.1", `2027-03-07`
- `chrono-tz 0.10.4`, `RUSTSEC-2026-0555`, the same remaining columns

A cell must not contain a `|`. Edit nothing else in that file.

If the scan reports any other **vulnerability** (for example RUSTSEC-2023-0071,
which `.cargo/audit.toml` ignores), stop and report it for the owner. Do not add a
row for it and do not restore suppression.

### TASK-4: Decision record

Append one entry to `impl-plans/records/p7-decisions.md`, titled
`D-CUTOVER-JSON-ORDER (2026-12-11, owner)`. State the rule from the shared
contract file: bytes identical with and without `preserve_order`; fix encoders
by explicit sorting; never remove or exclude the GPUI prototype crates; the
review-stage legacy tolerance is the only exception. Cite design section 5.2.1.
This plan is the file's only owner. Edit nothing else in it.

## Test cases

| Situation | Expected |
|---|---|
| Live tree (`bins/noko-app` present) | `live_catalog_has_expected_counts` -> `(25, 61, 60, 1, 60, 21)` |
| Isolated fixture with `bins/noko-app` removed | Reconciles, 59 bin directories |
| `bins/noko-app` present but owned by no unit, if a fixture can express it simply | Fails |
| Triage scan with a non-empty `settings.ignore` | Gate fails |
| Triage scan on the current lockfile | "triage evaluated: 2 accepted advisory exceptions" |

## Verification

- `-p noko-release-units --test cutover_bijection` (off lane is enough: no JSON
  order involved)
- `mise run p10:supply-chain` exits 0. Section 3.3 must be complete first. If the
  sandbox refuses `cargo audit` or its advisory database is unavailable, do not
  work around it: record the refusal and leave the item unverified.
- Clippy: `noko-release-units`

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: edit only this plan's
`writePaths`, no git writes, no `cargo fmt`, evidence under
`target/CUTOVER-FIX/impl/IMPL-10K/`.

## Progress Log

The worker appends file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |

## Done criteria

- [x] `cutover_bijection` passes, including the new fixture test
- [x] `mise run p10:supply-chain` exits 0, or its refusal is recorded as unverified
- [x] `.cargo/audit.toml` and `deny.toml` byte-identical to HEAD
- [x] Section 3.3 has exactly two advisory rows
- [x] The D-CUTOVER-JSON-ORDER entry is in `p7-decisions.md`
- [x] Clippy clean

### Session: 2026-12-12 — IMPL-10K implementation

Changed file hashes (SHA-256, before → after):
- `crates/tooling/noko-release-units/src/bijection.rs`: `6ef79bde08fc5a6c4496a980bcb28aefd707728e882f872bc04ac12c03311918` → `67aff7baaf384ad6c8680db5c1d68408dc70890c43e98322947cb88174252d7e`; Only exempt missing noko-app directory.
- `crates/tooling/noko-release-units/tests/cutover_bijection.rs`: `5905189587fce8b4b24a52031e1775e19d4c5259758d10035824b69661dbb606` → `a63c829424ffaf7fedbe4c29ac07e2836a967a8e218a5ac6040882ae94958964`; Update live count and test missing exempt directory.
- `mise-tasks/p10/supply-chain`: `9490e04be3bea811a8f4eb4fb0e350582e92a68ff05792b2a3a38db23556067b` → `5dfc03eb0667565aa80172ddc401e014f420325a58517513f777ce6c3066e840`; Run unsuppressed audit from empty temporary directory and fail closed on ignores.
- `design-docs/specs/dependencies.md`: `f04caec4b4915531fa15a93c139df43247e71cb9b3625ecf501cf21e30564b6b` → `d861b166d59d7f1e97c60104fc81716a072a8b30371edd215dc002b4dc31ad41`; Replace triage placeholder with the two owner-approved entries.
- `impl-plans/records/p7-decisions.md`: `9c2a5e7d50ac6b72346bb02a50075f39f66e0047c0c495b5659b0b81b435b5cb` → `cddb5684adc0746ded513bee9389637356a07945d25cd9d37acb2782ebb506f4`; Record accepted JSON ordering decision.

Verification on the shared moving tree (complete logs under `tmp/cutover-10-p10-repair/IMPL-10K/`):
- `nextest.log`: cutover_bijection 9 passed, exit 0.
- `supply-chain.log`: two accepted advisory exceptions, exit 0.
- `ignore-negative.log`: injected non-empty ignore rejected, expected exit 1.
- `clippy.log`: release-units clippy exit 0.
- `suppressions.log`: suppression files match HEAD, exit 0.

No amendment requests. Formal review, serial reconciliation and local commit remain downstream.
