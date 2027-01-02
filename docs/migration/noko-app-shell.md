# noko-app-shell: a Noko window that shows and cancels real runs

Design for slice `noko-app-shell` (audit item N17), base commit `0c05ab1`. Rust
reference: `3c7ee38`, read with `git show`.

Status: implemented, not verified. The code, tests, proof, models, driver and
mise tasks are written and the Odin packages pass `odin check -vet`. Nothing was
built or run: no test, proof, model, replay, mutation control or driver mode.
`mise run verify:app-shell` has never run, so N17 stays open.

Differences from the text below, as implemented:

* A service that is disabled during its back-off delay also logs `disabled`.
* The reader marks the listed entries it dealt with in the current round of
  batches and leaves them until the round ends, so that more than 32 running runs
  cannot keep older rows from being read.
* Switching to another screen sends `Hidden` to the screen left, which closes an
  open confirmation.
* While a cancel is on its way the bar says "Cancelling run N…"; a waiting run
  shows its question there.

## 1. Outcome

`noko-app` is a macOS menu bar app. Its status item shows how many runs are
active and opens a window that lists the runs of the default run store. A run
that has not ended can be cancelled there, after an in-window confirmation.

### User journey

1. The person starts `noko-app`. "Noko" appears in the menu bar and the window
   opens. The list fills from `~/.noko/nokoapp/runs`, newest first.
2. In a terminal `noko run daily` starts run 12. Within about a second the row
   `12  daily  Running` appears and the status item reads `Noko 1`.
3. They select the row and press **Cancel run**. The bar asks
   "Cancel run 12?" with **Yes, cancel** and **Keep running**.
4. After **Yes, cancel** the bar says "Cancel requested. Run 12 stops after its
   current work." The row changes to `Cancelled` when the run has settled.
5. They close the window. The status item stays, still counts, and its menu lists
   the active runs. Choosing one opens the window with that run selected.
6. **Quit Noko** ends the app. Runs are separate processes and continue.

Without HOME, or with a run folder that is not private, the window says why
instead of showing an empty list.

## 2. The gap, checked in the code

| Claim | Evidence |
| --- | --- |
| No window, menu or status item exists | No file below `odin/` or `tests/` imports `vendor/emaki`; `odin/cmd` holds only `noko` and `noko-storage` |
| The Rust desktop had no data | `crates/desktop/noko-desktop/src/lib.rs:1`: "design-only, zero backend I/O" |
| Nothing supervises host services | No Odin counterpart of `noko-app-core/src/supervisor.rs`. In Rust its user is `noko-events/src/serve.rs`; the desktop never used it |
| The pin is ready | `vendor/emaki` at `f2c0122`; `vendor/emaki/odin/gekko` is a symlink to its Gekko |
| Default runs live in one folder per run | `odin/runhome/runhome_darwin.odin` `numbers`, `inspect`, `root` |
| The CLI already derives a run's state | `session_row` in `odin/cmd/noko/default_session_darwin.odin:128`, private to `package main`, so it cannot be imported |
| Reading a status takes the owner lock briefly | `runhost.status_snapshot` (`odin/runhost/main_darwin.odin:183`) reaches `acquire_owner`; only a recorded journal makes that safe (`noko-run-defaults.md`, fact 4 and I8) |
| A live run can be cancelled from another process | `runhost.pinned_cancel` (`odin/runhost/instance_darwin.odin`) places the cancel marker and waits at most 50 x 20 ms (`execute.odin` `cancel_mark_and_wait`) |
| `runhost.execute` and `cause_name` are private | Use `pinned_cancel` and `runhost.session_status(...).cause` |

The audit row says the slice needs "vendor pins"; the base already has them.

## 3. Rust reference: what is kept and what differs

| Rust | Here |
| --- | --- |
| Window "Noko", 1380 x 840 | Same title and initial size |
| Transparent titlebar | Ordinary titlebar: Gekko has no such option (section 12) |
| Light and dark token tables, light first, a toggle | Same colours (`theme.rs`), same default, same toggle; not saved |
| Pill navigation with mock Today, Workflows, Bots, Plugins, Settings | A sidebar that lists only registered screens. A tab without data would mislead |
| Supervisor: restart Never, OnFailure, Always | Same |
| Back-off 1 s, doubling, at most 60 s | Same |
| Second `spawn` of a name, or after shutdown, does nothing | Same, and reported to the caller |
| Events `started`, `exited`, `restarted`, `disabled`, `aborted` | Same |
| `supervisor.jsonl`, one `{detail,event,name}` object per line, 0600, 16 MiB then `supervisor.jsonl.1` | Same names, fields and limits, in `~/.noko/nokoapp/logs` |
| Insecure log is moved to `.1`; a symlink is refused and counted | Same |
| Names and details redacted, cut to 4096 bytes | Stricter: names and failure codes must match `[a-z0-9_-]{1,64}`, so no user text or secret can reach the log |
| Shutdown aborts tasks after the grace time | A thread cannot be killed safely. Shutdown returns false after the grace time and keeps everything the thread can still reach. The caller then exits the process |
| Waits without limit for the log lock | At most 250 ms, then the event is counted as failed |
| A panic is a failure and restarts | An Odin panic ends the process; there is nothing to restart |
| A short write leaves a partial line | The file is cut back to its earlier size |

## 4. Structure for this slice and N51 to N54

```
odin/cmd/noko-app/          composition only: HOME, logs folder, exit status
  screens.odin              the registration list, one line per screen
odin/appscreens/<name>/     one package per screen: its data type, its reader, its drawing
odin/appshell/              window, status item, sidebar, input, frame builder
odin/appshell/decide/       pure decisions: rows, confirmation, resident turn
odin/appmodel/              the shared read-only model and the worker that feeds it
odin/appservice/            the supervisor
```

```
main thread                                 worker thread (service "feed")
status item, window, scene, screens         Source.open / read / act / close
   |  hub_post(action), hub_refresh  ------>  one job at a time, actions first
   |  model_take, model_outcome      <------  a finished snapshot, an outcome
```

Rules for every screen:

* **One package, one line.** A screen package exports `SCREEN`, an
  `appshell.Screen`. The only other change is `name.SCREEN,` in
  `odin/cmd/noko-app/screens.odin` with its import.
* **All IO is in `Source`.** `open`, `read`, `act` and `close` run on the worker.
  `build`, `event` and `menu` run on the main thread and must not open a file,
  wait, or start a process.
* **Snapshots are immutable.** The worker builds one, hands it over and never
  touches it again. Any screen may read another screen's data with
  `appshell.view_data(v, "runs", runs_screen.Data)`.
* **Draw what is visible.** Use `appshell.list_range`. A build costs time in
  proportion to the visible rows, never to the length of the data.
* **Labels lie above every rectangle** (`scene_paint` draws all quads, then all
  text). Never place a panel over text; give it its own area.
  A screen with an action bar draws everything else inside
  `appshell.frame_push_above_bar`, so that a short window leaves its
  confirmation alone in the bar; `appshell/barcheck` is how tests ask.
* **Long text** (logs, transcripts) uses Emaki's `document_view` or `stream`, not
  one label per line. The single-line labels of this slice use `scene_paint`.
  List selection uses Emaki's `list_nav`.

N51 to N54 each add one package `odin/appscreens/{timeline,instances,flows,topics}`
and one line. They need no change in the other packages of this slice.

## 5. Invariants

* **I1 No blocking on the main thread.** It does no file IO, joins no thread
  before quit, and holds `Hub.mutex` only to move pointers and small values.
* **I2 One owner per snapshot.** It is with the worker (draft), in
  `Hub.pending`, or in `Model.current`, never in two places. A newer draft
  replaces and frees an untaken pending one.
* **I3 No stale borrow.** The frame copies every text it draws. Taking a snapshot
  of the shown section, or of a source that its screen reads (`Screen.uses`),
  marks the scene dirty, and a dirty scene is rebuilt before it is drawn.
* **I4 Every accepted action gives exactly one outcome.** Queued, running and
  undelivered actions together never exceed `MAX_ACTIONS`, so an outcome always
  has room.
* **I5 One confirmation, one cancel.** A cancel is sent only for the run named in
  a prompt that was on screen, once per confirmation, while the latest data shows
  that run as not ended, and never while another is unanswered.
* **I6 Reading does not disturb runs.** The owner lock is probed only when a
  journal exists, and only if the row is new, was `Running` at the last look, or
  its journal changed. Ended runs are read once.
* **I7 Bounded.** 256 runs, 32 run reads per pass, 1024 quads, 512 labels and
  64 KiB of text per frame. Above a frame limit an item is left out and counted;
  the draw never fails because of data.
* **I8 A refused draw cannot loop.** A window that ends with a failure is not
  reopened by itself.
* **I9 Checks stay invisible.** No check calls `window.run_resident`,
  `status_item.attach` or activates an app.

## 6. Public API

### 6.1 `odin/appservice` (package `appservice`)

Imports `core:*` only.

```odin
MAX_SERVICES  :: 16
MAX_NAME      :: 64
MAX_LOG_BYTES :: 16 * 1024 * 1024
LOG_LOCK_MS   :: 250
ABORT_LOCK_MS :: 10

Policy :: enum u8 {Never, On_Failure, Always}
Wake   :: enum u8 {Timeout, Notified, Stopped}

// One waitable per service. stopped is sticky and wins over notified.
Signal :: struct {
	mutex:             sync.Mutex,
	cond:              sync.Cond,
	stopped, notified: bool, // guarded by mutex
}
signal_wait    :: proc(s: ^Signal, timeout_ms: int) -> Wake // takes the notification
signal_notify  :: proc(s: ^Signal)
signal_stop    :: proc(s: ^Signal)
signal_stopped :: proc(s: ^Signal) -> bool

// name and every returned failure are static literals of [a-z0-9_-]{1,64}.
// An empty failure is success.
Service :: struct {
	name:   string,
	policy: Policy,
	run:    proc(data: rawptr, signal: ^Signal) -> (failure: string),
	data:   rawptr,
	signal: ^Signal, // owned by the caller, like data
}
Timing :: struct {first_ms, last_ms: int}
DEFAULT_TIMING :: Timing{1000, 60000}

Supervisor :: struct {/* private fields; heap allocated, never moved */}
Spawn_Error :: enum u8 {None, Bad_Service, Duplicate, Full, Closing, Thread}

// logs is an open private directory whose ownership moves here, or -1 for no
// log. Without a log every event counts as a failure.
open         :: proc(logs: posix.FD, timing: Timing, a: mem.Allocator) -> (^Supervisor, bool)
spawn        :: proc(s: ^Supervisor, service: Service) -> Spawn_Error
disable      :: proc(s: ^Supervisor, name: string) -> bool
log_failures :: proc(s: ^Supervisor) -> u64
// true: every thread was joined and s is freed. false: a service did not
// stop; s, data and signal must stay valid. May be called again.
shutdown     :: proc(s: ^Supervisor, grace_ms: int) -> bool

next_delay_ms :: proc "contextless" (ms, last_ms: int) -> int // min(2 * ms, last_ms), no overflow
wants_restart :: proc "contextless" (policy: Policy, failed: bool) -> bool
```

One thread per service, started with `create_and_start_with_poly_data(Start{s,
index}, service_main)`. The loop is that of the Rust `spawn`:

1. Return if stopped, else log `started` and call `run`.
2. If stopped: log `disabled` when `disable` asked for it, then `exited` with
   detail null, and return.
3. Log `exited` with the failure or null. Return unless `wants_restart`.
4. `signal_wait` for the delay in a loop until the delay has passed; a
   notification does not shorten it, a stop ends the service. Log `restarted`,
   double the delay, go to 1.

A failure code that breaks the grammar is logged as `invalid_failure`. The last
act of a service thread is to set `finished` under the supervisor mutex and
signal `done`. A `disable` that nobody has logged yet is taken over in the same
critical section, logged outside the lock and only then is `finished` set, so a
`disable` cannot fall between the two. `shutdown` stops all signals, waits on `done` until the deadline
and joins only when all are finished. When it returns false it writes `aborted`
once for each unfinished name, waiting at most `ABORT_LOCK_MS` for the log.

Log append (`log_darwin.odin`), all relative to the directory descriptor:

1. Take the in-process mutex and then `flock(supervisor.lock, LOCK_EX|LOCK_NB)`,
   both by retrying every 5 ms until the time limit.
2. Create `supervisor.jsonl` with `EXCL|NOFOLLOW|APPEND`, mode 0600, and
   `fchmod` it. On `EEXIST` open it without `CREAT`, with
   `NOFOLLOW|NONBLOCK|APPEND`.
3. `fstat`. A regular file that is not ours, not 0600 or has more than one link,
   or a file whose size plus the line would exceed `MAX_LOG_BYTES`, is renamed to
   `supervisor.jsonl.1` and step 2 runs once more. Anything that is not a regular
   file, including a symlink (`ELOOP`), is a failure and stays untouched.
4. Write the whole line, handling `EINTR` and short writes. On an error
   `ftruncate` to the size before.
5. Unlock on every path. Any failure adds one to `log_failures`.

### 6.2 `odin/appmodel` (package `appmodel`)

Imports `core:*` and `odin/appservice`.

```odin
MAX_SECTIONS :: 16
MAX_ACTIONS  :: 16 // queued + running + undelivered
MAX_PROBLEM  :: 160
MUTANT :: #config(APPMODEL_MUTANT, "") // test only

Env     :: struct {home: string} // borrowed; outlives the hub
Problem :: struct {text: [MAX_PROBLEM]u8, n: int}
Action  :: struct {ticket: u64, section: int, verb: u8, key: u64}
Outcome :: struct {ticket: u64, section: int, code: u8, key: u64}

Read_Status :: enum u8 {
	Unchanged, // nothing to publish
	Published,
	More,      // publish, then read again at once
	Failed,    // problem is set; the previous snapshot stays
}

// Everything allocated for a snapshot comes from draft.allocator (an arena).
Draft :: struct {allocator: mem.Allocator, data: rawptr, type: typeid}
draft_new :: proc(d: ^Draft, $T: typeid) -> (^T, bool)

// All four run on the worker thread. state is owned by the source.
Source :: struct {
	id:    string, // static, unique
	open:  proc(env: Env, a: mem.Allocator) -> (state: rawptr, ok: bool),
	read:  proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^Draft, problem: ^Problem) -> Read_Status,
	act:   proc(state: rawptr, action: Action, stop: ^appservice.Signal) -> (code: u8), // may be nil
	close: proc(state: rawptr),
	visible_ms, hidden_ms: int, // 100 to 3600000
}
CODE_UNSUPPORTED :: u8(255) // act is nil or the source is not open

Hub :: struct {/* signal, mutex, pending, health, rings; heap allocated */}
hub_create      :: proc(env: Env, sources: []Source, a: mem.Allocator) -> (^Hub, bool) // copies sources
hub_service     :: proc(h: ^Hub) -> appservice.Service // name "feed", policy On_Failure, run = hub_run
hub_post        :: proc(h: ^Hub, section: int, verb: u8, key: u64) -> (ticket: u64, ok: bool)
hub_refresh     :: proc(h: ^Hub) // the next read of every section is full
hub_set_visible :: proc(h: ^Hub, visible: bool)
hub_destroy     :: proc(h: ^Hub) // only after the supervisor joined the worker

// Main thread only.
Model :: struct {hub: ^Hub, current: [MAX_SECTIONS]^Snapshot, health: [MAX_SECTIONS]Health}
Health        :: struct {failed: bool, problem: Problem}
model_take    :: proc(m: ^Model) -> (changed: bit_set[0 ..< MAX_SECTIONS; u16])
model_outcome :: proc(m: ^Model) -> (Outcome, bool)
model_data    :: proc(m: ^Model, id: string, $T: typeid) -> (^T, bool) // false: no data yet or another type
model_destroy :: proc(m: ^Model)
```

`Snapshot` is private: a `virtual.Arena`, the data pointer, its typeid and a
revision. It is allocated with `new`, because its arena must not move.

`hub_create` refuses more than 16 sources, an empty or repeated id, a nil `open`,
`read` or `close`, and a period outside the limits. A section is the index in
`sources`.

`hub_run`, until the signal is stopped:

1. Take one action if any. Run `act`, push the outcome, make its section due.
2. Otherwise run the section whose due time is earliest, if it has come.
   `open` it first if it is not open; a refused `open` sets a problem and is
   tried again after `hidden_ms`.
3. Otherwise `signal_wait` until the next due time.
4. After each job `free_all(context.temp_allocator)`. `hub_run` owns that reset.

The due time is the end of the last read plus the period for the current
visibility. A change of visibility, an action or a refresh notifies the signal.
An arena or `new` that fails becomes the problem "Not enough memory." Before it
returns, `hub_run` closes every open state.

`fresh` is an atomic flag, set with `.Release` after a publish, outcome or health
change. `model_take` and `model_outcome` read it with `.Acquire` first, so an idle
turn does not take the mutex. `model_take` clears it under the mutex only when
no outcome is left; `model_outcome` clears it when it takes the last one and
nothing is pending.

### 6.3 `odin/appshell/decide` (package `appdecide`)

Pure and `contextless`. No imports except `base:intrinsics` and `core:math`.

```odin
UNIT :: 64 // lengths and offsets are whole 1/64 points
MUTANT :: #config(APPDECIDE_MUTANT, "")

// rows.odin. Out of range input (count over 1<<20, row over 1<<16, view over
// 1<<24, anything negative) gives an empty range and offset 0.
max_offset     :: proc "contextless" (count: int, row, view: i64) -> i64 // max(0, count*row - view)
clamp_offset   :: proc "contextless" (offset: i64, count: int, row, view: i64) -> i64
visible_rows   :: proc "contextless" (offset: i64, count: int, row, view: i64) -> (first, end: int)
reveal_row     :: proc "contextless" (offset: i64, index, count: int, row, view: i64) -> i64
scroll_offset  :: proc "contextless" (offset: i64, dy: f64, precise: bool, count: int, row, view: i64) -> i64
```

With `o = clamp_offset(offset)`: `first = o / row`,
`end = min(count, (o + view + row - 1) / row)`. `scroll_offset` subtracts
`round(dy * UNIT)` when precise and `round(dy) * row` otherwise. A `dy` that is
not finite changes nothing; its size is limited to 1e6 first.
`reveal_row` changes the offset only as far as needed, and shows the top of the
row when the view is lower than one row.

```odin
// confirm.odin
Confirm_Phase :: enum u8 {Idle, Armed, Ready, Sent}
Confirm :: struct {phase: Confirm_Phase, run, ticket: u64}
Confirm_Event_Kind :: enum u8 {
	Arm,     // run, live: the person pressed Cancel run
	Shown,   // run: a drawn frame contained the prompt of this run
	Confirm, // live
	Back,    // Keep running, Escape, another selection, window hidden
	Data,    // live: new data
	Posted,  // ticket: the hub accepted
	Refused, // the hub had no room
	Outcome, // ticket
}
Confirm_Event :: struct {kind: Confirm_Event_Kind, run, ticket: u64, live: bool}
confirm_step :: proc "contextless" (c: Confirm, e: Confirm_Event) -> (next: Confirm, send: bool)
```

`live` always means: the latest data shows `c.run` (for Arm: `e.run`) as
Running, Waiting or Nonterminal.

| Event | From | To |
| --- | --- | --- |
| Arm, live, run not 0 | Idle, Armed, Ready | Armed with this run |
| Shown, same run | Armed | Ready |
| Confirm, live | Ready | Sent with ticket 0, `send` true |
| Confirm, not live | Ready | Idle |
| Back; Data, not live | Armed, Ready | Idle |
| Posted, ticket not 0 | Sent with ticket 0 | Sent with this ticket |
| Refused | Sent with ticket 0 | Idle |
| Outcome, same ticket, not 0 | Sent | Idle |

Every other pair changes nothing and sends nothing. In particular `Confirm` in
`Armed` does nothing, so a double click cannot confirm an unseen prompt.

```odin
// turn.odin
Phase   :: enum u8 {Idle, Live, Draining, Ended}
Intents :: struct {open, close, quit: bool}
Act     :: enum u8 {Wait, Open, Focus, Close, Quit}
decide_turn :: proc "contextless" (phase: Phase, i: Intents) -> (act: Act, left: Intents)
```

| Phase | quit | else close | else open | none |
| --- | --- | --- | --- | --- |
| Idle | Quit | with open: Open; alone: Wait | Open | Wait |
| Live | Quit | Close | Focus | Wait |
| Draining, Ended | Quit | Wait, open is kept | Wait, open is kept | Wait |

Everything not said to be kept is cleared.

### 6.4 `odin/appshell` (package `appshell`)

Imports `odin/appmodel`, `odin/appshell/decide`, Emaki's `list_nav`, and Gekko's
`ui`, `scene_paint`, `text`, `window` and `status_item` through
`vendor/emaki/odin/gekko`. Always use that path: the same package reached through
`vendor/emaki/vendor/gekko` would be a second copy with its own classes.

```odin
MAX_SCREENS :: 9
MAX_QUADS   :: 1024
MAX_LABELS  :: 512
MAX_TEXT    :: 64 * 1024
MUTANT :: #config(APPSHELL_MUTANT, "")

// One entry of the registration list. All strings are static.
Screen :: struct {
	title:   string,
	source:  appmodel.Source, // source.id names the screen
	create:  proc(a: mem.Allocator) -> (state: rawptr, ok: bool),
	destroy: proc(state: rawptr, a: mem.Allocator),
	build:   proc(state: rawptr, v: ^View, f: ^Frame),
	event:   proc(state: rawptr, v: ^View, e: Event) -> (redraw: bool),
	menu:    proc(state: rawptr, v: ^View, m: ^Menu), // may be nil
	uses:    string, // id of another source that build reads, "" for none
}

// Valid for one call.
View :: struct {shell: ^Shell, section: int, area: ui.Rect, theme: ^Theme}
view_data    :: proc(v: ^View, id: string, $T: typeid) -> (^T, bool)
view_problem :: proc(v: ^View) -> string // "" when the last read worked
view_post    :: proc(v: ^View, verb: u8, key: u64) -> (ticket: u64, ok: bool)

Event_Kind :: enum u8 {Click, Scroll, Key, Data, Outcome, Shown, Hidden, Open_Key}
Event :: struct {
	kind:    Event_Kind,
	target:  Target,         // Click
	point:   [2]f32,         // Click, Scroll
	dy:      f64,            // Scroll
	precise: bool,
	key:     u16,            // Key: window.KEY_*
	modifiers: window.Modifiers,
	repeat:  bool,
	outcome: appmodel.Outcome, // Outcome
	open:    u64,            // Open_Key: chosen in the status menu
}

// kind 1 to 0xEF for screens. key must be below 1<<56.
Target :: struct {kind: u8, key: u64}

// frame.odin. Every call is safe at a limit: the item is left out and counted.
Frame :: struct {/* scene, labels, text, clip stack, fonts, dropped */}
Style :: enum u8 {Title, Body, Strong, Small}
frame_rect      :: proc(f: ^Frame, r: ui.Rect, color: ui.Color)
frame_target    :: proc(f: ^Frame, r: ui.Rect, t: Target, color: ui.Color) -> bool
frame_label     :: proc(f: ^Frame, text: string, style: Style, x, baseline, width: f32, color: ui.Color)
frame_push_clip :: proc(f: ^Frame, r: ui.Rect) -> bool
frame_pop_clip  :: proc(f: ^Frame)
// A target only when the rectangle and the complete title are inside the clip.
frame_button    :: proc(f: ^Frame, r: ui.Rect, t: Target, title: string, pad: f32, fill, ink: ui.Color) -> bool

// list.odin
List :: struct {offset: i64}
list_range    :: proc(l: ^List, area: ui.Rect, count: int, row_height: f32) -> (first, end: int)
list_row      :: proc(l: ^List, area: ui.Rect, row_height: f32, index: int) -> ui.Rect
list_scroll   :: proc(l: ^List, area: ui.Rect, count: int, row_height: f32, e: Event) -> bool
list_reveal   :: proc(l: ^List, area: ui.Rect, count: int, row_height: f32, index: int)
list_step     :: proc(selected: Maybe(int), count: int, key: u16, modified: bool) -> (index: int, ok: bool)

// menu.odin
Menu :: struct {/* fixed storage */ badge: int}
menu_add :: proc(m: ^Menu, title: string, key: u64) -> bool // 5 rows per screen

// shell.odin
Desk :: struct {
	user:   rawptr,
	attach: proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool),
	update: proc(user: rawptr, h: status_item.Handle, spec: status_item.Spec) -> bool,
	detach: proc(user: rawptr, h: status_item.Handle),
	poll:   proc(user: rawptr, h: status_item.Handle) -> (id: u64, ok: bool),
	pump:   proc(user: rawptr, wait_ms: int) -> bool, // wait_ms is at least 1
	run:    proc(user: rawptr, turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr) -> window.Result,
	config: window.Config, // title, size and activation; copied for each open
	pump_error: proc(user: rawptr) -> status_item.Result, // why pump was false; may be nil
}
native_desk :: proc() -> Desk // desk_darwin.odin: the only production binding

Shell :: struct {/* heap allocated */}
shell_create  :: proc(screens: []Screen, hub: ^appmodel.Hub, desk: Desk, a: mem.Allocator) -> (^Shell, bool)
shell_run     :: proc(sh: ^Shell) -> window.Result
shell_destroy :: proc(sh: ^Shell)

// The same code the window uses, without a window. For checks.
shell_turn    :: proc(event: window.Resident_Event, user: rawptr) -> window.Resident_Request
shell_capture :: proc(sh: ^Shell, width, height, scale: f64) -> (scene_paint.Pixels, scene_paint.Error)
shell_pointer :: proc(sh: ^Shell, e: window.Pointer)
shell_scroll  :: proc(sh: ^Shell, e: window.Scroll)
shell_key     :: proc(sh: ^Shell, e: window.Key) -> bool
screen_sources :: proc(screens: []Screen, out: ^[MAX_SCREENS]appmodel.Source) -> ([]appmodel.Source, bool)
```

**Frame.** `frame_label` copies the text. While copying it replaces C0 controls,
DEL, U+0085, U+2028 and U+2029 by a space and each invalid UTF-8 byte by `?`, and
cuts at 1024 bytes on a character boundary. So `scene_paint` never gets text it
refuses. If `len(text) * size > width` it measures with `text.fit` and one font
per style, and puts `…` where it cuts. The label's clip is the intersection of the
clip stack, because `scene_paint` labels ignore `ui` clips. A label or rectangle
completely outside the clip is not added. Rectangles with a negative extent become
empty.

**Build.** `shell_build` runs in the draw hook, and only if the scene is dirty or
the size changed: `ui.begin_frame`, chrome, the active screen's `build`,
`ui.commit_frame`, generation plus one. The returned effects end a press whose
target is gone. If a step fails, the label list is emptied, the earlier scene is
drawn and the scene stays dirty. After a successful draw of a new build the
active screen gets `Shown`.

**What rebuilds.** Only the shown screen is drawn. Data or health of its section,
or of the source named in `uses`, dirties the scene; other sections still get
`Data` and still update the menu, and their wish to redraw is ignored. An outcome
always reaches its screen. It dirties the scene when it is the shown screen's, or
when that screen was refused a `view_post` (the queue was full) and the outcome
has freed room; the next `Shown` then lets the screen ask again.

**Input.** Pointer events go through `ui.input_down`, `input_move` and `input_up`.
A `Click` is a release over the target that got the press. Hover does nothing.
Losing focus calls `ui.deactivate`, getting it `ui.activate`.

Only `.Down` events can dispatch. Other key event kinds return false.
Shortcuts require Command with neither Control nor Option. Shift and repeat
are allowed.

| Shortcut | Effect |
| --- | --- |
| Physical Command-1 to 9 | Select the corresponding section if it exists |
| Command character `r` | Refresh |
| Command character `w` | Consume the event and call `window.perform_close` if a window exists |
| Command character `q` | Set quit intent |

Physical digits take precedence. An unavailable digit goes to ordinary
handling without character lookup. For other positions with a borrowed event,
`ime.command_key` resolves it synchronously. Missing, multiple or unrelated
characters go to ordinary handling. Positional R/W/Q are used only when the
event is nil and there is no window. If `shell_current` holds, an unhandled
down reaches the active screen as a `Key` event with its original key code,
modifiers and repeat flag.

**Turn.** `shell_turn` is the callback of `run_resident`:

1. Unless the phase is Ended, `pump`: 1 ms if an intent is waiting, else 50 ms
   Live, 10 ms Draining, 500 ms Idle.
2. `poll` until empty. Open, a run row, Refresh and Quit only set intents, the
   active screen and `Open_Key`.
3. `model_take` and all `model_outcome`: send `Data` to the screens whose
   section changed and `Outcome` to its section; mark dirty.
4. Build the menu again only when a section with a menu provider changed, the
   window failure changed or a screen called `view_menu_changed`. Call `update`
   only if the values differ from what is published; a refused update is sent
   again without a build. A menu that a screen left incomplete (`Menu.partial`)
   is titled `Noko N+`, also when N is 0.
5. If dirty and Live, `window.request_display`.
6. `decide_turn`. Focus calls `window.request_focus`.

A pump that fails is an intent to quit and a painter that cannot be prepared
leaves no window. When no window failed, `shell_run` returns either as a failure
(`Loop_Exited`; `Allocation` or `Renderer`) with the operation and error in
`diag`, so the command exits nonzero; a later open that works clears the painter
failure. `shell_run` sets the intent open, attaches
the status item, runs the desk and detaches. A failed attach returns
`Result{failure = .Init_Rejected}` before any window opens.

**Window.** An open creates a painter (`MAX_QUADS`, `MAX_LABELS`) and a
`scene_paint.Host`, and takes `scene_paint.hooks()` plus `pointer`, `scroll`,
`key`, `focus`, `resize` and `visibility`. All these hooks get the `^Host`; the
shell is `host.user`. `on_init` keeps the window pointer, `on_close` clears it. The
host destroys the painter of an accepted attempt; at Ended the shell destroys it
if it still exists. `Hidden` and `Covered`, and no window, mean
`hub_set_visible(false)`; `Hidden` also sends the event. After Ended with a
failure the status menu shows a disabled row "The window stopped: <failure name>"
until the next open (I8).

**Menu.** Rows: Open Noko (1); up to 5 per screen (100 + i); Refresh (2), Quit
Noko (3). The title is `Noko`, or `Noko N` with the sum of the badges. A run row
maps through the table published with this menu; the status item drops queued
events when it is updated, so an old id never meets a new table.

**Layout**, in points: sidebar 200 wide, 36 per screen, theme toggle at its
bottom, left out where it would lie on a screen's row. A frame that fails to
build takes no click on its content, and a press held across it is dropped. The
rest is `View.area`. All widths are limited to zero or more, so any
window size is valid.

### 6.5 `odin/appscreens/runs` (package `runs_screen`)

```odin
MAX_RUNS  :: 256
MAX_BATCH :: 32
MUTANT :: #config(RUNS_SCREEN_MUTANT, "")

Row :: struct { // plain values, compared with ==
	number:       u64,
	state:        runhome.State,
	version:      i64,
	steps:        u32,
	workflow:     [128]u8, workflow_n: int,
	cause:        [24]u8, cause_n: int,
	question:     [240]u8, question_n: int, // cut on a character boundary
}
Data :: struct {
	rows:    []Row, // newest first, at most MAX_RUNS
	total:   int,   // all runs in the folder
	active:  int,   // Running, Waiting, Nonterminal
	loading: bool,  // older rows are still being read
}
live :: proc "contextless" (s: runhome.State) -> bool // Running, Waiting, Nonterminal

VERB_CANCEL :: u8(1)
Cancel_Code :: enum u8 {Requested, Settled, Unavailable, Failed}
SCREEN :: appshell.Screen{...}

// The effects of the reader. Production binds runhome and runhost.
Store :: struct {
	user:    rawptr,
	numbers: proc(user: rawptr, home: string, a: mem.Allocator) -> ([]u64, runhome.Failure),
	inspect: proc(user: rawptr, home: string, n: u64) -> (runhome.Facts, runhome.Failure),
	stamp:   proc(user: rawptr, home: string, n: u64) -> Stamp,
	status:  proc(user: rawptr, home: string, n: u64, report: ^runhost.Report),
	cancel:  proc(user: rawptr, home: string, n: u64) -> Cancel_Code,
}
Stamp :: struct {device, inode, size: u64, seconds, nanoseconds: i64}
native_store :: proc() -> Store
reader_open  :: proc(store: Store, home: string, a: mem.Allocator) -> (^Reader, bool)
reader_read  :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status
reader_act   :: proc(r: ^Reader, action: appmodel.Action) -> u8
reader_close :: proc(r: ^Reader)
```

`SCREEN.source` wraps these four with `native_store`; period 1000 ms visible,
5000 ms hidden.

**Read.** The reader keeps the last rows, their stamps, a reused
`runhost.Report` and a scratch arena.

1. At the start of a round, which is a `full` call or the first after a complete
   round, list with `numbers`, newest first, into the scratch arena. A failure
   gives a problem and `Failed`. Copy the first 256 and the count of all out of
   the arena and release it. The later batches of the round use this copy.
2. `full` marks every kept row as old.
3. Walk the listing and the kept rows together, both descending. An entry already
   dealt with in this round keeps what it gave. A kept row that is not old is
   reused if it ended (Completed, Cancelled, Failed). Every other entry can be
   dealt with only while fewer than 32 rows were read; its stamp is then taken
   once. A `Waiting` or `Nonterminal` row whose stamp is unchanged is reused. All
   others are read. The stamp is taken before the read, so a change during it is
   seen next time.
4. Entries left after 32 reads make the status `More`: the rows so far are
   published with `loading`. Kept rows behind that point stay in the reader and
   are published too, unless they are gone.
5. Between two rows look at `stop`; when set return `Unchanged`.
6. If rows, total and loading equal the last publication return `Unchanged` (or
   continue at once while loading).

Reading a row is `session_row` of the CLI: `inspect`, then `status` only for a
private folder with a journal, then `runhome.classify`. `status` runs with
`context.allocator` set to the scratch arena, which is reset after each row,
because that path was written for a process that ends. `cause` comes from
`runhost.session_status`, `steps` from `view.used`, the question from
`view.pending_prompt`, workflow and version from the snapshot token.

**Cancel.** `reader_act` refuses a run that is not private or has no journal
(`Unavailable`), else calls `runhost.pinned_cancel`, marks the row old and lets a
round in progress read it again. This
takes about a second for a live run, on the worker.

**Drawing**, inside the area: header 64 high with "Runs" and
"N active, M in total" (or "Showing the newest 256 of M"), with "N+" and ", still
reading" until every batch of the round is read; a 32 high problem line
only when there is one; the list, 44 per row; a bar 56 high at the bottom. Row
columns: number, workflow and version, state in its colour, cause or steps. A
number of 1<<56 or more is drawn without a click target; the arrow keys reach it.

The selection is a run number, not an index, so new rows do not move it. Up and
Down step it and reveal it. Its row is remembered per publication
(`row_place`), so a frame, a scroll step or an arrow searches no hidden row. The bar shows the selected run and, when it is live,
**Cancel run** at the right edge. While armed, the bar shows "Cancel run N?" with
**Keep running** exactly where **Cancel run** was and **Yes, cancel** to its left.
Selecting another run, Escape and hiding the window are `Back`. Return confirms
only without repeat and only in `Ready`.

| Result | Text |
| --- | --- |
| Requested | Cancel requested. Run N stops after its current work. |
| Settled | Run N has stopped. |
| Unavailable | Run N could not be reached. Try again. |
| Failed | Run N could not be cancelled. See: noko session show N |
| hub_post refused | Too many requests are waiting. Try again. |
| no data yet | Loading runs… |
| no runs | No runs yet. Start one with: noko run <workflow> |

Problems: No_Home "HOME is not set."; Unsafe and IO with a cause
"The runs folder cannot be used: <part> <approot.cause_text>."; without one "The
runs folder cannot be read."; Too_Many "There are too many runs."

### 6.6 `odin/cmd/noko-app`

```odin
// screens.odin: add one line here for a new screen.
SCREENS := [?]appshell.Screen {
	runs_screen.SCREEN,
}
```

`noko-app` takes no arguments; `--help` prints one usage line and exits 0, any
other argument exits 2 before anything starts. `main`:

1. Read HOME (empty when unset) and clone it.
2. Open `~/.noko/nokoapp` with `approot.open(home, .App, true)`, then make and
   open `logs` (0700, own user, no link). On failure use -1 and print the reason.
3. `appservice.open`, `screen_sources`, `hub_create`, `shell_create`, `spawn`.
4. `shell_run`.
5. `appservice.shutdown_reported(sup, 3000)`. Joined: destroy the shell, then the
   hub, free HOME, and exit 0, or 1 if the last window result has a failure.
   Not joined: print "noko-app: a service did not stop", free nothing, exit 1.
   A log folder whose release reports an error is printed as "noko-app: a log
   folder could not be closed". After the join it also fails the exit; at startup
   the app goes on, without the log when the parent folder was the one.

`cleanup_darwin_test.odin` holds 6 tests of these releases. The two that run a
service end it through one fixture procedure: a bounded shutdown that joins the
thread, or a report and `_exit(1)` before any borrowed storage unwinds.
`terminal_timeout_exits` does nothing in a normal run; `verify:app-shell` runs it
alone with `NOKO_APP_STUCK` set and requires exit 1, the report and no cleanup
line.

## 7. Ownership and failure paths

| Object | Owner | Released |
| --- | --- | --- |
| Hub, its Signal | `main` | `hub_destroy`, only after a true `shutdown` |
| Source states | worker | `close` at the end of `hub_run` |
| Draft, Snapshot | see I2 | main thread at the next take, `model_destroy`, or `hub_destroy` for pending ones |
| Threads, log descriptors | Supervisor | `shutdown` returning true |
| Shell, screen states, fonts, scene, Model | `main` through `shell_destroy` | after `shell_run` returned |
| Painter | shell, or the host after an accepted init | the host's close hook, or the shell at Ended |
| Status item | `shell_run` | before it returns |

* If creation stops half way, `main` undoes the finished steps in reverse. A
  worker is running only after `spawn`, so before that nothing must be joined.
* The worker reads `Hub.sources` and `Env` without the lock. They are set before
  the thread starts and never change.
* `pinned_cancel` on a run without an owner installs signal handlers for a few
  milliseconds and then restores the defaults. `noko-app` installs none itself. A
  SIGTERM in that moment is lost; Quit and SIGKILL are not affected.
* `runhost.status_snapshot` sets SIGPIPE to ignore for the process, which the app
  wants too.
* A run read as `Running` because another command held its lock for a moment is
  read again one second later.
* If a run's process was killed, one probe takes the free lock and shows
  `Nonterminal`; after that the stamp rule leaves the lock alone.

## 8. Files

New: `odin/appservice/{appservice,signal,log_darwin}.odin` and
`appservice_test.odin`; `odin/appmodel/{appmodel,hub,feed}.odin`,
`appmodel_test.odin`, `feed.qnt`, `replay/main.odin`;
`odin/appshell/decide/{rows,confirm,turn}.odin`, `decide_test.odin`,
`confirm.qnt`, `proofs/Rows.lean`, `replay/main.odin`;
`odin/appshell/{screen,frame,list,menu,theme,shell,input}.odin`,
`desk_darwin.odin`, `appshell_test.odin`;
`odin/appscreens/runs/{runs,reader,store_darwin,view}.odin`, `runs_test.odin`;
`odin/cmd/noko-app/{main_darwin,logs_darwin,screens}.odin` and
`cleanup_darwin_test.odin`; `tests/app_shell/{check.py,mutants.py,driver/main.odin}`.

Changed: `mise.toml` (two tasks, one entry in `tasks.test`), `ODIN-PACKAGES.md`
(one section), `scripts/verify_check_modes.py` (one exemption line and one
`PRODUCT_TASKS` entry, section 11), this file. Nothing else, and nothing in `vendor/`.

## 9. Lean and Quint

**`proofs/Rows.lean`** (core Lean only, no `sorry`, no axiom). Definitions mirror
`visible_rows` over `Nat`, with `o` already clamped and `0 < row`:

```lean
def first (o row : Nat) : Nat := o / row
def stop (o view row count : Nat) : Nat := min count ((o + view + row - 1) / row)

theorem visible_iff (h : 0 < row) :
    (first o row ≤ i ∧ i < stop o view row count) ↔
    (i < count ∧ i * row < o + view ∧ o < (i + 1) * row)
theorem few_rows (h : 0 < row) : stop o view row count - first o row ≤ view / row + 2
theorem clamped (o count row view : Nat) :
    min o (count * row - view) + view ≤ max (count * row) view
theorem no_overflow (hc : count ≤ 2^20) (hr : row ≤ 2^16) (hv : view ≤ 2^24) :
    count * row + view + row < 2^63
```

`visible_iff` says that exactly the rows meeting the view are drawn, `few_rows`
that their number depends on the view only. Useful lemmas:
`Nat.div_lt_iff_lt_mul`, `Nat.le_div_iff_mul_le`, `Nat.succ_mul`, then `omega`.

**`confirm.qnt`**: runs 1 and 2, a set of live runs that can only shrink or
gain run 2 again, the `Confirm` record, a hub that accepts or refuses, late
outcomes with old tickets. Ghost variables: `shown` (run of the last drawn
prompt), `confirms`, `sends`, `outstanding`. Invariant `safe`: `sends <=
confirms`; at most one outstanding; every send named `shown`, and that run was
live at that step. Witnesses `cancel_run`, `double_click_run`, `gone_run`,
`refused_run`, `old_ticket_run`, `rearm_run`.

**`feed.qnt`**: one section, `MAX_ACTIONS` 2. State: draft, pending, current
(revision numbers, 0 for none), queue, running, outcomes, delivered. Actions:
build, publish, take, post, start, finish, deliver, stop. Invariant `safe`: the
three snapshot places hold different revisions; `current` never decreases;
queue + running + outcomes at most 2; each accepted ticket is in exactly one place
or was delivered once. Witnesses `replace_pending_run`, `full_run`,
`stop_with_work_run`.

Each replay program reads ITF files, performs the action on the production code
and compares the whole state after each step. `appmodel/replay` drives the hub
on one thread through the package procedures that `hub_run` itself uses
(`hub_begin_action`, `hub_finish_action`, `hub_publish`), so these are public.
The models say nothing about threads, files or pixels.

## 10. Acceptance tests

Expected values come from this section, not from the code. Tests wait for events
with a limit of 10 s and never for a fixed time.

**`appdecide`, 8 tests**

1. `rows_match_scan`: count 0..6, row 1..5, view 0..12, offset -3..40, against a
   loop that keeps index `i` when `i*row < o+view && o < (i+1)*row`, with `o`
   clamped by hand.
2. `rows_values`: count 1000, row 2816, view 28160. Offset 0 gives [0,10), 64
   gives [0,11), 9999999 gives [990,1000) with offset 2787840.
3. `rows_refuse`: negative and too large input gives [0,0).
4. `reveal_and_scroll`: offset 0, view 28160: row 9 stays 0, row 10 gives 2816.
   From 28160: `dy` 1.5 precise gives 28064, 1 line gives 25344, NaN changes
   nothing.
5. `confirm_path`: Arm, Shown, Confirm, Posted, Outcome; exactly one send.
6. `confirm_table`: all 8 events in all 4 phases, with same and other run, ticket
   and live, against a literal table of the rows in section 6.3.
7. `confirm_undrawn`: Arm, Confirm, Confirm sends nothing.
8. `turn_table`: all 32 combinations as literals.

**`appservice`, 17 tests**: `never_runs_once`; `on_failure_restarts_only_failure`;
`always_restarts`; `delays` (1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000);
`duplicate_and_full`; `disable_order` (`started`, `disabled`, `exited`, no
`restarted`); `shutdown_is_bounded` (a service held by a semaphore: false and one
`aborted`; after its release a second call returns true); `log_lines` (parsed with
`core:encoding/json`, exactly three keys, mode 0600); `rotation` (a 16 MiB + 1
file moves to `.1` unchanged); `insecure_and_link` (0644 file moved with its text;
symlink target unchanged and failures above 0); `two_writers` (two supervisors, 16
services each on one folder: 64 whole lines, no failure). `log_contention` is
part of the last one: with the lock held, `disable` returns and `shutdown` ends.
`disable_at_the_end_is_logged_once` holds a thread just before it finishes, under
`Never` and after a back-off, and disables on both sides of its end.
`occupied_folder_is_refused` leaves a folder it did not make alone.

The threads borrow probes and gates from the test's stack, so each supervisor
ends through one fixture procedure: a bounded shutdown that joins every thread,
or a report and `_exit(1)` before any owner is unwound or erased.
`held_thread_is_joined_before_cleanup`, `refused_spawn_waits_for_nothing` and
`refused_contention_releases_the_lock` check it. `terminal_timeout_exits` does
nothing in a normal run; `verify:app-shell` runs it alone with
`NOKO_APPSERVICE_STUCK` set and requires exit 1, the report and no cleanup line.

**`appmodel`, 9 tests**: `take_moves_once`; `newer_replaces_pending`;
`typed_access` (another type gives false); `failed_keeps_data`; `room` (16 posts
accepted, the 17th refused, still refused after the worker finished all, accepted
after one outcome is taken); `actions_first`; `stop_closes_sources` (each
`open` has one `close`); `create_refuses`; `allocation_failures` (fail at every
allocation of create, publish and take; no leak).

**`appshell`, 17 tests** with a fake desk and a fake screen:
`frame_text` (`"a\nb"`, U+2028, byte 0xFF, a 2000 byte Japanese text: every label
passes `text.validate_line_text`); `frame_limits` (2000 labels: 512 kept, 1488
counted, capture succeeds); `label_clip`; `ellipsis` (the kept text fits by
`text.font_measure`); `click_needs_same_target`; `target_gone_while_pressed`;
`keys`; `menu_rows` (ids, titles, badge sum, `update` not called when equal);
`turn_reopens` (open, Ended, open: new painter each time); `failure_does_not_loop`;
`build_failure_keeps_scene`; `menu_is_built_on_change` (provider calls, a refused
update, ids of the last accepted menu); `pump_failure_is_reported`;
`painter_failure_is_reported`; `confirm_only_whole`; `refused_setup_stops`;
`refused_history_is_reported`.

**`runs_screen`, 23 tests** with a fake store that counts calls:
`states` (each `Evidence` row of `noko-run-defaults.md` section 5.2);
`ended_read_once` (10 reads: 1 status call); `running_probed_each_time`
(10 reads: 10); `idle_read_on_change` (10 reads: 1, new stamp: 2);
`no_journal_no_status` (0); `batches` (100 runs: 32, 64, 96, 100 rows, loading
true, true, true, false); `limit` (300 runs: 256 rows, total 300);
`unchanged_not_published`; `selection_follows_run`; `cancel_flow` (one `cancel`
call for the shown run after clicks on both buttons); `double_click_is_safe` (two
clicks at the place of Cancel run: 0 calls, prompt closed); `problems`;
`failed_reads_are_told` (health and retained rows); `refused_setup_stops`;
`partial_counts_are_marked` (33 runs, header and badge); `index_follows_rows`;
`work_follows_view` (17 rows visited for 100 and 256 runs, at both ends);
`listing_is_released_with_its_arena`; `round_lists_once`;
`vanished_names_do_not_stall`; `round_keeps_its_listing`;
`changed_journals_probed_once`; `change_during_read_is_seen`.

**`tests/app_shell/check.py`**

* `source`: no file below `odin/app*` or `odin/cmd/noko-app` contains
  `vendor:darwin`, `core:sys/darwin`, `objc_`, `vendor/emaki/vendor/gekko` or a
  model name; `run_resident(`, `begin_accessory` and `status_item.attach(` occur
  only in `desk_darwin.odin`.
* `pixels`: the driver captures 1380 x 840 at scale 1 and 2 with 256 fake runs. In
  light mode (pixels are BGRA) the sidebar at (10, 400) is `ff ff ff ff` and the
  canvas at (210, 5) is `f9 f6 f4 ff`, each within 1. The list is 720 high, so
  exactly 17 row targets exist (720 / 44 = 16.4); at offset 1 pt still 17, and
  with 100 runs the same number of commands and labels as with 256. No ink of a
  row label lies below y = 784. Dark mode gives `14 0f 0c ff` at (210, 5).
* `native`: `window.run_resident_unattended` with the real `shell_turn`, a desk
  whose pump only sleeps 1 ms and `config.unattended`: open, one committed frame,
  close, reopen, one frame, quit. Result ok, two Ended, `unattended_forbidden_count`
  0, never key, main or visible.
* `status`: a fresh process with `begin_accessory` and `attach_unattended`:
  attach, two updates and detach return `.Ok` with the shell's real menu.
* `runs`: a private HOME, the real `noko` and its offline agent fixture
  (`tests/direct_run/fake_claude.py`, as in `tests/run_defaults/cli_check.py`
  case O). One finished run and one held run. The driver, using the real store, hub
  and supervisor without a shell, prints `1 daily completed` and `2 ask running`,
  posts the cancel and prints the code and the final `cancelled`. Then
  `noko session list`, a separate program, must say `cancelled` for 2 and
  `completed` for 1. The files of run 1 are byte for byte the same before and
  after, apart from the `owner.lock` at the root of its folder.
* `entry`: `noko-app --help` exits 0 and `noko-app x` exits 2, both without
  creating anything below a private HOME. `noko-app` is never started without
  arguments in a check.
* `session`: the HOME refusals and the session control of the shared helpers below.

**Shared by the five app suites** (test code below `tests/app_shell`; the controls
of the Python parts are `checks_test.py`, run by `verify:app-shell`):

* `kit`, Odin, imported by every driver. `check_home`: a driver runs a mode only
  when HOME is a direct child of its scratch argument that exists, is a real
  directory of this user and is closed to others; a link, `..`, an empty or missing
  path and refused memory are all refusals, before any store or worker call.
  `session_run`: the one owner of a supervisor, hub and model. A failure to open,
  create or start releases what exists; the worker is joined before the model and
  then the hub are destroyed; a worker that does not stop keeps them and fails the
  driver. `after_first` posts nothing without the first snapshot. The `session`
  mode of each driver runs it against fakes with its own grace and visibility.
* A record is built whole or not at all, and `emit` writes a line only after all of
  it was serialized. The `records` modes (Timeline and Operations, Instances,
  Workflows) refuse each request for memory in turn. They then run the live
  "write the line, then ask" steps with `kit.traced`, a session on fake effects
  that records requests instead of posting them: a refused record or line writes
  nothing and no dependent request follows.
* A seeded Quint model counts only with exit 1, on both streams together one
  violation verdict (stdout) and one invariant error (stderr), and a new ITF
  trace of that model, a nonempty regular file by `lstat`, whose last state
  shows the seeded defect. An undrawn send is the step from that run Armed,
  counts one send and has no ticket outstanding on either side. A repeated
  request follows a success: the reader wants the selection, nothing is in flight
  and not every post was refused; after a single success it has published no
  detail or that of the selection, and none is on screen. A follow request beside
  an open one names that one in `asked`, and while it is queued or has failed the
  target is what was sent.
* `held.py`: a failed check interrupts its own `noko`, waits, and kills only that
  child as a last resort. A signal that cannot be sent is reported and never skips
  a wait. Launches that are new in the private ledger are only
  observed to end; no recorded number is signalled. A launch is complete only
  with a text prompt, a list of argument texts and a process number; a number is
  observed even when the other fields are wrong, and no message holds the line.

**Mutation controls** (`mutants.py <dir> <kept test binaries>`): each must fail
exactly the named tests, with a clean run before and after. The clean runs start
the test binaries that the task compiled and kept, of the mode the mutants are
built in; they compile nothing. `tests/app_shell/harness.py` is shared by the five
app suites: it admits at most two jobs at once (fewer when `MISE_JOBS` says so),
accepts only one complete test summary with the expected total, names and exit
status, each failure row whole up to its line end, and compares file trees only after every listing and read worked.
Only LF ends a line: a summary or failure row hidden behind a carriage return, on
either stream, contradicts the report. So does a second record that begins the
runner's count, whole or cut, at the start of a line or behind a carriage return.
A forced exit has no such record at all.
`harness_test.py` holds its controls.

| Define | Defect | Must fail |
| --- | --- | --- |
| `APPDECIDE_MUTANT=floor_end` | the last partly visible row is missing | `rows_match_scan`, `rows_values` |
| `APPDECIDE_MUTANT=confirm_undrawn` | Confirm is accepted in Armed | `confirm_table`, `confirm_undrawn`, and the replay of `double_click_run` |
| `APPMODEL_MUTANT=queue_room` | room counts only queued actions | `room` |
| `RUNS_SCREEN_MUTANT=poll_idle` | the stamp is ignored | `idle_read_on_change` |
| `RUNS_SCREEN_MUTANT=prefix_scan` | no row is remembered | `work_follows_view` |
| `APPSHELL_MUTANT=label_unclipped` | labels ignore the clip stack | `label_clip` |

A copy of `confirm.qnt` in which Confirm also works in Armed must violate `safe`
with a send whose prompt was not shown.

## 11. mise tasks

Add at the end of `mise.toml`, and `"verify:app-shell"` at the end of the
`depends` list of `[tasks.test]`:

```toml
[tasks."build:noko-app"]
description = "Build the macOS Noko app binary"
depends = ["builds:prepare", "build:hako-sqlite", "build:http-tls"]
run = '''
set -eu
mkdir -p .raven/bin
work=$(mktemp -d .raven/noko-app-build.XXXXXXXX)
odin build odin/cmd/noko-app -vet -vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen -o:speed -out:"$work/noko-app"
mv -f "$work/noko-app" .raven/bin/noko-app
rmdir "$work"
'''

[tasks."verify:app-shell"]
description = "Verify the Noko app shell: package boundaries, Lean row window, Quint confirmation and feed with production replay, unit tests, offscreen pixels, a never-visible native window and status item, a real run shown and cancelled, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/appservice --forbid vendor --forbid odin/cmd --forbid odin/runhost
python -B "$deps" odin/appmodel --require odin/appservice --forbid vendor --forbid odin/cmd --forbid odin/runhost
python -B "$deps" odin/appshell/decide --forbid vendor --forbid odin/appmodel --forbid odin/appservice
python -B "$deps" odin/appshell --require vendor/emaki --require odin/appmodel --require odin/appshell/decide --forbid odin/cmd --forbid odin/runhost --forbid odin/appscreens --forbid vendor/raven
python -B "$deps" odin/appscreens/runs --require odin/appshell --require odin/runhome --require odin/runhost --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/cmd/noko-app --require odin/appscreens/runs --forbid odin/cmd/noko --forbid vendor/raven
proof=odin/appshell/decide/proofs/Rows.lean
if grep -nwE 'sorry|admit|native_decide|unsafe|partial|^axiom' "$proof"; then echo "proof hole or new axiom"; exit 1; fi
.raven/raven lean prove "$proof"
.raven/raven quint check odin/appshell/decide/confirm.qnt
.raven/raven quint check odin/appmodel/feed.qnt
odin build odin/appshell/decide/replay -vet -o:none -out:"$d/confirm-replay"
odin build odin/appmodel/replay -vet -o:none -out:"$d/feed-replay"
python -B tests/app_shell/check.py model "$d/confirm-replay" "$d/feed-replay" "$d/model"
python -B tests/app_shell/harness_test.py
python -B tests/app_shell/check.py source
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in appservice:18 appmodel:11 appshell/decide:8 appshell:19 appscreens/runs:23 cmd/noko-app:6; do
    package="${row%:*}"; count="${row#*:}"; label=$(echo "$package" | tr / -)
    fixture=$(mktemp -d "$d/$mode/$label.XXXXXXXX")
    python -B tests/app_shell/harness.py first-run "$package" "$count" "$fixture" odin test "$root/odin/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$label-tests" -keep-executable
  done
  odin build tests/app_shell/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko-app -vet -vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen -o:"$mode" -out:"$d/$mode/noko-app"
  python -B tests/app_shell/check.py run "$d/$mode/driver" "$d/$mode/noko-app" "$check_noko" "$d/$mode/run"
done
python -B tests/app_shell/mutants.py "$d/mutants" "$d/$check_tool"
'''
```

`build:noko-app` is a product build, so `scripts/verify_check_modes.py` needs two
changes, the same as `build:noko-storage` has:

1. The task breaks two rules of `verify:check-modes`. R1 refuses `-o:speed`. R4
   refuses every statement that contains the text `.raven/bin/noko` (`NOKO in
   words` in `scan_shell`), and `.raven/bin/noko-app` in the `mv` line contains
   it. Add after the `build:noko-storage` line of `EXEMPTIONS`:

   ```python
       *exempt("build:noko-app", "R1 R4", "the product build that users start"),
   ```

   Both entries match something, so neither is reported as unused.
2. Add the task to `PRODUCT_TASKS`, so that R4 also refuses a check that depends
   on it:

   ```python
   PRODUCT_TASKS = ("build:noko", "build:noko-storage", "build:noko-app")
   ```

No check may use `.raven/bin/noko-app`; `verify:app-shell` builds its own copy.
R4 now enforces both halves: the path by its text, the task by `PRODUCT_TASKS`.
The same text rule covers Python, so `check.py` and `mutants.py` must not contain
that path either; they get the binaries as arguments.

## 12. Gekko gaps

| Missing | Needed API | Until then |
| --- | --- | --- |
| Application menu bar | `app_menu.publish(sections)` with key equivalents and the event queue of `status_item` | The status item's menu, and keys handled in the key hook |
| Waking the event pump from another thread | `status_item.wake()`, callable from any thread, ends `pump_once` | 50 ms and 500 ms waits, so data appears that much later |
| Smallest content size, transparent titlebar | `Config.min_width`, `min_height`, `titlebar` | Layout that is valid at any size; ordinary titlebar |
| Light or dark system setting | `window.dark_appearance(w)` and a change hook | A toggle, light first |
| Text below a later panel | Layers in `scene_paint.Scene` | No panel over text (section 4) |

Seen more than once in Emaki: `visible_range` (`terminal/view/geometry.odin:74`),
`visible_range` (`chart_view/interaction/pan.odin:56`) and `visible_rows`
(`page_catalog/grid.odin:407`). Bukko was not examined, because it is not in this
checkout; compare its lists before a shared helper is made. A shared one could
replace `rows.odin`; importing the terminal for it would be wrong. The reading of
one run row exists in `odin/cmd/noko/default_session_darwin.odin` and now in
`reader.odin`; move it into a package when no other slice edits that file.

## 13. Left open

* VoiceOver: `accessibility.publish` allows 64 elements. The shell knows all
  targets, so it can be added there once for all screens.
* Steps of a run while it is running: `status_snapshot` answers only `busy`, and
  the lock-free `session_read` refuses catalog runs. N51 needs a reader in
  `runhost`, which this slice may not edit.
* Runs in explicit `--store` folders, other servers (N60), and the owner socket of
  a running web host (`odin/webhost/control_socket_darwin.odin`).
* App bundle, icon, signing and one instance per user (N59).
* Saved window position, theme and selected screen.

## 14. Instructions for the implementer

Read `.agents/odin-safety/GUIDE.md` first. Check each package with
`odin check <package> -vet -no-entry-point` when it is written. Do not build or
run anything in this phase.

1. `odin/appservice`: signal, decisions, supervisor, log, then its 17 tests.
   Put a `// lifetime:` comment on `Start.s`, `Service.data` and
   `Service.signal`. Check the thread handle; if it is nil, clear the slot and
   return `.Thread`. Declare `flock` as `odin/connectors/auth/fs_darwin.odin`
   does.
2. `odin/appshell/decide`: three files, 8 tests, `Rows.lean`, `confirm.qnt`, the
   replay. Add the two mutants with `when MUTANT == ...`.
3. `odin/appmodel`: types and `hub_create`; the rings; publish and take; `hub_run`
   last. Run `act` and `read` without holding the mutex. Free a replaced pending
   snapshot after unlocking. Then 9 tests, `feed.qnt`, the replay.
4. `odin/appshell`: theme (values of `theme.rs`, each channel / 255), frame, list,
   menu, input, shell, `desk_darwin.odin`. Tests set the fake `Desk` and call
   `shell_turn` and `shell_capture`. `shell_capture` uses its own painter, since a
   painter is either for drawing or for capture. Keep each file under 1,000 lines.
5. `odin/appscreens/runs`: types, reader over `Store`, `store_darwin.odin`, view,
   12 tests. Copy the evidence rules from `session_row` and keep their order.
   Never call `status` without a journal.
6. `odin/cmd/noko-app`: `screens.odin`, `logs_darwin.odin`,
   `main_darwin.odin`.
7. `tests/app_shell`: driver with the modes `pixels`, `native`, `status` and
   `runs`, one JSON object per line; `check.py`; `mutants.py`. Follow
   `tests/google_auth/check.py` for the model part and
   `tests/run_defaults/cli_check.py` for the private HOME and the held agent. The
   driver must refuse a HOME that is no private child of its scratch folder.
8. `mise.toml` and both changes to `scripts/verify_check_modes.py` (the `R1 R4`
   exemption and `PRODUCT_TASKS`) exactly as in section 11. Add to
   `ODIN-PACKAGES.md` a section "Noko app" with the tree and the rules of section 4.
9. Run the whole type check and the safety check. Explain a finding only with
   `// safety: <reason>`.
10. Write `implementation.md` in the notes directory of this slice (outside the
    checkout): every test, model, proof and
    driver mode as NOT RUN, each difference from this design, and the likely
    trouble in the build phase:
    * linking `runhost` (SQLite, TLS) and Gekko (AppKit, Metal) into one binary for
      the first time;
    * `pinned_cancel` on a waiting catalog run, which no test covers today;
    * whether `status_snapshot` leaves descriptors or heap memory behind when it is
      called for hours;
    * the five second stall limit of the unattended window;
    * the exact test counts in the mise task.
