# CUTOVER-10A: Store and Review-Stage JSON Stability

**Status**: Ready
**Plan ID**: IMPL-10A
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

A review stage row in `noko-store-sqlite` is the JSON text of a `StepExecution`
(`crates/core/noko-session/src/model.rs:StepExecution`). Its three embedded
values (`input_snapshot`, `accepted_output`, `metadata`) are written in insertion
order when `preserve_order` is on, but a reloaded session is canonical-sorted.
The text comparison then fails and the runner reports "review stage is not
publisher-owned" (`crates/core/noko-runner/src/runner/execution.rs:397`). This
also causes the runner test `rerun_review_findings` and probably the two
`cross_workflow::coverage` tests (checked by IMPL-10L).

**Non-goals**: no schema change, no migration, no rewrite of stored rows, no
change to receipts, ownership, transactions or `StepExecution` itself.

## Tasks

### TASK-1: One stage encoding and one comparison

Files: new `crates/core/noko-store-sqlite/src/session/review_stage.rs`;
`src/session.rs` (897 lines, so the logic goes in the new submodule; imitate how
`session.rs` declares `session/budget.rs`).

- `encode(stage: &StepExecution) -> Result<String, StoreError-style error already used in session.rs>`:
  typed field order, embedded three values sorted at every depth. Equals
  today's feature-off bytes. Do not `to_value` the struct.
- `matches(stored: &str, expected: &str) -> bool`: true when the texts are equal,
  or differ only in object-member order, at any depth, inside those three
  embedded values. Everything else is false, including unparsable text.
- Replace the `to_string` in `check_review_stage` (:402-418) and in the stage
  save and conflict path (:760-775) with `encode` plus `matches`.
- The conflict path's SQL uses `ON CONFLICT DO UPDATE ... WHERE
  execution_json=excluded.execution_json`, then reads back and compares. Keep
  the statement so a legacy row is not rewritten; only the read-back comparison
  changes.

Pitfalls:

- Do not decide by `StepExecution` or `Value` equality. Both drop duplicate
  keys; the former also drops extra fields and fills in omitted ones.
- Compare raw JSON structure (for example a `serde` visitor over an ordered
  member list, or `RawValue` if that feature is already enabled). Detect a
  duplicate key at any depth before building any map. Do not add a dependency or
  feature.
- Scalars compare by their raw spelling: `1.0` is not `1`, and an escaped
  character is not its literal form. Whitespace differences are a mismatch.
- Top-level member order must match exactly. The result must not depend on
  `preserve_order`.

### TASK-2: Definition-apply hashes

File: `crates/core/noko-store-sqlite/src/definition_apply/local.rs`.

At :109-110 and :115 hash the sorted payloads, using the file's existing
`sorted` / `commitment` helpers. **Cross-plan contract** with IMPL-10E
(`apply_dispatch.rs:value_hash`): the digest is SHA-256 over the compact JSON of
the fully key-sorted value.

### TASK-3: Remaining store candidates

Classify and fix per the JSON rule: `manager_control.rs:237`,
`local_fanout.rs:165,307,313,474`, `local_fanout_deps.rs:166`,
`local_fanout_admission.rs:112`, `definition_apply.rs:166,306`,
`definition_apply/local.rs:153`, `session.rs:691,778`, `session/admission.rs:17`,
`session/budget.rs:62`, `routine.rs:191,216,256,291`, `journal.rs:98,126,282`,
`git_lineage.rs:381`. A row compared with stored text or bytes is Integrity. Do
not apply the legacy tolerance of TASK-1 anywhere else.

## Test cases

In `crates/core/noko-store-sqlite/tests/session_claim.rs` (imitate the stage test
near :443) or as unit tests in `review_stage.rs`; every name contains
`review_stage`. The legacy row is literal text with unsorted embedded keys,
stored before the check; never generate it with `encode`.

| Situation | Expected |
|---|---|
| Legacy row, store reopened, `check_review_stage` | Owned; stored text unchanged |
| Legacy row, same stage saved again | No conflict; stored text unchanged |
| No row (check only) | Not owned |
| Malformed text; missing field; extra field | Not owned; conflict |
| Duplicate key at top level, and duplicate key nested in an embedded value | Not owned; conflict |
| Top-level fields reordered | Not owned; conflict |
| Embedded value changed; extra whitespace; `1.0` for `1`; a letter spelled as its JSON unicode escape (backslash, `u0061`) where the expected text has the literal `a` | Not owned; conflict |
| New stage whose embedded values were built in unsorted order | Stored text equals the literal feature-off bytes |
| Definition-apply payload with unsorted keys | Digest equals the literal feature-off digest |

In `crates/core/noko-runner/tests/rerun_review_findings.rs`, extend
`checked_publisher_receipt_survives_sqlite_reopen_and_replays`: before the reopen,
one interrupted review (near :331-345) gets a legacy stage row -> it resumes and
publishes with no new dispatch; the existing foreign-stage rejection still holds.

## Verification

Both lanes (see Shared Contract):

- `-p noko-store-sqlite`, `test(review_stage)` and the definition-apply test
- `-p noko-store-sqlite`, off lane only: whole crate once (core type touched)
- `-p noko-runner`, `binary(rerun_review_findings)`

Clippy: `noko-store-sqlite`, `noko-runner`.

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10A/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |

## Done criteria

- [ ] Both stage checks call the one `matches` helper; no other stage comparison remains
- [ ] Every row of the test table has a passing test in both lanes
- [ ] `session.rs` and all touched files are under 1,000 lines
- [ ] Every TASK-3 candidate has a classification row in the progress log
- [ ] Clippy clean
