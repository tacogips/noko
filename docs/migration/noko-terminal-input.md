# Terminal input for local status

First design. Implementation waits for explicit approval from read-only design review.

## Evidence and scope

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, the TUI app
entered raw alternate screen mode and restored it on exit. It routed key
presses through the shell after checking Ctrl-C. The shell accepted Rust
characters, popped a scalar on Backspace and supported focused plugin search.
The renderer showed the draft. App tests covered Ctrl-C while editing and
selection clamping. The supplied reducer only handled key presses. It gives
no evidence of bracketed paste handling or grapheme-safe deletion.

Scope `Tui.unicode` to editing and finding a receipt. Scope `Tui.paste` to
framed insertion. Today `odin/tui/status_darwin.odin` switches on each byte
of a 64-byte read. Pasted `jjrq` can move and quit. A split scalar never
becomes text. Keep the sole `odin/cmd/noko/main.odin` dispatch to
`tui.process_main` and the existing `tui --store ROOT --run-id ID` grammar.
Only read through `runhost.status_snapshot`. No store writes, command
submission, provider calls, remote chat, reconnect or run cancellation.
Search is session-local. Reject unsupported flags and durable requests with
usage and exit 2. Leave other operations, catalog spellings and proofs alone.

## Observable contract

- Keep browse keys j/k, r, q, Ctrl-C and Ctrl-D. Add `/ find` after the
  existing footer hints and in TUI help. Slash opens an empty `Find> `
  draft. Keep selection and scroll stable while editing except for normal
  viewport clamping. Treat printable keys including slash and j/k/r/q as
  text. Backspace or DEL removes one final extended grapheme if present.
  Ctrl-G cancels and clears. Show this binding in help. Unframed Ctrl-C
  still quits. Refuse Ctrl-D in edit. Ignore ordinary browse text.
- Only typed Enter in edit mode commits a nonempty draft. Search the full
  untruncated `Attempt …   …   rev …   … bytes` strings in snapshot order
  using the same formatter as paint. Fold fullwidth ASCII U+FF01 through
  U+FF5E by subtracting 0xFEE0 for comparison only. Use case-sensitive
  substring matching. Thus `Attempt ４` selects Attempt 4 even off screen.
  Keep original text for drawing. First hit sets the list index, clears
  the draft and returns to browse. Reveal it via Neko visible. Empty input,
  no receipts or no match keeps edit and selection with a short reason.
  Clear notices on the next edit. Never search hidden payloads.
- Paint the draft in the existing footer. Use pinned Neko grapheme widths
  and its 32-byte cell limit. Clip the prompt first, then show the longest
  contiguous suffix of whole clusters that fits. Accept equality. Never
  split a wide cell or detach a mark. Clear stale cells on shrink or erase.
  A missing footer hides the draft without consuming it. Preserve decoder,
  staged paste, focus, text and selection through repaint and resize.
  Keep the title at 1 by 8. Redirected output stays the same 80-column
  plain snapshot with all receipts, no prompt, input reads or mode bytes.

## Stream invariants

Consume bytes in order. Read boundaries have no meaning. At equal elapsed
time every partition gives the same decisions and final state. Separate
browse/edit focus from UTF-8 carry, marker prefix, paste and discard state.
Recognize exact ESC [ 200 ~ and ESC [ 201 ~ without spaces. Hold incomplete
prefixes across reads and idle polls. Reserve ESC for framing. Reject an
unknown escape, stray end or broken opening prefix as a protocol error.
Never replay its tail as keys. Use Ctrl-G for unambiguous cancellation.

- Bound draft and staged payload separately to 256 bytes each. Keep at
  most four scalar bytes and six marker bytes. Validate shortest-form UTF-8
  including scalar range and surrogate exclusion. Reject C0, DEL, C1,
  format controls and standalone zero-width clusters as text. Accept base
  plus combining marks, precomposed text and width-two CJK. Recheck the
  joined text against the pinned iterator. Require each cluster to occupy
  one or two columns and at most 32 bytes. Reject unsupported clusters
  explicitly. No normalization beyond the search fold.
- A start in either focus captures all bytes through the first exact end.
  No payload byte emits a key, refresh, quit, selection or commit. Browse
  paste is discarded with a notice. In edit, append once only at end if
  the entire payload and joined draft pass UTF-8 and control checks.
  Apply cluster checks to the joined draft so a pasted mark may complete
  a typed base. Empty edit paste does nothing.
  Overflow, nested start, embedded ESC, controls including CR/LF and
  Ctrl-C/D/G, or malformed text poison the whole paste. Drain with constant
  storage, retaining the longest suffix matching an end prefix. Preserve
  the old draft and show rejection. Resume on the next byte after end,
  even in the same read. Framing cannot authenticate a literal end marker
  or distinguish unframed clipboard input from typing.
- Refuse invalid typed text without changing the draft. Consume an invalid
  continuation with its failed scalar. Never dispatch it as a shortcut.
  Recognize framing even on ESC interrupting a scalar. Treat incomplete
  text at paste end as rejection. Bound any unfinished frame including
  discard to 4096 body bytes and five seconds from initial ESC. Apply the
  same deadline to pending typed scalars. Check monotonic time on reads
  and polls. Exceeding the drain bound or reaching the deadline fails the
  session closed with exit 1. Never fall back to browse on timeout.

## Ownership and integration

Add one pure `odin/terminalinput` package shared by TUI and external replay.
Expose caller-owned state, byte and elapsed-time transitions, a borrowed
display view, row matching and selection resolution. Keep decoder and
validation helpers private. Return explicit effects. The host resolves a
find synchronously before consuming another byte. Keep fixed buffers in
session state. Copy retained bytes. Views expire on mutation. Borrow one
formatted row only during comparison. Check additions against remaining
space using signed int locals before size_t conversion. Saturate counters.

Keep list, report, clock, Neko, terminal and effects in Darwin TUI. Poll
size on idle reads as today. After successful tty.open enable bracketed
paste with CSI ?2004h. Arm cleanup before the first mode write. Handle
short writes and EINTR. On every exit attempt CSI ?2004l before tty.close
even after partial enable. Always attempt screen, cursor and saved termios
restoration independently of disable success. Preserve open rollback.
Defer screen destruction. Size, allocation, read, draw, refresh, framing
or cleanup failure returns 1 with a bounded diagnostic and no input echo.
Normal quit returns 0 only after cleanup. A broken output channel can
prevent physical restoration. Report that failure. No vendor or gitlink edits.

## Acceptance after approval

Add only `verify:terminal-input` to the existing `tasks.test` dependencies.
Keep `test:tui` and every other gate. Follow the Raven builds run shell
with `noko:raven`, `verify:packages` and `build:hako-sqlite`. Preserve pinned
ODIN flags, Sonnet 5.6 and SQLite through Hako. No Turso. Fail on missing
tools, Darwin PTY support, empty witnesses or skipped checks.

1. Under `tests/terminal_input/` exercise the public API from a separate
   Odin package. Require private import probes to fail for the intended
   names. Use deps.py before and after integration. Require main through
   tui to terminalinput. Exclude tui, runhost, store, providers, vendor
   and test code from the pure package. Check direct imports and linked
   dependencies. Track leaks, invalid frees, failed resize rollback and
   repeated open/close. Vary receipt counts, order, revisions and attempts
   to catch canned rows and fixed indices.
2. Beside the package prove in warning-free Lean that an append of n bytes
   to u used bytes with u ≤ 256 fits iff n ≤ 256 − u. Prove accepted length
   is bounded and refusal preserves the draft. Prove the same remaining
   space comparison for whole clusters of width one or two, including
   equality. Run Raven Lean prove with no holes or added axioms. Mirror
   zero, exact, one-over and maximum cases in native tests. These arithmetic
   results do not verify segmentation, terminal IO or the Odin binary.
3. Check a bounded Quint model of focus, marker progress, scalar carry,
   draft, staging, poison, budget, deadline, viewport, selection, effects
   and exit. Assert no paste action dispatches keys and only a valid end
   appends atomically. Include resize, cancel, refusal and cleanup paths.
   Record init and each input in post-state. Run seeded invariants and
   named deterministic witnesses. Replay actual bytes, ticks and synthetic
   rows through production decisions from a separate consumer. Drive
   host-only cleanup decisions through the same TUI lifecycle with a
   recording sink. Keep terminal handles out of the pure package. Compare
   every observable initially and after each step. Keep expected fields
   out of inputs. Require targeted mutants for leaked q, early append,
   lost prefix on resize, exact-fit refusal and wrong selection to diverge
   at the intended step. Retain seed and failing ITF. Minimize confirmed
   regressions under tests. Keep generated traces private.
4. Build real `odin/cmd/noko` with `-vet -vet-packages:main,tui` in both
   `-debug` and `-o:speed`. Run unchanged `tests/tui.py` and focused headless
   slave PTYs for each. Reconstruct ANSI screen cells across differential
   frames with an independent oracle. Assert actual prompt, selection,
   scroll, trailing blanks and wide continuations. With `Find> ` and
   `e` plus U+0301 then `界`, expect both clusters at nine columns, only
   `界` at eight and neither at seven. Test backspace, precomposed é,
   isolated marks, malformed bytes, 256/257 bytes and long clusters.
   Resize through 1 by 8 and 12 by 80 mid-scalar and mid-marker.
5. Split both markers and multibyte text at every boundary in reducer
   tests. Include bytewise and coalesced streams. Fragment real PTY writes
   across polls. Prove pasted `/jjrq`, controls and escape sequences
   cannot act. Observe unchanged selection before typed Enter, a real
   fullwidth match after it, and rollback on Ctrl-G. Count refresh effects
   separately. Test poisoned drain, missing end with idle and continuous
   input, ordinary navigation, refresh, quit and Ctrl-C/D. Assert mode
   ordering and saved slave attributes after success and forced failure
   such as oversized resize. Inject partial enable, read, draw, refresh,
   disable and close failures at the host boundary. Check remaining cleanup
   attempts. Compare plain bytes, bad ID `01`, help, missing store and
   before/after workflow status. Check store write absence independently
   of identical status via read-only fixture access and file comparisons.

Resolve the quoted build root via `python3 -B scripts/odin_paths.py` before
changing HOME. Use private Raven runs under that checkout root. Separate
build, trace and scratch paths. Confine HOME, XDG, TMPDIR, TMP, TEMP and
databases to the run. Use only synthetic local fixtures, bounded waits
and owned child processes. Reap children and close descriptors on failure.
Remove only fixture-created paths. No GUI, network, live services, credentials
or user data. Report deterministic case counts, modes and witness results.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:terminal-input`. Record each exit status and
complete log path. An incomplete log leaves the gate open. The coordinator
runs integrated `mise run test`. No implementation or verification is
claimed by this design.
