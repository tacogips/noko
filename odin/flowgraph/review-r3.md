# Independent Review (Round 3): `odin/flowgraph` Test Repair

**Verdict: CHANGES REQUESTED**

**Reviewer:** Gemini 4 Neon (independent Round 3 review, Riela session `noko-flowgraph-session-19`)
**Scope reviewed:** Round 3 test-only edits (`odin/flowgraph/flowgraph_test.odin`, `odin/flowgraph/tests/check.py`) and reports (`odin/flowgraph/implementation-r3.md`, `odin/flowgraph/tests-r3.md`), checked against `odin/flowgraph/review-r2.md`, approved `odin/flowgraph/design.md` (`78624655…`), `odin/flowgraph/design-review.md` (`APPROVED`), `odin/flowgraph/proofs/Flowgraph.lean` (`2d5d5585…`), `.raven/noko-flowgraph/production-r2.sha256`, `.raven/noko-flowgraph/co-check-r3.log`, `.raven/noko-flowgraph/gate-r3.log`, and `.raven/noko-flowgraph/co-proof.log`.
**Files written by this review:** `odin/flowgraph/review-r3.md` only (independent foreground verification logs and binaries kept under `.raven/noko-flowgraph/review-r3-probes/`).

---

## Executive Summary

- **Production code, model, replay, and proofs are completely unchanged and verified:** All 10 files listed in `.raven/noko-flowgraph/production-r2.sha256` match byte-for-byte, as do `design.md`, `design-review.md`, `proofs/Flowgraph.lean`, `tests/invalid/edges.itf.json` (byte-identical to `.raven/noko-flowgraph/edges.itf.json`), and `tests/invalid/marker.itf.json`. `odin check -vet`, `odin build -vet` (`noko`, `replay`), `deps.py`, 14/14 native Odin tests (`0` leaks), 11/11 Quint tests, 11/11 ITF replays (`leaks=0 bad_frees=0`), 5/5 replay mutation checks, and all 3 retained invalid-trace tamper checks pass cleanly.
- **R2 P1 in `odin/flowgraph/flowgraph_test.odin` is RESOLVED:** `test_escaped_keys` now generates real `\uXXXX` bytes at runtime via `@` -> byte `92` (`real_escapes`), explicitly asserts byte `92` + byte `117` + 4 hex digits with no stray backslashes or surviving `@`, adds `test_escape_helper_produces_real_bytes`, updates the stale comment on line 64, and covers all 5 object levels (Root, Node, Step, Transition, Target), rejected keys/kinds, duplicates at every level, and lookalikes across 89 verified `@uXXXX` escape placeholders.
- **One new P1 test-expectation regression in `odin/flowgraph/tests/check.py:206` blocks approval:** `esc-dup-step-transitions` fails (`exit 1`, `1 of 76 flowgraph checks failed`, `E2E_FAILED` in both `.raven/noko-flowgraph/co-check-r3.log` and independent foreground execution). The test asserts `duplicate_key` on `steps: [{"id":"s1","nodeId":"a","transitions":[],"\u0074ransitions":[]}]`, whereas `design.md:50,78-80,93` and `design-review.md:107-108` explicitly mandate immediate `unsupported` upon encountering Step inline `transitions` (first violation in input order). Production `project.odin:250-251` is strictly faithful to `design.md`; only `tests/check.py:206` needs a 1-line fix.

---

## Disposition of Round 2 Findings & Round 3 Regression

| Item | Severity | R3 Status | Independent Verification |
| --- | --- | --- | --- |
| `flowgraph_test.odin`: `test_escaped_keys` had zero `\u` escapes + stale L64 comment | P1 (R2) | **RESOLVED** | Raw byte audit finds 89 `@uXXXX` placeholders across `test_escape_helper_produces_real_bytes` (L275–282) and 13 cases in `test_escaped_keys` (L285–306). `real_escapes` (L242–264) swaps byte `64` -> `92`, rejects any `\` not followed by byte `117` + 4 hex digits, and asserts `replaced > 0` and `found == replaced`. Comment at L64 updated accurately. All 14/14 native tests pass (`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`). |
| `tests/check.py`: missing Step-level, `entryStepId`, `condition`, `label` escaped-key coverage | P1 (R2) | **REGRESSED (1/76 FAILING)** | New `esc(tmpl)` helper (L160–171) swaps `@` -> `chr(92)` and verifies byte `92`, byte `117`, and 4 hex digits across 62 `@uXXXX` placeholders (plus 12 preserved `\\uXXXX` escapes in L151–155, 234) and 3 self-tests. 75/76 checks pass, including all new Step-level happy/error/duplicate cases, **but L206 `esc-dup-step-transitions` fails** due to a contract-contradicting expectation (`duplicate_key` vs required `unsupported`). |
| R2 production sources, model, replay, proof & design integrity | Required | **VERIFIED UNCHANGED** | `shasum -a 256 -c .raven/noko-flowgraph/production-r2.sha256` passes 10/10; `design.md`, `design-review.md`, `Flowgraph.lean`, `tests/invalid/{edges,marker}.itf.json` all unchanged. |

---

## Prioritized Findings (Round 3)

### P1 (Blocking): `esc-dup-step-transitions` in `odin/flowgraph/tests/check.py:206` fails because its expected code contradicts `design.md`

- **Location:** `odin/flowgraph/tests/check.py:206`
- **Observed failure (both coordinator `.raven/noko-flowgraph/co-check-r3.log:47-49` and independent run `batch4-cli-check.log`):**
  ```text
  esc-dup-step-transitions: expected (1, '', 'noko: workflow: duplicate_key\n'), got (1, '', 'noko: workflow: unsupported\n')
  1 of 76 flowgraph checks failed
  ```
- **Root cause:**
  - `odin/flowgraph/tests/check.py:206` submits:
    ```python
    esc_fail("esc-dup-step-transitions", '{"id":"w",' + N2 + ',"steps":[{"id":"s1","nodeId":"a","transitions":[],"@u0074ransitions":[]}]}', "duplicate_key")
    ```
  - Per approved `odin/flowgraph/design.md`:
    - Line 50: *"Within a scan take the first violation in input order."*
    - Lines 78–80: *"Reject presence of Root `extends` or Step inline `transitions` immediately upon encountering the key as `unsupported` (for any JSON value, including `null` or `[]`)."*
    - Line 93: *"Step | Required `id` and `nodeId`. Reject presence of inline `transitions` as `unsupported`."*
    - Confirmed by `odin/flowgraph/design-review.md:106-108`.
  - Production `odin/flowgraph/project.odin:250-251` implements this exact requirement (`case key_is(&k, "transitions"): return p, .Unsupported`). When scanning the Step object left-to-right, the first `"transitions"` key immediately returns `unsupported` before the second `"\u0074ransitions"` key is ever reached. Independent probes (`batch4-cli-check.log`) confirm reversing the order (`"\u0074ransitions"` before `"transitions"`) and repeating Root `extends` / `"\u0065xtends"` both return `unsupported` as specified.
  - As honestly noted in `odin/flowgraph/tests-r3.md:39-45`, the R3 test step could not run `check.py` directly and concluded before `co-check-r3.log` refreshed with the failure.
- **Required fix (surgical, `odin/flowgraph/tests/check.py` only):**
  - Do **not** modify `odin/flowgraph/project.odin`, `design.md`, or any other production/model/proof/replay file.
  - Fix `odin/flowgraph/tests/check.py:206` either by asserting `"unsupported"` on `esc-dup-step-transitions` (explicitly documenting immediate `unsupported`-on-first-encounter precedence per `design.md:50,78-80`) or replacing it with a valid recognized-key duplicate (for example Target `label` duplicate `"label":"x","@u006cabel":"y"` or Transition `target` duplicate; both verified to return `duplicate_key` in `batch4-cli-check.log`). Step-level recognized non-rejected duplicates are already covered by `esc-dup-step-id` (L204) and `esc-dup-step-nodeid` (L205), and escaped Step inline `transitions` -> `unsupported` is already covered by L190–193.
  - Re-verify `co-check-r3.log` shows `flowgraph executable checks passed: 76` (0 failures) and allow the coordinator to complete the full `mise run test` gate cleanly.

### P3 / Informational Notes (Non-blocking)

1. **`esc(tmpl)` assertion order in `odin/flowgraph/tests/check.py:168-169`:** `assert seq[1] == "u" and len(seq) == 6 ...` indexes `seq[1]` before checking `len(seq) == 6`, so a trailing `@` at end-of-string (`"x@"`) raises `IndexError` rather than `AssertionError` (confirmed in `batch4-cli-check.log`). Putting `len(seq) == 6` first (and indexing `raw = text.encode()` directly at byte offsets) is cleaner, though all current fixtures and self-tests are ASCII and unaffected.
2. **Coordinator full gate (`gate-r3.log`):** `.raven/noko-flowgraph/gate-r3.log` contains 29 lines (`verify:packages`, `test:adapter-consumer`, `builds:prepare`, and partial `test:design-gate` output) and did not produce a passing `test:flowgraph` gate because `tests/check.py` fails on `esc-dup-step-transitions`. Coordinator owns re-running `mise run test` after the 1-line fix in `tests/check.py`.

---

## Byte-Level Escape Coverage Audit

### 1. `odin/flowgraph/flowgraph_test.odin` (`c8cf61759f6511ce1c7beff9f760e8f0bd45465fbdfbd6e309132b8b53135c64`)

- **Mechanism (`lines 233-282`):** Raw backtick templates use `@` (byte `64`) in place of JSON `\`. `real_escapes` allocates a temporary byte slice, replaces every byte `64` with byte `92`, scans every byte `92` to enforce `buf[i+1] == 117` (`'u'`) and four ASCII hex digits (failing immediately on any stray backslash), and asserts `replaced > 0` and `found == replaced`. `test_escape_helper_produces_real_bytes` explicitly asserts `len(s) == 13`, `s[2] == 92`, `s[3] == 117`, `s[4:8] == "0069"`, and `!strings.contains_rune(s, '@')`.
- **Actual bytes on disk (`batch1-hashes-bytes.log`):** 89 `@uXXXX` sequences across L276 and L289–305 (plus 1 literal `\ud800` at L81 for unpaired-surrogate `Invalid_Json`). Every hex codepoint was checked against its intended ASCII byte (`0069='i'`, `006e='n'`, `0074='t'`, `0053='S'`, `0061='a'`, `0065='e'`, `0063='c'`, `006c='l'`, `0073='s'`, `006f='o'`).
- **Level & error coverage (`test_escaped_keys`, L285–306):**
  - Root: `id`, `nodes`, `steps`, `transitions`, `entryStepId` (key & value `@u0061`), `extends` (`Unsupported`), duplicates (`id` escaped/escaped & escaped/plain, `entryStepId` escaped/plain).
  - Node: `id`, duplicate (`id` escaped/plain).
  - Step: `id`, `nodeId`, inline `transitions` (`Unsupported`), duplicate (`nodeId` escaped/plain).
  - Transition: `fromStepId`, `target`, duplicate (`fromStepId` escaped/plain).
  - Target: `kind` key, value `local` (`loc@u0061l`), value `fanout` (`fan@u006fut` -> `Unsupported`), `toStepId`, `condition`, `label`, duplicate (`toStepId` escaped/plain).
  - Lookalikes: `idx`, `entryStepId1`, `toStepId2` (ignored extras).

### 2. `odin/flowgraph/tests/check.py` (`ef2b67f825a9ba13b75fe444fea5c37848e3b7c58b9b35c103d43f2ad12225c1`)

- **Mechanism (`lines 160-177, 216-222`):** `esc(tmpl)` replaces `@` with `chr(92)`, asserts `n > 0`, no `'@'` left, `text.count(chr(92)) == n`, six-char `\uXXXX` with hex digits, and `text.encode()[at] == 92` and `text.encode()[at+1] == 117`. Self-tests verify `"no at sign"`, `"x@y"`, and `"x@u12"` raise `AssertionError`.
- **Actual bytes on disk (`batch1-hashes-bytes.log`):** 62 `@uXXXX` placeholders across L179–213, plus 12 intact double-backslash `\\uXXXX` escapes in the original R2 checks (L151–155, L234).
- **Execution result (`batch4-cli-check.log`):** 75/76 checks pass; only L206 (`esc-dup-step-transitions`) fails as documented in P1 above.

---

## Independent Verification Evidence

All independent commands ran in the foreground with `MISE_JOBS=2 nice -n 10`, isolated private run directories resolved via `python3 -B scripts/odin_paths.py` before any `TMPDIR`/`TMP`/`TEMP` export and cleaned up on exit, without running full `mise run test` (coordinator-owned) or any Git commands.

| Check | Scope & Key Results | Exit | Complete Log |
| --- | --- | --- | --- |
| Integrity, byte audit & deps | `shasum -c production-r2.sha256` (10/10 OK), `design.md`/`design-review.md`/`Flowgraph.lean` digests unchanged, `tests/invalid/edges.itf.json` byte-identical to `.raven/noko-flowgraph/edges.itf.json`, `shasum -c gate-r3.sha256` (12/12 OK), raw byte scan (`flowgraph_test.odin`: 89 `@uXXXX`; `check.py`: 62 `@uXXXX` + 12 `\\uXXXX`), `deps.py odin/flowgraph` (`odin/flowgraph` only) | `0` | `.raven/noko-flowgraph/review-r3-probes/batch1-hashes-bytes.log` |
| Odin check, builds & native tests | `odin check -vet`, `odin build odin/cmd/noko -vet`, `odin build odin/flowgraph/replay -vet`, `odin test odin/flowgraph -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (14/14 passed in 4.24s, seed `245435404706103`, 0 leaks/bad frees) | `0` | `.raven/noko-flowgraph/review-r3-probes/batch2-build-test.log` |
| Quint model, replay & tamper checks | `quint test` (11/11 passing, seed `12345`), `replay` on 11 traces (`leaks=0 bad_frees=0`), `scripts/check-replay-mutation.py` (5/5 rejected: `mutated-k`, `mutated-cells`, `marker`, `edges`, `reordered-edges`), `.raven/noko-flowgraph/edges.itf.json` (`rc=1`, `STATE_MISMATCH`, `field edges`), `tests/invalid/edges.itf.json` (`rc=1`, `STATE_MISMATCH`, `field edges`), `tests/invalid/marker.itf.json` (`rc=1`, `DECODE`, no marker echo) | `0` | `.raven/noko-flowgraph/review-r3-probes/batch3-quint-replay.log` |
| Executable suite & regression probes | `python odin/flowgraph/tests/check.py <abs-noko>` reproduced `esc-dup-step-transitions` failure (`exit=1`, `1 of 76 flowgraph checks failed`); independent CLI probes confirmed `unsupported` for both plain-then-escaped and escaped-then-plain Step `transitions` and Root `extends`, `duplicate_key` for Step `id`/`nodeId`, Target `label`, and Transition `target`, and `IndexError` on `esc("x@")` | `0` (`check.py` inner `exit=1`) | `.raven/noko-flowgraph/review-r3-probes/batch4-cli-check.log` |
| Coordinator evidence reviewed | `.raven/noko-flowgraph/co-check-r3.log` (14/14 native, 11/11 Quint/replay `leaks=0 bad_frees=0`, 5/5 mutations, `RETAINED_EDGE_TAMPER_REJECTED`, `1 of 76 flowgraph checks failed` / `E2E_FAILED` on `esc-dup-step-transitions`); `co-proof.log` (410 decls, 200 theorems, exit `0`, unchanged `Flowgraph.lean`); `gate-r3.log` (29 lines, incomplete / no passing `test:flowgraph` gate) | n/a | `.raven/noko-flowgraph/co-check-r3.log`, `.raven/noko-flowgraph/co-proof.log`, `.raven/noko-flowgraph/gate-r3.log` |

---

## Proof, Model, and Runtime Scope Reminder

- **Lean proof (`odin/flowgraph/proofs/Flowgraph.lean`, unchanged `2d5d5585…`):** Covers the mathematical positive-length walk characterization of Warshall, in-place row-major sweep equivalence, report predicates/lengths, 3-phase analyzer state machine invariants, CLI exit partition, ID JSON-safety, and the exact `<= 33,604 < 36,864` byte bound. Does not verify Odin compilation, memory safety, strict UTF-8/JSON parsing, Phase 3/4 projection, or POSIX syscalls.
- **Quint model & ITF replay (`odin/flowgraph/flowgraph.qnt`, `replay/main.odin`, unchanged):** Covers 1–4 vertices and 0–4 edges against the production analyzer transitions, including order- and multiplicity-sensitive retained `edges` checking. Does not model the 128-step/1,024-edge caps, JSON parsing, rendering, or host I/O.
- **Native & executable tests (`flowgraph_test.odin`, `tests/check.py`):** Cover strict UTF-8/JSON scanning, `\u`-escaped structural keys across all 5 levels, Phase 3/4 precedence, caps, allocator/I/O/write failure cleanup, and CLI isolation. Once `tests/check.py:206` is fixed and passes both focused checks and the coordinator's full `mise run test` gate, all R1/R2/R3 requirements will be satisfied.
