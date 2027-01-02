# Tests, round 2

`tests/check.py` (same direct executable, offline, single absolute binary path):

- **Real closed descriptors.** `run(..., closed_fds=...)` closes descriptors in
  the child with `os.close` (EBADF, not the earlier broken pipe). Every subset
  of {0, 1, 2} x {garbage.pdf, doc.pdf} x `CG_PDF_VERBOSE` unset/1 asserts: no
  signal death, exit code (4 for garbage, 0 for the valid file, 1 when stdout is
  closed), stderr matching the fixed `noko:` shape, no `CoreGraphics`/`CGPDF`/
  `xref` text, stdout only on success. The existing broken-pipe and `max_fds=4`
  checks stay.
- **Cleanup.** An `atexit` handler restores fixture permissions, closes the
  socket, removes this run's `check-SYNTHETIC-PDF-MARKER-*` directory and its
  private temporary directory under `~/.builds/odin/noko/tmp`. It runs on
  failure and exceptions too. Stale directories from earlier runs are left
  alone.

Result: see `co-check-r2.log` (947 checks, 0 failures, work directory removed).
Not covered: EINTR retry paths (no signal injection) and non-arm64 ABI.
