# noko-tui-list: `noko tui` lists runs and opens one

Status: implemented, not verified. Slice N16. Base `a7b0d28`. Rust reference
`3c7ee38`, read with `git show`. Production code, tests, the Quint model and
`verify:tui-list` are written and pass the type check only. No build, test,
Quint run, mutant or PTY case has run, so N16 stays open. Two differences from
the text below: a failed allocation of the rows keeps the session open with the
warning of 5.3 (8.1 lists it under failures), and the empty-list text is not
shown while no scan has succeeded. The first scan is made before the first paint.

Decision by the owner: the terminal is the first screen. `noko tui` alone must
therefore work with only HOME set and must survive ordinary keys.

## 1. Verified gap

| Fact | Evidence |
| --- | --- |
| `noko tui` without operands is a usage error, exit 2 | `odin/tui/status_darwin.odin:88` `process_main` calls `host.status_snapshot(tail, ...)`; `odin/runhost/main_darwin.odin:183` returns 2 when parsing fails |
| One run can be shown only by `--store ROOT --run-id ID` | `odin/tui/status_darwin.odin:9` `HELP`, `odin/tui/session_darwin.odin` `watch` |
| Control needs a profile and a run ID | `odin/tui/control_darwin.odin:24`, `control_worker_darwin.odin` `parse_selection` |
| Runs of `noko run NAME` are in `~/.noko/nokoapp/runs/<N>`, one store root each | `odin/runhome/runhome_darwin.odin` `reserve`, `numbers`, `root` |
| Reading and classifying one such run already exists, private to one file | `odin/cmd/noko/default_session_darwin.odin:28` `Session_Row`, `:128` `session_row` |
| Reading a held run gives `busy` and no details | same procedure, `evidence.busy` |
| An arrow key or a lone Esc ends the program with exit 1 | `odin/terminalinput/terminalinput.odin` `marker_byte` (`Protocol`), `tick` (`Timeout`) |

The audit row N16 is correct. It names `tui` and `tuicontrol`; the key problem
also needs an addition to `odin/terminalinput`, which only the TUI uses.

### Rust behaviour and the differences

| Rust | Here | Why |
| --- | --- | --- |
| `noko tui` starts an embedded server and shows eight views (`src/commands/tui.rs`, `shell.rs` `VIEWS`) | Reads the run folders directly. Two screens: runs, one run | No server is needed to read. The other views are N58 and later |
| `views/workflows.rs` lists workflow definitions with ID, digest, versions and a diff | Lists runs with number, state, workflow ID and version | N16 asks for runs. Definitions stay with `noko workflow list` and `versions` |
| Refresh every 2 s and on `r` (`tui.rs`, `connect_socket`) | The same cadence. A 2 s poll rereads only runs that may still change by themselves (I5) | Reading a recorded run takes its owner lock for a moment. Doing that every 2 s to a waiting run could make `noko session resume N` fail with `busy` |
| Up and Down move, Enter selects, `q` and Esc quit, Ctrl-C quits (`shell.rs` `key`, `app.rs` `handle_event`) | Up, Down, `j`, `k`, Enter, `q`, Ctrl-C. Esc goes back or cancels a search, and does nothing in the list | A second Esc must not close the program by accident |
| A failed refresh shows `Disconnected` and polling goes on | A failed folder scan keeps the last list, says so and tries again | Same intent |
| The TUI does not limit the number of entries | `runhome.MAX_LISTED` 65536; the background reads the newest 1024, others are read when they are visible | Bounded cost per open |
| `--socket`, `--connect`, `--auth-token-file` | Not accepted, exit 2 as today | Owner decision 4: remote control later (N64) |

## 2. User journey

```
$ noko tui
Noko   Runs   3
newest first
> 3     Running       daily   version 2
  2     Completed     daily   version 2
  1     Failed        ask   version 1
j/k move   Enter open   r refresh   / find   q quit
```

Enter opens the selected run:

```
Noko   Run 1   ask   version 1
Failed (Timeout)   steps 2   active 0   receipts 2
> Attempt 2   Failure   rev 9   0 bytes
  Attempt 1   Success   rev 5   120 bytes
j/k move   r refresh   / find   b back   q quit
```

Line 3 of a run is a hint line. It is present only when it has text (section 5.4).
`b` or Esc returns to the list with the same run selected.

* No runs: `No runs yet. Start one with: noko run WORKFLOW`.
* A run started in another terminal appears within about 2 s. The selection stays
  on the run it was on.
* A running run has no details: `Details appear when the run pauses or ends.`
  When it ends, the screen changes by itself.
* Redirected input or output: a plain list of the newest 64 runs, exit 0.

## 3. Invariants

* **I1 Existing forms unchanged.** `noko tui` with any operand behaves as today,
  except that `--help` gains lines. `watch`, `run_session`, `step`,
  `control_step` and `tick` keep their code and results.
* **I2 Selection is a run number, not a position.** A scan never changes which run
  is selected while that run exists. When it is gone, the next older run is
  selected, else the oldest.
* **I3 What Enter opens is what was painted as selected**, moved only by keys typed
  since. No scan or read happens between two bytes of one read, and every scan is
  followed by a paint before the next key is read.
* **I4 Reads create nothing** below HOME, no `owner.lock` for an unrecorded run
  included. This holds because all reads go through `session_row`.
* **I5 Few locks.** The automatic poll rereads only visible runs, or the open run,
  in state Running, Not recorded or Unreadable. Completed, Cancelled, Failed,
  Waiting and Nonterminal are read once and then only after `r` or opening.
* **I6 Input stays live.** After each run read, and at the latest 50 ms after the
  reading slice began plus one read, waiting input is served. There is no thread.
* **I7 No stale details.** The run screen shows details only from a report read
  for that run after it was opened. When a later read gives no details, the old ones
  disappear.
* **I8 Terminal restored** on every handled exit, as in `run_session`.
* **I9 Read only.** Nothing is started, cancelled, answered or written. Pasted
  text is discarded in the list and in a run, as today. One exception: when the opening
  marker itself arrives in parts more than 500 ms apart (4.2).
* **I10 No ordinary key ends the program with an error.** Arrow keys, function keys,
  Alt combinations and Esc are consumed whole. An unfinished sequence or character,
  such as Alt+`[` (`\e[`, also the start of the paste marker) or a lone lead byte from
  a terminal that is not UTF-8, is dropped after 500 ms. Only an unfinished bracketed
  paste, one whose opening marker is complete, still fails closed after 5 s.

## 4. Packages and public API

| Package | Owns |
| --- | --- |
| `odin/tuicontrol/runs.odin` (new file) | Pure decisions: selection, what to read next, what a poll rereads |
| `odin/terminalinput` | Pure key decoding |
| `odin/tui/runs_darwin.odin`, `runs_paint_darwin.odin` (new files) | Loop, storage, painting, plain list |
| `odin/cmd/noko/tui_runs_darwin.odin` (new file) | Binds HOME and `session_row` to `tui.Runs_Source` |

`odin/tui` gains the import `odin/runhome` for the names of states, and never
imports `odin/cmd`. `odin/tuicontrol` keeps importing nothing, which
`tests/terminal_control/check.py` requires of every file in it. `odin/runhost`,
`odin/runstore` and `odin/runhome` are not edited.

### 4.1 `odin/tuicontrol/runs.odin` (type checked)

Every row type contains `using mark: Run_Mark`. Rows are strictly descending by `n`.
Add the comments that are missing here.

```odin
package tuicontrol

RUNS_POLL_MS :: u64(2000)
RUNS_AHEAD :: 1024 // newest rows that are read before they are visible

Run_Class :: enum u8 {
	Unread,
	Moving, // may change by itself: a poll reads it again
	Settled, // read again only when asked
}

Run_Mark :: struct {
	n:     u64, // never zero
	class: Run_Class,
	stale: bool, // read, and to be read again
}

Runs :: struct {
	selected: u64, // a run number, zero only without rows
	open:     u64, // zero on the list screen
	poll_at:  u64,
}

runs_wants :: proc "contextless" (m: Run_Mark) -> bool {
	return m.class == .Unread || m.stale
}

// The row of the selected number, else the next older one, else the last.
runs_index :: proc "contextless" (s: Runs, rows: []$R) -> int {
	if len(rows) == 0 {return -1}
	if s.selected == 0 {return 0}
	low, high := 0, len(rows)
	for low < high {
		middle := low + (high - low) / 2
		if rows[middle].n > s.selected {low = middle + 1} else {high = middle}
	}
	return min(low, len(rows) - 1)
}

runs_pick :: proc "contextless" (s: ^Runs, rows: []$R, index: int) {
	if s.open != 0 {return}
	s.selected = 0
	if len(rows) > 0 {s.selected = rows[clamp(index, 0, len(rows) - 1)].n}
}

// Take a new scan. Rows with an equal number are kept whole. List screen only.
runs_adopt :: proc "contextless" (s: ^Runs, old, fresh: []$R) {
	at := 0
	for &row in fresh {
		for at < len(old) && old[at].n > row.n {at += 1}
		if at < len(old) && old[at].n == row.n {row = old[at]}
	}
	runs_pick(s, fresh, runs_index(s^, fresh))
}

runs_open :: proc "contextless" (s: ^Runs, rows: []$R) -> bool {
	index := runs_index(s^, rows)
	if s.open != 0 || index < 0 || rows[index].n != s.selected {return false}
	s.open = s.selected
	rows[index].stale = true
	return true
}

// Back to the list, which is scanned at once.
runs_back :: proc "contextless" (s: ^Runs) {
	if s.open == 0 {return}
	s.open, s.poll_at = 0, 0
}

runs_refresh :: proc "contextless" (s: ^Runs, rows: []$R) {
	if s.open != 0 {
		rows[runs_index(s^, rows)].stale = true
		return
	}
	for &row in rows {row.stale = true}
	s.poll_at = 0
}

// first and end bound the visible rows. True asks the caller to scan now.
runs_poll :: proc "contextless" (s: ^Runs, rows: []$R, first, end: int, now: u64) -> (scan: bool) {
	if now < s.poll_at {return false}
	s.poll_at = now + RUNS_POLL_MS if now <= max(u64) - RUNS_POLL_MS else max(u64)
	low, high := clamp(first, 0, len(rows)), clamp(end, 0, len(rows))
	if s.open != 0 {
		low = runs_index(s^, rows)
		high = low + 1
	}
	for i in low ..< high {
		if rows[i].class == .Moving {rows[i].stale = true}
	}
	return s.open == 0
}

// The next row to read: the open one only, else visible ones, else the newest.
runs_next :: proc "contextless" (s: Runs, rows: []$R, first, end: int) -> (index: int, found: bool) {
	if s.open != 0 {
		index = runs_index(s, rows)
		return index, runs_wants(rows[index])
	}
	for i in clamp(first, 0, len(rows)) ..< clamp(end, 0, len(rows)) {
		if runs_wants(rows[i]) {return i, true}
	}
	for i in 0 ..< min(len(rows), RUNS_AHEAD) {
		if runs_wants(rows[i]) {return i, true}
	}
	return 0, false
}
```

While `open` is nonzero the caller must not call `runs_adopt` and must not replace the
rows. `runs_poll` returns false then, so the loop cannot do it. This is why
`rows[runs_index(...)]` always exists there. Extend the package comment by: "It also
decides what the run list of `noko tui` reads next (runs.odin)."

### 4.2 `odin/terminalinput/terminalinput.odin` (type checked)

`tests/terminal_input/check.py` requires every source file of the package to have
exactly the present two imports, so add to this file. `State` gains the last field
`skip: Skip`. Nothing outside the new procedures reads it.

```odin
// Keys of the run list. Open is Enter. Back is b or a lone escape.
Nav_Key :: enum u8 {Other, Open, Back}

// A lone escape byte is a key after this time.
ESCAPE_MS :: i64(500)

// An escape sequence whose rest is consumed without effect.
Skip :: enum u8 {None, Csi, Ss3}

// tick for nav_step. Call it on every read and idle poll, with the clock of the
// nav_step calls that follow. After ESCAPE_MS a lone escape is a key, and any other
// unfinished sequence or character is dropped. Only a paste can time out.
nav_tick :: proc(s: ^State, now_ms: i64) -> (effect: Effect, key: Nav_Key) {
	if s.fault == .None && !s.pasting && now_ms - s.since_ms >= ESCAPE_MS {
		used := s.marker_used
		s.skip, s.marker_used = .None, 0
		if used == 1 {
			if s.focus == .Browse {return .None, .Back}
			s.focus, s.used, s.notice = .Browse, 0, .None
			return .Redraw, .Other
		}
		if s.scalar_need > 0 {
			s.scalar_need = 0
			return refuse(s), .Other
		}
	}
	return tick(s, now_ms), .Other
}

// step for a screen without dangerous keys. Arrows move, other escape sequences
// are consumed whole. Paste framing is that of step.
nav_step :: proc(s: ^State, b: u8, now_ms: i64) -> (effect: Effect, key: Nav_Key) {
	if s.fault != .None || s.pasting {return step(s, b, now_ms), .Other}
	if s.skip != .None || s.marker_used > 0 {return sequence_byte(s, b, now_ms), .Other}
	browse := s.focus == .Browse && s.scalar_need == 0
	effect = step(s, b, now_ms)
	if browse && effect == .None {
		switch b {
		case '\r', '\n':
			key = .Open
		case 'b':
			key = .Back
		}
	}
	return
}

@(private)
sequence_byte :: proc(s: ^State, b: u8, now_ms: i64) -> Effect {
	if b == 0x1b {
		s.skip, s.marker_used, s.since_ms = .None, 1, now_ms
		return .None
	}
	switch s.skip {
	case .Ss3:
		s.skip = .None
		return arrow(s, b)
	case .Csi:
		if b < 0x20 || b >= 0x40 {s.skip = .None}
		return .None
	case .None:
	}
	if b == START[s.marker_used] {return step(s, b, now_ms)}
	used := s.marker_used
	s.marker_used = 0
	switch {
	case used == 1:
		if b == 'O' {s.skip, s.since_ms = .Ss3, now_ms}
	case b >= 0x20 && b < 0x40:
		s.skip, s.since_ms = .Csi, now_ms
	case used == 2:
		return arrow(s, b)
	}
	return .None
}

@(private)
arrow :: proc(s: ^State, b: u8) -> Effect {
	if s.focus != .Browse || (b != 'A' && b != 'B') {return .None}
	s.notice = .None
	return .Up if b == 'A' else .Down
}
```

Consequences to keep in mind. A stray paste end marker is consumed as an unknown
sequence here, where `step` fails. That is safe because no key of these screens
changes anything. N58 must not reuse `nav_step` for a key that acts. If a slow
connection splits an escape sequence for more than 500 ms, its tail is read as
typed keys. For an opening paste marker the tail includes the pasted text, which can
then move, open a run, search or quit with exit 0, but cannot change a run.

`nav_tick` must clear every value of `marker_used`, not only 1. The prefixes `\e[`,
`\e[2`, `\e[20` and `\e[200` leave it at 2 to 5 with `pasting` false, and `tick` fails
with `Timeout` on any nonzero value after 5 s. Only the value 1, a lone escape, is a
key: the others give no Back and keep the draft of a search. `tick` also fails on a
pending `scalar_need`, so that is dropped too, with the notice of a refused character
in a search. A marker and a scalar are never pending together, because `marker_byte`
clears the scalar.

### 4.3 `odin/tui`

```odin
// What one read learned about a run.
Run_Info :: struct {
	state:        runhome.State,
	workflow:     [128]u8, // ASCII, checked by the reader
	workflow_len: int, // zero when unknown
	version:      i64, // zero when unknown
}

// The runs behind the list. user is borrowed for the whole session.
Runs_Source :: struct {
	user: rawptr,
	// Every run number, strictly descending. The caller deletes list with a.
	scan: proc(user: rawptr, a: mem.Allocator) -> (list: []u64, ok: bool),
	// One run. False when its folder is gone. report.kind is .View_Report only
	// when report holds the details of this very read.
	read: proc(user: rawptr, n: u64, info: ^Run_Info, report: ^host.Report) -> bool,
}

// `noko tui` without operands. Returns the exit status.
runs_main :: proc(source: Runs_Source) -> int

// One interactive session. h.waiting is required. h.refresh and h.observe are unused.
run_runs :: proc(h: Host, source: Runs_Source) -> bool
```

`Host` in `session_darwin.odin` gains one last optional field:

```odin
	// Whether read would return bytes at once. Only the run list needs it.
	waiting: proc(user: rawptr) -> bool,
```

All existing `Host` values use field names, so nothing else changes. The live
binding is a one-line procedure that calls the existing `input_waiting`.
Export nothing else.

### 4.4 `odin/cmd/noko`

```odin
// tui_runs_darwin.odin
tui_runs_main :: proc() -> int
```

`default_session_darwin.odin` loses the line `@(private = "file")` above
`Session_Row` and above `session_row`. Nothing else in it changes. This is the smallest way to
have one reader and one classification for `noko session list` and `noko tui`.

## 5. Behaviour

### 5.1 Process entry, in order

`main.odin`, inside the existing `args[1] == "tui"` block, first line:

```odin
		if len(args) == 2 { os.exit(tui_runs_main()) }
```

`tui_runs_main`:

1. `home := process_home()`. Empty: `default_no_home_say("noko: tui: ")`, return 2.
2. `runhome.numbers(home, context.allocator)`. On failure return
   `default_runs_failure("noko: tui: ", failure)`. Delete the list. This gives an unsafe
   folder the explanation of `noko session list` before the terminal changes.
3. Return `tui.runs_main({user = &source, scan = ..., read = ...})`, where `source`
   is a local struct that holds `home`. `home` borrows the environment, which this
   process does not change.

`read` sets `report.kind = .None`, calls `session_row(home, n, report)`, and copies
`state`, `workflow`, `workflow_len` and `version`. The reset is needed because
`session_row` leaves `report` untouched when a run has no journal. It returns
`present`.

`runs_main`: if `tty.available()` is false, print the plain list. Otherwise call
`run_runs` with a `Host` over a local `Live`, as `run_live` does. On false print
`noko tui: terminal failed` to stderr and return 1.

### 5.2 State

```odin
@(private)
Run_Row :: struct {
	using mark: tc.Run_Mark,
	info:       Run_Info,
	gone:       bool,
}

@(private)
Browser :: struct {
	source:    Runs_Source,
	core:      tc.Runs,
	rows:      []Run_Row, // owned, allocator below
	allocator: mem.Allocator,
	report:    ^host.Report, // owned
	detailed:  bool, // report belongs to the open run and holds a view
	unscanned: bool, // the last scan failed
	keys:      input.State,
	list:      ui.List,
	receipts:  ui.List,
	first, end: int, // rows painted last
}
```

`run_runs` allocates `report` with `new` **before** `h.open`; nil returns false with
the terminal untouched. Then it follows `run_session`: open, `PASTE_ON` through
`send`, loop, `PASTE_OFF`, close, with all results combined. A `defer` frees `report` and
`rows`.

### 5.3 Loop

```
redraw := true
for {
	size; when redraw or the size changed: ui.resize, paint, h.draw, redraw = false
	_, pending := tc.runs_next(core, rows, first, end)
	due := u64(now) >= core.poll_at
	n := 0
	if h.waiting(user) || (!pending && !due) { n = h.read(...) }    // read waits at most 0.1 s
	now := h.now()
	effect, key := input.nav_tick(&keys, now);  handle(effect, key)
	for each byte:  effect, key := input.nav_step(&keys, b, now);  handle(effect, key)
	work(now)
}
```

Failure of size, resize, draw, read, or an effect `.Fail` ends the loop with false. `.Quit`
ends it with true. Every other effect and every key except `.Other` sets `redraw`.
Check `n` as `watch` does: `!ok || n < 0 || n > len(keys)` fails.

`handle` on the list:

| Input | Action |
| --- | --- |
| `.Down`, `.Up` | `runs_pick(&core, rows, runs_index(core, rows) ± 1)` |
| `.Refresh` | `runs_refresh` |
| `.Find` | `input.resolve` over `len(rows)` with the row text; found: `runs_pick(index)` |
| `.Open` | `runs_open`; when true `detailed = false`, `receipts = {}` |
| `.Back` | nothing |

On a run: `.Down` and `.Up` change `receipts.selected` as `watch` does; `.Refresh` is
`runs_refresh`; `.Find` resolves over the receipts, with count 0 when not `detailed`;
`.Open` does nothing; `.Back` is `runs_back` and `detailed = false`.

`work`:

```
started := h.now()
if tc.runs_poll(&core, rows, first, end, u64(started)) { rescan; redraw = true }
for {
	index, found := tc.runs_next(core, rows, first, end)
	if !found {break}
	read rows[index]; redraw = true
	if h.waiting(user) || h.now() - started >= 50 {break}
}
```

The clock is monotonic milliseconds from the start and never negative.

*Rescan*: call `scan`. When it fails, set `unscanned` and keep the rows. Otherwise make
`[]Run_Row` of the same length, checking the error; on failure delete the list, set
`unscanned` and keep the rows. Fill `n`, call `runs_adopt(&core, old, fresh)`, delete
the old rows and the number list, publish the new slice, clear `unscanned`. Zero
runs give a nil or empty slice and must work.

*Read a row*: `info: Run_Info`; `present := source.read(user, row.n, &info, report)`.
Set `row.stale = false`. Not present: `row.gone = true`, class Settled, keep the old
`info`. Present: `row.gone = false`, `row.info = info`, class Moving for `.Running`,
`.Not_Recorded` and `.Unreadable`, else Settled. When `core.open == row.n`, set
`detailed = present && report.kind == .View_Report`. The single report buffer is safe:
on a run screen only the open run is read, and `detailed` is false on the list and
after opening until that read.

Unreadable is Moving because a run can be seen while it is being created. It repairs
itself on the next poll.

### 5.4 Painting

Text columns: write the text, then spaces up to the column width, at least two.
One helper writes into a bounded buffer and drops what does not fit; never use an
unbounded index.

List row, used for painting, finding and the plain list:
`column(number, 6)`, `column(state, 14)`, workflow or `-`, then `   version V` when
`version > 0`. State is `runhome.state_title`; `reading` when the row is Unread;
`Removed` when it is gone. The row buffer is `input.ROW_BYTES` (160). A longest
workflow ID can lose the end of the version there; it is ASCII, so no
character is split.

Examples: `7     Completed     daily   version 3`,
`12    Not recorded  -`, `4     reading       -`.

List screen: title `Noko   Runs   COUNT`; line 2 in this order of preference:
`the runs folder cannot be read; showing the last list` (Warning),
`reading runs` (Muted) while one of the first `RUNS_AHEAD` rows is Unread,
`newest first` (Muted). Then rows through `ui.visible` and `ui.list_row`, footer last. Set
`list.selected = runs_index(...)` before `ui.visible` (0 without rows) and store its result
in `first` and `end`.

Run screen: title `Noko   Run N`, then `   WORKFLOW` and `   version V` when known. Line
2 (Accent): the state title; for Failed with details ` (CAUSE)` of
`view.terminal.cause`; with details also `   steps U   active A   receipts R`.
Use buffers sized like `STATS_BYTES`. Line 3 exists only when it has text:

| Condition, first match | Text |
| --- | --- |
| gone | `This run is no longer in the runs folder.` |
| not yet read after opening (`stale` and not `detailed`) | `Reading` |
| details with a pending question and a nonempty prompt | `Question: PROMPT` |
| Running | `Details appear when the run pauses or ends.` |
| Not recorded | `Reserved but not recorded. It is starting, or noko stopped before any step.` |
| Unreadable | `This run cannot be read. More: noko session show N` |
| Nonterminal | `Stopped before the end. Continue it with: noko session resume N` |

`ui.line` replaces unsafe characters of the prompt. Then the receipts through `receipt_text`
and `ui.list_row`; with details and no receipts `No receipts`.

Footer: reuse `paint_footer`. It gains two optional last parameters,
`hints := BROWSE_HINTS` and `note := ""`. `BROWSE_HINTS` names the present literal
`j/k move   r refresh   q quit   / find`. A nonempty `note` replaces the notice text.
The list passes a note for two notices: `.No_Receipts` is `no runs`, and `.No_Match`,
while a row is Unread, is `no match in the runs read so far`.

`HELP` starts with two new lines; the present text follows unchanged:

```
noko tui
  Lists your runs. Up/Down or j/k move   Enter open   b back   r refresh   / find   q quit
```

### 5.5 Plain list

Scan, read the newest `PLAIN_RUNS :: 64` rows, and paint title, `newest first` and the rows
into a `ui.Screen` of 80 columns, written with `tty.draw(&t, &s, false)` as
`process_main` does. No row carries a selection mark: every row starts with two
spaces, painted with `ui.line`. Without runs the third line is the empty-list text.
With more than 64 runs the last line is `and N more: noko session list --after M`,
with M the number of the last row shown. Scan, allocation or write failure: exit 1
with `noko tui: cannot list the runs`. This output is for people. Scripts use
`noko session list --output json`.

## 6. Ownership and failure paths

| Owned thing | Owner | Released |
| --- | --- | --- |
| `Report` | `run_runs`, plain list | `defer free` right after the checked `new` |
| `rows` | `Browser` | replaced in rescan, `defer delete` in `run_runs` with the stored allocator |
| number list | rescan, plain list, `tui_runs_main` | deleted there with the allocator passed to `scan` |
| `ui.Screen` | loop, plain list | `defer ui.destroy` |
| terminal | `run_runs` | `PASTE_OFF`, then `h.close`, on every path after open |
| HOME text | process environment | never |

There is no thread, callback from foreign code, child process or new descriptor.
Put `// lifetime:` comments on `Runs_Source.user` and `Browser.report`. Do not keep `&rows[i]`
over a rescan.

| Failure | Result |
| --- | --- |
| HOME unset | exit 2, reason on stderr |
| runs folder unsafe or unreadable at the start | exit 1, reason on stderr, terminal untouched |
| the same during the session | last list and a warning; retried every 2 s |
| one run unreadable | its row says so; the others are unaffected |
| run folder deleted | `Removed` until the next scan drops it |
| allocation of report or screen | exit 1, terminal restored |
| resume started while a run is open | next read says Running and drops the old details |

Costs: a poll reads one directory, sorts it and allocates about 170 bytes per run.
A row read replays one journal, the same work as one line of `noko session list`.
After the background pass a list of finished runs reads nothing more.

## 7. Models and proofs

**Lean: none.** The new arithmetic is a clamp, a binary search midpoint that cannot
overflow for lengths up to 65536, and one guarded addition. Consumer tests cover the
borders. A proof over a copied definition would show nothing about the Odin code.

**Quint: `odin/tuicontrol/runs.qnt`**, module `runs`, because scans, polls, keys and
reads interleave. Copy the form of `model.qnt`: record `inp` with every step, and
`st` with the observables, both also at init. Avoid the reserved names `next` and
`item`.

* Numbers 1..4. A row is `{ n, cls, stale }`, `cls` one of `unread`, `moving`,
  `settled`; rows are a descending list. The visible window is an input, `first` and `last`.
* `inp`: `{ op, fresh: List[int], index, first, last, at, cls }`.
* `st`: `{ rows, selected, open, pollAt, asked: Set[int], answer: int, flag: bool }`.
  `answer` and `flag` are the results of the last operation, `-1` and false when it has
  none. `asked` is a ghost: numbers for which `refresh` or `open` asked since their last
  read. The replay does not compare it.
* Operations: `scan` (guard `open == 0`), `pick`, `open`, `back`, `refresh`, `poll`,
  `choose` (`runs_next`), `read` (sets the class of the row that `choose` last returned
  true for and clears `stale`). Scan inputs include removed and added numbers and the
  empty list.

`safe` is the conjunction of:

* `descending`: rows strictly descend.
* `listed`: `selected == 0` exactly when there are no rows; otherwise some row has that number.
* `openSelected`: `open != 0` implies `open == selected`.
* `kept`: after `scan`, if the previous `selected` is in `fresh`, `selected` is unchanged.
* `quiet`: a `settled` and `stale` row is in `asked`.
* `onlyOpen`: after `choose` with `flag` and `open != 0`, `rows[answer].n == open`.

Six witness runs, each ending in `.expect`: `newRunKeepsSelection_run`,
`removedSelectsOlder_run`, `removedOldestSelectsLast_run`, `openReadsOnlyThatRun_run`,
`settledIsNotPolled_run`, `refreshReadsAll_run`.

`tests/tui_list/replay/main.odin` drives production with the inputs alone, in the form of
`tests/terminal_control/replay/main.odin`, using a row type with a `tag: int` payload. The
tag is set from the number at the first scan and must survive every later one. `read` is
done by the replay on its rows. The model covers the
reducer. It does not cover painting, the terminal or the file system.

## 8. Acceptance tests

### 8.1 `tests/tui_list/consumer/consumer_test.odin`, 12 tests

A public consumer with a recording `Host` and a fake `Runs_Source`. The host keeps the
cells of the last drawn frame as text lines, a manual clock, scripted input and a call count.
`waiting` reports whether the next scripted event has data. The source has a mutable
list of `{n, state, workflow, version, has view}` and counts reads per number. Expected
strings are literals from sections 2 and 5.4.

| Test | Expectation |
| --- | --- |
| `selection_follows_the_run` | rows 2,1 with 1 selected, adopt 3,2,1: selected 1, index 2. Adopt 3,2: 1 is gone, nothing older, so 2. From 4,3,1 with 3 selected adopt 4,1: 1. Adopt nothing: 0 and index -1 |
| `adopt_keeps_what_was_read` | payload, class and stale flag of kept rows are unchanged; a new row is Unread |
| `poll_reads_only_moving_rows` | rows Moving, Settled, Unread, Moving with window 0..2: after a poll at 2000 only row 0 is stale. A poll at 3999 does nothing, at 4000 it runs. `poll_at` near `max(u64)` does not wrap |
| `open_run_is_read_alone` | with others wanted, `runs_next` returns only the open row, and nothing once it is read; `runs_poll` returns false |
| `reading_order_and_limit` | window rows come first, then the newest; row 1024 (zero based) outside the window is never offered, row 1023 is |
| `arrows_and_sequences` | `\e[A` Up, `\e[B` Down, `\eOA` Up; `\e[C`, `\e[5~`, `\e[2~`, `\e[1;5B`, `\ej` and `\e[201~` give no effect and no fault; a following `j` gives Down. The same at every split of each stream |
| `escape_is_a_key_after_a_delay` | a lone escape at 0: nothing at 499, Back at 500; in a search it clears the draft; escape then `[A` at 100 is Up. For each of `\e[`, `\e[2`, `\e[20`, `\e[200` and the byte 0xE9 begun at 0: ticks at 499, 500, 5000 and 6000 give no Fail and no Back, then `j` gives Down; the same with a first tick at 5000. In a search with draft `ab` the draft stays, and 0xE9 gives Redraw with `Rejected_Text` at 500. Complete `START` at 0 still gives Fail at 5000 |
| `paste_stays_inert` | `START + "\rbq" + END` gives no key and no effect other than Redraw, at every split, while `step` on `\e[A` still fails |
| `list_opens_the_painted_run` | runs 3,2,1; frame lines equal section 5.4; Down, Enter opens 2; title `Noko   Run 2   daily   version 2`; `b` returns with `> 2` |
| `new_run_does_not_move_the_selection` | with 1 selected the source gains 4, the clock passes 2000, the frame shows 4 first and `> 1`; Enter opens 1 |
| `running_run_shows_details_when_it_ends` | Running: the hint line, no receipts; the source changes to Completed with a view, the clock passes 2000, details appear without a key; two more polls do not read it again |
| `failures_restore_the_terminal` | failing size, draw, read, close, allocation of rows and of the screen, and `r` while `scan` fails: the last case keeps the rows and warns, the others return false with `PASTE_ON + PASTE_OFF` and one close. A failing report allocation returns false with zero opens |

### 8.2 `tests/tui_list/pty_check.py`, 8 cases

Usage: `pty_check.py NOKO WORK_DIR [--only CASE]`. Real processes, new HOME per
case, headless PTYs, no window. Set `sys.argv` to `[name, NOKO, NOKO, WORK_DIR]` (its driver binary is not used here) and load
`tests/run_defaults/cli_check.py` for
`Box`, `Agent`, `document`, `tree`, `private` and `journal`. Load
`tests/terminal_control/pty_check.py` for `Terminal`; its last line becomes
`if __name__ == "__main__":` and `main()`. Print `FAIL case X:` like `cli_check.py`.

| Case | Steps and expectation |
| --- | --- |
| A empty | HOME without `.noko`: the empty text, `q`, exit 0, `tree(home)` is `{}` |
| B open | two runs; rows `2` and `1` `Completed     daily   version 1`; Down key, Enter, `Run 1`, `b`, Enter, Esc, `q`. Terminal attributes restored. Files below `runs` have the same content before and after |
| C running | `Agent` in `hold` mode as `case_o`: `Running`; Enter shows the hint; SIGINT to the run; `Cancelled` appears without a key. The run exits 130, so the reader did not disturb it |
| D new run | run 1 open list, then `run_named(2)`: row 2 appears, `> 1` stays, Enter opens run 1 |
| E damaged | an empty private folder 5 and a folder 6 of mode 0755: `Not recorded` and `Unreadable`, no `owner.lock` in 5, `tree` unchanged; opening each shows its hint |
| F entry | plain output for two runs equals the literal lines; HOME unset exit 2; runs folder 0755 exit 1 with the text of `noko session list` under the prefix `noko: tui: `; `noko tui --bogus` exit 2 with `HELP`; `noko tui --store S --run-id 1` equals its earlier plain output |
| G size and keys | resize to 1 by 8 and to 12 by 80; Left, Page Up, Home and F5 do nothing; then `q`, exit 0 |
| H paste | framed `\rq`, whole and split inside both markers with no pause between the parts (below 500 ms): still the list, `paste ignored`, then `q` |

### 8.3 Mutation controls

Each is one exact source replacement that must match once in a private copy of `odin`, as
in `tests/terminal_control/check.py`. A failed build is not a rejection.

| Mutant | File | Replacement | Rejected by |
| --- | --- | --- | --- |
| `position-selection` | `tuicontrol/runs.odin` | `runs_pick(s, fresh, runs_index(s^, fresh))` to `runs_pick(s, fresh, runs_index(s^, old))` | replay of `newRunKeepsSelection_run`, field `selected` |
| `settled-poll` | `tuicontrol/runs.odin` | `if rows[i].class == .Moving {` to `if rows[i].class != .Unread {` | replay of `settledIsNotPolled_run`, field `rows` |
| `swapped-arrows` | `terminalinput/terminalinput.odin` | `return .Up if b == 'A' else .Down` to `return .Down if b == 'A' else .Up` | consumer test `arrows_and_sequences` |

Check of the first by hand: rows 2,1 with 1 selected, scan 3,2,1. Production finds
number 1 and keeps it. The mutant takes old position 1, which is now number 2.

### 8.4 `tests/tui_list/check.py`

Follow `tests/terminal_control/check.py`: private scratch from `RAVEN_RUN_DIR`, logs
in `.raven/tui-list.*`, modes from `check_modes`, exact counts. In order: dependency rules,
consumer tests, Quint check, witnesses, 1000 samples of `safe` and seeds 1..8, clean replay,
mutants, build of the CLI, PTY cases.

Dependency rules: `odin/tuicontrol` forbids `odin/tui`, `odin/runhome`, `odin/runhost`,
`odin/cmd`, `vendor`; `odin/tui` requires `odin/runhome`, `odin/tuicontrol`,
`odin/terminalinput` and forbids `odin/cmd`, `tests`; `odin/cmd/noko` requires `odin/tui`,
`odin/runhome`. Take the PTY work directory from `private_scratch` of
`tests/run_defaults/check.py`: the CLI refuses stores below folders that others can write.

### 8.5 The task, exactly

```toml
[tasks."verify:tui-list"]
description = "Verify the run list of noko tui: boundaries, public consumer tests, Quint witnesses and seeded traces with production replay, mutation controls and the real CLI on headless PTYs with only HOME set"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
python -B tests/tui_list/check.py
'''
```

Put it after `verify:terminal-control` and add `"verify:tui-list"` once to
`[tasks.test] depends`, directly after `"verify:terminal-control"`.

## 9. Files

Add: `odin/tuicontrol/runs.odin`, `odin/tuicontrol/runs.qnt`, `odin/tui/runs_darwin.odin`,
`odin/tui/runs_paint_darwin.odin`, `odin/cmd/noko/tui_runs_darwin.odin`,
`tests/tui_list/{check.py,pty_check.py,consumer/consumer_test.odin,replay/main.odin}`.

Change: `odin/tuicontrol/tuicontrol.odin` (package comment only),
`odin/terminalinput/terminalinput.odin`, `odin/tui/session_darwin.odin` (one field),
`odin/tui/status_darwin.odin` (`HELP`, `paint_footer`),
`odin/cmd/noko/default_session_darwin.odin` (two lines removed),
`odin/cmd/noko/main.odin` (one line), `odin/operator/tests/check.py:1259` (the pinned
help text), `tests/terminal_control/pty_check.py` (main guard), `README.md`, `mise.toml`.

Do not add tests to `odin/tui` or to the terminal test directories: their gates count tests
(`ADAPTER_TESTS`, `CONSUMER_TESTS`). Do not write the source texts of their `MUTANTS`
tables a second time in the same file.

## 10. Implementation instructions

1. Read the safety skill, sections 2 to 6 of its guide, and
   `odin/tui/session_darwin.odin`, `status_darwin.odin`, `default_session_darwin.odin`.
2. Add `odin/tuicontrol/runs.odin` from 4.1 and extend the package comment.
   `odin check odin/tuicontrol -vet -no-entry-point`.
3. Add 4.2 to `terminalinput.odin`: the field at the end of `State`, the rest after
   `control_step`. Check the package.
4. `status_darwin.odin`: `BROWSE_HINTS`, the two optional parameters of `paint_footer`, `HELP`.
   `session_darwin.odin`: the field `waiting`. Do not touch `watch`.
5. Write `runs_paint_darwin.odin`: column helper, row text, list screen, run screen.
6. Write `runs_darwin.odin`: types, rescan, read, handle, work, loop, `run_runs`, plain
   list, `runs_main`. Put `#+build darwin` first in both files.
7. `default_session_darwin.odin`: remove the two attribute lines. Add
   `tui_runs_darwin.odin` and the line in `main.odin`. Check `odin/cmd/noko`.
8. Update the pinned help in `odin/operator/tests/check.py` and the README section
   "Inspect a saved workflow in the terminal": first `noko tui` with its keys, then the
   present text.
9. Write the consumer tests of 8.1. Trace each by hand against the code.
10. Write `runs.qnt` and the replay. Trace the six witnesses by hand through 4.1.
11. Write `check.py`, `pty_check.py`, the main guard, then the task and its dependency.
12. Run the type check script named in the slice brief and the safety checker with the
    base commit. Repair every finding on a changed line.
13. Write `notes/implementation.md`: files, deviations, every test, model and mutant as
    NOT RUN, and what most likely needs attention in the build phase. Do not claim a pass.

Prerequisite found during design: this checkout has no
`vendor/odin-http-client/.raven/tls`, which `build:http-tls` prepares. Without it `odin check`
of `odin/tui` and `odin/cmd/noko`, and so the whole type check, fails on the unchanged base.
Do not work around it in `vendor/`. Until it is prepared, check in a private copy of `odin`
and `vendor` below `$TMPDIR` with the prepared folder of a checkout at the same submodule
revision (`4907242`). In such a copy both packages of the base passed.

Most likely to need attention: list parameters of the Quint inputs in the replay,
timing of PTY case C, and the exact spacing of literal frames.

## 11. Deliberately open

* Cancel, answer, approve and talk from the terminal: N58. `--control` cannot open these
  runs today, because `runhost.session_read` refuses catalog runs.
* Live progress of a running run. `runhost` gives no view while the owner holds the run,
  and that package belongs to noko-command-steps. When a read without the lock exists,
  only `Runs_Source.read` changes.
* A run that was Waiting or Nonterminal and is resumed elsewhere shows the old state until
  `r` or opening (I5).
* Runs in explicit stores and profiles: `--store ROOT` without a run ID stays a usage error.
* The other Rust views, remote servers, mouse input, and Page Up and Page Down.
* `noko.tui.status` in the operator index still shows only the explicit form. A new
  entry changes counted operator tests while the help slice edits the same file.

## 12. Gekko gaps

None. This is a terminal program over the pinned Neko API, with no Metal, window or
native text code and no new foreign binding. No code shared by Emaki and Bukko was
touched or seen.
