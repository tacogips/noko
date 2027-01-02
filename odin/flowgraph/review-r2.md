# Production Review (Round 2): `odin/flowgraph` and `odin/cmd/noko`

**Verdict: CHANGES REQUESTED**

**Reviewer:** Gemini 4 Neon (independent Round 2 production review, Riela session `noko-flowgraph-session-18`)
**Scope reviewed:** Round 2 targeted corrections in `odin/flowgraph/` and unchanged `odin/cmd/noko/main.odin`, verified against `odin/flowgraph/review.md`, `odin/flowgraph/implementation-r2.md`, `odin/flowgraph/tests-r2.md`, approved `odin/flowgraph/design.md` (`78624655…`), `odin/flowgraph/design-review.md` (`APPROVED`), `odin/flowgraph/proofs/Flowgraph.lean` (`2d5d5585…`), legacy Rust excerpts under `.raven/reference/`, and coordinator evidence in `.raven/noko-flowgraph/{co-check-r2.log,gate-r2.log,co-proof.log,oracle.log,parser-oracle.log,edges.itf.json}`.
**Files written by this review:** `odin/flowgraph/review-r2.md` only (independent foreground probe logs and binaries kept under `.raven/noko-flowgraph/review-r2-probes/`).

---

## Executive Summary

The production implementation (`types.odin`, `analyzer.odin`, `scan.odin`, `project.odin`, `render.odin`, `run.odin`, `host_darwin.odin`), `odin/cmd/noko/main.odin`, Lean proofs, Quint model, ITF replay harness, and package encapsulation are all sound and verified:

- **P1 replay `edges` tamper gap is completely closed:** `odin/flowgraph/replay/main.odin` now retains accepted-load edges in `State` and compares `edges` order- and multiplicity-sensitively via `q.check_list`. Independently verified against `.raven/noko-flowgraph/edges.itf.json`, byte-identical `odin/flowgraph/tests/invalid/edges.itf.json`, `odin/flowgraph/tests/invalid/marker.itf.json`, `scripts/check-replay-mutation.py` (5/5 rejections), and 23 independent tamper/decode probes (including same-length/same-count reordered edges, multiplicity changes, refused-load steps, and pivot steps), plus 11 named traces (`leaks=0 bad_frees=0`) and 2,000-sample `quint run --invariant=safe`.
- **P1 `check.py` max-output (33,604-byte), `steps` 128/129, 128-chain, and `ai --help` isolation gaps are closed:** `odin/flowgraph/tests/check.py` passes 51/51 checks, and 89 independent focused CLI/parser/differential probes passed (including both implicit and explicit 33,604-byte max-output fixtures, the 3 real `.raven/reference/examples/*/workflow.json` files, and 50 randomized differential graphs).
- **P2 `project.odin` visibility and `flowgraph.qnt` comment are closed:** All 8 internal types/procedures in `project.odin` are now `@(private)` (0 public declarations; verified inaccessible from an external consumer package), and `flowgraph.qnt:175-178` accurately states the invariant scope.

However, **one P1 test-coverage defect from Round 1 remains open**:

- **P1 (Required): `test_escaped_keys` in `odin/flowgraph/flowgraph_test.odin:230-249` contains zero `\u` escape sequences** — every intended `\uXXXX` escape across all 11 test cases was silently decoded to plain ASCII when written to disk (repeating the exact failure mode flagged on lines 64–66 in Round 1, whose stale comment also remains). Meanwhile `odin/flowgraph/tests/check.py:150-155` covers actual `\u` escapes for Root, Node, Transition, and Target, **but omits the Step object level** (`steps`, Step `id`, Step `nodeId`, Step inline `transitions`), `entryStepId`, `condition`, and `label`, leaving the Step level with zero escaped-key coverage across the entire checked-in suite (`design.md:205`).
- **Important distinction:** Independent CLI probes confirmed the **production parser (`scan.odin` + `project.odin`) handles all 24 actual `\u`-escaped structural-key cases across all 5 levels without defect**. This finding is strictly a test-suite authoring defect; **no production code, proof, model, replay, or CLI dispatch changes are needed**.

---

## Disposition of Round 1 Findings

| R1 Finding | Severity | R2 Status | Independent Verification |
| --- | --- | --- | --- |
| Replay ignores `edges` state variable (`replay/main.odin`) | P1 (Blocking) | **RESOLVED** | `replay/main.odin:37-38,64-65,131,158,167-169,194-195` retains accepted-load edges and compares via `q.check_list("edges")`. `.raven/noko-flowgraph/edges.itf.json`, `tests/invalid/edges.itf.json`, same-length/same-count order swaps, multiplicity diffs, refused-load tamper, and pivot tamper all rejected (`rc=1`, `STATE_MISMATCH`, `field edges`, zero leaks). |
| Missing 33,604-byte max-output executable test (`tests/check.py`) | P1 (Required) | **RESOLVED** | `tests/check.py:126-134` asserts `len == 33604` and exact stdout match; independently verified on both implicit and explicit 128-step / 128-byte-ID / 1,024-self-loop fixtures (`batch4-cli-probes.log`). |
| Missing explicit `steps` 128/129 cap and 128-step chain tests (`flowgraph_test.odin`, `tests/check.py`) | P1 (Required) | **RESOLVED** | `flowgraph_test.odin:289-310` (`test_step_cap_and_chain`: 128/129 explicit steps, cap-before-type on 129th element, 128-chain, 128-ring) and `tests/check.py:136-148` (`chain-128`, `steps-128`, `steps-129`) all pass. |
| Missing `ai --help` isolation check (`tests/check.py`) | P1 (Required) | **RESOLVED** | `tests/check.py:221-224` verifies exit 0, empty stderr, no `workflow`, and preserved `DISCOVERY` suffix; independently verified alongside `--help`, `ai run --help`, `pdf --help`, and `--version`. |
| Missing actual `\u`-escaped structural keys at every level (`flowgraph_test.odin`, `tests/check.py`) | P1 (Required) | **PARTIALLY RESOLVED (OPEN)** | `tests/check.py:150-155,167` adds real `\u` escapes for Root, Node, Transition, and Target, but omits Step (`steps`, `id`, `nodeId`, `transitions`), `entryStepId`, `condition`, `label`. `flowgraph_test.odin:230-249` (`test_escaped_keys`) and lines 64–66 contain **zero** `\u` escape sequences on disk (see P1 defect below). |
| Public export of `project.odin` Phase 3/4 internals | P2 (Non-blocking) | **RESOLVED** | All 8 symbols (`Span`, `Step_Rec`, `Pair`, `Entry_Kind`, `Workspace`, `Projector`, `project_root`, `check_graph`) marked `@(private)`. External consumer compile probe confirms all 8 fail to compile from outside `flowgraph` (`batch2-build-test.log`). |
| `analyzer_report` caller-buffer precondition (`analyzer.odin:72-87`) | P2 (Non-blocking) | **ACCEPTED AS DOCUMENTED** | Documented at `analyzer.odin:72` and satisfied by all callers (`render.odin:115-116`, `replay/main.odin:185-186`). |
| Overstated refusal comment (`flowgraph.qnt:175-178`) | P2 (Non-blocking) | **RESOLVED** | Comment accurately describes single-state refusal clause and cites `Flowgraph.lean` + `refused_load_run`/`out_of_phase_run` for state preservation. |
| Coordinator wiring of `tests/invalid/{marker,edges}.itf.json` | P2 (Coord note) | **RESOLVED** | `tests/invalid/edges.itf.json` is byte-identical to `.raven/noko-flowgraph/edges.itf.json` (`d4046ccc…`); `scripts/check-replay-mutation.py` directly exercises both `marker.itf.json` and `edges.itf.json` plus `reordered-edges.itf.json` (`batch3-quint-replay.log`). |

---

## Prioritized Defects (Round 2)

### P1 (Required): `test_escaped_keys` in `odin/flowgraph/flowgraph_test.odin` contains zero `\u` escapes, and Step-level escaped keys have zero checked-in test coverage

- **Locations:** `odin/flowgraph/flowgraph_test.odin:64-66`, `230-249`; `odin/flowgraph/tests/check.py:150-155`.
- **Defect:**
  1. Scanning `odin/flowgraph/flowgraph_test.odin` for literal `\u` sequences (`batch1-hashes-deps.log`) returns only two lines in the entire 543-line file: line 81 (`"\ud800"`, an unpaired-surrogate `Invalid_Json` test) and line 233 (the comment `// Every recognized key at every level written with \u escapes...`). **Every single one of the 11 test cases in `test_escaped_keys` (lines 235–248) is plain unescaped ASCII** (e.g. `{"id":"w","nodes":[{"id":"a"},{"id":"b"}],"steps":[{"id":"a","nodeId":"a"},...],"transitions":[...]}`). Likewise, `test_shapes` (lines 64–66) retains its Round 1 comment claiming `escaped keys at every level` with zero `\u` escapes. The intended `\uXXXX` escapes were silently decoded to plain ASCII characters when serialized into Odin raw backtick strings.
  2. `odin/flowgraph/tests/check.py:150-155,167` does contain genuine Python `\\uXXXX` escapes covering Root (`\u0069d`, `\u006eodes`, `\u0074ransitions`, `\u0065xtends`), Node (`\u0069d`, duplicate `\u0069d`), Transition (`from\u0053tepId`, `t\u0061rget`), and Target (`k\u0069nd`, value `loc\u0061l`, `toSt\u0065pId`). However, it does **not** exercise the **Step** object level (`\u`-escaped Root `steps`, Step `id`, Step `nodeId`, Step inline `transitions`, or Step escaped duplicate keys), Root `entryStepId`, Target `condition`/`label`, or Transition/Target escaped duplicate keys.
  3. Consequently, across the entire checked-in test suite (`flowgraph_test.odin` + `tests/check.py`), **Step-level escaped keys and `entryStepId`/`condition`/`label` escaped keys have zero coverage**, and `test_escaped_keys` is a false-positive test that tests zero unicode escapes while claiming full coverage (`tests-r2.md:45` also missed this when reading the file).
- **Production impact:** None. Independent Batch 4 probes (`batch4-cli-probes.log`) verified 24 actual `\u`-escaped cases through the compiled `noko` binary across all 5 levels (Root, Node, Step, Transition, Target), including escaped `steps`, Step `id`/`nodeId`/`transitions`, `entryStepId`, `condition`/`label`, escaped duplicates at all 5 levels, escaped ID values, and 12-byte escaped lookalikes (`\u0065ntryStepId1`). Every probe passed with the exact expected output or error code.
- **Required fix (surgical, test-only):**
  - Restore actual literal `\uXXXX` sequences on disk in `odin/flowgraph/flowgraph_test.odin:230-249` (`test_escaped_keys`), covering Root (`id`, `nodes`, `steps`, `transitions`, `entryStepId`, `extends`), Node (`id`), Step (`id`, `nodeId`, `transitions`), Transition (`fromStepId`, `target`), Target (`kind`, value `local`, value `fanout`, `toStepId`, `condition`, `label`), escaped duplicates at all 5 levels, and escaped lookalikes (taking care to double-escape `\\u` when passing through JSON tool serialization, and verifying literal `\u` presence in the file).
  - Update the stale comment on `flowgraph_test.odin:64` so it accurately reflects what line 65 tests (reordered keys, ignored payload, and extras).
  - Add an explicit-steps + `entryStepId` escaped-key case (and escaped Step inline `transitions`) to `odin/flowgraph/tests/check.py` so the executable binary suite also exercises all 5 object levels directly.
  - **Do not touch** `design.md`, `design-review.md`, `proofs/Flowgraph.lean`, `flowgraph.qnt`, `replay/main.odin`, `tests/invalid/{edges,marker}.itf.json`, `odin/cmd/noko/main.odin`, or any production `.odin` file.

### P3 / Informational Notes (Non-blocking)

1. **Cosmetic indentation in `odin/flowgraph/replay/main.odin:169`:** `if s.accepted { s.edges, s.edge_count = edges, act.count }` has one extra leading tab (already noted in `tests-r2.md:55-56`). Zero semantic effect; leave alone or normalize only if `replay/main.odin` is ever touched for another reason.
2. **Stale assertion in `odin/flowgraph/tests-r2.md:45`:** Reports `test_escaped_keys` as covering escaped structural keys at each level without catching the missing `\u` escapes.
3. **Coordinator full gate status (`gate-r2.log`):** At review time `.raven/noko-flowgraph/gate-r2.log` was still progressing through `mise run test` (`verify:packages`, `test:design-gate`, `test:adapter-consumer`, `test:miko`, and `test:cliargs` had completed and passed; `test:adapter` finished its 77 native tests and `test:aicli` was running). Coordinator owns the final complete `mise run test` gate after the `flowgraph_test.odin` fix.

---

## Independent Verification Details

### 1. Approved Artifacts & File Integrity (`batch1-hashes-deps.log`)

- `odin/flowgraph/design.md`: `786246555393bdfe88c139b9702f0442f9a0a7a67a55e43e91494041a3c6c01f` (unchanged since approval).
- `odin/flowgraph/design-review.md`: `5512ed491111b73f8064de95fbb6644dc2944401810b6e460a6d7118cee8c66a` (`APPROVED`, unchanged).
- `odin/flowgraph/proofs/Flowgraph.lean`: `2d5d55854bd0ff92ddcf6caf786b1b45df364fee99ef4112499e5ae822b742ad` (unchanged; matches `.raven/noko-flowgraph/co-proof.log`: 410 declarations, 200 theorems, only `propext`/`Classical.choice`/`Quot.sound`, exit `0`).
- All 12 `.odin`/`.qnt`/`.py` source files match `.raven/noko-flowgraph/gate-r2.sha256` and `.raven/noko-flowgraph/co-check-r2.log` verbatim.
- `odin/flowgraph/tests/invalid/edges.itf.json` is byte-identical to `.raven/noko-flowgraph/edges.itf.json` (`d4046ccc459529821b3a71a0d361ac802e1e5367294e6d90f89f51cbacb2f7c6`).

### 2. Replay & Retained-Edge Tamper Checks (`batch3-quint-replay.log`)

- `replay/main.odin` applies decoded actions exclusively via production `analyzer_init`, `analyzer_load`, and `analyzer_pivot`, reads actual observables from `Analyzer` and `analyzer_report`, and copies action edges into `State.edges[:s.edge_count]` only when `analyzer_load` returns `true` (`apply_init` zeroes them; refused `load` and `pivot` leave them untouched). `Expected` never feeds any transition.
- Verified with fresh compiled `replay` binary:
  - `quint typecheck`, `quint test` (11/11 named `*_run` scenarios), and `quint run --invariant=safe` (2,000 samples × 12 steps, seed 42, 0 violations) all passed.
  - All 11 generated traces replayed cleanly: `Replayed 11 traces (flowgraph) leaks=0 bad_frees=0`.
  - `scripts/check-replay-mutation.py` rejected all 5 mutations (`mutated-k`, `mutated-cells`, `marker`, `edges`, `reordered-edges`).
  - Independent tamper battery (**23/23 passed**, zero leaks, zero marker leakage):
    - `.raven/noko-flowgraph/edges.itf.json` and `odin/flowgraph/tests/invalid/edges.itf.json`: `rc=1`, `STATE_MISMATCH`, `field edges: expected [] actual [Edge{from = 0, to = 0}]`.
    - `odin/flowgraph/tests/invalid/marker.itf.json`: `rc=1`, `DECODE`, no `SYNTHETIC-FLOWGRAPH-MARKER` in output.
    - Same length + same `edgeCount` + swapped edge order on `load` (step 1) and on `Done` (step 4): `rc=1`, `STATE_MISMATCH`, `field edges`.
    - Same length + same `edgeCount` + same unique edge set + different multiplicity: `rc=1`, `STATE_MISMATCH`, `field edges`.
    - Parallel-edge endpoint swap, refused-load tamper from `Empty` (step 1) and `Running` (step 3), and pivot-step drop (step 2): all `rc=1`, `STATE_MISMATCH`, `field edges`.
    - Out-of-range edge endpoint (`src=4`), 5-edge list (`> MAX_EDGES=4`), marker `op`, and load inputs on `init`/`pivot`: all `rc=1`, `DECODE` without marker leakage.
    - All other 9 observable fields (`accepted`, `phase`, `n`, `entry`, `edgeCount`, `k`, `cells`, `unreachable`, `cyclic`): all `rc=1`, `STATE_MISMATCH`.

### 3. Exact 33,604-Byte Output, Escaped-Key Parser Probes, Visibility & CLI Isolation (`batch2-build-test.log`, `batch4-cli-probes.log`)

- **33,604-byte max output:** Independently verified through the compiled `noko` binary on both an implicit-steps fixture (128 distinct 128-byte IDs, 1,024 self-loops) and an explicit-steps fixture (1 shared node, 128 distinct 128-byte step IDs, non-first entry `ids[127]`, 1,024 self-loops): both exit `0`, empty stderr, exact byte length `33,604`, exact JSON key order `["entry","steps","transitions","unreachable","cyclic"]`, 127 unreachable, 128 cyclic.
- **Parser `\u`-escaped keys & limits:** 24 actual `\u`-escaped probes across all 5 levels (Root, Node, Step, Transition, Target), 128-step explicit chain, mid-entry 128-chain, 128-ring, 128-step incoming/outgoing tail graph, `steps` 129 cap-before-schema, the 3 real `.raven/reference/examples/{linear,branch,convergence}/workflow.json` files, and 50 randomized differential graphs (seed `20261215`) all passed (**89/89 independent CLI probes**, plus **51/51 `tests/check.py`**).
- **Visibility & dependencies:** `deps.py` confirms `odin/flowgraph` has zero repository dependencies outside itself; `otool -L` confirms only macOS system libraries (`libobjc`, `CoreFoundation`, `CoreGraphics`, `Foundation`, `PDFKit`, `libSystem.B.dylib`); external-consumer compile checks confirmed all 8 `@(private)` symbols in `project.odin` are inaccessible outside `flowgraph`.
- **CLI isolation:** `noko --help`, `noko ai --help`, `noko ai run --help`, `noko pdf --help`, and `noko --version` exit `0` with empty stderr, unchanged `DISCOVERY` suffix on top-level/`ai`/`ai run` help, and zero mention of `workflow`.

---

## Independent Verification Evidence

All commands ran in the foreground with `MISE_JOBS=2 nice -n 10`, isolated temporary run directories from `python3 -B scripts/odin_paths.py` cleaned up on exit, and without invoking full `mise run test` (coordinator-owned).

| Check | Scope | Exit | Complete Log |
| --- | --- | --- | --- |
| Hashes, deps, exports & `\u` audit | Approved `design.md`/`design-review.md`/`Flowgraph.lean` digests, `shasum -c gate-r2.sha256`, `cmp edges.itf.json`, `deps.py`, public symbol scan (`project.odin: []`), literal `\u` scan (`flowgraph_test.odin`: 0 in `test_escaped_keys`; `check.py`: 5 lines) | `0` | `.raven/noko-flowgraph/review-r2-probes/batch1-hashes-deps.log` |
| Build, `-vet`, native tests & visibility | `odin check -vet`, `odin build noko/replay -vet`, `otool -L`, `odin test` (13/13 pass, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, seed `244284413897186`, 0 leaks), external-consumer compile rejection of all 8 `@(private)` `project.odin` symbols | `0` | `.raven/noko-flowgraph/review-r2-probes/batch2-build-test.log` |
| Quint model, simulation, replay & tamper battery | `quint typecheck`, `quint test` (11/11), `quint run --invariant=safe` (2,000 samples × 12 steps, seed 42), `replay` on 11 traces (`leaks=0 bad_frees=0`), `scripts/check-replay-mutation.py` (5/5), 23 independent tamper/decode probes incl. `.raven/noko-flowgraph/edges.itf.json` & `tests/invalid/{edges,marker}.itf.json` | `0` | `.raven/noko-flowgraph/review-r2-probes/batch3-quint-replay.log` |
| Executable suite & focused CLI/parser/oracle probes | `odin/flowgraph/tests/check.py` (51/51 pass) + 89 independent probes (33,604-byte implicit & explicit max output, 3 real `.raven/reference/examples/*/workflow.json`, 24 actual `\u`-escaped key/value/dup probes across all 5 levels, 128-chain/ring/tails, `steps` 129 limit-before-schema, CLI isolation, 50 differential graphs seed `20261215`) | `0` | `.raven/noko-flowgraph/review-r2-probes/batch4-cli-probes.log` |
| Coordinator evidence reviewed | `.raven/noko-flowgraph/co-check-r2.log` (13 native, 11 replay, 5 mutations, `RETAINED_EDGE_TAMPER_REJECTED`, 51 `check.py`), `co-proof.log` (410 decls / 200 theorems exit 0), `oracle.log` (146 graphs max 33,604 bytes seed 18651), `parser-oracle.log` (74 strict JSON cases 0 mismatches), `gate-r2.log` (in progress at review time; `verify:packages`, `test:design-gate`, `test:adapter-consumer`, `test:miko`, `test:cliargs` passed) | n/a | `.raven/noko-flowgraph/co-check-r2.log`, `.raven/noko-flowgraph/gate-r2.log` |

---

## Proof, Model, and Runtime Scope Limitations

1. **Lean proof scope (`odin/flowgraph/proofs/Flowgraph.lean`):** Proves the mathematical positive-length walk characterization of Warshall, in-place row-major sweep equivalence, cycle/tail/reachability predicates, 3-phase analyzer state machine invariants, CLI exit partition, ID JSON-safety, and the exact `<= 33,604 < 36,864` byte bound. Does **not** verify Odin compilation, memory safety, strict UTF-8/JSON parsing, Phase 3/4 projection, or POSIX syscalls.
2. **Quint model scope (`odin/flowgraph/flowgraph.qnt`):** Models 0–4 vertices (`n in 1..4` when live) and 0–3 random edges (up to 4 in `tails_run`), checking reachability independently via bounded walks. Does **not** model the 128-step / 1,024-transition caps, negative inputs, JSON parsing, rendering, or host I/O.
3. **Contractual and runtime boundaries of `noko workflow inspect`:**
   - Local topology only: does not validate executability, condition expression syntax, plugin catalogs, node configs, termination, or convergence.
   - Rejects `extends`, inline step `transitions`, and non-`local` transition target kinds (`crossWorkflow`, `dynamicWorkflow`, `fanout`) as `unsupported`.
   - Rejects explicit `null` on optional Target `condition` or `label` fields as `schema` (per `design.md`).
   - Follows symlinks to regular files while rejecting symlinks to FIFOs, directories, or devices via `fstat`.
   - macOS-only host layer (`#+build darwin`); non-Darwin targets are out of scope.
   - Shared `vendor/raven/quint-odin` `q.require_exact_fields` echoes unknown field names on schema-mismatched ITF trace rows (value decode faults in `replay/main.odin` use fixed strings and never echo trace text).
