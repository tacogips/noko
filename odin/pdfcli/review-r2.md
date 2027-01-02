# Implementation Review (Round 2): `odin/pdfcli` and `odin/cmd/noko`

**Verdict: APPROVED**

**Reviewer:** Gemini 4 Neon (independent Round 2 implementation review, Riela workflow `noko-pdfcli-session-16`)
**Scope reviewed:** Round 2 corrective changes in `odin/pdfcli/` and unchanged `odin/cmd/noko/main.odin`, verified against `odin/pdfcli/review.md`, `.raven/noko-pdfcli/oracle/red.log`, `.raven/noko-pdfcli/co-check-r2.log`, approved `odin/pdfcli/design.md`, `odin/pdfcli/design-review.md` (`APPROVED`), `odin/pdfcli/proofs/Pdfcli.lean`, and `odin/pdfcli/pdfcli.qnt`.
**Files modified by this review:** `odin/pdfcli/review-r2.md` only.

## Executive Summary

All blocking (`P0`), important (`P1`), and minor (`P2`) findings from Round 1 (`odin/pdfcli/review.md`) and the coordinator's closed-descriptor failure (`.raven/noko-pdfcli/oracle/red.log`) are resolved cleanly within the approved contract. No approved design, proof, model, or existing Odin package file was modified; only four source/test files (`host_darwin.odin`, `native_darwin.odin`, `replay/main.odin`, `tests/check.py`) plus Round 2 implementation/test notes changed between Round 1 and Round 2.

Independent foreground compilation (`-debug` and `-o:speed` under `.raven/noko-pdfcli/review-r2/`), dependency/symbol inspection, package tests, replay + mutation checks, coordinator `descriptor.py`, `odin/pdfcli/tests/check.py` (pass and failure cleanup paths), `odin/aicli/tests/check.py`, and 600 independent closed-fd and `RLIMIT_NOFILE` corner-case probes all passed with **0 failures**.

---

## Resolution of Round 1 Findings & Coordinator `red.log`

### P0 (Previously Blocking) — RESOLVED
**Prior defect (`review.md` P0; `.raven/noko-pdfcli/oracle/red.log`):** `quiet_begin()` in `odin/pdfcli/host_darwin.odin` failed open when stdin (fd 0) or stdout (fd 1) was closed while stderr (fd 2) was open (`if null < 3`), allowing raw CoreGraphics stderr and C++ exception traces to leak (`descriptor cases 16 failures 3` in `red.log`). `fstat(2)` also treated all non-zero errors as a closed fd and lacked `EINTR` retry.

- **Changes verified (`odin/pdfcli/host_darwin.odin:196-256`):**
  - Removed the `null < 3` fail-open bypass. Descriptor 2 is silenced whenever `fstat_retry(2, ...)` succeeds, regardless of fd 0 / fd 1 state.
  - Added `fstat_retry` (retrying `EINTR` only) and checked `c_errno_loc()^ == EBADF` (`9`) to permit unsilenced execution solely when fd 2 is genuinely closed; any other `fstat` error fails closed (`ok = false`). (`host_snapshot` also now uses `fstat_retry`.)
  - Added `EINTR` retry loops for `c_open("/dev/null", O_WRONLY | O_CLOEXEC)` and `dup2_retry` in both `quiet_begin` and `quiet_end`. Every error path closes acquired temporary descriptors and returns `ok = false`.
- **Independent evidence:**
  - Coordinator `oracle/descriptor.py` run independently on fresh `noko-debug` and `noko-speed` (`.raven/noko-pdfcli/review-r2-core.log`): `descriptor cases 16 failures 0` on both binaries (resolving all 3 failures in `oracle/red.log`).
  - Independent Probe 1 (`.raven/noko-pdfcli/review-r2-probe.log`): **480 runs, 0 failures** across all 8 subsets of closed `{0, 1, 2}` × `{info, pages, text}` × `{doc.pdf, garbage.pdf, locked.pdf, open.pdf, bad_rot.pdf}` × `{default env, CG_PDF_VERBOSE=1}` × `{noko-debug, noko-speed}` — exercising `host_load`, `host_geometry`, `host_text`, and `host_close` under every descriptor state with exact exit codes, fixed `noko:` stderr shape, zero native tokens, and clean stdout discipline.
  - Independent Probe 3 (`.raven/noko-pdfcli/review-r2-probe.log`): **120 runs, 0 failures** across `RLIMIT_NOFILE` ∈ `{4, 5, 6, 8}` × `closed_fds` ∈ `{(), (0,), (1,), (2,), (0, 1)}` × `{info, pages, text}` × `{doc.pdf, garbage.pdf}` with `CG_PDF_VERBOSE=1`. When `max_fds=4` and fds `{0, 1, 2}` are open, both `doc` and `garbage` fail closed (`rc=1`, fixed stderr shape, zero native text); when fd 0 or fd 2 is closed at `max_fds=4`, execution completes cleanly without leaking native diagnostics.

### P1 (Previously Important) — RESOLVED
**Prior defect (`review.md` P1):** `odin/pdfcli/tests/check.py` only tested broken pipes (`EPIPE`), not actually closed descriptors (`EBADF`), and leaked its `.raven/noko-pdfcli/check-SYNTHETIC-PDF-MARKER-*` work directory on exit.

- **Changes verified (`odin/pdfcli/tests/check.py:69-85, 266-303, 489-504`):**
  - `run(..., closed_fds=...)` closes descriptors in the child via `os.close(fd)` in `preexec_fn`, testing all 8 subsets of `{0, 1, 2}` × `{garbage.pdf, doc.pdf}` × `CG_PDF_VERBOSE` off/on (increasing total checks from 787 to 947 while retaining the `EPIPE` and `max_fds=4` checks).
  - Registered an `atexit` `cleanup()` handler that closes `sock`, restores modes on `FX`, `FX/realdir`, and `FX/noread.pdf`, deletes `WORK` (`shutil.rmtree(WORK, ignore_errors=True)`), and calls `RUN_TMP.cleanup()`.
- **Independent evidence:**
  - Verified `.raven/noko-pdfcli/check-SYNTHETIC-PDF-MARKER-gdvxjtj2` from `co-check-r2.log:77` was removed after the coordinator run.
  - Independent Probe 4a (`.raven/noko-pdfcli/review-r2-probe.log`): `odin/pdfcli/tests/check.py` on fresh `noko-speed` exited 0 (`947 checks, 0 failures, 13.2s`) with **0** leaked `WORK` directories in `.raven/noko-pdfcli/` and **0** leaked `pdf-check-*` directories in `~/.builds/odin/noko/tmp`.
  - Independent Probe 4b (`.raven/noko-pdfcli/review-r2-probe.log`): Running `odin/pdfcli/tests/check.py` against a failing dummy binary (`exit 99`, causing `check.py` to terminate with exit 1) also left **0** leaked `WORK` directories and **0** leaked `pdf-check-*` directories.

### P2 (Previously Minor / Hygiene) — RESOLVED
1. **`native_close` autorelease pool (`odin/pdfcli/native_darwin.odin:176`):** Added `NS.scoped_autoreleasepool()`. Independently verified with `odin test odin/pdfcli -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (34/34 tests pass, 0 leaks, 0 bad frees).
2. **`c_open` C ABI (`odin/pdfcli/host_darwin.odin:75-77`):** Removed unused `mode` parameter from `open$NOCANCEL` binding with an explicit comment forbidding `O_CREAT` without a variadic-safe binding. Verified in both `-debug` and `-o:speed` arm64 builds.
3. **Replay `render_spec` `{lo: 0, hi: 0}` (`odin/pdfcli/replay/main.odin:383`):** Guarded open-range hyphen with `if it.hi == 0 && it.lo != 0`, so `{lo: 0, hi: 0}` formats as `"0"` instead of `"0-"`. Independently verified fresh `replay` binary on all 43 `*_run.itf.json` traces (`leaks=0 bad_frees=0`), mutated `publications` (`exit 1`, `STATE_MISMATCH`, `field publications: expected 0 actual 1`), and `odin/pdfcli/tests/invalid/marker.itf.json` (`exit 1`, `DECODE`, marker not echoed).
4. **Documentation lag:** `implementation.md` and `tests.md` append Round 2 errata referencing `implementation-r2.md` and `tests-r2.md`.

---

## Informational Notes (Non-Blocking)

1. **Transient fd 1 occupancy when both fd 0 and fd 1 are closed (`odin/pdfcli/host_darwin.odin:236`):** When both stdin (0) and stdout (1) are closed while stderr (2) is open, `c_open("/dev/null")` receives fd 0 and `c_dup(2)` temporarily places `saved` (duplicated original stderr, without `FD_CLOEXEC`) at fd 1 during the native call, closing it again in `quiet_end`. Using `fcntl(2, F_DUPFD_CLOEXEC, 3)` would keep `saved >= 3` and set `FD_CLOEXEC` without raising the minimum descriptor count at `max_fds=4`. Because the process is single-threaded, spawns no child processes, does not write to stdout during native calls, explicitly documents this behavior (`host_darwin.odin:186-189`, `implementation-r2.md:36-37`), and passed all 480 closed-fd runs cleanly, this is non-blocking.
2. **Narrative count typo (`odin/pdfcli/implementation-r2.md:28`):** Line 28 states "43 Odin tests passing", whereas `.raven/noko-pdfcli/co-check-r2.log:23,71` shows **34** Odin package tests and **43** Quint model scenarios. Documentation-only typo with no impact on code, proofs, or tests.

---

## Contract, Proof, Dependency & Integration Integrity

- **Exact digest match:** All 16 `.odin`/`.qnt`/`.py` source files match `.raven/noko-pdfcli/co-check-r2.log` SHA-256 digests verbatim. Only `host_darwin.odin`, `native_darwin.odin`, `replay/main.odin`, and `tests/check.py` changed relative to Round 1 (`co-check.log`).
- **Approved contract & Lean proof untouched:** `odin/pdfcli/design.md` (`1f9957fd...`), `odin/pdfcli/design-review.md` (`9849eb2a...`), `odin/pdfcli/proofs/Pdfcli.lean` (`2e9cfb12...`, matching `.raven/noko-pdfcli/co-proof.log`: `1217 declarations, 479 theorems`, only `propext`/`Classical.choice`/`Quot.sound`, `exit 0`), and `odin/pdfcli/pdfcli.qnt` (`14a744fc...`) are unchanged.
- **No existing Odin packages modified:** `git status --short -- odin/` confirms only `odin/cmd/` and `odin/pdfcli/` exist as additions under `odin/`.
- **Dependency & native symbol isolation (fresh `-o:speed` binary):**
  - `deps.py odin/pdfcli --require odin/cliargs --forbid odin/aicli --forbid odin/adapter --forbid vendor/miko` -> `odin/cliargs`, `odin/pdfcli` (exit 0).
  - `deps.py odin/cmd/noko --require odin/aicli --require odin/pdfcli --require odin/cliargs` -> clean (exit 0).
  - `otool -L .raven/noko-pdfcli/review-r2/noko-speed` links only `libobjc.A.dylib`, `libSystem.B.dylib`, and system frameworks `CoreFoundation`, `CoreGraphics`, `Foundation`, `PDFKit`.
  - `nm -u` confirms strictly read-only, prompt-free CoreGraphics/PDFKit APIs (no unlock, write, URL, OCR, or scanner bindings).
- **Preservation of `noko ai run`, `--version`, and top-level help:** `odin/cmd/noko/main.odin` is unchanged from Round 1 (`435b9e79...`), and `odin/aicli/tests/check.py` against freshly built `noko-speed` passed (`checked 571 conditions, 0 failures`).

---

## Verification Evidence

| Check | Command / Source | Log Path | Exit / Result |
| --- | --- | --- | --- |
| Source, contract & proof SHA-256 check | `shasum -a 256` vs. `co-check-r2.log` & `co-proof.log` | `.raven/noko-pdfcli/co-check-r2.log`, `.raven/noko-pdfcli/co-proof.log` | exit 0 (16/16 source hashes & 3/3 contract/proof hashes identical) |
| Coordinator Lean proof audit | `mise exec -- .raven/raven lean prove odin/pdfcli/proofs/Pdfcli.lean` | `.raven/noko-pdfcli/co-proof.log` | exit 0 (`1217 declarations, 479 theorems`, standard axioms only) |
| Coordinator Round 2 focused suite | 34 package tests, 43 Quint `*_run`, 43 replay + 2 mutations, `descriptor.py` (16/0), `inspect-pdf.py` (40 probes), `pdfcli/tests/check.py` (947/0, WORK removed), `aicli/tests/check.py` (571/0) | `.raven/noko-pdfcli/co-check-r2.log` | All passed, 0 failures |
| Coordinator full gate (observed running separately) | `mise run test` (`test:design-gate` passed including `Pdfcli.lean`, `test:pdfcli` started during review) | `.raven/noko-pdfcli/gate-r2.log` | Running under coordinator; not duplicated |
| Independent build, vet, deps & symbol audit | `odin check -vet`, `odin build` (`-debug`, `-o:speed`, `replay`), `deps.py`, `otool -L`, `nm -u` | `.raven/noko-pdfcli/review-r2/` build + foreground run | exit 0 (all builds & audits clean) |
| Independent package tests, replay, mutation, marker, `descriptor.py` (debug & speed), `aicli/tests/check.py` (speed) | Foreground run against `.raven/noko-pdfcli/review-r2/{noko-debug,noko-speed,replay}` | `.raven/noko-pdfcli/review-r2-core.log` | exit 0 (`34 tests` ok; `43 traces leaks=0 bad_frees=0`; `mut_rc=1` `STATE_MISMATCH` `field publications: expected 0 actual 1`; `mk_rc=1` `DECODE` marker not echoed; `descriptor cases 16 failures 0` ×2; `checked 571 conditions, 0 failures`) |
| Independent Round 2 corner-case & cleanup probes (Probes 1, 3, 4a, 4b) | 480 closed-fd runs (debug & speed, 3 cmds, 5 fixtures), 120 `RLIMIT_NOFILE`×closed-fd runs, `check.py` pass + failure-path cleanup check | `.raven/noko-pdfcli/review-r2-probe.log` | exit 0 (`TOTAL_FAILURES=0`; 0 leaked `WORK` or `pdf-check-*` dirs on both pass and failure) |

---

## Honest Limitations

- **Native parser CPU and private allocations:** CoreGraphics and PDFKit execute in-process with no deadline, worker process, or sandbox. Crafted PDFs can consume unbounded CPU time or private framework memory (decompressed streams, font tables, full page `NSString` before the bounded `room + 2` UTF-16 copy), and a native framework crash terminates the process by signal rather than a contract exit code.
- **Transient snapshot peak memory:** `CFDataCreate` copies snapshot bytes before `release_snapshot` frees the Odin buffer, so up to two copies (2 × 64 MiB max) can briefly coexist during load.
- **OS, ABI & signal boundaries:** `EINTR` retry loops in `fstat_retry`, `c_open`, and `dup2_retry` were verified by code inspection rather than live signal injection. ABI verification covers `arm64` macOS only (`fstat$INODE64` on `x86_64` was not executed here). `Input_Changed` detects size changes during read, not same-size concurrent overwrites; a stalled network mount can block `read`; `RLIMIT_NOFILE=3` aborts in macOS dyld before `main`.
- **Synthetic fixtures & full gate ownership:** All tests use synthetic offline PDFs (no OCR, no real-world documents, no live AI providers). Per workflow ownership, the coordinator's full `mise run test` gate (including 100-trace random simulation) is tracked in `.raven/noko-pdfcli/gate-r2.log` rather than duplicated here.
