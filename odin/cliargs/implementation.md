# cliargs implementation

Author: Sonnet (implementation step). Design: `design.md`, review: `design-review.md`
(APPROVED), proof: `proofs/Cliargs.lean`. None of those three files was edited.

## Verification

Sonnet wrote the package and corrected the model and replay. The coordinator
runs the pinned toolchain because Sonnet's shell requires separate approval.
See [tests.md](tests.md) for the results and remaining limits.

## Files

| file | role |
| --- | --- |
| `cliargs.odin` | production; no import declarations, all procs `"contextless"` |
| `cliargs_test.odin` | native baseline tests (design section 8, items 1 to 11) |
| `cliargs.qnt` | Quint model, invariant `safe`, 16 `*_run` cases |
| `replay/main.odin` | typed ITF replay using `vendor/raven/quint-odin` |
| `tests/invalid/` | minimized traces for an inconsistent argv and an untrusted action |

## Correspondence to the approved design

Production follows the Lean `classify`, `remoteNameCheck`, `resolveLong`,
`resolveShort`, `optStep`, `step`, `scan`, `parse` in the same check order
(review obligation 1).

- `classify`: `< 2` bytes or no leading `-` is Positional; `-x...` Short with
  name `a[1:]`; exactly `--` Terminator; `--body` Long or Long_Attached split at
  the first `=`. A lone `-` and `""` are Positional.
- `remote_name_check`: empty, then any `*` or `?` (before the shape check),
  then first byte alphanumeric, length at most 63, rest `[A-Za-z0-9._-]`.
- Resolution: `help`, `remote`, `all-remotes` first, then `n == ""` is unknown,
  then the lowest matching spec index. Short: exactly one byte, `h` is help, byte
  0 is unknown, then the lowest spec index with that short byte.
- `parse`: `Invalid_Spec` at index -1 for more than 64 options; the lazy
  `MAX_ARGS` check runs before each scanned argument; first error wins.
  Flag-like next argument is never consumed (`take`). Check orders:
  - ALL: attached, unsupported, duplicate, conflict.
  - REMOTE: unsupported, duplicate, conflict, take, name check at `i + width - 1`.
  - Flag option: attached, duplicate, too many items.
  - Value option: duplicate, take, too many items.
  - Positional: positional limit (negative treated as 0), then too many items.
- `diag.option`, `diag.arg_index` and the D6 bound follow section 4.4 and T9.
- Items are written in argument order (the Lean model reverses its stack).
  `rest` is `args[i+1:]` (same backing memory). `remote` and item values are
  substrings of argument elements. No copy, no allocation.
- Zero `Parsed` is `Reject`/`None`. Help and Reject results have every other
  field zero. `buf` contents are unspecified after Reject and Help.

### Decisions and disagreements

- The coordinator checked `core/flags/doc.odin` on dev-2026-12. Its Unix mode
  supports option values, and error messages use `context.temp_allocator`.
  Noko needs a borrowed result with numeric errors, no imports or implicit
  allocator, and explicit authority for each remote selection. A small parser
  owns that decision so callers cannot accidentally dispatch on a partial parse.
- `Item.value` for `Flag` items is `""` as designed.
- The `seen` set is a `u64` bit set, valid because `Invalid_Spec` bounds options
  to 64.
- Indices are `int` internally and narrowed to `i32` and `i16` only in `reject`
  and `Item` construction; `MAX_ARGS + 1` and 63 are the maximum values.

## Model coverage (Quint, by sampling, not exhaustive)

`cliargs.qnt` feeds one argument per step from the design's 23-string alphabet
and recomputes the expected observables with a pure fold over a static
classification table (no string operations). `safe` counts over `argv` and uses
only the alphabet tables (`REMOTE_SPELLED`, `ALL_SPELLED`, `SAFE_NAMES`) and
`firstTerm`; it does not call the fold. It states T1, T2, T4, T5, T6, T9, the
8-item bound and increasing item indices. The 16 named runs are the ones listed
in design section 6; `local_run` also checks item contents.

Model limits (deliberate, record only):

- `MAX_ARGS`/`Too_Many_Args` and `Invalid_Spec` are not reachable in the model
  (60-step traces, fixed three-option spec). They are covered by native tests.
- `help_after_error_run` and others also reset with `resetWith`; the `reset`
  action is part of `step` next to `push`.
- The model's remote-name table `NAME_CODE` covers exactly the names the
  alphabet can produce.
- Option 2 (`verbose`) has the long name `verbose` and short `v`; the alphabet
  only exercises `-v`.

The gate replays 100 simulated traces of up to 60 steps and samples 1,000
runs. A reset can truncate an argv sequence, so the named runs and native
tests explicitly exercise boundary conditions.

## Replay

`replay/main.odin` maps pushed strings to static alphabet indices before
Raven formats actions. It rejects unknown words and nonempty init/reset
arguments. The runner owns the list of references to static strings.
The list outlives each trace row, which may be freed after comparison.
Init and reset clear that list and set capabilities. Push requires matching
capabilities, then appends one word. Each step parses the resulting list
through the public production API. The expected argv, target, outcome,
remote, diagnostic, items and tail are used only for comparison. String
values are compared through equality and length, keeping argument bytes out
of mismatch diagnostics.

## Native tests (design section 8)

1. `test_section7_rows`, `test_invalid_spec_and_big_argv`: section 7 rows with
   full `diag.arg_index` and `diag.option`, including the `MAX_ARGS` rows
   (about 48 MB of heap while it runs).
2. `test_classify_fixed`, `test_classify_exhaustive`: all strings of length 0 to
   2 over every byte, lengths 3 and 4 over `{'-','=','a','h','*',0,0xFF}`; C1,
   terminator iff `--`, borrowing of `name` and `value`.
3. `test_remote_names`: every byte as a name and after `a`, lengths 1, 62, 63,
   64, 65, 70, C2 on every accepted name.
4. `test_exhaustive_selection`: 11-string oracle alphabet, argv length 0 to 5,
   caps 0 to 3 (708,624 parses), T1, T2, T4, T5, T6, T7 (two selections never
   dispatch), T9 by counting over argv.
5. `test_tail_independence` (T3 and `rest` aliasing), 7. `test_first_error_stable`
   (T8).
6. `test_borrowing`: pointer offsets, mutation visible through the result, items
   alias `buf`.
8. `test_diagnostics`: distinct non-empty messages, marker absent, `Diagnostic`
   field types by reflection. `test_no_imports_in_production` loads the source
   with `#load` and rejects `import` and `foreign` lines.
9. `test_zero_value`. 10. `test_spec_edges`. 11. `test_command_options`.

## Proof scope versus model versus tests

- Lean (`proofs/Cliargs.lean`): proves the section 5 contract for the Lean
  model only. It is the approved gate input and was not touched.
- Quint: samples multi-step sequences against the fold; invariant `safe` is
  independent of the fold.
- Odin tests and replay tie production to the model. Index safety, allocation
  freedom (no imports and `"contextless"`), value-free diagnostics (by type) and
  aliasing are covered by tests and types, not by Lean.
