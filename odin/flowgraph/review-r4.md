# Independent Review (Round 4): `odin/flowgraph` Single Fixture Expectation Fix

**Verdict: APPROVED**

**Reviewer:** Gemini 4 Neon (independent Round 4 review, Riela session `noko-flowgraph-session-20`)
**Scope reviewed:** Round 4 single test-fixture expectation edit (`odin/flowgraph/tests/check.py:206-207`) and R4 reports (`odin/flowgraph/implementation-r4.md`, `odin/flowgraph/tests-r4.md`), verified against approved `odin/flowgraph/design.md` (`78624655…`), `odin/flowgraph/design-review.md` (`APPROVED`), `odin/flowgraph/proofs/Flowgraph.lean` (`2d5d5585…`), `odin/flowgraph/review-r3.md`, `.raven/noko-flowgraph/production-r2.sha256`, `.raven/noko-flowgraph/gate-r4.sha256`, `.raven/noko-flowgraph/co-check-r4.log`, `.raven/noko-flowgraph/co-proof.log`, and `.raven/noko-flowgraph/check-loop-r4.log`.
**Files written by this review:** `odin/flowgraph/review-r4.md` only (independent foreground verification logs and focused binary kept under `.raven/noko-flowgraph/review-r4-probes/`).

---

## Executive Summary

- **R3 blocking finding (P1) is cleanly RESOLVED:** `odin/flowgraph/tests/check.py:206-207` updates `esc-dup-step-transitions` to expect `"unsupported"` (with an accurate inline comment on line 206) instead of `"duplicate_key"`. This matches the approved contract in `odin/flowgraph/design.md:50,78-80,93`, `odin/flowgraph/design-review.md:106-108`, and production `odin/flowgraph/project.odin:250-251`: within a scan, the first violation in input order wins, and encountering Step inline `transitions` immediately returns `unsupported`, so a subsequent duplicate `\u0074ransitions` key is never reached.
- **Zero unintended changes anywhere (cryptographically verified):**
  - All 10 files in `.raven/noko-flowgraph/production-r2.sha256` match byte-for-byte (`10/10 OK`).
  - All 12 files in `.raven/noko-flowgraph/gate-r4.sha256` match (`12/12 OK`), including `odin/flowgraph/flowgraph_test.odin` (`c8cf6175…`, unchanged from R3).
  - Approved `design.md` (`78624655…`), `design-review.md` (`5512ed49…`), `proofs/Flowgraph.lean` (`2d5d5585…`), `tests/invalid/edges.itf.json` (byte-identical to `.raven/noko-flowgraph/edges.itf.json`), and `tests/invalid/marker.itf.json` are all unchanged.
  - Reversing only the 2-line hunk at `odin/flowgraph/tests/check.py:206-207` in memory reproduces the exact R3 SHA-256 (`ef2b67f825a9ba13b75fe444fea5c37848e3b7c58b9b35c103d43f2ad12225c1`), proving no other byte, case, or expectation in `tests/check.py` was altered.
- **All 76 executable checks and 10 focused independent probes pass:** Both `.raven/noko-flowgraph/co-check-r4.log` and independent foreground execution against a freshly built `noko` binary report `flowgraph executable checks passed: 76` (`exit 0`). All 62 `@uXXXX` runtime-escaped templates and 12 `\\uXXXX` escapes remain intact, and 10/10 focused CLI probes confirm real raw `\uXXXX` byte generation, first-violation precedence, and unchanged duplicate-key / happy-path behavior.
- **No remaining blocking defects:** No additional release-blocking fixture defects were named in `review-r3.md` or found in R4. The coordinator retains ownership of completing the full `mise run test` suite (`.raven/noko-flowgraph/gate-r4.log` was actively progressing at 84 lines during inspection).

---

## Disposition of Round 3 Findings

| Item | Severity | R4 Status | Verification |
| --- | --- | --- | --- |
| `tests/check.py:206`: `esc-dup-step-transitions` expected `duplicate_key` instead of `unsupported` | P1 (Blocking) | **RESOLVED** | Updated at `tests/check.py:206-207` to assert `"unsupported"` with precedence comment. Cryptographic diff proof confirms this is the sole change from R3 (`ef2b67f8…` -> `88e42c2a…`). Both `co-check-r4.log` and independent execution pass `76/76` checks (`exit 0`). |
| `tests/check.py:168`: `esc()` checks `seq[1]` before `len(seq) == 6` | P3 (Non-blocking) | **DEFERRED (Acceptable)** | Intentionally untouched under R4 no-scope-expansion rule; all 62 `@uXXXX` fixtures and 3 self-tests pass without issue. |
| Earlier production, model, replay, proof, design, and native test integrity | Required | **VERIFIED UNCHANGED** | `production-r2.sha256` (`10/10 OK`), `gate-r4.sha256` (`12/12 OK`), `design-flowgraph-noko-flowgraph-session-20.sha256` (`3/3 OK`), `flowgraph_test.odin` (`c8cf6175…`), `tests/invalid/{edges,marker}.itf.json` all unchanged. |

---

## Detailed Assessment of the R4 Change

### Exact Diff (`odin/flowgraph/tests/check.py:206-207`)

- **R3 (`ef2b67f825a9ba13b75fe444fea5c37848e3b7c58b9b35c103d43f2ad12225c1`):**
  ```python
      esc_fail("esc-dup-step-transitions", '{"id":"w",' + N2 + ',"steps":[{"id":"s1","nodeId":"a","transitions":[],"@u0074ransitions":[]}]}', "duplicate_key")
  ```
- **R4 (`88e42c2a1d5bc47a8eb92807fc31d96f49982835493729d0f1cca49c5d0072fc`):**
  ```python
      # Error precedence: the first inline Step transitions is already unsupported, so the duplicate is never seen.
      esc_fail("esc-dup-step-transitions", '{"id":"w",' + N2 + ',"steps":[{"id":"s1","nodeId":"a","transitions":[],"@u0074ransitions":[]}]}', "unsupported")
  ```

### Contract Alignment & Coverage Check

1. **Precedence alignment:** `odin/flowgraph/design.md:50` (*"Within a scan take the first violation in input order."*), `design.md:78-80` (*"Reject presence of Root `extends` or Step inline `transitions` immediately upon encountering the key as `unsupported` (for any JSON value, including `null` or `[]`)."*), `design.md:93`, and `design-review.md:106-108` leave `"unsupported"` as the sole contract-compliant result. Production `odin/flowgraph/project.odin:250-251` implements this immediately in `project_step`.
2. **Real runtime escape integrity:** Raw byte inspection of `odin/flowgraph/tests/check.py` (16,828 bytes, 303 lines) confirms all 62 `@uXXXX` placeholders (covering 12 unique ASCII hex escapes: `2`, `S`, `a`, `c`, `e`, `i`, `l`, `n`, `o`, `s`, `t`, `z`) and all 12 `\\uXXXX` escapes are preserved verbatim, and `esc()` continues to verify `chr(92)` + `'u'` + 4 hex digits and raw byte offsets `92`/`117` at runtime.
3. **No coverage loss:** All 76 executable checks remain in place. Step-level `duplicate_key` on valid recognized keys remains covered by `esc-dup-step-id` (L204) and `esc-dup-step-nodeid` (L205); escaped Step inline `transitions` -> `unsupported` remains covered by `esc-step-inline-transitions` (L190-191) and `esc-step-inline-transitions-live` (L192-193); and `esc-dup-step-transitions` (L207) now explicitly pins the first-violation precedence invariant.
4. **R4 test report note (`odin/flowgraph/tests-r4.md`):** Accurately disclosed static-only verification due to command approval constraints and deferred execution verification to `co-check-r4.log`, which is now independently corroborated by our foreground probe run below.

---

## Independent Verification Evidence

All independent commands ran in the foreground with `MISE_JOBS=2 nice -n 10`, isolated private run directories resolved via `python3 -B scripts/odin_paths.py` before exporting `TMPDIR`/`TMP`/`TEMP` and removed on exit, with generated binary and logs confined to `.raven/noko-flowgraph/review-r4-probes/`. No full `mise run test` suite, network, provider, delegation, or Git command was executed.

| Check | Scope & Key Results | Exit | Complete Log |
| --- | --- | --- | --- |
| Integrity & byte audit (`probe1`) | `shasum -a 256 -c .raven/noko-flowgraph/production-r2.sha256` (`10/10 OK`); `shasum -a 256 -c .raven/noko-flowgraph/gate-r4.sha256` (`12/12 OK`); `.raven/design-flowgraph-noko-flowgraph-session-20.sha256` (`3/3 OK`); `design.md` (`78624655…`), `design-review.md` (`5512ed49…`), `proofs/Flowgraph.lean` (`2d5d5585…`), `flowgraph_test.odin` (`c8cf6175…`), `tests/invalid/edges.itf.json` (`d4046ccc…`, `IDENTICAL` to `.raven/noko-flowgraph/edges.itf.json`), `tests/invalid/marker.itf.json` (`fff19a23…`); raw byte audit of `tests/check.py` (`16,828` bytes, `303` lines, `62` `@uXXXX` + `12` `\\uXXXX`). | `0` | `.raven/noko-flowgraph/review-r4-probes/probe1-integrity-bytes.log` |
| Exact diff proof, focused build, `check.py` & CLI probes (`probe2`) | Cryptographic SHA-256 reconstruction proved only L206 comment + L207 `duplicate_key` -> `unsupported` changed (`ef2b67f8…` -> `88e42c2a…`); `odin build odin/cmd/noko -vet -vet-packages:main,flowgraph` (`exit 0`); `python3 -B odin/flowgraph/tests/check.py` (`flowgraph executable checks passed: 76`, `exit 0`); `10/10` focused standalone probes passed (plain-first, escaped-first, both-escaped, and `null` Step `transitions` -> `unsupported`; Step `id`/`nodeId` escaped duplicates -> `duplicate_key`; Root `extends` plain-first/escaped-first -> `unsupported`; `esc-steps-nonfirst-entry` & `esc-lookalikes` -> exit `0` with exact JSON stdout, all asserting raw `b'\\u'` bytes on disk). | `0` | `.raven/noko-flowgraph/review-r4-probes/probe2-focused-cli.log` |
| Coordinator R4 evidence inspected | `.raven/noko-flowgraph/co-check-r4.log` (`14/14` native Odin tests passing in 3.73s, seed `245668640359633`, `0` leaks; `11/11` Quint tests passing; `11/11` ITF replays `leaks=0 bad_frees=0`; `5/5` replay mutation rejections; `RETAINED_EDGE_TAMPER_REJECTED`; `flowgraph executable checks passed: 76`); `.raven/noko-flowgraph/check-loop-r4.log` (design snapshot `3/3 OK`, `production-r2.sha256` `10/10 OK`); `.raven/noko-flowgraph/co-proof.log` (`410` declarations, `200` theorems, `exit 0`, unchanged `Flowgraph.lean`); `.raven/noko-flowgraph/gate-r4.log` (84 lines, coordinator-owned full `mise run test` in progress). | n/a | `.raven/noko-flowgraph/co-check-r4.log`, `.raven/noko-flowgraph/check-loop-r4.log`, `.raven/noko-flowgraph/co-proof.log`, `.raven/noko-flowgraph/gate-r4.log` |

---

## Proof, Model, and Runtime Scope Separation

- **Lean proof (`odin/flowgraph/proofs/Flowgraph.lean`, unchanged `2d5d5585…`):** Verifies the mathematical positive-length walk characterization of Warshall, in-place row-major sweep equivalence, report predicates/ordering/bounds, 3-phase analyzer state machine invariants, CLI route/exit partition, ID JSON-safety, and the `<= 33,604 < 36,864` rendered-line byte bound (`410` declarations, `200` theorems, standard axioms only). Does not cover Odin compilation, memory safety, strict UTF-8/JSON parsing, Phase 3/4 projection, or POSIX syscalls.
- **Quint model & typed ITF replay (`odin/flowgraph/flowgraph.qnt`, `replay/main.odin`, unchanged):** Verifies the production analyzer transitions across 1–4 vertices and 0–4 edges, including order- and multiplicity-sensitive retained `edges` checks (`11/11` traces, `leaks=0 bad_frees=0`, `5/5` mutation rejections, retained edge-tamper rejection). Does not model the 128-step/1,024-edge caps, JSON scanning/projection, rendering, or host I/O.
- **Native & offline executable tests (`flowgraph_test.odin` unchanged, `tests/check.py` R4):** Cover strict UTF-8/JSON scanning, runtime-generated `\uXXXX`-escaped structural keys across all 5 object levels, Phase 2/3/4 error precedence (including immediate `unsupported` on Step inline `transitions`), caps, allocator/I/O/write-failure cleanup, and CLI isolation (`14/14` native tests and `76/76` executable checks passing). Full repository gate completion remains coordinator-owned via `mise run test`.
