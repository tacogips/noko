# flowgraph test record, round 2

Sonnet 5.5, step `test`. Scope: `odin/flowgraph` only. `design.md`,
`design-review.md`, proofs, `review.md`, `tests.md`, `implementation*.md` are
untouched. No production file changed in this step; no contract change needed.

## What I ran

**Nothing.** Every shell command I tried was held for approval, including the
plain `shasum` and `python3 -B scripts/odin_paths.py` (needed to make the
private run directory). I did not work around it. I could not build, test or
replay anything myself, and I could not recompute the file hashes. Everything
under "Evidence" is the coordinator's log, not my own pass/fail result.

## Evidence (`.raven/noko-flowgraph/co-check-r2.log`, log clock 04:31:15)

- Native `odin test`, memory tracking on: 13 tests, all successful, no leak
  report. (An earlier log had `test_step_cap_and_chain` failing, Limit vs
  Schema. The test was wrong, not the code, and was fixed before this log.)
- Quint model: 11 `*_run` traces pass. `Replayed 11 traces (flowgraph) leaks=0
  bad_frees=0`.
- Replay mutation checks rejected `mutated-k`, `mutated-cells`, `marker`,
  `edges` and `reordered-edges`.
- `edges.itf.json`: `STATE_MISMATCH`, `field edges: expected [] actual
  [Edge{from = 0, to = 0}]`, then `RETAINED_EDGE_TAMPER_REJECTED`.
- `tests/check.py`: `flowgraph executable checks passed: 51` (43 earlier plus 8
  new).

The log's file-hash header lists 12 files, including `check.py` and
`flowgraph_test.odin`. I could not confirm those hashes match the current
files. Files were last modified at 13:30 to 13:31 and the log at 13:31, so the
log looks current. The coordinator should refresh it if any edit follows.

## Review of the checked-in tests (read, not executed)

| Requirement | Where | Status |
| --- | --- | --- |
| Regression trace `edges.itf.json` | `tests/invalid/edges.itf.json` | `cmp` with `.raven/noko-flowgraph/edges.itf.json`: identical. Rejected in the log. |
| `marker.itf.json` | `tests/invalid/marker.itf.json` | Present; rejected in the log. |
| Replay retains edges and compares order and multiplicity | `replay/main.odin` `State.edges`, `compare` (`q.check_list "edges"`) | Present. `apply_init` zeroes them. They are copied only when production `analyzer_load` returns true. Refused load and `pivot` keep them. |
| Expected never feeds actual transitions | `compare` and `decode_expected` | Actual edges come only from the decoded action. `Expected` is read-only in `compare` (copied before slicing). |
| Mismatch field is `edges`, no input echo | the `edges` diff in the log | Shows decoded model integers only. The `action:` line in the diagnostic comes from the shared harness, as before. |
| Unrelated malformed op fields rejected | `decode_action`, `decode_expected` | `init`/`pivot` with load inputs gives a fixed fault. An unknown op is rejected in both decoders. Values are range-checked. |
| Full max output (128 IDs of length 128, 8 self-loops each, 1024 edges, 33604 bytes) | `check.py` "max-output" | Present, with `assert len == 33604` and an exact stdout compare. The native max-output test is kept. |
| Escaped structural keys at each level | native `test_escaped_keys`, `check.py` "escaped-keys", "escaped-extends", "escaped-dup-node" | Present. |
| `steps` 128/129 and the 128-step chain | native `test_step_cap_and_chain`, `check.py` "steps-128", "steps-129", "chain-128" | Present. |
| `ai --help` isolation | `check.py` | Present: exit 0, empty stderr, no `workflow`, discovery suffix kept. |
| Fixtures embedded, no `.raven/reference` at test time | `check.py` | Synthetic linear, branch and convergence fixtures are inline. |
| P2 visibility | `project.odin` | Representation types and `project_root`/`check_graph` are `@(private)` per `implementation-r2.md`. The log's `-vet` build passes. |

## Findings

- No defect found in production code or in the tests I read.
- Cosmetic only, left alone so the verified hashes stay valid:
  `replay/main.odin:169` (`if s.accepted { s.edges, s.edge_count = ... }`) has
  one extra level of indentation. It has no semantic effect.

## Not verified (for the coordinator)

1. My own runs. The evidence above is the coordinator's log only.
2. `quint run --invariant=safe`, the earlier pdf/ai/cliargs suites, the Lean
   re-check (proof file unchanged), and `mise run test:flowgraph`.
3. The mutation script's use of `tests/invalid/edges.itf.json` directly. I did
   not edit scripts. The log used `.raven/noko-flowgraph/edges.itf.json`, which
   is byte-identical.
