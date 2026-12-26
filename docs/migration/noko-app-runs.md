# noko-app-runs: run timeline, logs and operations in the Noko app

Design for slice `noko-app-runs` (audit item N51), base commit `b0366a8`. Rust
reference: `3c7ee38`, read with `git show`.

Status: implemented, not verified. The production code, tests, model, proof,
driver, checks and the `verify:app-runs` task exist and pass `odin check -vet`,
the whole type check and the safety rules. Nothing was built, run or proved:
every unit test, `Bar.lean`, `follow.qnt`, its replay, the driver, `check.py`,
the mutation controls and the mise task are NOT RUN. `odin/appshell` and
`odin/appscreens/runs`, on which this slice stands, are themselves unverified
(`docs/migration/noko-app-shell.md:6-9`). Section 17 lists where the code differs
from the text below.

## 1. Outcome

Two new screens in `noko-app`:

* **Timeline**: what one run did, step by step, with times, the output of a step
  and the full event log. It follows a run while it works.
* **Operations**: how many runs are active, waiting and failed, which ones need a
  person, and the log of the app's own background service.

### User journey

1. The person opens **Timeline**. The newest run is selected at the left. At the
   right are its steps, one row each: name, attempt, state, duration and a bar on
   a common time axis.
2. In a terminal they start `noko run ask`. The run appears at the left. They
   select it. A row `q  Running` appears and its duration grows once a second.
3. The step ends. Its bar turns green. They select the row and the lower pane
   shows the text that the step produced.
4. They press **Events** and see every journal event with its offset from the
   start: `reserve`, `dispatch`, `complete success` and so on.
5. A run failed overnight. **Operations** lists it under "Needs attention" with
   its cause and the command that shows it in a terminal.
6. Something is odd with the app itself. The lower part of **Operations** shows
   the service events, for example `feed  restarted`, newest first.

The app never takes the owner lock of a run for these screens and never writes to
a run folder.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| Only one screen is registered | `odin/cmd/noko-app/screens.odin:9-11` |
| The Runs screen has one row per run: state, step count, cause. No steps, times or events | `odin/appscreens/runs/runs.odin:17-28` |
| `noko session events`, `logs` and `export` refuse the runs that `noko run` makes: the catalog binding magics are absent from `binding_class` on purpose | `odin/runhost/catalog_binding.odin:3-6`, `odin/runhost/session_read_darwin.odin:190` |
| The status reader takes the owner lock, so a live run answers only `busy` | `odin/appscreens/runs/reader.odin:120-121` |
| A lock-free, read-only and fully validating journal reader exists and is public | `odin/runstore/committed_darwin.odin:10` |
| It reports every record to an observer | `odin/runstore/stream_darwin.odin:35,52`, type `odin/runstore/types.odin:108` |
| Step results are private files with a derivable public name | `odin/runhost/pure.odin:193` |
| The app writes `logs/supervisor.jsonl`, and nothing shows it | `odin/appservice/log_darwin.odin:1-4,64-83` |
| The deferred list names the Rust screens | `docs/migration/deferred.tsv:28,60-62` |

### What Rust had

The Rust screens have no behavior to port. `crates/desktop/noko-desktop/src/lib.rs`
calls the crate design-only with no backend I/O, `views/ops_deck.rs` shows
constants (a score of 86, "14 live", fixed series), and `views/mod.rs` and
`views/secondary.rs` are placeholders. The intent is in
`design-docs/specs/design-gpui-desktop.md:239-263`: a command deck, a session
detail with a timeline waterfall and event viewer, operator controls, a stall
watchdog panel and a log view.

| Rust intent | Here | Why |
| --- | --- | --- |
| Command deck with counts and health | Operations, from real runs | The Rust numbers were mock data |
| Score and 24h/7d/30d charts | Left out | A run stores no wall-clock time (section 13) |
| Timeline waterfall | Timeline, Steps tab | |
| Event viewer | Timeline, Events tab | Same fields and spellings as `noko session events`, without its 64-row page |
| Output viewer | Detail pane, stored text of a step | Streams of a live agent are not stored |
| Cancel | Already on the Runs screen | One confirmation, not two |
| Rerun, resume, handover, nudge | Left out, the command is shown | Section 13 |
| Watchdog panel | Left out | Runs from `noko run` are not monitored |
| Log view | Operations, service log | |

## 3. Invariants

| | Invariant | Checked by |
| --- | --- | --- |
| I1 | Nothing below `runs/` is created, changed or locked by these screens | byte comparison and a held owner lock in the `runs` part, a source scan |
| I2 | Shown steps and events come only from a journal that validated completely, from one revision | `failed_read_keeps_data`, `races_are_quiet` |
| I3 | A journal is read again only when its stamp or the request changed | `reads_on_change` |
| I4 | Output is shown only if its size and SHA-256 equal the receipt | `output_checked` |
| I5 | No request is posted before the first snapshot of the worker arrived, and at most one is outstanding. After that, when nothing is outstanding or held, the worker follows what the screen wants | Quint `follow`, replay |
| I6 | A bar lies inside its track, is at least 2 points wide, covers its interval, and later starts are never drawn further left | Lean `Bar` |
| I7 | A frame costs time in proportion to the visible rows | pixel part: equal commands and labels for 40 and 4095 events |
| I8 | An output or log is never shown for another run than the header names | `data_of_other_run` |
| I9 | No clock, file, wait or process on the main thread | source scan |

## 4. Packages

```
odin/appscreens/timeline/decide/   package rundecide      bar, follow. No imports
odin/appscreens/timeline/trace/    package runtrace       journal records -> attempts. No IO
odin/appscreens/timeline/          package timeline_screen
odin/appscreens/operations/        package operations_screen
```

| Package | May import |
| --- | --- |
| `rundecide` | `base:*` only |
| `runtrace` | `odin/runstate`, `odin/flowrun` |
| `timeline_screen` | `odin/appshell`, `odin/appmodel`, `odin/appservice`, `odin/appscreens/runs`, `odin/approot`, `odin/runhome`, `odin/runhost`, `odin/runstore`, `odin/runstate`, `odin/flowrun`, `odin/flowplan`, the two above, `vendor/emaki/odin/gekko/{ui,window}` |
| `operations_screen` | `odin/appshell`, `odin/appmodel`, `odin/appservice`, `odin/appscreens/runs`, `odin/approot`, `odin/runhome`, `vendor/emaki/odin/gekko/{ui,window}` |

`flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `appshell`, `appmodel`
and `appscreens/runs` are used as they are. No edit to them is needed.

## 5. Public API

### 5.1 `rundecide`

```odin
package rundecide

MUTANT :: #config(RUNDECIDE_MUTANT, "")

// bar.odin. Lengths are whole 1/64 points, times are milliseconds from the start.
MIN_BAR   :: i64(128)       // 2 points
MAX_TRACK :: i64(1) << 20   // 16384 points
MAX_TIME  :: u64(1) << 40   // about 34 years

// The bar of [start, end) on a track of this width that shows [0, total).
// Times are cut to MAX_TIME. A total of 0 counts as 1. A track below MIN_BAR or
// above MAX_TRACK gives 0, 0.
bar :: proc "contextless" (start, end, total: u64, track: i64) -> (left, right: i64)

// follow.odin
Follow :: struct {
	wanted:  u64,  // what the screen shows; 0 is nothing
	sent:    u64,  // what the worker follows, if known
	known:   bool, // sent is valid
	pending: u64,  // the key of the outstanding request
	ticket:  u64,  // 0: none outstanding
	held:    bool, // the last request failed: wait for new data
	ready:   bool, // the first snapshot arrived, so the source is open
}
follow_start   :: proc "contextless" () -> Follow // known = true, ready = false
follow_want    :: proc "contextless" (f: ^Follow, key: u64) // another key ends held
follow_due     :: proc "contextless" (f: ^Follow) -> (key: u64, due: bool)
follow_posted  :: proc "contextless" (f: ^Follow, ticket: u64) // after an accepted post of the due key
follow_outcome :: proc "contextless" (f: ^Follow, ticket: u64, worked: bool) -> (mine: bool)
// Ends held. has_snapshot: the model holds data of this source. It sets ready,
// which never goes back.
follow_data    :: proc "contextless" (f: ^Follow, has_snapshot: bool)
```

`bar`:

```
total = max(total, 1), at(t) = min(t, total) * track / total
left  = min(at(start), track - MIN_BAR)
right = max(at(end), left + MIN_BAR)
```

`follow_due` is true when `ready`, `ticket == 0`, not `held`, and
`!known || wanted != sent`.
A refused post changes nothing: the next event tries again. A failed outcome sets
`known = false` and `held = true`. `held` prevents a loop: an outcome makes the
shell rebuild, the rebuild causes `Shown`, and `Shown` would post again at once.

`ready` closes a race at the start. The worker runs actions before reads, and
`act_on` answers 255 while the source is not open (`odin/appmodel/feed.odin:93-101`,
`hub_run`). A request in that time would fail, and `held` could then stay forever:

* a read with key 0 that returns `.Unchanged` leaves the health as it was, so no `Data`
  event follows (`set_health`, `odin/appmodel/hub.odin`);
* one snapshot published by that read is not enough either. `shell_turn` delivers all
  `Data` events before all outcomes (`odin/appshell/shell.odin:407-421`). The failed
  action and the read directly after it usually finish within one turn, so `Data`
  would come first, find nothing held, and the outcome would then set `held` for good.

Therefore the reader publishes one empty snapshot at its first read (6.2, step 1), and
the screen posts nothing before it has it. `hub_run` closes a source only when it ends,
and `reader_act` always accepts `VERB_SHOW`, so a request of this screen cannot fail
afterwards. `held` remains as the guard against the loop. A later verb that can fail
needs a retry of its own, because of the order of events above.

### 5.2 `runtrace`

```odin
package runtrace

MUTANT :: #config(RUNTRACE_MUTANT, "")
MAX_TICKETS  :: fr.MAX_BUDGET // 256
MAX_REPLACED :: 256
MAX_ATTEMPTS :: MAX_TICKETS + MAX_REPLACED

Phase :: enum u8 {
	Reserved, Running, Waiting, Answered, Rejected, // open
	Done, Failed, Unlaunched, Uncertain, Replaced,  // ended
}

// Times are milliseconds from the start of the run.
Attempt :: struct {
	ticket:   fr.Ticket,
	attempt:  u64, // unique in a run
	issued:   u64,
	started:  u64,
	ended:    u64,
	launched: bool, // started is valid
	closed:   bool, // ended is valid
	lost:     bool, // the worker lost the result
	phase:    Phase,
	cause:    rs.Cause,
	output:   rs.Ref, // size 0: none
}

Trace :: struct {
	start:    u64, // header.start_ms, set by trace_begin
	last:     u64, // offset of the latest record
	revision: u64,
	entries:  [MAX_ATTEMPTS]Attempt,
	count:    int,
	replaced: int, // replaced attempts kept in entries
	omitted:  int, // replaced attempts no longer kept
	ending:   rs.Cause, // None while the run is open
	bad:      bool,
	latest:   [MAX_TICKETS + 1]u16, // serial -> index + 1
}

trace_begin :: proc(t: ^Trace, start_ms: u64)
// The offset of the record. Call in revision order.
trace_add   :: proc(t: ^Trace, r: ^rs.Record) -> (at: u64)
trace_open  :: proc(t: ^Trace) -> bool // a launched attempt has not ended and the run has not
trace_find  :: proc(t: ^Trace, serial: u32) -> (^Attempt, bool) // the latest attempt of a ticket
```

`Trace` is about 60 KiB. It lives on the heap inside the reader, never on a stack.

`trace_add(r)`, in this order:

1. `at = max(r.now_ms - start, last)`, with `now_ms < start` counted as 0. Set
   `last` and `revision`. Time never runs backwards (a `Clock_Lost` stop repeats
   an old time, `odin/runstate/transition.odin`, `propose`).
2. By `r.event.op`, on the latest attempt of `r.event.key.ticket.serial`, only if
   its attempt number equals `r.event.key.attempt`:
   `Dispatch` sets `started`, `launched`, `Running`; `Park` sets `Waiting`;
   `Answer_True` and `Answer_False` set `Answered`; `Loss` sets `lost`;
   `Prompt_Reject` sets `Rejected`, `ended`, `closed`. Other operations change
   nothing here. `Progress` changes only `last`.
3. For each `r.issued[0 ..< issued_count]`:
   * no attempt of this serial: append with `issued = at`;
   * the latest one was never launched: overwrite its attempt number in place and
     keep `issued`. A recovered but unlaunched attempt is not a row of its own;
   * otherwise end it as `Replaced` at `at` (a `Rejected` one keeps its phase and
     end) and append a new one. If `replaced == MAX_REPLACED`, overwrite the old
     entry instead of appending and count `omitted`.
4. For each `r.closed[0 ..< closed_count]`: the attempt gets `ended = at` unless
   it is already closed, `closed`, `output`, `failure`, and
   Success -> `Done`, Failure -> `Failed`, Unlaunched -> `Unlaunched`,
   Uncertain -> `Uncertain`.
5. If `r.terminal.cause != .None`, set `ending`.

A serial of 0 or above 256, or a closed receipt without an attempt, sets `bad`.
Entries stay within `MAX_ATTEMPTS`: at most one current entry for each of 256
serials plus 256 replaced ones.

### 5.3 `timeline_screen`

```odin
#+build darwin
package timeline_screen

MUTANT :: #config(TIMELINE_SCREEN_MUTANT, "")
SCREEN :: appshell.Screen{title = "Timeline", source = {id = "timeline", visible_ms = 1000, hidden_ms = 5000, ...}, ...} // menu = nil

VERB_SHOW :: u8(1)
ATTEMPT_BITS :: 13 // attempt numbers are at most 2*(4096-1) = 8190
MAX_RUN :: u64(1) << 43 - 1
// 0 means nothing. attempt 0: no step selected.
show_key   :: proc "contextless" (run, attempt: u64) -> (key: u64, ok: bool)
show_parts :: proc "contextless" (key: u64) -> (run, attempt: u64)

Output_State :: enum u8 {
	None,       // no step is selected
	Pending,    // the step has not ended
	Not_Stored, // literal and pass steps, or a step without output
	Shown,
	Damaged,    // size, digest, mode or encoding is wrong
	Unreadable,
}

Event_Line :: struct {
	row: runhost.Event_Row,
	at:  u64, // ms from the start
	step: u32, // valid when row.has_key
}

Step_Row :: struct {
	using entry: runtrace.Attempt,
	ordinal:     u32, // 1 for the first shown attempt of its ticket
}

// One immutable snapshot, all in the arena of the draft.
Data :: struct {
	run:       u64, // 0: nothing is followed yet
	attempt:   u64, // the step whose output this is
	recorded:  bool, // false: the run has no journal yet
	revision:  u64,
	ending:    rs.Cause,
	open:      bool, // runtrace.trace_open
	now:       u64, // offset: the clock while open, else the last event
	attempts:  []Step_Row, // in order of issue
	omitted:   int,
	steps:     []string, // by step index; empty when the names are unknown
	events:    []Event_Line, // oldest first
	output:    Output_State,
	lines:     []string, // Shown: wrapped output
}

File_State :: enum u8 {Read, Missing, Refused, Failed}
Stamp :: struct {device, inode, size: u64, seconds, nanoseconds: i64}

// The effects of the reader. Production binds runstore and the run folders.
Store :: struct {
	user:    rawptr,
	stamp:   proc(user: rawptr, home: string, run: u64) -> (Stamp, File_State),
	journal: proc(user: rawptr, home: string, run: u64, observe: runstore.Observer, ctx: rawptr) -> (rs.Header, runstore.Reason),
	file:    proc(user: rawptr, home: string, run: u64, name: string, buf: []u8) -> (int, File_State),
	now_ms:  proc(user: rawptr) -> u64, // the clock of the journal
}
native_store :: proc() -> Store

Reader :: struct {/* private fields */}
reader_open  :: proc(store: Store, home: string, a: mem.Allocator) -> (^Reader, bool)
reader_read  :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status
reader_act   :: proc(r: ^Reader, action: appmodel.Action) -> u8 // 0 worked
reader_close :: proc(r: ^Reader)

// Cuts text into lines of at most COLUMNS columns. The lines borrow text.
COLUMNS :: 80
wrap :: proc(text: string, a: mem.Allocator) -> ([]string, bool)
```

`Reader`, `Store` and `wrap` are public because the driver and the tests use them,
as in the Runs screen.

### 5.4 `operations_screen`

```odin
#+build darwin
package operations_screen

MUTANT :: #config(OPERATIONS_SCREEN_MUTANT, "")
SCREEN :: appshell.Screen{title = "Operations", source = {id = "operations", visible_ms = 2000, hidden_ms = 30000, ...}, ...} // act = nil, menu = nil

MAX_TAIL    :: 64 * 1024
MAX_ENTRIES :: 512
MAX_SERVICES :: 16

Text  :: struct {bytes: [64]u8, n: u8}
Entry :: struct {name, event, detail: Text} // detail.n 0: null

Service :: struct {
	last:     Entry,
	restarts: int, // in the shown tail
}

Data :: struct {
	entries:  []Entry, // newest first
	services: []Service, // ordered by name
	skipped:  int, // lines that are not in the format
	cut:      bool, // older lines exist that are not shown
	absent:   bool, // no log yet
}

Which :: enum u8 {Current, Rotated}
Log_Folder :: struct {fd: i32, device: u64}
Store :: struct {
	user:   rawptr,
	folder: proc(user: rawptr, home: string) -> (Log_Folder, File_State),
	open:   proc(user: rawptr, folder: Log_Folder, which: Which) -> (fd: i32, stamp: Stamp, state: File_State),
	// The last len(buf) bytes of a file of size bytes. whole: it starts at buf[0].
	tail:   proc(user: rawptr, fd: i32, size: u64, buf: []u8) -> (n: int, whole: bool, state: File_State),
	close:  proc(user: rawptr, fd: i32),
}
// Stamp as in 5.3, declared again: neither screen imports the other. File_State
// also has .Replaced: a regular private file without a link, rotated away
// between its open and its check.

// {"detail":null|"x","event":"x","name":"x"} exactly as appservice writes it.
parse_line :: proc "contextless" (line: string) -> (Entry, bool)
```

`parse_line` accepts only the byte layout of `format_line`
(`odin/appservice/log_darwin.odin:64`) with values of 1 to 64 bytes from
`[a-z0-9_-]` (`appservice.valid_name`). A JSON parser is not needed.

## 6. Reading a run

The worker thread owns all of this.

### 6.1 Request

`reader_act` accepts `VERB_SHOW`, stores the key and returns 0. The hub reads the
section at once afterwards (`odin/appmodel/feed.odin:93-101`). Any other verb
returns `appmodel.CODE_UNSUPPORTED`. Key 0 means paused. Before the source is open the
hub itself answers `CODE_UNSUPPORTED`, so a caller waits for the first snapshot (5.1).

### 6.2 `reader_read`

1. Key 0: no call to the store, also when `full`. If this reader has not published
   anything yet, publish the empty `Data{run = 0}` once: it tells the screen that the
   source is open. Set `announced` only after the draft is complete, so that a failed
   allocation is tried again. Otherwise `.Unchanged`, and the last snapshot stays.
   Any other successful publish sets `announced` too.
2. `stamp` before the read, so a change during the read is seen next time.
   * `.Missing`: publish `Data{run, recorded = false}` once.
   * `.Refused` or `.Failed`: the problem "Run N cannot be read.", `.Failed`.
3. If the run, the stamp and the attempt are the ones last published and the read
   is not `full`: when the trace is open and the clock moved to another second,
   go to step 6, else `.Unchanged`.
4. If the run or the stamp changed, or `full`: read the journal into the scratch
   trace and events, in the scratch slot, not in the kept one. The result counts
   only if the reason is `.None`. Then swap the slots.
   * `.Ownership_Lost`, `.Stale` and `.Busy` are races with the writer: return
     `.Unchanged` and count them. From the fifth in a row on one run, `.Failed`
     with "Run N changes too fast to read." Another run, a pause or any result
     that is not a race resets the count. A changed stamp alone does not.
   * `.Missing`: as in step 2.
   * Every other reason: `.Failed`, "The journal of run N is damaged." for
     `.Corrupt`, `.Identity_Mismatch` and `.Incomplete`, else "Run N cannot be read."
   * A trace that is `bad` counts as damaged.
   * If the stamp after the read differs from the one before, keep the data and
     let the next read see the difference.
5. If the run changed: read the step names (6.3). If the run, the attempt, the
   phase of the attempt or `full` changed: read the output (6.4).
6. Copy trace, events, names and lines into the draft, set `now`, publish.

`now` is `max(clock - start, last)` while the trace is open, else `last`. A clock
below `start` (the machine started again since) gives `last`.

Cost: an image is at most 144 + 4095 * 1088 bytes, about 4.5 MB, plus the seal.
It is read at most once a second and only while the run writes. Memory of the
reader: two traces, two arrays of 4096 `Event_Line`, one 1 MiB source buffer
allocated only while names are read, and one buffer of 65537 bytes. A snapshot
copies only the output it shows, at its validated size.

If the journal of one run is refused while the screen still holds another run, the
problem line names the refused run. The header and the list always use `Data.run`
(I8).

### 6.3 Step names

A journal has step indices only. The names are in `h-<16 hex>/source`.

1. Read at most 1 MiB. Its SHA-256 must equal `header.identity.definition`.
2. Parse it with `core:encoding/json` in the scratch arena. Collect the names in
   `parameters` of the root object and of each object in `bases` that have no
   `default`, each name once, at most 64.
3. Bind each to a placeholder: `p0`, `p1` and so on. The inputs of a run are not
   stored. They differ from each other because equal texts could make two branch
   labels equal. Only names and kinds are used, never a bound text.
4. `flowplan.compile(source, bindings, a)`. Copy `flowplan.step(&plan, i).id` and
   the kind of its node for every step, then `flowplan.release`.

If any part fails, `steps` is empty and the screen says "step 3" (index plus one).
That is no problem of the run and sets no problem text.

### 6.4 Output

For the selected attempt:

* not ended: `.Pending`;
* `output.size == 0`, or a known node kind of Literal, Pass or Fail: `.Not_Stored`;
* else take the bound of the engine: `flowrun.result_limit(kind, ticket.wave)`,
  or for an unknown kind 4096 bytes in a wave and `MAX_RESULT_BYTES` (65536)
  outside one. A receipt above it gives `.Damaged` without a read.
* read `runhost.result_name(rs.Key{header.identity, ticket, attempt}, output)`:
  `.Missing` gives `.Not_Stored` if the kind is unknown, else `.Damaged`.
  `.Refused` gives `.Damaged`, `.Failed` gives `.Unreadable`.
* The number of bytes must equal `output.size`, the SHA-256 must equal
  `output.hash`, and `flowrun.text_ok` with that bound must accept it (UTF-8,
  not blank, no NUL). Otherwise `.Damaged`,
  and no byte of it is shown.

`wrap` splits at `\n` (a `\r` before it is dropped) and then at 80 columns. A rune
counts `unicode.normalized_east_asian_width`, a tab counts 1. The cut is at the
last space among the last 20 columns, else before the rune that does not fit.
A rune of width 0 is never moved to the next line. An empty line stays a line.

### 6.5 `native_store`

`approot.open_explained(home, .Runs, false)` gives the runs folder. From there on
every step is `openat` with `NOFOLLOW`, `CLOEXEC`, `NONBLOCK` and, for folders,
`DIRECTORY`: `<N>`, then `h-<16 hex of N>` for `file` and `<16 hex of N>` for
`stamp`. Paths are never joined for opening.

* `journal`: open `<N>`, call `runstore.committed(fd, run, observe = ..., observe_ctx = ...)`
  with `durable` false, return `status.reason`.
* `file`: the opened file must be regular, owned by the user, mode 0600, with one
  link and at most `len(buf)` bytes, on the device of its folder. Read all, then
  compare size and inode with a second `fstat`. Otherwise `.Refused`.
* `stamp`: `fstatat` of `journal` with `SYMLINK_NOFOLLOW`.
* `now_ms`: `flowrun.native_now_ms()`.

`ENOENT` is `.Missing`, `ELOOP`, `ENOTDIR` and `EACCES` are `.Refused`, the rest
`.Failed`. Every descriptor is closed by a `defer` right after its check.

## 7. The Timeline screen

`Screen_State` (private): three lists (runs, steps, events) and one for the
output, `run`, `attempt`, `tab`, `focus {Runs, Rows}`, `follow: rundecide.Follow`.

Layout, in points relative to `v.area` (1180 x 840 at the default window):

| Part | Rectangle |
| --- | --- |
| Title "Timeline" | baseline 30, x 24 |
| Run list | left 0, top 64, width 240, to the bottom, rows of 44 |
| Head of the run | x 256: "Run 12 · daily v3 · Completed", baseline 30, and "4 steps · 12.4 s", baseline 50 |
| Tabs **Steps** and **Events** | top 64, height 36, each 96 wide, from x 256 |
| Steps | left 240, top 100, rows of 28, to 240 above the bottom |
| Output pane | the last 240 points: a head of 28, then lines of 18 in `Small` |
| Events | left 240, top 100, rows of 24, to the bottom |

A step row, from its left edge: name at 16 (220 wide), state at 244 (100), duration
at 352 (80), track from 448 to 16 before the right edge, 10 high, centered. The
track is `theme.subtle`. The bar uses `rundecide.bar(started, end, max(Data.now, 1), track)`
where `end` is `ended`, or `Data.now` while open. An attempt that was never launched
has no bar. A second or later attempt shows "q #2"; the number counts the attempts
of the same ticket in `attempts` and is `Step_Row.ordinal`, set by the reader.

Colors: Running `sky`; Waiting, Answered, Rejected and Reserved `amber`; Done
`emerald`; Failed and Uncertain `coral`; Unlaunched and Replaced `ink_muted`. The
state is always written too, so color is never the only sign.

An event row: offset at 16 (90), kind at 112 (130), step at 248 (200), attempt at
456 (60), outcome at 524 (120), cause at 652 (rest). Kind, outcome and cause come
from `runhost.event_row_names`.

Durations: below 1 s "840 ms", below 60 s "12.4 s", below 1 h "3 m 05 s", else
"2 h 07 m". Round down.

Texts:

| Case | Text |
| --- | --- |
| No runs | No runs yet. Start one with: noko run <workflow> |
| A run is selected and there is no Timeline data yet, or `run` differs from `Data.run` | Loading run 12… |
| The selected number is above `MAX_RUN` | Run 8796093022208 has a number too large to show its steps. |
| Not recorded | This run has not written its first event yet. |
| No step selected | Select a step to see its output. |
| The selected step differs from `Data.attempt` | Loading output… |
| `.Pending` | This step has not finished. |
| `.Not_Stored` | The output of this step is not stored. |
| `.Damaged` | The stored output does not match the run and is not shown. |
| `.Unreadable` | The output cannot be read. |
| `omitted > 0` | 12 replaced attempts are not shown. |

The state in the head comes from the Runs data (`runs_screen.Data`), because only
that reader knows whether a process owns the run. If the run is open there but not
Running, the head adds "not running", and `now` is replaced by the last event for
the shown duration.

Input:

* A click on a run, step or tab selects it and moves the focus there. Run rows use
  target kind 1 with the run number, step rows kind 2 with `show_key(run, attempt)`,
  tabs kinds 3 and 4. A step click counts only for the run that is selected and in
  `Data`. Numbers above `MAX_RUN` are drawn without a target; selecting one by key,
  at first display or from the menu shows why it has no steps and asks nothing.
* Up and Down move in the focused list and reveal the row. Left and Right change
  the focus. Tab is left to the shell.
* Another run clears the step, the row lists and the output offset.
* Scrolling goes to the list under the pointer.

Following: a private `pump(s, v)` takes `follow_due`, posts with `view_post` and
calls `follow_posted` if accepted. It runs after Click, Key, Data and Shown. Before the
first snapshot nothing is due, so a selection made earlier is posted by the `Data` event
of that snapshot.

| Event | Action |
| --- | --- |
| Shown | with no run selected, select the newest of the Runs data; `follow_want(show_key(run, attempt))`; pump; return false unless the selection changed |
| Data | `follow_data(has_snapshot)`, where `has_snapshot` is the `ok` of `view_data(v, "timeline", Data)`: a change of health alone also sends `Data`; pump; return true |
| Outcome | `follow_outcome(ticket, code == 0)`; return true |
| Hidden | `follow_want(0)`; pump |

`Shown` is also what resumes after `Hidden`. A selected run that is no longer in the
Runs data stays selected. The Runs data is limited to 256 rows.

## 8. The Operations screen

Top to bottom, 24 points in from the left:

1. Title "Operations" and, below, "In the newest 256 of 300 runs" when the Runs data
   is cut.
2. Four tiles of 64 points height from the Runs data: **Active** (Running,
   Nonterminal), **Waiting**,
   **Failed**, **Completed**. A tile is a surface, a number in `Title` and a name in
   `Small`. While the Runs data is loading the subtitle says "Counting runs…".
3. "Needs attention": the rows whose state is Waiting, Nonterminal, Failed or
   Unreadable, newest first, 36 points each, at most 5 visible rows with their own
   scrolling. A row has number, workflow, state, cause or question, and
   `noko session show N`. Empty: "No run needs attention."
4. "Service": one line per service: name, last event and detail, and "3 restarts"
   when there are any. A last event of `disabled` or `aborted` is `coral`,
   `restarted` is `amber`.
5. "Service log": rows of 24, newest first: name, event, detail. Below the title:
   "The log has no times." and, if any, "2 lines were skipped."

A private `tally(data: ^runs_screen.Data) -> Tally` makes the four counts and a fixed
`[runs_screen.MAX_RUNS]u16` of indices for part 3 in one pass. `build` and the scroll
event call it. Nothing is kept between calls, because the shell sends `Data` only to
the section that changed and a borrowed row must not outlive a model update.
Timeline and Operations name `runs` in `Screen.uses`, so a change of its data or
health rebuilds them while they are shown. The pass
is limited to 256 rows, and runs once for each publication of the Runs data: the
screen keeps the counts and row indices with that publication's number.

The health of the Runs source is read by name (`runs_screen.problem_of`), apart
from the log's own. A failed read keeps the rows, which Operations and Timeline
then mark as possibly out of date; before the first rows they say the failure
instead of loading or empty.

Reader: one attempt opens the logs folder once and each file at most once; the
marks and the bytes of a file come from one descriptor, and all are closed with
the attempt. A replaced file, or one file under both names, repeats the attempt,
at most `MAX_ATTEMPTS` (3) times, after which what is shown stays. Unchanged marks
and not `full`: `.Unchanged`. Read the
last 64 KiB of the current file. If it is `whole` and has fewer than 512 entries,
read the tail of the rotated file for the rest. Drop the first piece of a tail that
is not whole, up to its first `\n`, and a last line without `\n` (it is still being
written). A missing current file with no rotated file gives `absent`: "No service
events yet." `.Refused` and `.Failed` give the problem "The service log cannot be
read." `native_store` opens `approot.open_explained(home, .App, false)`, then `logs`
and the file by `openat`, with the file rules of 6.5 except that the size may be
larger than the buffer. It never takes `supervisor.lock`. A rotation between the two
opens shows one file under both names, which is read again.

## 9. Ownership and failure

| Thing | Owner | Released |
| --- | --- | --- |
| `Reader` and its buffers | the hub, as `state` of the source | `reader_close` on the worker |
| Scratch arena of the reader | the reader | emptied at the start of each read, destroyed in `reader_close` |
| Slots `kept` and `scratch` | the reader | swapped by index, freed in `reader_close` |
| Step names | an arena of the reader | reset when the run changes, before the new names are read |
| `flowplan.Plan` | `read_names` | `defer flowplan.release` directly after the success check |
| `Data` and all it points to | the snapshot arena | the hub |
| `home` | `appmodel.Env` | outlives the hub |
| `Screen_State` | the shell | `destroy` |
| Descriptors | the procedure that opened them | `defer posix.close` |

Every pointer, slice and string field in a struct gets a `// lifetime:` comment.
`reader_open` checks each allocation and frees the partial reader through
`reader_close`, which accepts nil fields.

The observer runs inside `committed` with the `context` of the caller. It writes only
into the scratch slot and does not allocate. It ignores revision 1, whose record is
nil, and stops storing at `rs.MAX_REVISION` entries by setting `bad`.

Failure paths:

* No memory for a snapshot: the problem "Not enough memory.", `.Failed`. The old
  snapshot stays and `published` is not set, so the next read tries again.
* `signal_stopped(stop)` is checked before the journal, the source and the output.
  It returns `.Unchanged` without marking anything as published.
* A `.Failed` read keeps the kept slot as it was. The screen shows the problem line
  over the old data.
* The worker is shared by all screens. The longest job is one journal read of 4.5 MB
  or one compile of a 1 MiB source. Neither waits for a lock.

## 10. What is modeled and proved

* **Quint** for the follow rule. It has state on two threads, and its failures (a
  second request, a stale worker) are hard to see in a unit test.
* **Lean** for `bar`. It is arithmetic with division and two clamps.
* **Neither** for the fold: it follows the journal's own model
  (`odin/runstate/model.qnt`), and the unit tests give hand-written histories.
* Visible rows are already proved in `odin/appshell/decide/proofs/Rows.lean`.

### 10.1 `odin/appscreens/timeline/decide/follow.qnt`

```quint
// What the Timeline screen wants and what its worker follows. Key 0 is nothing.
// odin/appscreens/timeline/decide/replay drives rundecide through these traces.
module follow {
  type Request = { ticket: int, key: int }
  type Answer = { ticket: int, ok: bool }

  var wanted: int
  var sent: int
  var known: bool
  var asked: int            // Follow.pending
  var ticket: int           // 0: none
  var held: bool
  var ready: bool           // the screen has the first snapshot
  var opened: bool          // the worker opened the source
  var nextTicket: int
  var queue: List[Request]  // accepted, not yet run
  var answers: List[Answer] // run, not yet delivered
  var target: int           // what the worker follows
  var lastAction: str
  var argument: int

  pure def isDue(r: bool, t: int, h: bool, k: bool, w: int, s: int): bool =
    r and t == 0 and not(h) and (not(k) or w != s)

  action keepOpening = all { ready' = ready, opened' = opened }

  action init = all {
    wanted' = 0, sent' = 0, known' = true, asked' = 0, ticket' = 0, held' = false,
    nextTicket' = 1, queue' = [], answers' = [], target' = 0, lastAction' = "init", argument' = 0,
    ready' = false, opened' = false,
  }

  action want(k: int): bool = all {
    wanted' = k, held' = if (k != wanted) false else held,
    sent' = sent, known' = known, asked' = asked, ticket' = ticket, nextTicket' = nextTicket,
    queue' = queue, answers' = answers, target' = target, lastAction' = "want", argument' = k,
    keepOpening,
  }

  action post = all {
    isDue(ready, ticket, held, known, wanted, sent),
    queue' = queue.append({ ticket: nextTicket, key: wanted }),
    asked' = wanted, ticket' = nextTicket, nextTicket' = nextTicket + 1,
    wanted' = wanted, sent' = sent, known' = known, held' = held,
    answers' = answers, target' = target, lastAction' = "post", argument' = 0,
    keepOpening,
  }

  // The hub had no room.
  action refuse = all {
    isDue(ready, ticket, held, known, wanted, sent),
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket, held' = held,
    nextTicket' = nextTicket, queue' = queue, answers' = answers, target' = target,
    lastAction' = "refuse", argument' = 0, keepOpening,
  }

  action work(ok: bool): bool = all {
    length(queue) > 0,
    queue' = tail(queue), answers' = answers.append({ ticket: head(queue).ticket, ok: ok }),
    target' = if (ok) head(queue).key else target,
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket, held' = held,
    nextTicket' = nextTicket, lastAction' = "work", argument' = if (ok) 1 else 0,
    keepOpening,
  }

  action deliver = all {
    length(answers) > 0,
    answers' = tail(answers),
    ticket' = if (head(answers).ticket == ticket) 0 else ticket,
    sent' = if (head(answers).ticket == ticket and head(answers).ok) asked else sent,
    known' = if (head(answers).ticket == ticket) head(answers).ok else known,
    held' = if (head(answers).ticket == ticket) not(head(answers).ok) else held,
    wanted' = wanted, asked' = asked, nextTicket' = nextTicket, queue' = queue, target' = target,
    lastAction' = "deliver", argument' = if (head(answers).ok) 1 else 0,
    keepOpening,
  }

  // The first read of the worker opens the source and publishes a snapshot.
  action openSource = all {
    not(opened),
    opened' = true, ready' = ready,
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket, held' = held,
    nextTicket' = nextTicket, queue' = queue, answers' = answers, target' = target,
    lastAction' = "openSource", argument' = 0,
  }

  // The health changed and there is no snapshot yet.
  action notice = all {
    not(ready),
    held' = false, keepOpening,
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket,
    nextTicket' = nextTicket, queue' = queue, answers' = answers, target' = target,
    lastAction' = "notice", argument' = 0,
  }

  // A snapshot arrives.
  action data = all {
    opened,
    ready' = true, opened' = opened, held' = false,
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket,
    nextTicket' = nextTicket, queue' = queue, answers' = answers, target' = target,
    lastAction' = "data", argument' = 0,
  }

  action step = {
    nondet k = Set(0, 1, 2).oneOf()
    nondet ok = Set(true, false).oneOf()
    any { want(k), post, refuse, work(ok), deliver, openSource, notice, data }
  }

  val safe = and {
    ready implies opened,
    (length(queue) > 0) implies opened,
    length(queue) + length(answers) <= 1,
    (ticket == 0) iff (length(queue) + length(answers) == 0),
    (ticket == 0 and known) implies sent == target,
    (ready and ticket == 0 and not(held) and not(isDue(ready, ticket, held, known, wanted, sent))) implies target == wanted,
  }

  run latest_wins_run =
    init.then(openSource).then(data).then(want(1)).then(post).then(want(2)).then(work(true)).then(deliver)
      .expect(target == 1 and isDue(ready, ticket, held, known, wanted, sent))
      .then(post).then(work(true)).then(deliver).expect(target == 2 and sent == 2)

  run failed_waits_run =
    init.then(openSource).then(data).then(want(1)).then(post).then(work(false)).then(deliver)
      .expect(held and not(isDue(ready, ticket, held, known, wanted, sent)))
      .then(data).expect(isDue(ready, ticket, held, known, wanted, sent))
      .then(post).then(work(true)).then(deliver).expect(target == 1)

  run pause_run =
    init.then(openSource).then(data).then(want(1)).then(post).then(work(true)).then(deliver)
      .then(want(0)).then(post).then(work(true)).then(deliver).expect(target == 0)

  run refused_run =
    init.then(openSource).then(data).then(want(1)).then(refuse).expect(ticket == 0)
      .then(post).expect(ticket == 1)

  run opening_run =
    init.then(want(1)).expect(not(isDue(ready, ticket, held, known, wanted, sent)))
      .then(notice).expect(not(isDue(ready, ticket, held, known, wanted, sent)))
      .then(openSource).expect(not(isDue(ready, ticket, held, known, wanted, sent)))
      .then(data).expect(isDue(ready, ticket, held, known, wanted, sent))
      .then(post).then(work(true)).then(deliver).expect(target == 1 and sent == 1)
}
```

Known traps from the shell slice: braces must balance, and no definition may use the
built-in name `next` (QNT101). If `argument` or another name clashes with a builtin,
rename it in the model and in the replay.

`decide/replay/main.odin` follows `odin/appmodel/replay/main.odin`. For each step it
calls `follow_want`, `follow_due` + `follow_posted`, `follow_due` only (`refuse`),
`follow_outcome`, `follow_data(true)` for `data` or `follow_data(false)` for `notice`,
does nothing for `work` and `openSource`, and compares `wanted`, `sent` (only when
known), `known`, `ticket`, `held`, `ready` and the result of `follow_due` with the state. It fails on a trace without steps or with an unknown action.

### 10.2 `odin/appscreens/timeline/decide/proofs/Bar.lean`

```lean
/-
The time bar of odin/appscreens/timeline/decide/bar.odin over Nat. `total` is
positive, `w` is the track and `m` the smallest bar, in 1/64 points.
-/

def scaled (t total w : Nat) : Nat := min t total * w / total

def left (s total w m : Nat) : Nat := min (scaled s total w) (w - m)

def right (s e total w m : Nat) : Nat := max (scaled e total w) (left s total w m + m)

theorem scaled_le (t total w : Nat) : scaled t total w ≤ w := by
  unfold scaled
  exact Nat.div_le_of_le_mul (Nat.mul_le_mul_right w (Nat.min_le_right t total))

theorem scaled_mono (s e total w : Nat) (h : s ≤ e) : scaled s total w ≤ scaled e total w := by
  unfold scaled
  exact Nat.div_le_div_right (Nat.mul_le_mul_right w (by omega))

/-- The bar is inside the track and at least `m` wide. -/
theorem inside (s e total w m : Nat) (h : m ≤ w) :
    left s total w m + m ≤ right s e total w m ∧ right s e total w m ≤ w := by
  have h1 := scaled_le e total w
  unfold right left
  omega

/-- The bar covers the exact interval. -/
theorem covers (s e total w m : Nat) :
    left s total w m ≤ scaled s total w ∧ scaled e total w ≤ right s e total w m := by
  unfold right left
  omega

/-- A later start is never drawn further left. -/
theorem ordered (a b total w m : Nat) (h : a ≤ b) : left a total w m ≤ left b total w m := by
  have h1 := scaled_mono a b total w h
  unfold left
  omega

/-- The product fits a signed 64 bit integer. -/
theorem no_overflow (t total w : Nat) (ht : total ≤ 2^40) (hw : w ≤ 2^20) :
    min t total * w < 2^63 := by
  have h := Nat.mul_le_mul (Nat.le_trans (Nat.min_le_right t total) ht) hw
  simp only [Nat.reducePow, Nat.reduceMul] at h ⊢
  omega
```

## 11. Files

| File | Change |
| --- | --- |
| `odin/appscreens/timeline/decide/{bar,follow}.odin`, `decide_test.odin`, `follow.qnt`, `proofs/Bar.lean`, `replay/main.odin` | new |
| `odin/appscreens/timeline/trace/{trace.odin,trace_test.odin}` | new |
| `odin/appscreens/timeline/{timeline,reader,names,wrap,store_darwin,view}.odin`, `timeline_test.odin`, `view_test.odin` | new |
| `odin/appscreens/operations/{operations,reader,store_darwin,view}.odin`, `operations_test.odin` | new |
| `odin/cmd/noko-app/screens.odin` | two imports, two lines |
| `tests/app_runs/{check.py,mutants.py,driver/main.odin}` | new |
| `mise.toml` | the task of section 12, its name in `[tasks.test]`, two packages in the two existing `-vet-packages` lists of `noko-app` |
| `ODIN-PACKAGES.md` | four lines in "Noko app" |

Test files start with `#+test` above the package clause
(`scripts/check-test-tags.py`). Files stay below 1,000 lines.

## 12. Checks

Expected values below are written from the journal rules and the layout of section 7,
not copied from output.

### 12.1 Unit tests

`appscreens/timeline/decide`, 6 tests:

| Test | Expectation |
| --- | --- |
| `bar_values` | track 640. (0,1000,1000) -> 0,640. (500,750,1000) -> 320,480. (999,1000,1000) -> 512,640. (0,0,1000) -> 0,128. (2000,3000,1000) -> 512,640. (0,0,0) -> 0,128. Track 127 and `MAX_TRACK+1` -> 0,0 |
| `bar_scan` | all start <= end in 0..50 of total 50 on tracks 128, 129 and 640: inside, at least 128 wide, `left` never falls |
| `bar_limits` | `max(u64)` times on `MAX_TRACK` stay inside |
| `follow_opening` | the calls of `opening_run`: nothing is due after `follow_want(1)` nor after `follow_data(false)`; key 1 is due after `follow_data(true)`, and stays due while no post was accepted |
| `follow_latest` | the steps of `latest_wins_run`; at no time a second due request |
| `follow_failure` | the steps of `failed_waits_run`; a foreign ticket changes nothing |

`appscreens/timeline/trace`, 7 tests, records written by hand with start 1000:

| Test | Records | Expectation |
| --- | --- | --- |
| `two_steps` | reserve 1000, dispatch 1000, complete 1010, reserve 1010, dispatch 1020, complete 4020 + succeeded | attempt 1: 0/0/10 Done. Attempt 2: 10/20/3020 Done. `ending` Succeeded, `last` 3020 |
| `recovered_unlaunched` | reserve attempt 1, recover issues attempt 2 | one entry with attempt 2 and the old `issued` |
| `repeated_command` | reserve, dispatch, recover at 1500 issues attempt 2 | attempt 1 Replaced, ended 500; attempt 2 Reserved |
| `waiting_answer` | reserve, park, answer_true, dispatch | Waiting, Answered, Running in this order |
| `stop_closes` | two dispatched, stop closes both Uncertain | both Uncertain at the time of the stop, not open |
| `replaced_bound` | 300 repeats of one ticket | 257 entries, 44 omitted, latest is the last attempt |
| `clock` | times 1000, 5000, 3000 | offsets 0, 4000, 4000 |

For `replaced_bound`: 301 attempts, 300 of them replaced, 256 kept, so 44 omitted and
256 + 1 entries.

`appscreens/timeline`, 24 tests with a fake `Store`:

| Test | Expectation |
| --- | --- |
| `keys` | parts of `show_key(12, 8190)` are 12 and 8190; run above `MAX_RUN` and attempt 8192 are refused |
| `reads_on_change` | 10 reads with one stamp: 1 journal call. New stamp: 2. `full`: 3. A new reader with key 0: the first read is `.Published` with `run` 0, the next ones `.Unchanged`, also when `full`; no call of `stamp`, `journal` or `file`. Key 0 after a run was published: `.Unchanged` |
| `races_are_quiet` | four races are `.Unchanged`, the fifth `.Failed`, then a success publishes; another run, a missing or refused journal, a success or a pause in between starts again |
| `open_fails_cleanly` | every failing allocation of `reader_open` leaves no reader |
| `output_limits` | the engine's bound of each kind and wave, shown whole or not at all |
| `runs_failure_is_flagged` | a failed Runs read is neither loading nor empty; old rows are flagged and kept with the selection |
| `runs_notice_clears_the_tabs` | with the detail kept and no run rows, the notice stays in the run column |
| `failed_view_reads` | a failed first and later read keep health and rows as the worker does |
| `stale_step_hits` | a press on a step of one run selects nothing after another run is chosen |
| `unsupported_run_numbers` | `MAX_RUN` is followed, `MAX_RUN + 1` is explained and asks nothing |
| `index_follows_rows` | cached places follow reordered, missing and replaced runs and attempts |
| `work_follows_view` | rows visited per frame, scroll and arrow are the same for 40 and for thousands |
| `failed_read_keeps_data` | an observer that reported 3 records and then `.Corrupt`: `.Failed`, and the next good read has only the good records |
| `events_match_cli` | `event_row_names` of a hand-written history give the spellings in `noko session events` |
| `names` | a plan with two required parameters gives the ids `a`, `q`; one changed source byte gives no names |
| `output_checked` | text `answer` is shown; a changed byte, a longer file and invalid UTF-8 are `.Damaged` with no lines; literal is `.Not_Stored` |
| `live_clock` | open trace: clock +999 ms within the same second `.Unchanged`, next second `.Published`; ended: always `.Unchanged`; a clock below the start gives `last` |
| `wrapping` | 80 `a` one line, 81 two; 41 wide characters 40 + 1; a cut at a space; a combining mark stays; `a\n\nb` three lines |
| `follows_selection` | on the rig, with Runs data but no Timeline snapshot: frames and a click on run 1 leave `hub.queued` at 0. The empty snapshot arrives: exactly one action with the key of run 1. After its outcome a click posts another run once, and leaving posts 0. A second rig without a click posts the newest run |
| `data_of_other_run` | snapshot of run 1 with run 2 selected: "Loading run 2…" and no step row |
| `texts` | every text of section 7 |
| `keyboard` | Up, Down, Left, Right and the revealed row |

`appscreens/operations`, 16 tests: `parse_valid` (null and text detail), `parse_refused`
(changed key order, space, upper case, 65 bytes, empty value, trailing byte),
`tail_edges` (cut first line, torn last line), `rotated` (rest comes from `.1`, never
above 512), `services` (last event and restarts by name), `reads_on_change`, `counts`
(one run of each state gives active 2, waiting 1, failed 1, completed 1 and attention
4), `texts`, `handles_per_poll` (one folder and two descriptors, no tail when
unchanged, all closed), `rotation_retries`, `native_log_checks` (real files),
`failed_reads_are_told`, `runs_failure_is_flagged`, `counts_once_per_publication`,
`open_fails_cleanly`, `close_failures_are_told`. The file changes of `native_log_checks`
are in `tests/app_runs/logfixture`, which only the tests import. The home, journal and
host file of the Timeline native store tests are made by
`tests/app_runs/timelinefixture` for the same reason.

### 12.2 `tests/app_runs/check.py`

`model`, `source` and `run` as in `tests/app_shell/check.py`. Import its helpers
(`Box`, `content`, `quint`, `require`, `equal`, `close_to`, `private`) by adding
`tests/app_shell` to `sys.path`. Name the import `app_shell_check` through
`importlib`, because both files are called `check.py`.

* `model`: the five witnesses, 20 random traces, the replay, and two model mutants that
  must each violate `safe`: `r and t == 0 and not(h)` -> `r and not(h)` (a second
  request: the trace ends with two outstanding, the open one and then the next ticket,
  no key 0 while ticket 1 is open) and `r and t == 0` -> `t == 0` (a
  request before the source is open: the trace ends with the post of ticket 1 with a
  nonzero key and no answer). In both, the
  screen's ticket, next ticket, asked and wanted are those of the queued tail, what
  is wanted is not known to be sent, and before the first delivery `known` is true
  and `sent` 0. The verdict
  is read strictly (`noko-app-shell.md`, section 10).
* `source`: in the new packages no `flock`, `O_CREAT`, `.CREAT`, `.WRONLY`, `.RDWR`,
  `unlink`, `rename`, `mkdir`, `status_snapshot`, `pinned_cancel` or `vendor:`. In
  `view.odin` no `posix`, `core:time`, `native_now_ms`, `core:os`.
* `run`, part `pixels`: published data, `shell_capture` at 1380 x 840, scale 1 and 2.
  Two attempts, [0, 5000) and [5000, 10000) of 10000 ms, both Done. The track is x 888
  to 1364 on the screen. At x 1007 the bar of row 1 (y 114) is BGRA `4a a3 16 ff` and
  row 2 (y 142) is the track `f6 f1 ee ff`; at x 1245 it is the other way round. The
  run list shows 18 rows ((840 - 64) / 44 = 17.6). With 40 and with 4095 events the
  frame has the same number of commands and labels, and 31 event rows
  (740 / 24 = 30.8).
* `run`, part `runs`: real `noko` with a private HOME and `fake_claude.py`. Run 1
  `daily`, run 2 `ask` finished with the output `answer`, run 3 `ask` held. The driver
  starts the hub with the sources of Runs, Timeline and Operations, waits (with a
  limit) for the first Timeline snapshot, which must have `run` 0, then posts keys and
  prints JSON with the published run and attempt: run 1, output (1,1), run 2, outputs
  (2,1) and (2,2), run 3, output (3,2). Every outcome of `VERB_SHOW` must be 0.
  Expected:
  * run 1: step `a` Done; events reserve, dispatch, complete success with cause
    succeeded on the last one;
  * run 2: steps `a`, `q`, both Done; output of `a` not stored, of `q` the line
    `answer`;
  * run 3: `a` Done, `q` Running, open; events reserve, dispatch, complete, reserve,
    dispatch, then only progress. In every run progress comes only while a dispatch
    is open, any number of times;
  * the files of runs 1 and 2, their `owner.lock` among them, are byte for byte the
    same afterwards, with the same types and modes. While the driver
    reads run 3, `noko session list` still says running and the process goes on.

  Stop the held run with SIGINT at the end; `tests/app_shell/held.py` ends it after a
  failure.
* `run`, part `damaged`: a copy of run 2 with one changed byte in its result file: the
  output is `Damaged`. With one changed byte in the journal: the problem text, no data.
* `run`, part `log`: a log of 3 good lines and 1 bad one, and an absent log.

* `run`, parts `session` and `records`: the shared controls of
  `noko-app-shell.md`, section 10.

No part shows a window. The driver refuses a HOME that is no private child of its
scratch folder (`tests/app_shell/kit`).

### 12.3 Mutation controls

Each value must fail exactly the named tests. A clean run comes before and after.

| Define | Value | Defect | Must fail |
| --- | --- | --- | --- |
| `RUNDECIDE_MUTANT` | `second_request` | `follow_due` ignores `ticket` | `follow_latest`, and the replay of `latest_wins_run` |
| `RUNDECIDE_MUTANT` | `post_unopened` | `follow_due` ignores `ready` | `follow_opening`, and the replay of `opening_run` |
| `RUNDECIDE_MUTANT` | `bar_overflow` | `left` is not limited to `track - MIN_BAR` | `bar_values`, `bar_scan`, `bar_limits` |
| `RUNTRACE_MUTANT` | `keep_old_open` | a replaced attempt is not ended | `repeated_command`, `replaced_bound` |
| `TIMELINE_SCREEN_MUTANT` | `reread` | the stamp is ignored | `reads_on_change`, `live_clock`, `failed_view_reads`, `refresh_rereads_damage` |
| `TIMELINE_SCREEN_MUTANT` | `trust_output` | the digest is not compared | `output_checked`, `output_limits`, `texts` |
| `TIMELINE_SCREEN_MUTANT` | `prefix_scan` | no place is kept: every lookup searches from the start | `work_follows_view` |

If a control fails other tests than these, find out why before changing the list.

### 12.4 The task

Append `"verify:app-runs"` to `depends` of `[tasks.test]` (`mise.toml:51`) and add at
the end of the file:

```toml
[tasks."verify:app-runs"]
description = "Verify the Timeline and Operations screens of the Noko app: package boundaries, Lean time bar, Quint follow rule with production replay, unit tests, offscreen pixels, real finished, held and damaged runs read without a change, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
timeline=odin/appscreens/timeline
python -B "$deps" "$timeline/decide" --forbid vendor --forbid odin/appmodel --forbid odin/appshell --forbid odin/runstate
python -B "$deps" "$timeline/trace" --require odin/runstate --forbid odin/appmodel --forbid odin/appshell --forbid odin/runhost --forbid odin/runstore --forbid vendor/emaki --forbid vendor/raven
python -B "$deps" "$timeline" --require odin/appshell --require odin/appscreens/runs --require odin/runstore --require "$timeline/decide" --require "$timeline/trace" --forbid odin/cmd --forbid odin/appscreens/operations --forbid vendor/raven
python -B "$deps" odin/appscreens/operations --require odin/appshell --require odin/appscreens/runs --forbid odin/cmd --forbid "$timeline" --forbid vendor/raven
python -B "$deps" odin/cmd/noko-app --require "$timeline" --require odin/appscreens/operations --forbid odin/cmd/noko --forbid vendor/raven
proof="$timeline/decide/proofs/Bar.lean"
if grep -nwE 'sorry|admit|native_decide|unsafe|partial|^axiom' "$proof"; then echo "proof hole or new axiom"; exit 1; fi
.raven/raven lean prove "$proof"
.raven/raven quint check "$timeline/decide/follow.qnt"
odin build "$timeline/decide/replay" -vet -o:none -out:"$d/follow-replay"
python -B tests/app_runs/check.py model "$d/follow-replay" "$d/model"
python -B tests/app_runs/check.py source
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in appscreens/timeline/decide:6 appscreens/timeline/trace:7 appscreens/timeline:29 appscreens/operations:17; do
    package="${row%:*}"; count="${row#*:}"; label=$(echo "$package" | tr / -)
    fixture=$(mktemp -d "$d/$mode/$label.XXXXXXXX")
    python -B tests/app_shell/harness.py first-run "$package" "$count" "$fixture" odin test "$root/odin/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$label-tests" -keep-executable
  done
  odin build tests/app_runs/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko-app -vet -vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,timeline_screen,operations_screen -o:"$mode" -out:"$d/$mode/noko-app"
  python -B tests/app_runs/check.py run "$d/$mode/driver" "$check_noko" "$d/$mode/run"
done
python -B tests/app_runs/mutants.py "$d/mutants" "$d/$check_tool"
'''
```

In `build:noko-app` and `verify:app-shell`, append
`,rundecide,runtrace,timeline_screen,operations_screen` to the `-vet-packages` list.
The task needs no entry in `scripts/verify_check_modes.py`: it takes its modes from
`check-modes.sh` and names no `.raven/bin/noko`.

In the build-free phase only `odin check <package> -vet -no-entry-point` and the given
`typecheck.py` may run. Everything in this section is then reported as NOT RUN.

## 13. Left open

* **Resume, rerun, answer and handover in the app.** The engine drives a run inside
  the calling process (`noko session resume`). On the shared worker it would stop every
  screen for the length of the run. It needs a child process owned by the supervisor.
  Until then the screens name the command.
* **Times of day and the 24h/7d/30d charts.** A run stores only milliseconds of
  `CLOCK_MONOTONIC_RAW`. Offsets and durations are exact; dates would need a new stored
  field in `runhost`, which this slice may not edit. File times are not used as a
  replacement, because a copy changes them.
* **Stall watchdog panel and nudge.** Runs from `noko run` have no monitor.
* **Live agent output.** Only finished step results are stored.
* **Outputs of literal and pass steps.** They are not stored as files.
* **Runs in an explicit `--store`**, and family, window and review journals.
  `committed` handles the plain journal only.
* **Opening the timeline from a row of the Runs or Operations screen.** The shell has no
  way for a screen to open another one. The slice that owns `appshell` could add
  `view_open(v, id, key)`, which sends the existing `Open_Key` event.
* **Copying output, searching events, VoiceOver.**
* `docs/migration/deferred.tsv` keeps its four `desktop:` rows until this slice is
  verified.

## 14. Gekko gaps

No new Metal, AppKit or Core Text binding is needed or added.

| Gap | API needed | Fallback here |
| --- | --- | --- |
| A block of wrapped, selectable text inside a `scene_paint` frame. Emaki has `document_view`, but it cannot be placed in a frame of quads and labels | `scene_paint.Text_Block{text, size_pt, width, first_line, clip}` with a line count from `text` | `wrap` at 80 columns on the worker, one label per visible line. In a narrow window a line can end in an ellipsis |
| Fixed-width font for `scene_paint.Label` | a font choice in `Label` | columns are aligned by x position |
| Text above a panel: labels lie above every rectangle | layers in `scene_paint` | no popups; the detail pane has its own area |
| Rounded and stroked quads for bars and tiles | corner radius in the quad primitive | plain rectangles |
| Accessible names for targets | an accessibility tree for `ui.Window` | none; left open |

Duplicated code seen:

* The visible-range calculation exists in Emaki at `terminal/view/geometry.odin:74`,
  `chart_view/interaction/pan.odin:56` and `page_catalog/grid.odin:407`, and in Noko in
  `odin/appshell/decide/rows.odin`. One proved helper in Gekko could replace them.
* `Stamp`, the private-file checks and `openat` walking exist in `runs_screen`,
  `runhost` (private) and now in both new screens. That is a Noko matter, not Gekko's:
  a small shared package is worth it once the parallel app slices are merged.
* Bukko is not part of this checkout, so duplication between Emaki and Bukko could not
  be compared.

## 15. Implementation instructions

1. Read `docs/migration/noko-app-shell.md` sections 4 and 6, `odin/appscreens/runs` and
   `odin/runstore/committed_darwin.odin`. Follow the style of the Runs screen.
2. Write `decide/bar.odin` and `decide/follow.odin` as in 5.1, with
   `when MUTANT == "..."` at the three `RUNDECIDE_MUTANT` places of 12.3. All procedures are `contextless`.
3. Write `decide_test.odin` with the six tests, then `follow.qnt`, `proofs/Bar.lean`
   and `replay/main.odin`.
4. Write `trace/trace.odin` as in 5.2 and its seven tests. Build records by a small
   helper that sets `revision`, `now_ms`, `event`, `issued` and `closed`. Do not run the
   engine in these tests.
5. Write `timeline.odin`: constants, `Data`, `Store`, `show_key`, `SCREEN`.
6. Write `wrap.odin` and `names.odin`. In `names.odin` check the digest before parsing.
   Hash with `core:crypto/sha2` as `odin/runstate/journal.odin` does.
7. Write `reader.odin` in the order of 6.2. Use two heap slots
   `Slot{header, trace, events: [dynamic]Event_Line}` with capacity
   `rs.MAX_REVISION` and an index of the kept one. Mark a stamp as read only after the
   swap and as published only after the draft is complete.
8. Write `store_darwin.odin` as in 6.5. One private helper opens the run folder, one
   opens a child folder, one checks a file. No path is built with string joining.
9. Write `view.odin` as in section 7. Use `list_range`, `list_row`, `list_scroll`,
   `list_reveal` and `list_step`, and a clip per list. Arrow keys carry extra modifier
   flags: test only Shift, Control, Option and Command, as `runs/view.odin` does.
10. Write the 13 tests. Copy the `Rig` pattern of `runs_test.odin`: hub and shell without
    a worker, snapshots published by hand, `shell_capture` to draw.
11. Write the operations package: `parse_line` first with its tests, then reader, store,
    view and the other tests.
12. Register both screens in `screens.odin`, Timeline after Runs, Operations last. Other
    slices add lines there too; add only these.
13. Write `tests/app_runs/driver/main.odin` with the modes `pixels`, `runs`, `damaged`
    and `log`, then `check.py` and `mutants.py`.
14. Edit `mise.toml` and `ODIN-PACKAGES.md` as in sections 11 and 12.4.
15. Run `odin check` with `-vet` on each new package, the driver, the replay and
    `odin/cmd/noko-app`, the given `typecheck.py`, and the safety script. Repair every
    finding or explain it with `// safety:`.
16. When building is allowed again: `mise run verify:app-runs`, `verify:app-shell`,
    `verify:check-modes` and `verify:safety`. Until then list each of them, every test,
    the proof, the model and the mutation controls as NOT RUN.
17. Look first at these points, which this design could not test: the Quint syntax, the
    `omega` steps in `Bar.lean`, whether an agent without monitoring writes `progress`
    events, the exact sequence of events of a literal step, and the pixel positions.

## 16. Design review

Round 1 had one P1 finding: a `VERB_SHOW` before the worker opens the source leaves
`Follow.held` set forever. Checked against `feed.odin`, `hub.odin` and `shell.odin`:
**correct**. The proposed correction, one empty snapshot at key 0, is adopted (6.2, step
1) but does not close the race alone, because `shell_turn` delivers `Data` before
outcomes and both can arrive in one turn. So the screen also waits for that snapshot
before its first post (`Follow.ready`, 5.1). The model now has the opening of the
source, a witness and a mutant for it; the unit tests, the driver and the mutation
controls follow (10.1, 12). Nothing of this was run.

## 17. Differences in the implementation

* A journal reports its records before its header, so the reader folds with start
  0 and then calls `runtrace.trace_rebase`. The offsets are the same.
* A damaged journal is remembered by run and file stamp, so that the same bytes
  are not read every second (I3). It is reported again on each read.
* The follow rule is also pumped after an Outcome, so that a change made while a
  request was outstanding is posted when the screen is no longer drawn.
* A step row selected in the Timeline uses the surface color, because the bar
  track is the subtle color.
* Each constructor has one more test, `open_fails_cleanly`, which makes every
  allocation fail in turn. The package counts are 14 and 9.
* At most six services are listed on the Operations screen; the data keeps 16.
