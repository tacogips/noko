# Local workflow inspection on macOS

Proposed contract for review before implementation. The Rust examples and
core model (authored.rs, ids.rs, transition.rs) define the input subset.
Success describes possible local paths only. It says nothing about conditions,
termination, convergence, payload validity or executability. No DB lookup,
inheritance resolution, GraphQL, HTTP, credentials, plugins or node execution.

## Command and observable bytes

In main, match argv[1] exactly against `workflow` before pdf and exit with
flowgraph.process_main(args[2:]). Leave all other paths, including discovery
and existing help bytes, untouched. Compare the borrowed tail literally.
`process_main` ignores `SIGPIPE` on macOS (matching `pdfcli` and `aicli`) so
a closed stdout pipe produces a write error rather than signal termination.

- `noko workflow --help` and `noko workflow -h` write `HELP_TEXT` of `help.odin` to stdout,
  empty stderr, exit 0. It names every action of the command with its syntax
  (docs/migration/noko-help.md).
- `noko workflow inspect FILE` takes one nonempty path without NUL or leading
  dash (use ./ for dash-prefixed names). No stdin, options or terminator.
- Every other workflow tail fails with `usage`. Help and usage never open input.

The help includes a final LF.

Success writes one compact JSON object plus LF to stdout, empty stderr,
exit 0. Fixed key order below. Counts are materialized steps and authored
local transitions including parallel edges. Both lists contain step IDs once
in declaration order. Cycles and unreachable steps are successful findings.
Golden lines for linear, branch and convergence respectively follow.

    {"entry":"one","steps":3,"transitions":2,"unreachable":[],"cyclic":[]}
    {"entry":"start","steps":3,"transitions":2,"unreachable":[],"cyclic":[]}
    {"entry":"work","steps":3,"transitions":3,"unreachable":[],"cyclic":["work","review"]}

Failure writes only `noko: workflow: CODE\n` to stderr with LF and one of the
16 literal lowercase codes: `usage` (exit 2), and `out_of_memory`, `io`,
`limit`, `invalid_json`, `duplicate_key`, `unsupported`, `schema`,
`invalid_id`, `duplicate_node`, `duplicate_step`, `missing_node`,
`missing_source`, `missing_target`, `invalid_entry`, `write_failed` (exit 1).
Never interpolate argv, paths, OS or parser text, IDs or payloads. Build the
whole result before writing. Loop over short writes (retrying `EINTR` and
polling `EAGAIN`). On stdout failure (for either `--help` or `inspect`
results) a prefix can remain; attempt `write_failed` once on stderr and exit 1
even if diagnostics fail.

## Bounded projection and errors

Use the first failing phase below. Within a scan take the first violation
in input order. Allocation failure anywhere stops with `out_of_memory`.

1. Reject paths longer than 4,096 bytes with `io` before opening. Open once
   with `O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC` (retrying `EINTR`),
   `fstat` (retrying `EINTR`) and check `S_IFMT == S_IFREG` before reading
   (`io` for open, stat, type or read failure). Read through EOF or 1,048,577
   bytes (retrying `EINTR`, handling short reads) into a bounded buffer from
   the supplied allocator; never size allocations from file metadata. Above
   1,048,576 bytes is `limit`.
2. Complete a full left-to-right strict UTF-8 JSON scan over the snapshot
   before Phase 3 begins, using a fixed 64-entry container stack and zero
   dynamic allocation. Require one strict UTF-8 JSON value with only RFC 8259
   whitespace (`0x20`, `0x09`, `0x0A`, `0x0D`) around it. Check depth before
   descent: root container counts as 1, maximum 64 (`limit`). Reject empty
   input, BOM, comments, trailing commas, extra input, bad numbers, invalid
   escapes, raw control bytes (`0x00`–`0x1F`) in strings, invalid UTF-8
   sequences and unpaired UTF-16 surrogates (`invalid_json`). Check number
   grammar syntactically without numeric conversion. Within Phase 2 the first
   violation in byte order wins, so malformed or over-depth skipped payloads
   always report Phase 2 errors before any Phase 3 error.
3. Walk the validated JSON to project the case-sensitive structural fields
   below. The root value, every element of `nodes`, `steps`, `transitions`
   and every `target` must be a JSON object (`schema` otherwise). Reject
   repeated recognized keys per object after unescaping (`duplicate_key`,
   including `"id"` beside `"\u0069d"`) using per-context seen bits; unlisted
   keys and opaque skipped objects are already syntax- and depth-checked by
   Phase 2 and are skipped without retaining keys (no last-key-wins on any
   projected or rejected structural field). Reject presence of Root `extends`
   or Step inline `transitions` immediately upon encountering the key as
   `unsupported` (for any JSON value, including `null` or `[]`). For Root
   `entryStepId`, capture string values for Phase 4; skip any non-string value
   (including `null`) and record an invalid entry type so Phase 4 reports
   `invalid_entry` (duplicate `entryStepId` keys still give `duplicate_key` in
   Phase 3). Missing required fields, wrong shapes, nulls on other recognized
   fields and empty `nodes` or empty `steps` arrays give `schema`. Array
   overflow (`nodes > 128`, `steps > 128`, `transitions > 1024`) gives `limit`
   before storing the excess element.

   | Object | Recognized members |
   | --- | --- |
   | Root | Required `id` and `nodes` (1–128). Optional `steps` (1–128), `transitions` (0–1024, default `[]`), `entryStepId`. Reject `extends` as `unsupported`. |
   | Node | Required `id` only. |
   | Step | Required `id` and `nodeId`. Reject presence of inline `transitions` as `unsupported`. |
   | Transition | Required `fromStepId` and `target` object. |
   | Target | Required string `kind`. Optional `toStepId`, `condition` and `label` must be strings when present (`condition` and `label` are never evaluated or printed). At close, check in order: missing `kind` (`schema`), `kind != "local"` (`unsupported`), missing `toStepId` (`schema`). |

   Thus `crossWorkflow`, `dynamicWorkflow`, `fanout` and unknown kinds cannot
   silently remove edges. Accept any member order. Check required fields at
   object close. Only absent `steps` synthesize one step per node with both
   IDs equal to its node ID, in node order (`steps: []` and `steps: null`
   give `schema`).
4. Check decoded workflow, node, step, `nodeId` and transition endpoint IDs
   in that order, source before destination per transition. Require ASCII
   `[A-Za-z0-9][A-Za-z0-9._-]{0,127}` without consecutive dots (`..`), case
   sensitive (`invalid_id` for bad strings). Reject repeated node IDs then
   repeated step IDs (`duplicate_node`, `duplicate_step`). Namespaces are
   separate. Resolve step `nodeId` references against `nodes` (`missing_node`).
   Then, for each transition in declaration order, resolve `fromStepId`
   (`missing_source`) followed by `toStepId` (`missing_target`) against
   materialized `steps`. Finally `entryStepId`, if present, must be a valid ID
   string naming a materialized step (`invalid_entry` for any violation
   including non-string/null, invalid ID grammar or unknown step). Otherwise
   choose the first materialized step (index 0).

## Invariants to review

One flowgraph package using only Odin base/core. Keep file and stream effects
in the shell. Pure projection and analysis accept borrowed inputs and explicit
caller storage. Defer close exactly once after open and release all owned
buffers on every return before main exits. Use checked allocations from the
supplied allocator for snapshot, workspace and output. Decode recognized keys
into a fixed 11-byte stack scratch (the longest recognized key is 11 bytes;
any longer decoded key is unlisted). Decode recognized ID strings in bounded
scratch (decoded bytes never exceed encoded bytes, so a snapshot-bounded
scratch of at most 1,048,576 bytes fits every decoded ID, or fixed 128-byte
slots with an overflow flag for Phase 4), keep ID views alive through
rendering and retain no payload tree.

Output line sizing: worst-case valid output has `n = 128` steps, `1024`
transitions, 128-byte IDs, 127 unreachable IDs (`entry` is never unreachable)
and 128 cyclic IDs: `73 + 128 + (127 * 130 + 126) + (128 * 130 + 127) = 33,604`
bytes. Because 32 KiB (32,768 bytes) would overflow by 836 bytes, allocate a
36 KiB (`MAX_OUTPUT_BYTES = 36,864`) output buffer. ID grammar guarantees
ASCII `[A-Za-z0-9._-]` only (no `"`, `\` or control bytes), so raw quoted
insertion is JSON-safe without escaping.

Only validated graphs enter analysis. Resolve by bounded linear search to
indices `0` through `n - 1`. The pure analyzer is a 3-phase state machine
(`Empty`, `Running`, `Done`):
- `init()`: sets `phase = .Empty`, `n = 0`, `entry = 0`, `edge_count = 0`,
  `k = 0`, and clears the `128 x 128` Boolean matrix.
- `load(n, entry, edges)`: requires `phase == .Empty`, `1 <= n <= 128`,
  `entry < n`, `len(edges) <= 1024`, and every edge `(u, v)` satisfies
  `u < n` and `v < n`. Seeds `R[u, v] = true` for each edge (including
  self-links and all conditional/parallel edges, never seeding identity),
  sets `k = 0`, `edge_count = len(edges)`, `phase = .Running`, and returns
  `true`. Any guard violation returns `false` with state unchanged.
- `pivot()`: requires `phase == .Running` and `k < n`. Runs one in-place
  Warshall sweep over `i in 0..<n`, `j in 0..<n` updating
  `R[i, j] = R[i, j] || (R[i, k] && R[k, j])`, increments `k += 1`, sets
  `phase = .Done` when `k == n`, and returns `true`. Out-of-phase calls return
  `false` with state unchanged. At most `128^3` updates, `128^2` cells, no
  recursion or path enumeration. Use `int` indices and counts within caps.
- `report()`: returns ordered `unreachable` and `cyclic` index lists (both
  empty while `phase != .Done`). When `phase == .Done`, `unreachable` lists
  all `i in 0..<n` with `i != entry && !R[entry, i]` in ascending order, and
  `cyclic` lists all `i in 0..<n` with `R[i, i]` in ascending order.

After `k` pivots a cell `R[i, j]` holds exactly when a **positive-length**
walk from `i` to `j` exists whose internal indices are all `< k`. Hence
`cyclic` means `R[i, i]` anywhere, even in a disconnected component.
`unreachable` means `i != entry` and `R[entry, i]` is false (an isolated
entry is reachable and non-cyclic). Neither an incoming tail nor an outgoing
tail of a cycle has a positive-length return walk, so tails are never cyclic.

## Evidence required after review

- Lean in `odin/flowgraph/proofs/Flowgraph.lean`. Prove:
  1. Positive-length bounded-internal walk characterization of Warshall: base
     matrix (`k = 0`, single edges, no identity seeding) and inductive pivot
     equivalence (`k -> k + 1`, splitting a walk at first and last occurrence
     of pivot `k` and joining subwalks for the converse).
  2. Pivot row and column invariance (`R'[k, j] = R[k, j]` and
     `R'[i, k] = R[i, k]`) and full equivalence of the sequential row-major
     in-place cell update sweep to the pure out-of-place pivot recurrence.
  3. Report predicates at `k = n`: `cyclic` iff positive-length cycle (never
     mistaking incoming/outgoing tails for cycle members, including
     disconnected cycles), `unreachable` iff `i != entry` and no
     positive-length walk from `entry` (isolated entry is reachable and
     non-cyclic), ordered and duplicate-free report lists, and `unreachable`
     length `<= n - 1`.
  4. Analyzer state machine (`init`, `load`, `pivot`, `report`) invariants:
     guard soundness, out-of-phase refusal preserving state, reachability of
     `Done` in exactly `n` pivots, and equality of `Done` report outputs to
     the walk specification.
  5. CLI route & exit partition (`usage` -> exit 2, help/success -> exit 0,
     all other codes -> exit 1; help/usage never open input), ID grammar
     JSON-safety (`validId` contains no `"`, `\` or controls and has length
     `1..=128`), and exact rendered output byte bound (`<= 33,604 < 36,864`).
  No claim about Odin compilation, native JSON parsing, memory safety or I/O.
- Quint and typed ITF replay. Start empty with op init. Load a valid small
  graph (1–4 ordered vertices, entry, ordered edge list), then advance one
  pivot per action until k=n. Record op and all action inputs in post-state.
  Model reachability independently by bounded walks of lengths 1 through n
  with allowed internal vertices. Compare phase, n, entry, edge count,
  k, every active matrix cell and final ordered unreachable and cyclic
  indices after init and every action (empty lists until done). Separate
  replay package calls the same production init, load, pivot and report
  operations using inputs only. Copy retained trace data. No second solver.
- Odin tests and offline executable tests must assert exact exit, stdout
  and stderr. Run the three real fixtures above. Add isolated entry, explicit
  nonfirst entry, shared node, duplicate edges, self-loop, diamond, disconnected
  cycle with incoming and outgoing tails, maximal chain, maximal 128-step
  128-byte-ID self-loop graph (33,604-byte output) and reordered keys. Cover
  every error code, escaped keys at each level, unsupported kinds, `extends`
  without `nodes`, `steps: []`, non-string/`null` `entryStepId`, malformed
  and over-depth skipped payloads (taking precedence over Phase 3 errors),
  per-transition `missing_source`/`missing_target` order, ID lengths 128/129,
  byte, depth and array caps at and one over. Inject allocation, read and
  write failures in package tests and check cleanup. Use sentinel secrets in
  payloads and bad argv. Exercise help (including closed-stdout `write_failed`),
  FIFO rejection and unchanged PDF/AI/version/help through the binary.
- Coordinator retains existing offline suites and dependency checks. Run
  foreground low priority with MISE_JOBS=2, isolated run directories per
  AGENTS.md and complete logs, statuses, seeds, traces and binaries under
  .raven/noko-flowgraph. Shrink and replay divergences before retaining a
  minimal regression in tests. Report proofs, model coverage and executable
  results separately.
