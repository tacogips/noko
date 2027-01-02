# Production Review: `odin/flowgraph` and `odin/cmd/noko`

**Verdict: CHANGES REQUESTED**

**Reviewer:** Gemini 4 Neon (independent production review, Riela session `noko-flowgraph-session-17`)
**Scope reviewed:** `odin/flowgraph/` and the `workflow` dispatch in `odin/cmd/noko/main.odin` against approved `odin/flowgraph/design.md` (`78624655…`), `odin/flowgraph/design-review.md` (`APPROVED`), `odin/flowgraph/proofs/Flowgraph.lean` (`2d5d5585…`), legacy Rust excerpts under `.raven/reference/`, and coordinator evidence in `.raven/noko-flowgraph/{co-check.log,gate.log,co-proof.log,oracle.log}`.
**Files written by this review:** `odin/flowgraph/review.md` only (probe logs and binaries kept under `.raven/noko-flowgraph/review-probes/`).

---

## Executive Summary

The production implementation of `noko workflow inspect FILE` (`types.odin`, `analyzer.odin`, `scan.odin`, `project.odin`, `render.odin`, `run.odin`, `host_darwin.odin`) and the thin 3-line `workflow` dispatch in `odin/cmd/noko/main.odin` are clean, bounded, memory-safe, and faithful to the approved contract and Lean proofs. Across 273 independent offline CLI/parser/UTF-8/topology/host/isolation probes, 11 native Odin tests with memory tracking, 43 `check.py` binary checks, Darwin libc ABI header verification, `deps.py` package isolation, and 2,000-sample Quint invariant simulation (`quint run --invariant=safe`), **no defect was found in the production parser, graph analyzer, renderer, macOS host layer, or CLI routing**.

However, **two P1 defects** block unconditional sign-off:

1. **Replay tamper gap on `edges` (`odin/flowgraph/replay/main.odin`):** `edges` is an observed Quint state variable in `flowgraph.qnt`, but `replay/main.odin` discards `expected.edges` after shape-checking and never compares it against the edges accepted by `load`. Mutating `edges` in `success_run.itf.json` (clearing to `[]`, reversing order, or substituting different valid endpoints) is silently accepted with exit `0`.
2. **Required test coverage gaps against `design.md` ("Evidence required after review"):**
   - `odin/flowgraph/tests/check.py` lacks the executable 33,604-byte max-output case (128 distinct 128-byte IDs, implicit steps, 1,024 self-loop transitions) and an `ai --help` isolation check.
   - `odin/flowgraph/flowgraph_test.odin:64-66` claims "escaped keys at every level" in its comment but contains zero `\u` escapes; `flowgraph_test.odin` also omits the `steps` array cap (128/129) and the 128-step maximal chain test.

All requested fixes are confined to `odin/flowgraph/replay/main.odin`, `odin/flowgraph/flowgraph_test.odin`, and `odin/flowgraph/tests/check.py` (with optional `@(private)` cleanup in `project.odin`). **No changes are needed to `design.md`, `design-review.md`, `proofs/Flowgraph.lean`, `flowgraph.qnt` transitions, the production algorithm, or `odin/cmd/noko/main.odin`.**

---

## Prioritized Defects

### P1 (Blocking): ITF replay ignores the `edges` state variable, allowing silent trace tampering

- **Location:** `odin/flowgraph/replay/main.odin:32-35`, `53-63`, `124-126`, `149-167`, `169-191`.
- **Defect:** `flowgraph.qnt` defines `var edges: List[Edge]` as part of the model state (set on accepted `load`, preserved on `pivot` and refused operations). In `replay/main.odin`, `decode_expected` validates the shape of `row.edges` into a local stack array `retained` and immediately discards it (lines 125–126); `State` does not retain accepted-load edges; and `compare` never compares `edges`.
- **Independent reproduction (`.raven/noko-flowgraph/review-probes/batch3-quint-replay.log`; also noted in `.raven/noko-flowgraph/co-check.log:38`):**
  - `edges-empty` (final state `edges` replaced with `[]`): `rc=0` (`Replayed 1 traces (flowgraph) leaks=0 bad_frees=0`)
  - `edges-reordered` (final state `edges` reversed): `rc=0`
  - `edges-swapped-endpoints` (final state `edges` replaced with `[{"src":0,"dst":0}]`): `rc=0`
  - All other 9 observable fields (`accepted`, `phase`, `n`, `entry`, `edgeCount`, `k`, `cells`, `unreachable`, `cyclic`) fail cleanly with `rc=1` (`STATE_MISMATCH`).
- **Required fix (no production `Analyzer` changes):**
  - Store `edges: [MAX_EDGES]flowgraph.Edge` and `edge_count: int` in replay `State` (zeroed in `apply_init`; copied from `act.edges[:act.count]` in `apply_step` only when `flowgraph.analyzer_load` returns `true`).
  - Store decoded `edges: [MAX_EDGES]flowgraph.Edge` and `edge_count: int` in `Expected`.
  - In `compare`, check exact equality (order and multiplicity) between retained `s.edges[:s.edge_count]` and `expected.edges[:expected.edge_count]` via `q.check_field(diffs, "edges", true, edges_equal)` (avoiding reflection of raw trace payloads).

### P1 (Required): Checked-in test gaps against `design.md` evidence requirements

- **Locations:** `odin/flowgraph/tests/check.py` and `odin/flowgraph/flowgraph_test.odin`.
- **Defects:**
  1. **Missing executable max-output (33,604-byte) test in `tests/check.py`:** Required by `design.md:203-204` and flagged in `.raven/noko-flowgraph/co-check.log:38`. Currently exercised only in native `flowgraph_test.odin:195-228` (and coordinator's external `oracle.py`), not through the real binary in `tests/check.py`.
  2. **Escaped-key coverage gap in `flowgraph_test.odin:64-66`:** The comment states `// Reordered keys, escaped keys at every level, ignored payload and extras.`, yet line 65 contains no `\uXXXX` escapes at all. Across the checked-in suite, only one root-level `"\u0069d"` duplicate key is tested (`tests/check.py:136`). `design.md:205` requires "escaped keys at each level".
  3. **Missing `steps` cap (128/129) and maximal 128-step chain tests:** `flowgraph_test.odin:158-184` checks `nodes` (128/129) and `transitions` (1024/1025), but does not check explicit `steps` (128/129) or a 128-step chain (`design.md:203,209`).
  4. **Missing `ai --help` isolation check in `tests/check.py:181-193`:** `tests/check.py` checks `--help`, `pdf --help`, and `--version`, but omits `ai --help` (`design.md:212`).
- **Required fix:**
  - Add the 128-step, 128-byte-ID, 1,024-self-loop executable test (asserting exit `0`, empty stderr, `len(stdout) == 33604`) and an `ai --help` check to `odin/flowgraph/tests/check.py`.
  - Add `\u`-escaped key tests across Root, Node, Step, Transition, and Target (including escaped `"loc\u0061l"`, `"\u0065xtends"`, Step `"\u0074ransitions"`, and escaped duplicates), `steps` 128/129 cap tests, and a 128-step chain test to `odin/flowgraph/flowgraph_test.odin`.

### P2 (Non-blocking): Package encapsulation and minor hygiene

1. **Public export of Phase 3/4 internals (`odin/flowgraph/project.odin:12-49,119,369`, `scan.odin:156`):**
   `Span`, `Step_Rec`, `Pair`, `Entry_Kind`, `Workspace`, `Projector`, `project_root`, and `check_graph` are exported publicly without `@(private)`, even though no external consumer imports them. Because `project_root` relies on `scan_json` having already validated the snapshot, calling `project_root` directly on unvalidated or empty bytes panics on unchecked `d[p]` indexing. Marking `project.odin`'s representation types and procedures `@(private)` (leaving `inspect_bytes`, `execute`, `process_main`, `route`, `valid_id`, `Analyzer` + `analyzer_*`, `Code`, and caps public) tightens the package boundary per `odin-package-design`.
2. **`analyzer_report` caller-buffer precondition (`odin/flowgraph/analyzer.odin:74-87`):**
   `analyzer_report` writes into caller-provided `unreachable` and `cyclic` slices assuming `len >= a.n` (documented on line 72 and satisfied by both `render.odin` and `replay/main.odin`, which pass `[MAX_STEPS]int`). Acceptable as documented; external callers must honor the precondition.
3. **Slightly overstated comment in `odin/flowgraph/flowgraph.qnt:175-176`:**
   `// A refused operation never changes the analyzer.` precedes `accepted or (op == "load") or (op == "pivot")`. As a single-state invariant it only checks that refused operations are `load`/`pivot`; state preservation on refusal is instead proved in `Flowgraph.lean` (`analyzerLoad_reject_preserves_state`, `analyzerPivot_reject_preserves_state`) and exercised in `refused_load_run` and `out_of_phase_run`.
4. **Coordinator note — `tests/invalid/marker.itf.json` wiring:**
   `odin/flowgraph/tests/invalid/marker.itf.json` is valid and rejected cleanly by `replay` with `DECODE` and no marker leakage (verified in `batch3-quint-replay.log`), whereas `scripts/check-replay-mutation.py` (coordinator-owned) synthesizes `invalid-phase.itf.json` instead of invoking `tests/invalid/marker.itf.json` directly.

---

## Detailed Review by Area

### 1. Approved Design & Lean Proofs vs Actual Code

- **Snapshot integrity:** `design.md` (`78624655…`), `design-review.md` (`APPROVED`), and `proofs/Flowgraph.lean` (`2d5d5585…`) are unchanged since approval (`co-proof.log`: 410 declarations, 200 theorems, only `propext`/`Classical.choice`/`Quot.sound`, exit `0`). All 12 source files match `.raven/noko-flowgraph/gate.sha256`.
- **Analyzer correspondence (`odin/flowgraph/analyzer.odin` vs `Flowgraph.lean`):**
  - `analyzer_init`, `analyzer_load`, `analyzer_pivot`, and `analyzer_report` match `analyzerInit`, `analyzerLoad`, `analyzerPivot`, and `analyzerReport` branch for branch.
  - Guards in `analyzer_load` validate `phase == .Empty`, `1 <= n <= 128`, `0 <= entry < n`, `len(edges) <= 1024`, and all `0 <= e.from, e.to < n` before mutating state; refusal leaves `a^` untouched.
  - Matrix seeding never seeds identity (`a.r[i][i]` is only set if an authored self-loop exists).
  - Row-major in-place Warshall sweep (`i in 0..<a.n`, `j in 0..<a.n`) matches `sweepMatrix` in `Flowgraph.lean`, which proves `sweepMatrix_eq_warshallStep` and `warshallInPlace_eq_warshall`.
  - `analyzer_report` returns `0, 0` when `phase != .Done`, and ascending index lists when `phase == .Done`. Incoming tails, outgoing tails, and bridge vertices between cycles (having both in-edges and out-edges but no return walk) are never marked cyclic; disconnected cycles are reported in both `unreachable` and `cyclic`.
- **CLI exit table & ID safety (`types.odin` vs `Flowgraph.lean`):**
  - Exactly 16 failure codes (`None` -> 0, `Usage` -> 2, all 15 other codes -> 1).
  - `valid_id` matches `Flowgraph.validId` (`1..=128` bytes, ASCII alnum start, `[A-Za-z0-9._-]` body, no `..`), guaranteeing JSON-safe raw quoted emission.
  - `MAX_OUTPUT_BYTES :: 36864` exceeds the proven worst-case line length (`33,604` bytes). Fixed framing string lengths in `render_line` sum to `66` bytes, matching `FIXED_JSON_BYTES :: 66` in `Flowgraph.lean`.

### 2. Parser, Projection, Schema, and Graph Edge Cases

- **Phase 2 (`scan.odin`):** Strict two-pass separation completes before Phase 3 begins, using a fixed 64-entry stack and zero heap allocation. Verified against RFC 8259 & RFC 3629: rejects empty input, UTF-8 BOM, comments, trailing/leading commas, extra trailing tokens, non-ASCII whitespace, raw `0x00`–`0x1F` bytes in strings, overlong UTF-8 (`C0`/`C1`, `E0 80..9F`, `F0 80..8F`), UTF-8 surrogates (`ED A0..BF`), code points `> U+10FFFF` (`F4 90+`, `F5+`), truncated UTF-8, invalid escapes, lone/reversed UTF-16 surrogates, invalid JSON numbers (`+1`, `-01`, `.5`, `1.`, `1e`, `1e+`, `NaN`), and depth 65 (including `{}` at depth 65). Accepts valid numbers with huge exponents without numeric conversion, valid surrogate pairs (`\uD800\uDC00`..`\uDBFF\uDFFF`), and `\u0000` inside ignored payloads.
- **Phase 3 (`project.odin`):** Recognizes keys after unescaping into an 11-byte stack scratch (`transitions` and `entryStepId` are the longest at 11 bytes). Rejects duplicate recognized keys per object via bitmasks (`duplicate_key`). Immediately rejects Root `extends` and Step inline `transitions` for any JSON value including `null`/`[]` (`unsupported`). Checks array caps (`128`/`128`/`1024`) before element type (`limit` before `schema`). Enforces Target close order: missing `kind` (`schema`) -> `kind != "local"` (`unsupported`) -> missing `toStepId` (`schema`). Captures non-string `entryStepId` (including `null`) as `.Bad_Type` so Phase 4 reports `invalid_entry` after earlier Phase 4 checks. Ignores node payloads and extra fields without retaining any payload tree.
- **Phase 4 (`project.odin`):** Synthesizes steps from nodes only when `steps` is absent (`steps: []` and `steps: null` fail with `schema`). Checks IDs in exact contract order (`workflow`, `nodes`, `steps`, `nodeId`, transition `fromStepId`/`toStepId`), then `duplicate_node`, `duplicate_step`, `missing_node`, per-transition `missing_source`/`missing_target` in declaration order, and finally `entryStepId` against materialized `steps` (respecting separate node/step namespaces and case sensitivity).

### 3. Ownership, Allocators, and macOS Host Layer

- **Ownership (`render.odin`, `run.odin`, `host_darwin.odin`):**
  - `inspect_bytes` makes four checked allocations (`Workspace`, `arena` of `len(data)`, `MAX_OUTPUT_BYTES` output buffer, `Analyzer`), frees `Workspace`/`arena`/`Analyzer` via `defer` on every return, explicitly frees `buf` on every error path, and transfers ownership of `buf` to the caller on `.None`.
  - `host_snapshot` allocates `MAX_INPUT_BYTES + 1` (1,048,577 bytes) regardless of `st_size`, closes `fd` exactly once via `defer c_close(fd)`, frees `buf` on read error or overflow (`> 1 MiB`), and returns `backing = buf` released once via `defer release_snapshot(snap, a)` in `execute`.
  - Native test suite passes with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` across all 4 injected allocation failure points (`0..3`) and error paths (zero leaks, zero bad frees).
- **macOS ABI (`host_darwin.odin`):** All 15 libc constants and struct layouts (`O_RDONLY`, `O_NONBLOCK`, `O_NOCTTY`, `O_CLOEXEC`, `S_IFMT`, `S_IFREG`, `EINTR`, `EAGAIN`, `SIGPIPE`, `SIG_IGN`, `POLLOUT`, `sizeof(stat)=144`, `offsetof(st_mode)=4`, `sizeof(sigaction)=16`, `sizeof(pollfd)=8`) were independently compiled against macOS system headers and match verbatim.
- **Safety:** `SIGPIPE` is ignored in `process_main`; `host_write` loops over short writes, retries `EINTR`, and polls `POLLOUT` on `EAGAIN`; stdout write failure on either `--help` or `inspect` attempts `noko: workflow: write_failed\n` once on stderr and exits `1`. FIFOs, symlinks to FIFOs, directories, `/dev/null`, `/dev/zero`, broken symlinks, unreadable files, and paths `> 4096` bytes all fail closed with `io` without hanging or echoing paths. Sentinel secrets in payloads, invalid IDs, environment variables, and failing argv never appear on stdout or stderr.

### 4. CLI Isolation, Dependencies, and Replay

- **CLI isolation (`odin/cmd/noko/main.odin`):** Matches `len(args) >= 2 && args[1] == "workflow"` before `pdf` and `aicli`. `DISCOVERY`, `--help`, `pdf --help`, `ai --help`, and `--version` are unchanged and never mention `workflow`.
- **Package boundary:** `deps.py` confirms `odin/flowgraph` has zero repository dependencies outside itself. `otool -L` on the linked `noko` binary shows only macOS system frameworks (from `pdfcli`) and `libSystem.B.dylib` — no SQLite, network/HTTP/TLS, or third-party dependencies.
- **Quint & replay (`flowgraph.qnt`, `replay/main.odin`):**
  - Replay calls production `analyzer_init`, `analyzer_load`, `analyzer_pivot`, and `analyzer_report` with decoded inputs only (no second solver).
  - `quint typecheck`, all 11 named `*_run` tests, and `quint run --invariant=safe` (2,000 samples x 12 steps, seed 42) passed; reachability of `Done` was confirmed (`--invariant='phase != "Done"'`, seed 7) and the witnessed random trace replayed cleanly (`leaks=0 bad_frees=0`).
  - `tests/invalid/marker.itf.json` rejected with `DECODE` (exit `1`) with no marker echo.
  - **Defect:** `edges` is not retained/compared in `replay/main.odin` (P1 above).

---

## Independent Verification Evidence

All commands were executed in the foreground with `MISE_JOBS=2 nice -n 10`, isolated run directories from `python3 -B scripts/odin_paths.py`, and without running full `mise run test` (coordinator-owned).

| Check | Command / Scope | Exit | Complete Log |
| --- | --- | --- | --- |
| Hash & package deps | `shasum -a256` design/proofs + `gate.sha256` + `deps.py odin/flowgraph --forbid ...` (reports only `odin/flowgraph`) | `0` | `.raven/noko-flowgraph/review-probes/batch1-deps.log` |
| macOS ABI, build & native tests | C header ABI check + `odin check -vet` + `odin build noko/replay -vet` + `otool -L` + `odin test` (11/11 pass, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, seed `243389120128104`) | `0` | `.raven/noko-flowgraph/review-probes/batch2-build-test.log` |
| Quint model, simulation & replay tamper probes | `quint typecheck`, `quint test` (11/11), `quint run --invariant=safe` (2,000 samples x 12 steps, seed 42, 0 violations), replay of 12 traces (`leaks=0 bad_frees=0`), `tests/invalid/marker.itf.json` (`DECODE`, exit 1, no leak), 19 tamper/decode probes (confirmed `edges-*` tamper gap `rc=0`; all other 9 fields `STATE_MISMATCH`) | `0` | `.raven/noko-flowgraph/review-probes/batch3-quint-replay.log` |
| Executable & independent CLI/edge-case probes | `odin/flowgraph/tests/check.py` (43/43 pass) + 273 independent probes (3 real `.raven/reference/examples/*/workflow.json`, bridge-between-cycles, figure-8, 128-chain, 128-cycle, 33,604-byte max output, 50 randomized differential graphs, UTF-8/surrogate/number/depth/escaped-key/cap/precedence/host/secret/isolation cases; 0 failures) | `0` | `.raven/noko-flowgraph/review-probes/batch4-cli-probes.log` |
| Quint `Done`-reachability & witness replay | `quint run --invariant='phase != "Done"'` (seed 7, witness found exit 1) + `replay sim-done.itf.json` (`leaks=0 bad_frees=0`) | `0` | `.raven/noko-flowgraph/review-probes/batch5-sim-done.log` |
| Coordinator logs reviewed | `.raven/noko-flowgraph/{co-check.log,gate.log,co-proof.log,oracle.log}` (`co-proof.log`: 410 decls / 200 theorems exit 0; `oracle.log`: 146 graphs max 33,604 bytes seed 18651; `gate.log`: design-gate/packages/adapter/miko) | n/a | `.raven/noko-flowgraph/co-check.log`, `.raven/noko-flowgraph/gate.log` |

---

## Proof, Model, and Runtime Scope Limitations

1. **Lean proof scope (`odin/flowgraph/proofs/Flowgraph.lean`):** Proves the mathematical positive-length walk characterization of Warshall, in-place row-major sweep equivalence, cycle/tail/reachability predicates, 3-phase analyzer state machine invariants, CLI exit partition, ID JSON-safety, and the exact `<= 33,604 < 36,864` byte bound. Does **not** verify Odin compilation, memory safety, strict UTF-8/JSON parsing, Phase 3/4 projection, or POSIX syscalls.
2. **Quint model scope (`odin/flowgraph/flowgraph.qnt`):** Models 0–4 vertices (`n in 1..4` when live) and 0–3 random edges (up to 4 in `tails_run`), checking reachability independently via bounded walks. Does **not** model the 128-step / 1,024-transition caps, negative inputs, JSON parsing, rendering, or host I/O.
3. **Contractual / semantic limitations of `noko workflow inspect`:**
   - Local topology only: does not validate executability, condition expression syntax, plugin catalogs, node configs, termination, or convergence.
   - Rejects `extends`, inline step `transitions`, and non-`local` transition target kinds (`crossWorkflow`, `dynamicWorkflow`, `fanout`) as `unsupported`.
   - Rejects explicit `null` on optional Target `condition` or `label` fields as `schema` (authored JSON omits absent fields; `serde_json`-serialized Rust `TransitionTarget` values containing `"condition": null` will fail with `schema` as specified in `design.md`).
   - Follows symlinks to regular files (by design: `O_NOFOLLOW` is omitted, while `fstat` still rejects symlinks targeting FIFOs, directories, or devices).
   - Fixed macOS-only host layer (`#+build darwin`); non-Darwin targets are out of scope.
   - Replay `q.require_exact_fields` in shared `vendor/raven/quint-odin` echoes unknown field names on schema-mismatched trace rows (shared harness behavior; enum/integer value decode faults in `replay/main.odin` do not echo trace text).
