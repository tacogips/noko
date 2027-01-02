# Terminal draft admission and worker ownership

First design for the combined terminal owner at `8560d038`. Implementation
waits for explicit Neon approval. The checks below are acceptance criteria.
No verification result is claimed.

## Evidence and limits

At `a5e62e1a`, Rust `crates/tui/noko-tui/src/shell.rs` pushed characters
and popped one scalar. Its sibling `app_tests.rs` checks Ctrl-C while
editing. In `src/commands/tui.rs` refresh can disconnect and cancellation
has a separate result. The adjacent `tui/busy_turn_test.rs` checks durable
intent during a blocked call. It does not establish worker termination.

Keep [terminal input](noko-terminal-input.md) and
[local control](noko-terminal-control.md) in force, including local busy
refusal, target pinning, bounded reconnect and no resend after uncertain
cancel. Keep the CLI dispatch, public APIs, package guards, Hako SQLite
and odin-graphql pins unchanged. No Turso, service join or vendor edits.

## One atomic edit

The release failed `tests/terminal_input/consumer/consumer_test.odin`
lines 79–86 for a lone combining acute in both input paths. Preserve that
test unchanged. The bounded Quint model already requires a preceding base.
The width and byte checks in `clusters_ok` cannot establish that fact.

* Keep one private admission path in pure `terminalinput` for a completed
  typed scalar and a complete unpoisoned edit paste. Check remaining
  capacity before addition. Form the exact old draft plus incoming bytes
  in bounded local storage. Validate the whole candidate before copying
  any bytes back. Empty paste remains a no-op. Borrowed draft views expire
  on mutation.
* Require valid UTF-8 and retain the control and format exclusions. Use
  the pinned Unicode general categories and existing extended grapheme
  iterator. Reject any cluster beginning with a Mark (Mn, Mc or Me),
  even if assigned positive width. Allow marks attached to an admitted
  base across reads, scalar events and paste boundaries. Never classify
  the paste alone for attachment. No character exceptions, new range
  tables, normalization or second segmenter.
* Keep the 256-byte draft limit and Neko's 32-byte and one or two column
  limits per cluster. Backspace removes the last whole cluster. Both
  footers keep the longest whole suffix fitting the available columns.
  Exact fits count. Resize and redraw preserve input.
* Refusal preserves draft storage, length, focus and selection. Only
  decoding, framing, notice and redraw bookkeeping may change in the
  editor. Keep typed rejection, full and paste rejection distinct.
  Consume a failed continuation and drain a rejected frame as before.
  Emit no find, submit, movement, refresh, quit or control shortcut.
  Preserve prompt disturbance and fail-closed deadlines. Only a fresh
  eligible input can act.

## Darwin adapter

Keep policy in `tuicontrol` and resources in `tui`. In both painters give
the cause and assembled statistics line independent stack buffers. Bound
each by the longest enum spelling, fixed text and maximum printed field
widths it holds. Check these bounds with maximal values before viewport
clipping. Remove the split at 128. Preserve each mode's wording, shared
receipt formatter, footer and prompt visibility rule.

After dispatch strip the exact mode token once. One private parser for
both callers consumes exactly `--profile-dir DIR --profile NAME --run-id ID`
in order and returns a borrowed `Selection` with canonical numeric ID.
Keep caller-specific checks separate. Control rejects missing, empty or
dash-led values and invalid locators before terminal and profile checks.
Keep control usage and exit 2, terminal failure and exit 1, then reload
diagnostics and reason exits in that order. Preserve the private worker's
path bound, FIFO checks, silent usage failures and subsequent profile
admission. Keep misplaced control flags out of snapshot dispatch. Preserve
help, plain output and status errors.

The private launcher in `odin/workerhost/sys_darwin.odin` requires a slot
directory and lock descriptor. Its protocol cannot serve this worker.
Use typed Darwin `posix_spawn` actions with `POSIX_SPAWN_CLOEXEC_DEFAULT`
in the adapter. Use platform FD, PID and C types with checked conversions.

1. Prepare the same executable, exact private argv and empty environment
   in the parent. Check path and string allocation. Release owned storage
   after spawn returns. Create two pipes and protect parent ends against
   exec. Duplicate both child sources with `F_DUPFD_CLOEXEC` above the
   highest protocol target before remapping. Let the kernel choose free
   slots. Never overwrite parent descriptors or scan to a guessed limit.
2. Open null standard streams by action and duplicate only command read
   to `WORKER_IN` (3) and reply write to `WORKER_OUT` (4). No inherited
   extras, child-side application code before exec, terminal use or
   fallback. Check every setup and spawn result. Destroy initialized
   action and attribute objects and close all temporary ends on every path.
3. Publish one positive owned PID, command writer and reply reader only
   on success. Preserve frame layout and generation checks. Before spawn
   failure returns, release every acquired resource. After child creation
   every failure owns retirement until reaped. Send launch or transport
   loss through the existing Lost transition. Never overlap replacements.
   Close both ends once, clear partial frames, respect existing grace and
   cancel budgets, retry interrupted waits and kill only a still-owned
   positive PID if necessary. Check final wait, never signal after loss
   of ownership and surface cleanup errors. Restore terminal modes before
   final waiting. Repeated retirement is inert.

## Acceptance after approval

* Extend `TerminalInput.lean` beside the arithmetic results. Model joined
  segmentation as a supplied partition covering the candidate bytes.
  Define admission by remaining capacity, valid text and a fold checking
  every nonempty cluster's initial category, width and size. Prove the
  fold equivalent to the universal predicate. Prove success commits
  exactly the bounded concatenation, a leading mark forces refusal and
  refusal preserves the draft and emits no command. Include the passing
  attached case under valid joined bounds. Retain the recovery proof.
  Require warning-free Raven Lean with no holes or added axioms. Unicode
  tables, segmentation, Odin and OS cleanup remain native obligations.
* Keep `marks_run`, seeded checks and all existing mutants. Add named
  deterministic Quint runs for split typed and framed orphan refusal,
  attachment across a paste boundary, erase and the next independent key.
  Cover start loss, retirement and replacement through the control model.
  Record init and each operation with all inputs. Replay ITF inputs alone
  through the production session and `tuicontrol.step`. Compare every
  observable initially and after each step including notices, draft,
  selection, effects and generation where applicable. In a private copy
  remove the leading-mark guard. Require clean replay to pass and the
  compiled mutant to diverge first on the predicted refusal step and
  field. Build failure or empty traces cannot count.
* Add external native consumer cases for multiple mark categories,
  orphan followed by a base in one paste, typed and pasted attachment,
  every byte split, malformed continuations, framed command bytes,
  exact and over limits, CJK, deletion and narrow column redraw.
  Assert unchanged state and absent actions at refusal. Exercise both
  real CLI modes on private headless PTYs, redirected status and exact
  stdout, stderr and exits for reordered, duplicate, missing, extra,
  invalid and valid arguments including the private entry.
* Exercise the actual launcher with isolated synthetic workers. Force
  target collisions, occupied 100 and 101 and inheritable sentinels above
  255. Inspect the child descriptor set, directions, null streams and
  environment, verify parent sentinels survive and exchange real frames.
  Force partial setup failure, spawn refusal, broken send, short reply,
  stalled exit, replacement and normal quit. Check descriptor baseline,
  exact PID reaped with no waitable child, no stale reply or repeated
  cancel, and PTY restoration. Keep fault injection test-only.
* Run native checks in checked and optimized modes with bad memory fatal.
  Keep import, privacy, count and linked dependency checks. Increase
  counts only for added cases. Keep all tasks and reach new checks through
  `mise run test`. Verification owns the scope checks and
  `verify:terminal-input`, `verify:terminal-control` and `test:tui`.
  Use pinned mise, private build-root runs and `.raven` artifacts only.
  Keep restrictions intact. Record final exits and complete log paths.
  Missing evidence leaves the gate open. The coordinator owns integration.

Neon reviews hardcoding, readability, product behavior and proof and test
integrity. Report remaining gaps separately from the P0/P1 verdict.
