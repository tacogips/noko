# Implementation, round 2 (corrective pass)

Date: 2026-12-15. Scope: findings P0, P1 and P2 of `review.md`, plus the
closed-descriptor leak recorded in `.raven/noko-pdfcli/oracle/red.log`. Design,
design review, proof, `review.md` and the historical implementation notes are
unchanged (errata appended to `implementation.md` and `tests.md` only).

## Changes

- **P0, `host_darwin.odin` `quiet_begin`.** The `null < 3` early return is gone.
  Descriptor 2 is redirected to `/dev/null` whenever it is open, whatever the
  state of descriptors 0 and 1. A temporary `/dev/null` or saved descriptor may
  take the slot of a closed 0 or 1 during the native call; both are closed on
  every failure path and in `quiet_end`, so closed descriptors end closed.
  `fstat` on descriptor 2 retries only `EINTR`; `EBADF` means "stderr closed,
  nothing to silence" (ok); any other error fails closed (`ok = false`, the
  native call is refused). `open("/dev/null")` and `dup2` also retry `EINTR`.
- **fstat EINTR.** `host_snapshot` uses the same `fstat_retry`.
- **P2 C ABI.** `c_open` no longer declares a `mode` argument (libc `open` is
  variadic; `O_CREAT` is never passed).
- **P2 autorelease.** `native_close` runs inside `NS.scoped_autoreleasepool()`.
- **P2 replay.** `render_spec` renders `{lo: 0, hi: 0}` as `0`, not `0-`.
- **P1 tests.** See `tests-r2.md`.

## Evidence

Read from `.raven/noko-pdfcli/co-check-r2.log` (coordinator run, refreshed at
12:23 JST after these edits): 43 Odin tests passing, 43 traces replayed with
`leaks=0 bad_frees=0`, both mutated traces rejected, `descriptor cases 16
failures 0`, 40 offline PDF probes passed, `947 checks, 0 failures`, `ok`; the
run's work directory no longer exists afterwards. I ran no build or test
myself (the shell was restricted); the log is the only evidence.

## Limits

- While descriptor 2 is redirected, a closed descriptor 0 or 1 can briefly be
  occupied by a private descriptor. The process is single threaded.
- If `/dev/null` cannot be opened or `dup`/`dup2` fails while stderr is open,
  the document is refused rather than parsed.
- Native parser CPU and private allocations remain outside the byte caps.
- The replay `render_spec` change is covered only by the replay run above.
