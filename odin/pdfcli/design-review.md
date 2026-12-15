APPROVED

# Design review: odin/pdfcli/design.md (`noko pdf info|pages|text`)

Reviewer: Opus 5.5, design-review step of Riela workflow `noko-pdfcli`
(session `noko-pdfcli-session-15`). I wrote this file and
`proofs/Pdfcli.lean`, and I corrected `design.md` in place (R1–R10 below). I
wrote no implementation, Quint model, replay or tests, and delegated nothing.

## Verification evidence

| Item | Value |
|---|---|
| Command | `mise exec -- .raven/raven lean prove odin/pdfcli/proofs/Pdfcli.lean` (from the Noko root) |
| Executed by | The Riela coordinator's `scripts/watch-proof.sh pdfcli`, not me. My shell refused Raven, `shasum` and `openssl` with "This command requires approval". I read the coordinator's log after each saved change. I never wrote that log. |
| Log | `.raven/noko-pdfcli/co-proof.log` |
| Digest in the log | `2e9cfb12e335d1cbe6fceb5f8e64100e83d9915b6d92a4a6a5f86914dfa55267  odin/pdfcli/proofs/Pdfcli.lean` |
| Digest of the final file | I could not hash it myself. Evidence that the logged digest is the file on disk: the watcher re-runs `shasum -a 256 -c` on the file after Raven finishes and publishes the log only if the hash still matches. The log was written at 11:44:56, after the file's last change at 11:44:05 (`ls -l -T`), and I made no proof edit after that run. The blocking gate re-hashes the file before the implementer starts. |
| Result | `axiom audit ok: odin/pdfcli/proofs/Pdfcli.lean (1217 declarations, 479 theorems, only propext/Classical.choice/Quot.sound)`, `exit 0` |
| Manual scan | `grep -nwE "sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|decreasing_by\|partial"` matches only the header comment on line 12. |
| Linter setting | `set_option linter.unusedSimpArgs false` is set at the top of the file. It silences a style warning about unused `simp` arguments and changes no statement or proof obligation. |

This approval covers only digest `2e9cfb12…`.

## Interfaces checked against the repository

- `odin/cliargs/cliargs.odin`: `classify`, `parse`, `Item`, `Diagnostic`,
  `message` and the reserved `help`/`-h`/`remote`/`all-remotes` behave as the
  design uses them. A second positional with `max_positionals = 1` gives
  `Unexpected_Positional`, which led to R2.
- `odin/aicli/decide.odin`, `types.odin`, `host_darwin.odin`: `decide`,
  `RUN_ITEMS`, `Decision.kind == .Help` and `process_main(argv)` are public.
  `process_main` drops `argv[0]` and ignores SIGPIPE. aicli's argument
  number is `arg_index + offset + 1` with offset 2 for the `ai run` tail,
  which showed that the pdfcli offsets were one too high (R1).
- `odin/aicli/tests/check.py` asserts that the four help invocations are
  byte-identical, start with `noko ai run:`, have empty stderr, and that
  `--help` and `--version` exit 1 on a closed stdout. The suffix design keeps
  all of these: every help level gets the same suffix, and a failed aicli
  write returns 1 before any suffix is added.
- `mise.toml` and `scripts/check-noko.sh` already name `odin/cmd/noko` and
  `pdfcli`. `scripts/verify-design.sh` and `watch-proof.sh` accept `pdfcli`.

## Corrections made to design.md

- **R1 Argument numbers (bug).** With offsets 2 and 1, the formula
  `K = arg_index + offset + ARG_BASE + 1` reported one position too high
  (`noko pdf info --bogus` came out as argument 4). The offset is now the index
  in `tail` of the first parsed argument: 1 for a command tail, 0 for the
  top level. §3.1 and §10 give worked examples.
- **R2 Two operands.** `info a b` never reaches `File_Arity`. cliargs rejects
  it as `Unexpected_Positional` (a `Syntax` usage stop, exit 2).
  `File_Arity` arises only with operands after `--`. §3.3 and the §14 model
  note (`file == "two"` is rendered as `-- a b`) now say so.
- **R3 `machine_written` always runs (bug).** §7 called it only when stdout
  had a kind. Every usage stop would then have stayed in `Report`, and
  `machine_exit` would have returned `(1, false)` (Internal) instead of exit
  2. It is now called exactly once in every `Report`, with `ok = true` when
  nothing was written. Fixed in §7 and §13.
- **R4 Selection guard.** `machine_decide` copied any `Run` selection. A
  forged decision with page 0, `first > last`, an overlap or 33 items would
  have produced duplicate or out-of-range pages. It now checks `sel_ok`
  (§13), and the Lean guard `runOk` is the same check. `info` must carry no
  selection.
- **R5 Ownership of the snapshot buffer and the document.** If a snapshot
  returned `Ok` but `machine_snapshot` refused it (no header, size out of
  range), §7 said nothing about freeing the buffer. Now the buffer is freed
  exactly once exactly when `snapshot` returned `Ok`, before any page call.
  `close` runs exactly once exactly when `load` returned `Ok`, after the
  pages and before any write. Proved by `P11_cleanup` and `P11_shell_shape`.
- **R6 Gate order.** The Lean gate checks `Unknown_Command` (no scan) first,
  then the cliargs result, then `Command_Required`. §5 lists
  `Command_Required` first. The two orders agree because those rows apply to
  disjoint routes. §16 records this as an assumption.
- **R7 History fields.** The P8/P9 theorems refer to proof-only history
  fields (`snapSt`, `snapBytes`, `snapHeader`, `loadSt`, `rendSt`,
  `wroteOk`) that record what the host reported, so the statements are about
  the inputs rather than flags derived from them. The Odin `Machine` does not
  have to store these fields. `info` now sets `selected = 0` explicitly.
- **R8 §16 rewritten.** It now names the proved theorems. UTF-8 validity,
  JSON escaping, `milli` rendering and `page_geometry` (old P12–P14) move to
  package tests at the named boundaries. Proving them would add byte-level
  encoders that the replay cannot link to Odin, and their inputs are small
  enough to test exhaustively. The old obligation text is kept as the
  reference for those tests.
- **R9 Empty argv.** `aicli.decide(args[1:], …)` panics in Odin when argv is
  empty. `main.odin` now slices only when `len(args) > 0`.
- **R10 Tests added (§18.1)** for R1–R5: argument numbers, forged `Run`
  decisions, `machine_written` reaching `Done` from every usage stop, and
  cleanup on every load and snapshot outcome.

No change was needed to the commands, output schema, exit codes, caps,
messages or observable names.

## What the Lean proves (meaning, not only names)

- **Range safety and overflow (P2–P6).** Each reader result equals an
  independent positional digit sum, lies in range, and every accumulator
  value stays below `10^digits` (`10^6` for pages, `10^8` for the budget).
  An accepted `--pages` value has at most 32 well-formed items, in written
  order and pairwise disjoint. `Pages_Duplicate` is reported exactly when two
  items share a page (`P4_duplicate_iff`, `P4_meets_shares_page`). A resolved
  selection enumerates `total` distinct pages, all in `1 ..= n`, with
  `1 <= total <= 10 000`, and the sum fits `u32`.
- **No file effect on help or denial (P7, P11).** Help, every usage stop and
  a guard-refused `Run` lead to zero opens and loads whatever calls follow,
  and in the effect shell to nothing but stdout/stderr writes. Any open
  implies the argv facts passed every row and the guard accepted the
  command, selection and budget.
- **Publication only after complete reading (P9).** stdout `Result` requires
  an accepted snapshot `Ok` of `1 ..= 64 MiB` bytes with a header, a load
  `Ok` with `1 ..= 100 000` pages, and render `Ok` (the whole page loop). An
  encrypted document never publishes and exits 6. Exit 0 implies exactly one
  publication whose write succeeded.
- **At most one of each (P8, P11).** At most one open, load and publication
  over every call sequence, and in the shell at most one snapshot, load,
  free, close and stdout write.
- **Failure behaviour (P1, P10).** The exit table is total with codes 0 to 7;
  exit 0 happens only for help or completion; every usage stop exits 2. A
  call in the wrong phase only increments `faults`, which saturates at 255.
  The invariant `Inv`, the machine part of `safe`, holds in every reachable
  state.
- **Cleanup authorization (P11).** `close` happens if and only if `load`
  returned a document, and the snapshot buffer is freed if and only if one
  was returned. The order is: snapshot, load, free, pages, close, writes.
- **Text budget (P12).** `textBytes <= max_text_bytes` and the remaining room
  never underflows. Only the last emitted page can be truncated. Copying
  `room + 2` UTF-16 units gives the same bytes and cut flag as the whole
  string, so withheld units always mark the page truncated.

## Proof assumptions (not proved here)

- `cliargs.parse` meets its own proved contract
  (`odin/cliargs/proofs/Cliargs.lean`). In particular, a help result follows
  only an error-free scan.
- Odin `decide` maps argv to the Lean `Facts` (path checks, `--pages` result,
  `--max-text-bytes` result), and the Odin `parse_pages` scanner agrees with
  the split-based Lean reference. Both are checked by the replay and the
  differential test of §16.
- The Odin `execute` makes host and machine calls in the order modelled by
  `shell`, which collapses the page loop into one effect. Checked by the
  scripted-host package tests.
- `takeU` models `take_utf8` on byte lengths only. The bytes themselves,
  JSON escaping, `milli` and geometry are covered by tests, not by Lean.
- CoreGraphics/PDFKit behaviour, the file system and `f64` rounding, as
  listed in §12 and §17. Native parser CPU time and private allocations stay
  outside every cap, and the design says so.

## Rationale for approval

The contract is small and complete for the scope: three read-only commands,
validation before any I/O, one bounded snapshot read once, encrypted input
always refused, and a single JSON line published only after every check.
The reviewed defects (R1, R3, R4, R5, R9) are fixed in the design and, where
they concern state or effects, covered by theorems that the coordinator's
Raven run checked with exit 0 and a clean axiom audit. The remaining risks
are native-library behaviour and the honest CPU/memory caveats of §12,
which the design states openly and which no further review here can remove.
No contract changes are allowed after this approval without a new review.
