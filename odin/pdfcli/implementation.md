# pdfcli implementation notes

Implements the approved `design.md` (`design-review.md` first line `APPROVED`)
against `proofs/Pdfcli.lean`. No approved file was edited. No contract changed.
Implemented by Sonnet 5.5 in Riela session `noko-pdfcli-session-15`.

This file records what exists, what was observed, and what was not run. The
coordinator owns every build, test and proof run; **this session's shell
refused all compound commands and every toolchain call**, so nothing below was
executed by the implementer. Observed results come only from the coordinator's
`.raven/noko-pdfcli/co-check.log`, quoted with the time I read it.

## Files

| File | Role |
| --- | --- |
| `types.odin` | caps, enums, `Machine`, `Decision`, exit table, stop messages (pure) |
| `select.odin` | `parse_pages`, `selection_ok`, `resolve`, `selected_page`, `parse_text_limit`, `has_pdf_header` (pure) |
| `decide.odin` | routing and option tables over `cliargs.parse` (pure) |
| `machine.odin` | `machine_*` transitions (pure) |
| `utf.odin` | `take_utf8` (pure) |
| `json.odin` | bounded JSON writer, escaping, milli numbers |
| `geometry.odin` | `page_geometry` (pure) |
| `render.odin` | help text, stderr lines |
| `run.odin` | `Host`, `execute`: the only effect sequence |
| `host_darwin.odin` | libc snapshot and write, `process_main`, `write_all` |
| `native_darwin.odin` | private CoreFoundation / CoreGraphics / PDFKit bindings |
| `pdfcli_test.odin` | package tests (scripted host, native fixtures, surface) |
| `pdfcli.qnt` | model: invariant `safe`, 43 named `*_run` scenarios |
| `replay/main.odin` | ITF replay importing `../../../vendor/raven/quint-odin` |
| `tests/check.py` | executable tests, one absolute binary path |
| `tests/invalid/marker.itf.json` | decode-fault trace (marker never echoed) |
| `../cmd/noko/main.odin` | thin entrypoint: `pdf` to `pdfcli`, the rest to `aicli` |

`odin/pdfcli` imports only `../cliargs`, `core:*` / `base:*` and the Darwin
system frameworks. It does not import `aicli`, `adapter` or Miko (the surface
test reads the sources and asserts it).

## Decisions inside the approved contract

1. **Snapshot ownership.** The coordinator observed that returning
   `buf[:size]` of a `size + 1` allocation would free one byte too few through
   `delete(slice)`. `Snapshot` therefore has a `backing` field: the real host
   returns the exact allocation there and `bytes` as a view; the shell frees
   `backing` once (`release_snapshot`), or `bytes` when `backing` is nil
   (synthetic hosts). The allocation stays a single `size + 1` buffer.
2. **`fstat`.** Declared against libc, with the stack buffer as `[18]u64` so the
   `st_mode` / `st_size` reads are aligned (little-endian: `st_mode` is the high
   half of word 0, `st_size` is word 12). `fstat$INODE64` on non-arm64.
3. **`open`.** `core:sys/posix` already declares `open` with other types, which
   the compiler rejects as a redeclaration, so the binding uses the equivalent
   `open$NOCANCEL` libsystem symbol (same call, no cancellation point). This is
   a linking detail, not a behaviour change; confirm with `check.py` on the gate
   host (a FIFO, a symlink leaf and a socket are exercised there).
4. **Writer bound overflow.** Design 8.3 says an over-bound write is `Internal`.
   The machine has no `Internal` rendering outcome, so `render` reports
   `Native_Failed` (exit 1, the same code). Unreachable by construction.
5. **Text path.** Pass 1 collects bounded UTF-8 per page into one buffer plus a
   record per page; pass 2 writes the line (the header needs `textBytes` and
   `truncated` before the page array). Peak own memory is the raw text (at most
   the budget) plus the line (at most the bound of 8.3).
6. **Decision.command.** `Decision` carries the routed command so that a
   `Syntax` diagnostic names the option from the right table. It is not part of
   the machine.
7. **Fixture builder F2** (CoreText through ctypes) is **not implemented**. The
   Japanese page uses a non-embedded Type0 font with a `ToUnicode` CMap (A5). If
   PDFKit does not extract it, the Japanese assertions of `tests/check.py` fail
   and say so; nothing weakens them.

## Observed results (from the coordinator's log, not from me)

Log read at 12:04 JST (files hashed as listed at the top of the log):

- Compile check of `odin/cmd/noko`, `odin/pdfcli` and `odin/pdfcli/replay`:
  clean after two fixes (the `open` clash, a `uint`/`int` mismatch).
- `quint test pdfcli.qnt --match '_run$'`: 43 passing.
- Replay: `Replayed 43 traces (pdfcli) leaks=0 bad_frees=0`.
- Replay mutation: `Replay rejected mutated-publications.itf.json`, and
  `Replay rejected marker.itf.json` (decode fault, marker not echoed).
- Package tests: 33 ran. The first full run failed one test,
  `test_json_escapes`: `json.odin` held raw U+2028/U+2029 characters in place of
  the six-byte escapes. Fixed by building the escape from bytes. All other
  tests of that run, including the native CoreGraphics/PDFKit fixtures, the
  scripted-host cleanup and allocation-failure tests and the surface test,
  passed.

### Latest coordinator run (`.raven/noko-pdfcli/co-check.log`)

After the last edits (closed-fd guard, temp home, 34th test), the log showed:

- Package tests: `Finished 34 tests ... All tests were successful.`
- Model: 43 passing `*_run` scenarios.
- Replay: 43 traces, `leaks=0 bad_frees=0`; mutated-publications and marker
  traces rejected.
- `odin/pdfcli/tests/check.py`: `772 checks, 0 failures` (this includes the
  Japanese ToUnicode fixture, so assumption A5 held on the gate host).
- `odin/aicli/tests/check.py`: `checked 571 conditions, 0 failures`.

I ran none of these myself; every figure comes from the coordinator's log.

### Decisions after coordinator notes

- Native stderr: fd 2 is redirected to `/dev/null` around native load,
  geometry, text and close (`quiet_begin`/`quiet_end`), because CoreGraphics
  writes diagnostics even without `CG_PDF_VERBOSE`. A closed fd 2 or fd 1 is
  detected (opened fd < 3), in which case the guard does nothing instead of
  reusing a low descriptor.
- Low descriptors: the coordinator reported that with `ulimit -n 4` a failed
  `dup` made `quiet_begin` fail open (`oracle/fd-4.log`). Now `quiet_begin`
  returns `ok`; when fd 2 is open (`fstat`) and `/dev/null`, `dup` or `dup2`
  fails, `host_load` reports `No_Memory`, `host_geometry` fails and `host_text`
  reports `No_Memory`, so no native call runs unsilenced. `host_close` still
  releases the document (closing logs nothing observed). Added to
  `tests/check.py`: a `max_fds=4` run with `CG_PDF_VERBOSE=1` on a garbage and a
  valid file, asserting no signal death, fixed stderr shape and no native text.
  **This change was made after the last log and has not been compiled or run
  by me; the 34-test/772-check figures above predate it.** Remaining
  limitation: when fd 0 or 1 is closed but fd 2 is open, the guard still does
  nothing (to avoid occupying the freed slot), so native text may reach stderr.
- `tests/check.py` puts its temporary home under
  `~/.builds/odin/noko/tmp` (`pdf-check-*`), never the home root.
- A strict-allocator test asserts exact-size frees of snapshot backing.
- The request to make an equivalent change in `odin/aicli/tests/check.py` is
  declined: that file is outside my ownership.

## Not run by me

- `tests/check.py` against a built `odin/cmd/noko` (needs the coordinator's
  `build:noko`), in debug and speed builds.
- The existing `odin/aicli/tests/check.py` against the new entrypoint. By
  construction the entrypoint passes every non-pdf argument to
  `aicli.process_main` unchanged and appends the discovery suffix only after a
  successful help, so the four help texts stay byte-identical and begin with
  `noko ai run:`.
- `quint run --invariant safe` simulation (the 100 traces of design 18.3) and
  the Lean proofs; both are the coordinator's and the review's.
- Any speed (`-o:speed`) build.

## Limits stated honestly

- **CPU.** There is no deadline, worker or watchdog. A crafted PDF can keep
  CoreGraphics or PDFKit busy without bound. SIGINT and SIGTERM end the process
  by default action with nothing on stdout, because all output is written at the
  end. Native crashes end the process with a signal status, not an exit code.
- **Memory.** The caps (64 MiB file, 100 000 pages, 10 000 selected pages,
  1 ..= 16 MiB text) bound only this package's allocations. CoreGraphics and
  PDFKit allocate privately (decompressed streams, fonts, the whole page string
  before the bounded copy) and are not bounded by any cap here. `CFDataCreate`
  copies the snapshot, so for a moment two copies of the file exist.
- **Text.** Content, order and spacing are what PDFKit returns on the installed
  macOS; tests assert tokens, not whole page strings. There is no OCR: a page
  without a text layer has `"text":""`.
- **Version.** `CGPDFDocumentGetVersion` is trusted for `version` (A2).
- **Encryption.** `CGPDFDocumentIsEncrypted` is trusted to be true for a file
  with an empty user password (A3); no unlock call is bound.
- **Races.** `Input_Changed` detects a size change during the read, not a
  same-size rewrite. A stalled network mount stalls `read`.
- **Architecture.** ABI notes (64-bit, `CGRect` by value) are verified only on
  the architecture the gate runs on.
- **Stdout.** A failed or interrupted `write` can leave a prefix of the line
  (`Output_Failed`, exit 1).

## Errata 2026-12-15 (round 2)

Superseded: the closed stdin/stdout stderr-guard limitation and the statements
that `max_fds=4` was not run and that `WORK` is not removed. Current behavior:
stderr is redirected whenever it is open, even with 0 or 1 closed; `EINTR` is
retried; the work directory is removed on exit. See
[implementation-r2.md](implementation-r2.md).
