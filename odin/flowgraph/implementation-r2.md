# flowgraph implementation, round 2

Targets the findings in `review.md` and the coordinator's items from `tests.md`.
`design.md`, `design-review.md`, `proofs/Flowgraph.lean`, `review.md` and the
earlier reports are untouched. No contract changed. `odin/cmd/noko/main.odin`,
`scripts/` and the production algorithm are unchanged. Sonnet 5.5.

## Changes

| File | Change |
| --- | --- |
| `replay/main.odin` | P1 edges tamper gap closed (see below) |
| `tests/invalid/edges.itf.json` | exact copy of `.raven/noko-flowgraph/edges.itf.json` (2 rows, 1 vertex, tampered `edges: []` after an accepted self-loop load); regression for the coordinator's mutation check |
| `flowgraph_test.odin` | new `test_escaped_keys`, `test_step_cap_and_chain` |
| `tests/check.py` | max output, 128-chain, steps 128/129, escaped keys, `ai --help` isolation |
| `project.odin` | P2: `Span`, `Step_Rec`, `Pair`, `Entry_Kind`, `Workspace`, `Projector`, `project_root`, `check_graph` now `@(private)` (package scope). Nothing outside the package used them. |
| `flowgraph.qnt` | P2: comment on the refusal clause no longer overstates the invariant (comment only; no transition or invariant change) |

## Replay `edges`

- `State` keeps `edges`/`edge_count`, zeroed by `apply_init`, copied from the
  decoded action only when production `analyzer_load` returns true. A refused
  load and `pivot` leave them alone, as the model does.
- `Expected` decodes the trace's `edges` into its own array. `compare` runs
  `q.check_list(diffs, "edges", expected, retained)`, so order and multiplicity
  count, including when length and edge count agree but order differs.
- The mismatch field is `edges`. Values shown are decoded model integers
  (range-checked 0..3), never raw trace text.
- Expected values never feed an actual transition; actual edges come from the
  decoded action only.
- Unrelated malformed op fields: the expected row's `op` must be `init`,
  `load` or `pivot` (fixed-message fault otherwise); an action row of
  `init`/`pivot` must carry zero `inN`, `inEntry` and no `inEdges` (already
  enforced, unchanged).

## Test coverage added

- Native: escaped keys with `\u` at root, node, step, transition and target
  (including an escaped `local` value, `extends`, step `transitions`, escaped
  duplicates at each level, and an escaped lookalike treated as an ignored
  extra); explicit `steps` 128 passes and 129 is `limit`, limit before element
  type; maximal 128-step chain (127 transitions, nothing cyclic) and a closed
  128-ring (all cyclic).
- Executable (`check.py`): max output with 128 distinct 128-byte IDs and 1024
  self-loops (asserts length 33604 and exact stdout), 128-chain, steps
  128/129, escaped keys, `ai --help` (exit 0, empty stderr, no `workflow`,
  discovery suffix retained). The original max-output native test is kept.

## Evidence

**I ran no toolchain command.** My shell required approval for
`python3 -B scripts/odin_paths.py` (needed to create the run directory), so I
did not compile or test anything myself, and did not work around the denial.

Results below are from `.raven/noko-flowgraph/co-check-r2.log` (coordinator
watcher), read after my edits at 04:30:50 (log clock):

- First log: replay failed to compile (`expected.edges[:...]` sliced a by-value
  parameter). Fixed with a local copy `want_edges`.
- Second log, after that fix:
  - replay builds; model: 11 `*_run` traces pass; `Replayed 11 traces
    (flowgraph) leaks=0 bad_frees=0`.
  - Mutation script: rejected `mutated-k`, `mutated-cells`, `marker`,
    `edges`, `reordered-edges`. `edges.itf.json` (the minimized tampered
    trace) is rejected with `STATE_MISMATCH`, `field edges: expected []
    actual [Edge{from = 0, to = 0}]`, i.e. `RETAINED_EDGE_TAMPER_REJECTED`.
  - Executable: **51 checks passed** (43 old + 8 new `check.py` cases,
    including the 33604-byte max output, steps 128/129, escaped keys and
    `ai --help`).
  - Native: 13 tests ran, 12 passed, 1 failed:
    `test_step_cap_and_chain` line 295, "expected Limit, got Schema". The
    test was wrong, not the code: it used 129 non-object elements, so the
    first element is already a type error; the cap applies at the 129th
    element. I changed it to 128 valid steps followed by `1` (Limit) plus
    `steps:[1]` (Schema).
- Third log (04:31:15 log clock), after that fix: **13 native tests, all
  successful** (memory tracking on, no leak report); 11 model traces pass;
  `Replayed 11 traces (flowgraph) leaks=0 bad_frees=0`; all five mutation
  rejections including `edges.itf.json` and `reordered-edges.itf.json`;
  `RETAINED_EDGE_TAMPER_REJECTED`; executable checks **51 passed**.

## Not verified, for the coordinator to run

1. Not run by anyone: `quint run --invariant=safe`, older pdf/ai/cliargs
   suites, Lean re-check (proof file unchanged).

Coordinator wiring: `tests/invalid/marker.itf.json` and
`tests/invalid/edges.itf.json` are both in place for
`scripts/check-replay-mutation.py`; I did not touch scripts.
