# Implementation Review: `odin/pdfcli` and `odin/cmd/noko`

**Verdict: CHANGES REQUESTED**

**Reviewer:** Gemini 4 Neon (independent implementation review, Riela workflow `noko-pdfcli-session-15`)
**Scope reviewed:** `odin/pdfcli/` and `odin/cmd/noko/main.odin` against approved `odin/pdfcli/design.md`, `odin/pdfcli/design-review.md` (`APPROVED`), `odin/pdfcli/proofs/Pdfcli.lean`, and `odin/pdfcli/pdfcli.qnt`.
**Files modified by this review:** `odin/pdfcli/review.md` only.

## Executive Summary

The pure core (`types.odin`, `select.odin`, `decide.odin`, `machine.odin`, `utf.odin`, `json.odin`, `geometry.odin`, `render.odin`, `run.odin`), the Quint model and replay (`pdfcli.qnt`, `replay/main.odin`), the read-only Darwin CoreGraphics/PDFKit surface (`native_darwin.odin`), and the thin `odin/cmd/noko/main.odin` entrypoint are well-structured, faithful to the approved contract and Lean proofs, and preserve `noko ai run` and `--version` cleanly.

However, **one blocking defect (P0)** violates `design.md` §10 ("No ... native error text appears on stderr") under a common process invocation shape: when stdin (fd 0) or stdout (fd 1) is closed while stderr (fd 2) is open, `quiet_begin()` in `odin/pdfcli/host_darwin.odin` fails open and allows raw CoreGraphics error text and C++ exception traces to reach stderr—even in the default environment without `CG_PDF_VERBOSE=1`. In addition, `odin/pdfcli/tests/check.py` has **two P1 test-hygiene defects**: its closed-descriptor tests only pass broken pipes (`EPIPE`) rather than actually closed descriptors (`EBADF`), which hid the P0 defect, and it never removes its `.raven/noko-pdfcli/check-SYNTHETIC-PDF-MARKER-*` work directory on exit despite `tests.md` claiming it does.

All requested fixes fit strictly inside the approved contract and require **no** changes to `design.md`, `design-review.md`, `proofs/Pdfcli.lean`, or `pdfcli.qnt`.

---

## Prioritized Findings

### P0 (Blocking): `quiet_begin` fails open when stdin or stdout is closed, leaking raw CoreGraphics stderr (§10 violation)

- **Location:** `odin/pdfcli/host_darwin.odin:190-223`
- **Issue:**
  1. When fd 2 is open (`c_fstat(2, ...) == 0`) but fd 0 (stdin) or fd 1 (stdout) is closed, `c_open("/dev/null", O_WRONLY | O_CLOEXEC, 0)` returns `0` or `1`. Line 207 (`if null < 3 { _ = c_close(null); return {}, true }`) aborts redirection and returns `ok = true` (fail-open). Native calls then run with fd 2 unredirected, printing CoreGraphics diagnostics directly to stderr in violation of `design.md` §10.
  2. Line 193 (`if c_fstat(2, raw_data(st[:])) != 0 { return {}, true }`) treats every `fstat(2)` error as "fd 2 is closed" instead of only `EBADF` (`9` on Darwin); non-`EBADF` failures should fail closed (`return {}, false`), and `EINTR` should be retried.
  3. `c_open`, `c_dup`, and `c_dup2` have no `EINTR` retry loops, and `c_dup(2)` neither sets `FD_CLOEXEC` nor guarantees `saved >= 3` (if both fd 0 and fd 1 are closed, `dup(2)` would temporarily occupy fd 0 or fd 1).
- **Evidence (independently reproduced in `.raven/noko-pdfcli/review-probe.log`, Probe 1; also observed in coordinator `.raven/noko-pdfcli/co-check.log:78` and `.raven/noko-pdfcli/oracle/slot-{0,1}.log`):**
  - Default environment, closed stdin (`0<&-`) on synthetic `garbage.pdf`:
    - `rc=4`, `out=b''`, `shape_ok=False`
    - `err='CoreGraphics PDF has logged an error. Set environment variable "CG_PDF_VERBOSE" to learn more.\nnoko: error: not a readable PDF document\n'`
  - Default environment, closed stdout (`1>&-`) on synthetic `garbage.pdf`:
    - `rc=4`, `out=b''`, `shape_ok=False`
    - `err='CoreGraphics PDF has logged an error. Set environment variable "CG_PDF_VERBOSE" to learn more.\nnoko: error: not a readable PDF document\n'`
  - `CG_PDF_VERBOSE=1` with `0<&-`, `1>&-`, or both `0<&- 1>&-` on `garbage.pdf`:
    - `rc=4`, `shape_ok=False`
    - `err='failed to find start of cross-reference table.\nmissing or invalid cross-reference trailer.\npdf_reader *pdf_reader_create(CGPDFSource *) caught exception: ((xref.get()) is Nil) - pdf-reader.cpp : 36\nnoko: error: not a readable PDF document\n'`
- **Recommended fix (preserves approved contract):**
  1. Retry `c_fstat(2, ...)` on `EINTR`. If it fails with `EBADF` (`9`), return `{}, true`; on any other error, return `{}, false` (fail closed).
  2. Save fd 2 with `fcntl(2, F_DUPFD_CLOEXEC, 3)` (`F_DUPFD_CLOEXEC = 67` on Darwin, retrying `EINTR`), guaranteeing `saved >= 3` and `FD_CLOEXEC` without touching fd 0 or fd 1. If `< 0`, return `{}, false`.
  3. Open `/dev/null` with `O_WRONLY | O_CLOEXEC` (retrying `EINTR`). Since `fstat(2)` succeeded, `null != 2`. Even if `null` is `0` or `1`, immediately `dup2(null, 2)` (retrying `EINTR`) and `close(null)`, which restores closed slot 0 or 1 before any native code executes. On `open` or `dup2` failure, close `saved` (and `null` if open) and return `{}, false`.
  4. In `quiet_end`, retry `c_dup2(q.saved, 2)` on `EINTR` before closing `q.saved`.

---

### P1 (Important): `tests/check.py` misses real closed-fd (`EBADF`) cases and leaks `WORK` directories

- **Location:** `odin/pdfcli/tests/check.py:36, 245-261, 440-476` (and `odin/pdfcli/tests.md:29, 63-65`)
- **Issues:**
  1. **Broken pipe vs. closed fd:** `close_stdout` and `close_stderr` in `tests/check.py` create a broken pipe (`dead_pipe()`, where the fd is still open in the child and `write` gets `EPIPE`). They never actually close fd 0, fd 1, or fd 2 (`EBADF`), which is why `check.py` reported 0 failures despite the P0 bug.
  2. **Leaked fixture work directories:** `WORK = Path(tempfile.mkdtemp(prefix=f"check-{MARKER}-", dir=BASE))` (containing 64 MiB `edge.pdf`, 64 MiB+1 `big.pdf`, FIFO, socket, and `0o555` directories) is never removed at exit (`shutil.rmtree` is absent; only `RUN_TMP.cleanup()` is called). Seven stale `check-SYNTHETIC-PDF-MARKER-*` directories currently remain in `.raven/noko-pdfcli/`. Furthermore, the `chmod` restoration and `RUN_TMP.cleanup()` at lines 467-471 are not wrapped in `try ... finally`, so an exception leaves mode-555 directories behind. This contradicts `tests.md:29` ("The directory is removed on exit").
- **Recommended fix:**
  1. Add real closed-descriptor tests (`os.close(0)`, `os.close(1)`, `os.close(0); os.close(1)`, and `os.close(2)` via `preexec_fn`) against `GARBAGE` (both default env and `CG_PDF_VERBOSE=1`) and `DOC`, asserting fixed stderr shape and no `CoreGraphics`/`CGPDF`/`pdf_reader` output, while keeping the existing broken-pipe (`EPIPE`) checks.
  2. Wrap the test body in `try ... finally` to restore permissions, close `sock`, remove `WORK` (`shutil.rmtree(WORK)`), and call `RUN_TMP.cleanup()`. Update `tests.md` and `implementation.md` to reflect the fix accurately.

---

### P2 (Minor / Hygiene)

1. **`native_close` omits `NS.scoped_autoreleasepool()` (`odin/pdfcli/native_darwin.odin:175-182`):**
   `design.md` §7.2 states "Every native call runs inside `NS.scoped_autoreleasepool()`". `native_load`, `native_geometry`, and `native_text` each open a scoped pool, but `native_close` invokes `obj_release(doc.kit)` (`-[PDFDocument release]`) without one. Adding `NS.scoped_autoreleasepool()` to `native_close` ensures any Objective-C objects autoreleased during `PDFDocument` deallocation are drained promptly in `odin test` or future in-process callers.
2. **Non-variadic `open$NOCANCEL` binding (`odin/pdfcli/host_darwin.odin:73-74`):**
   `c_open` declares `open$NOCANCEL :: proc(path: cstring, flags: c.int, mode: c.int) -> c.int`. On Darwin arm64, libc's `open` family is variadic (`...`) for the optional `mode` parameter. This is safe today only because `O_CREAT` is never passed (so the 3rd argument is unread). Dropping the unused `mode` parameter (`proc(path: cstring, flags: c.int) -> c.int`) or explicitly commenting that `O_CREAT` must never be passed avoids an arm64 variadic ABI hazard if reused.
3. **Replay `render_spec` renders `{lo: 0, hi: 0}` as `"0-"` instead of `"0"` (`odin/pdfcli/replay/main.odin:381-388`):**
   Because `if it.hi == 0` precedes `else if it.hi != it.lo`, `SP_ZERO` (`{lo: 0, hi: 0}`) is formatted as `"0-"` rather than `"0"`. Both produce `Pages_Invalid` in model and production, so replay soundness is unaffected, and `"0"` is directly covered by `pdfcli_test.odin` and `tests/check.py`.
4. **Documentation lag (`odin/pdfcli/implementation.md:116-117`, `odin/pdfcli/tests.md:29, 97-101`):**
   `implementation.md` still says the `max_fds=4` change has not been compiled or run (it has since passed in `co-check.log` and independent probes), and `tests.md` states `WORK` is removed on exit. Update once P0 and P1 are fixed.

---

## Detailed Audit by Review Area

### 1. Ownership & Dependency Isolation — PASS
- **Snapshot allocation:** `host_snapshot` allocates one `size + 1` buffer returned in `Snapshot.backing` with `Snapshot.bytes = buf[:size]`. `release_snapshot` in `run.odin:37-43` frees `backing` (exact original size) once right after `host.load` returns (or right after `machine_snapshot` rejects an `Ok` snapshot), before any page call. Tested by `test_execute_frees_exact_sizes` and tracking allocator (`leaks=0 bad_frees=0`).
- **Native handles:** `native_load` releases partial handles (`cg`, `provider`, `data`, `kit`) on every non-`Ok` path and returns zero `Doc`. `execute` calls `host.close(&doc)` exactly once iff `facts.status == .Ok`, after rendering and before any stdout/stderr write, matching `P11_cleanup`. (`native_close` autorelease pool noted as P2.1.)
- **Package & binary dependencies:**
  - `deps.py odin/pdfcli --require odin/cliargs --forbid odin/aicli --forbid odin/adapter --forbid vendor/miko` -> `odin/cliargs`, `odin/pdfcli` (exit 0).
  - `deps.py odin/cmd/noko --require odin/aicli --require odin/pdfcli --require odin/cliargs` -> clean (exit 0).
  - `otool -L .raven/bin/noko` links only `/usr/lib/libobjc.A.dylib`, `/usr/lib/libSystem.B.dylib`, and system frameworks `CoreFoundation`, `CoreGraphics`, `Foundation`, `PDFKit` (zero third-party or runtime dependencies).
  - `git status --short -- odin/` confirms no existing Odin packages were modified; only `odin/cmd/` and `odin/pdfcli/` were added.

### 2. Path, File & Descriptor Semantics — FAIL (due to P0 `quiet_begin`)
- **Pure pre-I/O validation:** `decide.odin` validates command routing, `cliargs.parse`, operand arity, empty/NUL/stdin (`-` even after `--`), 1023-byte path cap, URL prefix (`ALPHA *(ALPHA/DIGIT/"+"/"-"/".") "://"`), `--pages`, and `--max-text-bytes` before any syscall.
- **Darwin `struct stat` & flags:** Independently verified via `clang` against the macOS SDK on `arm64` (`.raven/noko-pdfcli/review-probe.log`, Probe 12): `sizeof(struct stat)=144`, `st_mode` offset `4` (size 2), `st_size` offset `96` (size 8), `sizeof(struct sigaction)=16`, `sa_mask` @ `8`, `sa_flags` @ `12`, and every `O_*`, `S_IF*`, `E*`, `SIGPIPE`, `POLLOUT` constant matches `host_darwin.odin`.
- **File corner cases verified live (Probe 5, Probe 7):**
  - Symlink leaf, dangling symlink (`dangling.pdf`), and parent symlink loop (`loopA/x.pdf`) -> exit 3 (`Not_Regular`).
  - Trailing slash on regular file (`simple.pdf/`) -> exit 7 (`Open_Failed`).
  - UTF-8 filename with Japanese and space (`確認 文件.pdf`) -> exit 0; invalid UTF-8 filename (`秘密.pdf`) -> exit 4 with `leak=False`.
  - `-- -` -> exit 2 (`File_Stdin`); `./https://example.invalid/a.pdf` -> exit 7 (treated as local path); 1023-byte name -> exit 7; 1024-byte name -> exit 2 (`File_Too_Long`).
  - Header `%PDF-` window: offsets 0, 512, 1019, 1023 -> exit 0; offset 1024 -> exit 4 (`Invalid_Pdf`).
- **Low `RLIMIT_NOFILE` (Probe 3, Probe 10):** `max_fds=4` fails closed (`rc=1`, `noko: error: out of memory`, fixed stderr shape, no native text); `max_fds=5, 6, 8` succeed cleanly (`rc=4` on `garbage.pdf`, `rc=0` on `simple.pdf`, no native text). `max_fds=3` aborts (`rc=-6`) inside macOS dyld before `main` (verified identical on `/usr/bin/true`).
- **Closed descriptors (Probe 1, Probe 2):** Closed fd 2 works cleanly (`rc=4` on garbage, `rc=0` on valid). Closed fd 0 or fd 1 with open fd 2 **fails P0** on `garbage.pdf` (raw CoreGraphics stderr leaked).

### 3. JSON, UTF-8 & Geometry — PASS
- **Escaping & UTF-8 (Probe 6):** Synthetic Type0/ToUnicode PDF containing Japanese `日` (`U+65E5`), `U+2028`, `U+2029`, `U+0001`, astral emoji `😀` (`U+1F600`, UTF-16 surrogate pair `D83D DE00`), and `U+007F` produced exact single-line JSON with raw UTF-8 for `日` (`\xe6\x97\xa5`) and `😀` (`\xf0\x9f\x98\x80`), `\u2028`, `\u2029`, `\u0001`, `\u007f`, and `bytes: 15`.
- **Budget edge `room == 0` (Probe 6):** Setting `--max-text-bytes 15` (exact size of page 1) over `[page1(15B), page2(blank), page3("XYZ")]` emitted page 1 (`truncated: false`), page 2 (`bytes: 0, truncated: false, text: ""`), and page 3 (`bytes: 0, truncated: true, text: ""`, top-level `truncated: true`); selecting `--pages 1,2` emitted `truncated: false` everywhere, matching `design.md` §8.2.
- **Output bound math:** Verified worst-case lengths fit `output_limit` (`Info`: 66 <= 256; `Pages`: `77 + 70*selected <= 256 + 96*selected`; `Text`: `139 + 61*selected + 6*textBytes <= 256 + 96*selected + 6*maxTextBytes`).
- **Geometry (Probe 4):** Zero-page PDF -> exit 4; `/Rotate 45` -> exit 4; `/Rotate -90` -> `rotation: 270` with swapped `100 x 200`; `/Rotate 720` -> `rotation: 0`; fractional A4 `595.2756 x 841.8898` -> `595.276 x 841.89`; disjoint crop falls back to media; oversized crop clips to media; `> 1,000,000 pt`, `0.0004 pt`, and zero-width media -> exit 4; inverted `[200 100 0 0]` normalized by CoreGraphics -> `200 x 100`.

### 4. Selected Pages & Overflow — PASS
- `select.odin` enforces 1..6 digits, no leading zero, `1..=100_000` (intermediate values `< 10^6`, no `u32` overflow), max 32 items / 512 bytes, `Pages_Invalid` before `Pages_Duplicate`, pairwise disjointness with open end `N-` treated as `N..=100_000` (no merging/dropping/repeating), written order preserved, never expanded to a slice (`selected_page` iterates ranges), max 10,000 selected pages (`resolve` total bounded by `32 * 100_000`).
- `pdfcli_test.odin` includes the exhaustive 97,656-string differential test (lengths 0..7 over `{'1','2','0','-',','}`) against an independent split-based reference.

### 5. Replay & Proof Correspondence — PASS
- **Digest verification:** All 16 implementation/test/model/replay files match the SHA-256 digests in `.raven/noko-pdfcli/co-check.log`, and `odin/pdfcli/proofs/Pdfcli.lean` matches `.raven/noko-pdfcli/co-proof.log` (`2e9cfb12e335d1cbe6fceb5f8e64100e83d9915b6d92a4a6a5f86914dfa55267`, `1217 declarations, 479 theorems, only propext/Classical.choice/Quot.sound`, `exit 0`).
- **Code-to-proof alignment:** `exit_code`, `usage_stop`, `read_page`, `parse_text_limit`, `parse_pages`, `resolve`, `machine_*`, `execute` (`run.odin`), and `take_utf8` match their Lean definitions in `Pdfcli.lean` 1-to-1.
- **Replay audit (`replay/main.odin`):** Imports `../../../vendor/raven/quint-odin`; decodes `inp` independently of `Expected`; never writes expected fields into `State` or chooses actual outputs from expected; runs production `pdfcli.decide`, `machine_*`, `machine_exit`, and `selected_page`; checks all 17 observables (`phase`, `stop`, `exitCode`, `stdout`, `command`, `opens`, `loads`, `publications`, `faults`, `pageCount`, `selected`, `selFirst`, `selSum`, `code`, `reqOk`, `maxTextBytes`, `file_equal`); never echoes arbitrary ITF strings.
- **Independent replay verification (Probe 8, Probe 11):**
  - `.raven/noko-pdfcli/oracle/replay` on `success_run.itf.json`: `rc=0`, `Replayed 1 traces (pdfcli) leaks=0 bad_frees=0`.
  - Mutating final `publications` (`1 -> 0`): `rc=1`, prints `STATE_MISMATCH` and `field publications: expected 0 actual 1`.
  - `odin/pdfcli/tests/invalid/marker.itf.json`: `rc=1`, `kind DECODE`, `has_marker=False` (`SYNTHETIC-CLI-MARKER` never echoed).

### 6. Prompt-Free Native Operations & Failure Isolation — PASS (except P0 stderr leak on closed fd 0/1)
- `nm -u .raven/bin/noko` confirms only the approved read-only CoreFoundation / CoreGraphics / PDFKit symbols are linked (`CFDataCreate`, `CGDataProviderCreateWithCFData`, `CGPDFDocumentCreateWithProvider`, `CGPDFDocumentIsEncrypted`, `CGPDFDocumentGetVersion`, `CGPDFDocumentGetNumberOfPages`, `CGPDFDocumentGetPage`, `CGPDFPageGetBoxRect`, `CGPDFPageGetRotationAngle`, `PDFDocument` `alloc`/`initWithData:`/`isLocked`/`pageCount`/`pageAtIndex:`/`release`, `PDFPage` `string`, `NSString` `length`/`getCharacters:range:`).
- Zero password/unlock, write, URL, Vision, drawing, or content-stream scanner bindings. Encrypted PDFs (both empty and non-empty user password) exit 6 with empty stdout on all three commands.
- No partial result is ever written to stdout before full validation and rendering succeed.

### 7. Preservation of `ai run` and Top-Level CLI — PASS
- `odin/cmd/noko/main.odin` (36 lines) routes only byte-exact `args[1] == "pdf"` to `pdfcli.process_main(args[2:])` and delegates all other invocations unchanged to `aicli.process_main(args)`.
- Guards `len(args) > 0` before slicing `args[1:]` (R9).
- Appends the single `DISCOVERY` suffix only when `code == 0` and `aicli.decide(tail, items[:]).kind == .Help`; `noko --version`, `noko ai run`, and error paths emit zero extra bytes.
- Verified live (Probe 9) and confirmed by `co-check.log` (`odin/aicli/tests/check.py`: `checked 571 conditions, 0 failures`).

---

## Verification Evidence

| Check | Command / Source | Log Path | Exit / Result |
| --- | --- | --- | --- |
| Source & proof SHA-256 match | `shasum -a 256` vs. `co-check.log` & `co-proof.log` | `.raven/noko-pdfcli/co-check.log`, `.raven/noko-pdfcli/co-proof.log` | exit 0 (17/17 hashes identical) |
| Coordinator Lean proof audit | `mise exec -- .raven/raven lean prove odin/pdfcli/proofs/Pdfcli.lean` | `.raven/noko-pdfcli/co-proof.log` | exit 0 (`1217 declarations, 479 theorems`, standard axioms only) |
| Coordinator focused suite | 34 package tests, 43 Quint `*_run`, 43 replay + 2 mutations, `pdfcli/tests/check.py` (787), `aicli/tests/check.py` (571) | `.raven/noko-pdfcli/co-check.log` | All passed; line 78 logs coordinator's closed-fd §10 finding (`oracle/slot-{0,1}.log`) |
| Coordinator full gate (in progress during review) | Observed `test:pdfcli` 43 scenarios + replay + mutation pass | `.raven/noko-pdfcli/gate.log` | Running separately under coordinator; not duplicated |
| Dependency & symbol isolation | `deps.py` on `odin/pdfcli` & `odin/cmd/noko`; `otool -L` & `nm -u` on `.raven/bin/noko` | Foreground review run | exit 0 (clean boundaries, system frameworks only) |
| Independent focused corner-case probes (Probes 1–12) | Synthetic F1 PDFs, closed fd 0/1/2, `RLIMIT_NOFILE` 3..8, geometry, header window 0..1024, UTF-8/escaping/astral/`room==0`, symlinks/UTF-8 paths, replay mutation & marker, `noko` CLI preservation, Darwin SDK ABI check | `.raven/noko-pdfcli/review-probe.log` | Probe script exit 0; **Probe 1 reproduced P0 (`shape_ok=False` on closed fd 0 and closed fd 1)**; Probes 2–12 passed |

---

## Honest Limitations

- **Native parser CPU and private memory:** CoreGraphics and PDFKit run in-process without a deadline, worker process, or sandbox. Crafted PDFs can consume unbounded CPU time or private framework memory (decompressed streams, fonts, full page `NSString` prior to the bounded `room + 2` UTF-16 copy), and a framework crash terminates the process by signal rather than a contract exit code.
- **Peak memory during load:** `CFDataCreate` copies the snapshot bytes before `release_snapshot` frees the Odin buffer, so two copies of up to 64 MiB can briefly coexist.
- **Filesystem & OS boundaries:** `Input_Changed` detects size changes during reading, not same-size concurrent overwrites; a stalled network mount can block `read`; `RLIMIT_NOFILE=3` aborts in macOS dyld before `main` runs; ABI verification covers `arm64` on this host only (`fstat$INODE64` on `x86_64` was not executed here).
- **No OCR / synthetic fixtures only:** Scanned pages without a text layer return `"text":""`. All tests use synthetic offline PDFs; no real-world samples or live providers were used.
- **Full gate not duplicated:** Per workflow instructions, the coordinator runs the complete `test:pdfcli` gate (debug + speed + 100-trace simulation) in `.raven/noko-pdfcli/gate.log`; this review relied on `co-check.log`, `co-proof.log`, static/ABI inspection, and focused independent probes against `.raven/bin/noko` and `.raven/noko-pdfcli/oracle/replay`.
