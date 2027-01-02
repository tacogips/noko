# noko-app-topics: a screen with the topics, their tasks and their agents

Design for slice `noko-app-topics` (audit item N54), base commit `b0366a8`. Rust
reference: `crates/desktop/noko-desktop/src/views/ops_deck.rs` at `3c7ee38`,
read with `git show`. It builds on `docs/migration/noko-app-shell.md`; names
from there are used without explanation.

Status: written, not verified. Production code, the 21 tests, the four mutation
controls, the driver, `check.py` and the `verify:app-topics` task exist and pass
`odin check -vet`; nothing was built, linked or run.

Differences from the text below:

* The production store is `production_store`, not `native_store`, which is the
  name of test 12 in the same package.
* `Data` has one more field, `loading`: a part that was never read and has no
  problem yet. With no topics the screen then says "Loading topics…", not that
  there are none. It also does not say so when the topic store cannot be read.
* The drawing is in `draw.odin`; `view.odin` has the events.
* The prompt text and the agent's identifier are kept in the screen state when
  the cancel is armed.
* An agent line has four labels (name, folder, state, time), not three.
* The `pixels` mode takes five captures: light at scale 1 and 2, 100 tasks,
  256 topics again, and dark at scale 1.

## 1. Outcome

`noko-app` gets a second screen, **Topics**. It lists the topics of the default
topic store. For the selected topic it shows the agents working now, the tasks
of the default task board by lane, and the agent tasks that have ended. An agent
task can be cancelled and a topic can be paused and resumed.

An *agent task* is what the command line calls a drone: one message given to an
agent with `noko send`. A *board task* is an item of `noko board`.

### User journey

1. The person opens the Noko window and selects **Topics** (Command-2). On a new
   machine it says "No topics yet. Create one with: noko topic create <slug>".
   Looking creates no file.
2. In a terminal they run `noko topic create side` and
   `noko board create --topic side --title "Write the guide" --status todo`.
   Within about two seconds the row "side, 1 open" appears, and its detail shows
   "To do 1" and "Write the guide".
3. They run `noko send "…" --topic side …`. "Agents working 1" appears at the top
   of the detail, with the agent's name, folder, state and running time. The
   status item counts it and names it in its menu.
4. They select that row and press **Cancel task**. The bar asks "Cancel the codex
   task of side?". **Yes, cancel** stops the agent. **Keep running** lies exactly
   where Cancel task was, so a double click changes nothing.
5. They press **Pause topic**. The row says "paused" and `noko topic show` agrees.
   **Resume topic** undoes it.

## 2. The gap, checked in the code

| Fact | Where |
| --- | --- |
| The app registers one screen, Runs | `odin/cmd/noko-app/screens.odin:9` |
| No app package reads topics, the board or agent tasks | `odin/appscreens` holds only `runs` |
| Topics can be listed and edited by folder handle | `odin/topics/store/store_darwin.odin:332` `list`, `local_darwin.odin:38` `apply_default` |
| The topic lock never waits; a second user gets `.Busy` | `odin/topics/store/store_darwin.odin:151` |
| The default board can be read in one transaction | `odin/workboard/localdb/localdb_darwin.odin:286` `open`, `:389` `load`; rows from `odin/workboard/query.odin:55` `list` |
| `workboard.lanes` works for one topic and analyzes the whole board each time | `odin/workboard/query.odin:162` |
| Agent tasks can be listed only all at once | `odin/delegate/store/store_darwin.odin:194` `list` has no limit |
| An active agent task whose owner died stays active until a command settles it | `odin/cmd/noko/delegate_darwin.odin:128` `observe` |
| Cancelling has one entry point | `odin/delegate/store/store_darwin.odin:413` `request_cancel` |

Missing are therefore the screen, a reader that joins the three stores, and a
bounded query for the newest agent tasks.

## 3. Rust reference: what is kept and what differs

`ops_deck.rs` is a visual prototype. `crates/desktop/noko-desktop/src/lib.rs:1`
calls it design only, without backend input or output, and every number in the
file is a constant. It has no operation, limit or error to match.

| Rust | Odin | Why |
| --- | --- | --- |
| "Your live cards" with an invented run, step and elapsed time | Rows of real agent tasks under "Agents working" | The useful part of the view |
| Scope chips `default`, `team.a`, `All Remotes` | The topic list | Topics are the scope that exists; there are no remotes on this machine |
| "Noko today" score 86/92/81 and stat tiles | Left out | No store holds a score, and an invented number would mislead |
| Pills 24h, 7d, 30d and the history chart | Left out | Nothing records a history to draw |
| Looks only | Cancel, pause and resume | The stores already support them |

The separate Rust view for bots stays out: `docs/migration/capabilities.tsv:817`
marks it excluded.

## 4. Invariants

* **T1 Reading changes nothing.** A read creates, writes and removes no file. A
  missing folder or database is an empty part. One exception belongs to SQLite:
  opening the agent database can roll back a journal left by a killed writer, as
  every command that reads it does.
* **T2 One bad part hides no other.** Each part keeps its last good content when
  a later read fails, and the screen says what failed.
* **T3 Reads follow changes.** A part is read only the first time, after Refresh,
  after an action or failure, or when its file changed. An idle pass costs three
  `lstat` calls and one lock probe for each working agent.
* **T4 No line is lost or doubled.** Every kept board task and agent task whose
  topic is shown is exactly one line of that topic, in exactly one group, and a
  header's count is the number of lines up to the next header.
* **T5 A lost agent is never called working.** It has state Starting or Running,
  its run lock is free, and a read after the probe still shows it active.
  "Cannot tell" counts as working. A Queued task has no owner, so it is never lost.
* **T6 An action reaches only its target.** The worker resolves a key to exactly
  one kept identifier or answers `Gone`.
* **T7 A cancel is confirmed once**, after its prompt was drawn. This is I5 of the
  app shell, with its code unchanged.
* **T8 A build costs time in proportion to the visible rows.** Grouping happens on
  the worker, once for each changed snapshot.
* **T9 The selection is a key, never a row number**, so new rows do not move it.
* **T10 No free text of an agent is shown.** The message, answer and `detail` are
  not read into the snapshot. `reason` is a fixed code and is shown.

## 5. Package boundaries

```
odin/cmd/noko-app ─► odin/appscreens/topics ─► odin/appshell, appshell/decide, appmodel, appservice
                                           ├─► odin/topics, odin/topics/store
                                           ├─► odin/workboard, odin/workboard/localdb
                                           ├─► odin/delegate, odin/delegate/store
                                           └─► odin/approot, Gekko ui and window
```

The package must not import `odin/cmd`, `odin/runhost`, `odin/flowrun`,
`odin/adapter`, `odin/delegate/agent` or `vendor/raven`. Gekko is reached only
through `vendor/emaki/odin/gekko`.

One procedure is added outside the app, in the new file
`odin/delegate/store/recent_darwin.odin`. The existing `list` returns every row
ever stored. A query in the screen would repeat the schema and the SQLite
binding. A new file keeps `store_darwin.odin` unchanged for other slices. Its test
lives in the screen package, because `verify:delegate-agents` pins the number of
tests in the store package.

## 6. Public API

### 6.1 `odin/delegate/store/recent_darwin.odin`

```odin
// The newest limit records, newest first; more says that older ones exist.
// Identifiers are UUIDv7, so their order is the order of creation. The strings
// live in the temporary allocator, as those of list do.
recent :: proc(s: ^Store, limit: int) -> (records: []Record, more: bool, status: Status)
```

`limit < 1` gives an empty result with `.Ok` and `more` false. SQL:
`"SELECT " + COLUMNS + " FROM drones ORDER BY id DESC LIMIT ?1"`, bound to
`i64(limit) + 1`. The loop is the one of `list`. Row `limit + 1` is not kept and
only sets `more`. Follow `list` in passing an integer `Value`, finalizing with
`defer`, and returning nil on a failed step. Check the error of `append`; on
failure return `nil, false, .Io`.

### 6.2 `odin/appscreens/topics/topics.odin` (package `topics_screen`)

```odin
MAX_TOPIC_ROWS :: 256
MAX_AGENTS     :: 512
MAX_TITLE      :: 240 // bytes of a board title kept, cut at a character
MUTANT :: #config(TOPICS_SCREEN_MUTANT, "") // test only

@(private) ID :: "topics"

VERB_CANCEL :: u8(1) // key of an agent task
VERB_PAUSE  :: u8(2) // key of a topic
VERB_RESUME :: u8(3) // key of a topic

Act_Code :: enum u8 {Done, Requested, Gone, Busy, Refused, Not_Due, Failed}

// Working, then the lanes in workboard.Status order, then Finished.
Group :: enum u8 {
	Working,
	Proposed, Backlog, Todo, In_Progress, Waiting_User, Pending_Review,
	Approved_For_Merge, Verifying_Integration, Blocked, Done, Cancelled,
	Finished,
}

Line_Kind :: enum u8 {Header, Task, Agent}

// value: Header: the number of lines in the group. Task: an index of
// Data.tasks. Agent: an index of Data.agents.
Line :: struct {
	kind:  Line_Kind,
	group: Group,
	value: i32,
}

Topic_Row :: struct {
	id:      string, // "topic:side"
	title:   string,
	key:     u64,    // 0: cannot be selected
	listed:  bool,   // in the topic store, so it can be paused
	life:    topics.Lifecycle, // only when listed
	pinned:  bool,
	open:    int,    // board tasks of kind Task not Done or Cancelled
	working: int,
	lines:   []Line,
}

Task_Row :: struct {
	id:     u64,    // workboard.Task_ID, also the key
	public: string, // what `noko board` accepts; "" when unregistered
	title:  string,
	topic:  i32,    // index of Data.topics, -1 when not shown
	kind:   workboard.Kind,
	status: workboard.Status,
}

Agent_Row :: struct {
	id:          string,
	key:         u64, // 0: cannot be selected
	topic:       i32,
	agent:       delegate.Agent,
	state:       delegate.State,
	lost:        bool,
	cancelling:  bool,
	reason:      string,
	working_dir: string,
	elapsed_ms:  i64,
}

Part :: enum u8 {Topics, Board, Agents}

Data :: struct {
	topics:       []Topic_Row,
	total_topics: int, // before the cap
	tasks:        []Task_Row,
	agents:       []Agent_Row, // newest first
	working:      []i32,       // indexes of agents that work, newest first
	more_agents:  bool,
	open:         int, // over all kept tasks
	problems:     [Part]string, // "" when the part is current
}

SCREEN :: appshell.Screen{ /* title "Topics", id ID, 1000 and 5000 ms */ }

working    :: proc "contextless" (a: ^Agent_Row) -> bool // !terminal(state) && !lost
can_cancel :: proc "contextless" (a: ^Agent_Row) -> bool // working && !cancelling && key != 0
key_of     :: proc(text: string) -> u64
```

`key_of` is `hash.fnv64a(bytes) & appshell.MAX_TARGET_KEY`, with 0 replaced by 1.
When two entries of one set have the same key, the later one gets 0. It is still
drawn but cannot be selected or acted on. A board task whose `Task_ID` exceeds
`MAX_TARGET_KEY` is treated the same way.

### 6.3 `lines.odin`: joining and grouping

Pure, no IO, all output in the given allocator.

```odin
Topic_In :: struct {id, title: string, life: topics.Lifecycle, pinned: bool}
Task_In  :: struct {id: u64, public, topic, title: string, kind: workboard.Kind, status: workboard.Status}
Agent_In :: struct {id, topic, reason, working_dir: string, agent: delegate.Agent, state: delegate.State, lost, cancelling: bool, elapsed_ms: i64}

// Inputs are borrowed; every string in data is copied. False when memory ran out.
assemble :: proc(data: ^Data, stored: []Topic_In, tasks: []Task_In, agents: []Agent_In, more: bool, a: mem.Allocator, scratch: mem.Allocator) -> bool
```

1. **Topics.** Stored topics in store order, which is the order of
   `noko topic list`. Then topics seen only on the board, by first appearance.
   Then topics seen only in agent tasks, by first appearance. A map from id to
   index in `scratch` finds them. `total_topics` counts all of them. Rows beyond
   `MAX_TOPIC_ROWS` are dropped and their entries get `topic = -1`. The title of
   an unlisted topic, or of a listed one with an empty title, is its id without
   `topic:`. A string that `workboard.topic_make` refuses makes no row, and its
   agent task gets -1.
2. **Tasks.** The anchor of a topic (`kind == .Topic`) is not a task and is left
   out. Folders and projects are lines, but only `.Task` counts in `open`.
3. **Lines.** Count into a table `[topic][Group]int`. Compute each topic's
   length as the counts plus one header for each group that is not empty.
   Allocate each `lines` once, write headers and starting positions, then fill
   by walking tasks in input order and agents in input order. That is two passes
   and no sort. Input order is board order (by identifier) and newest agent first.
   An agent is in `Working` when `working` says so, else in `Finished`.
4. Mutant `header_count` writes the count plus one into each header.

Group titles: "Agents working", "Proposed", "Backlog", "To do", "In progress",
"Waiting for you", "Waiting for review", "Approved for merge", "Verifying",
"Blocked", "Done", "Cancelled", "Finished agent tasks".

### 6.4 `reader.odin`: the source

It runs on the worker thread only.

```odin
Stamp :: struct {present: bool, device, inode, size: u64, seconds, nanoseconds: i64}
Part_Result :: enum u8 {Read, Busy, Failed}
Owner :: enum u8 {Alive, Lost}

// The effects of the reader. A part that does not exist is .Read and empty.
// why is written for .Failed only. The outputs live in a.
Store :: struct {
	user:   rawptr,
	stamp:  proc(user: rawptr, home: string, part: Part) -> Stamp,
	topics: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Topic_In, why: ^appmodel.Problem) -> Part_Result,
	board:  proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Task_In, why: ^appmodel.Problem) -> Part_Result,
	agents: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Agent_In, more: ^bool, why: ^appmodel.Problem) -> Part_Result,
	owner:  proc(user: rawptr, home, id: string) -> Owner,
	cancel: proc(user: rawptr, home, id: string) -> Act_Code,
	pause:  proc(user: rawptr, home, topic: string, pause: bool) -> Act_Code, // false: resume
}

native_store :: proc() -> Store // store_darwin.odin
reader_open  :: proc(store: Store, home: string, a: mem.Allocator) -> (^Reader, bool)
reader_close :: proc(r: ^Reader) // nil is allowed
reader_read  :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status
reader_act   :: proc(r: ^Reader, action: appmodel.Action) -> u8
```

`Reader` holds the store, the borrowed home, the allocator, a scratch arena, the
three kept slices with `more`, and for each part:

```odin
Kept :: struct {
	arenas:  [2]virtual.Arena, // the content lives in arenas[live]
	live:    int,
	loaded:  bool,
	again:   bool,
	stamp:   Stamp, // of the content
	seen:    Stamp, // of the last look
	busy:    int,   // times in a row
	problem: appmodel.Problem,
}
```

The Reader is allocated with `new` and never copied, because an arena must not
move. `reader_open` starts every arena; if one fails it calls `reader_close`,
which must accept a half-started Reader.

`reader_read`, in order:

1. An empty home sets the problem "HOME is not set." and returns `.Failed`.
2. For each part, in the order Topics, Board, Agents:
   1. Return `.Unchanged` if `stop` is set before the attempt, consuming no
      part result. Set `r.dirty` when a part changes and clear it only after
      publishing, so that a stopped read loses nothing.
   2. Take `now := stamp(part)` **before** reading, so that a write during the
      read is seen next time.
   3. Read when `!loaded`, `full` or `again`. Otherwise read when `now` differs
      from the kept `stamp`; for Topics also require `now == seen`. Set
      `seen = now`. The wait of one pass keeps the app's shared lock out of a
      burst of `noko topic` edits, which would fail with "busy".
   4. Reset the spare arena (`free_all`) and read into it.
      * `.Read`: flip `live`, take over the slices, set `stamp = now` and
        `loaded`, clear `again`, `busy` and `problem`, set `dirty`.
      * `.Busy` keeps the live rows and stamp and sets `again`. Count
        consecutive Busy results for this part up to `BUSY_LIMIT` (3). The
        first two leave any prior problem visible. At the limit set the
        problem to "in use by another program."
      * A part's `.Failed` keeps the live rows and stamp, sets `again`, resets
        `busy` to zero, and supplies its own problem text on every failure.
        On either retry path only a change in problem text sets `dirty`.
        A part failure can still publish a snapshot with the saved rows and
        problem text. Whole-reader `.Failed` cases are listed separately.
   5. Mutant `board_always` reads the board on every pass.
3. For each kept agent with state Starting or Running and `lost` false, ask
   `owner`. `.Lost` sets `lost` and `dirty`. An owner takes its lock before the
   record becomes active and never takes it again, so the answer is final until
   the part is read again. Check `stop` between probes. At most 4 agents run at
   once (`delegate.MAX_ACTIVE`); lost ones add to that only until the first look.
   Mutant `lost_is_working` ignores the answer.
4. Not `dirty`: return `.Unchanged`.
5. `draft_new`, then `assemble`, then copy the three problem texts with a prefix:
   "Topics: ", "Task board: ", "Agent tasks: ". Memory failure sets "Not enough
   memory.", leaves `dirty` set and returns `.Failed`. Otherwise clear `dirty`
   and return `.Published`.

`reader_act`:

1. An unknown verb gives `appmodel.CODE_UNSUPPORTED`. Key 0 gives `Gone`.
2. Compare `key_of(id)` with the key over the kept agents (cancel) or the stored
   topics (pause, resume). Anything but exactly one match gives `Gone`. Mutant
   `any_key` takes the first kept agent for a cancel.
3. Call the store procedure. Set `again` on the part, whatever the answer. The
   hub reads the section right after an act.

### 6.5 `store_darwin.odin`: the production store

The four source procedures are thin, as in `runs/store_darwin.odin:91`.

`open_part(home, name, &why) -> (fd: i32, result: enum {Ready, Absent, Failed})`
opens `HOME/.noko/nokoapp/<name>`: `approot.open_explained(home, .App, false)`,
then `openat` with `{.DIRECTORY, .NOFOLLOW, .CLOEXEC}`, then `fstat` and
`approot.component_private`. It closes the parent on every path. The steps are
those of `odin/cmd/noko/delegate_darwin.odin:77`, which is private to the
command. It never creates.

| Condition | Text after the prefix |
| --- | --- |
| Refusal with a cause | "<part> <approot.cause_text(cause)>." |
| Folder not private, a link, or not ours; `.Unsafe` | "the folder or file is not private to you." |
| `.Corrupt` | "the data is damaged." |
| `.Foreign`, `.Unsupported` | "written by another version of Noko." |
| Busy three times | "in use by another program." |
| `.Out_Of_Memory` | "not enough memory." |
| Anything else | "cannot be read." |

* **stamp**: `lstat` of `topics/topics.img`, `tasks/tasks.sqlite` or
  `drones/drones.db`, below the path of `approot.locate(home, .App, …)`. An error
  gives `{}`. Both databases use a rollback journal, so a commit changes the main
  file. The topic store replaces its image, which changes the inode.
* **topics**: `open_part("topics")`, then `topicstore.list(fd, MainBot_ID(1),
  views, a)` with `views` from `new([topics.MAX_TOPICS]topics.View, a)`: about
  100 KB, too large for the stack. `.None` and `.Missing` are `.Read`, `.Busy` is
  `.Busy`, the rest `.Failed`. Copy id and title into `a`.
* **board**: `wblocal.open(home, false)`; `.Missing` is an empty part. Close with
  `defer`. `load` into `context.temp_allocator`, which the hub empties after the
  job, then `workboard.list(&state, nil, nil, …)`. Copy the
  topic, the title cut at `MAX_TITLE` and the public id into `a`. Find public ids
  through a map built once from `reg.items`. Do not call `lanes`, and do not sort.
* **agents**: `open_part("drones")`, then `delegatestore.open(fd, path, .Read)`;
  `.Absent` is empty. `recent(&s, MAX_AGENTS)`, copy the strings into `a`, close
  the store and the folder with `defer`. `.Busy` is `.Busy`.
* **owner**: `lock_probe(fd, run_lock_name(…))`. Only `.Free` continues: open the
  store, `get` the id, and answer `.Lost` when the state is still Starting or
  Running. Everything else, including any error, is `.Alive`. It never settles
  the record; the next `noko drone` command does.
* **cancel**: open the store with `.Write` and call `request_cancel`.

  | Status, state | Code |
  | --- | --- |
  | `.Ok`, Queued before (returns Cancelled) or already terminal | `Done` |
  | `.Ok`, Starting or Running | `Requested` |
  | `.Not_Found`, `.Absent` | `Gone` |
  | `.Busy` | `Busy` |
  | other | `Failed` |

* **pause**: `topicstore.apply_default(fd, MainBot_ID(1), id, op, a)`, where op is
  `topics.Pause{}` or `topics.Resume{now = Tick(unix seconds)}`. A clock before
  1970 gives `Failed`.

  | Reason | Code |
  | --- | --- |
  | `.None`, `.No_Op` | `Done` |
  | `.Missing` | `Gone` |
  | `.Busy` | `Busy` |
  | `.Not_Due` | `Not_Due` |
  | `.Illegal_Transition`, `.Clock_Regressed`, `.Bad_Deadline`, `.Stale` | `Refused` |
  | other, including `.Indeterminate` | `Failed` |

  `apply_default` reads the revision under the exclusive lock, so the change
  applies to the topic as it is, not as it was drawn.

The board can wait 5 seconds and the agent database 2 seconds for another writer.
Quitting waits 3 seconds for the worker (`STOP_MS`), so a quit during such a wait
ends the process with the wait unfinished. A read holds nothing that needs
saving. A cancel or pause is one transaction and is either complete or absent.

### 6.6 `view.odin`: the screen

Main thread, no IO. At 1380 x 840 the area is 1180 x 840 at x 200.

| Part | Place |
| --- | --- |
| Header | 64 high: "Topics" (Title) and "3 topics, 5 open tasks, 2 agents working" (Small) |
| Problem line | 32 high, only when needed: `view_problem`, else the first text in `problems` |
| Topic list | 300 wide, rows of 44 |
| Detail header | right of the list, 56 high: title (Strong), id and state (Small), Pause or Resume at the right end |
| Lines | rows of 32 below it |
| Bar | 56 high at the bottom, over both columns |

With no problem line the topic list is 720 high and shows 17 rows; the lines are
664 high and show 21.

* **Topic row**: title, then a small line such as "3 open, 2 working, paused".
  Zero counts and "active" are left out; with nothing to say it reads "No open
  tasks". A pinned topic starts with "Pinned, ". With more than 256 topics the
  header says "Showing 256 of 300 topics".
* With `more_agents`, the detail header's small line ends with "older agent tasks
  are not shown".
* **Header line**: group title (Strong) and count (Small).
* **Task line**: title. Folders and projects add "folder" or "project" at the
  right.
* **Agent line**: agent name at 24; folder at 144; state at the right, 130 wide;
  time at the far right as "45 s", "12 min" or "3 h 5 min". State texts are
  `delegate.state_name`, but "Cancelling" when `cancelling` and working, and
  "Owner lost" when lost. Colours: working sky, Queued amber, Completed emerald,
  Failed and Owner lost coral, others muted.
* At most three labels for a line. A full window needs about 110 labels and 45
  rectangles, far below the limits of a frame.
* Target kinds: topic 1, task 2, agent 3, edit 4, cancel 5, keep 6, yes 7.
* Empty texts: no data, "Loading topics…"; no topics,
  "No topics yet. Create one with: noko topic create <slug>"; a topic without
  lines, "No tasks yet. Add one with: noko board create --topic <slug> --title <title>".
* `Data.known` names the parts that were read at least once. "No topics yet"
  needs all three, "No tasks yet" the board and the agents ("Loading tasks…"
  while one of them is on its first read; with a problem the problem line
  speaks). A total is left out when its part is unknown, the number of topics
  carries "+" while any is, a row says "Tasks not read yet" instead of "No open
  tasks", an unlisted topic says "topic store not read" while the topic store is
  unknown, and the status item marks its badge "+" while the agents are, or
  while there is no data at all.
* A part that was read and whose refresh failed keeps its rows and totals, and
  no empty list kept that way invites creation: "No topics yet" needs no
  current problem, "No tasks yet" none of the screen, the board or the agents.

```odin
Focus :: enum u8 {Topics, Lines}
Picked :: struct {kind: Line_Kind, key: u64} // key 0: none

@(private)
Screen_State :: struct {
	topics, lines: appshell.List,
	focus:         Focus,
	topic:         u64,  // key; 0 before the first data
	topic_index:   int,  // -1 when absent; found again on each Data event
	picked:        Picked,
	picked_line:   int,  // -1 when absent; found again on each Data event
	confirm:       decide.Confirm, // run is the agent's key
	prompt_drawn:  u64,
	edit_ticket:   u64,  // 0: no edit on its way
	edit_pause:    bool,
	note:          [200]u8,
	note_n:        int,
}
```

`resolve(s, data)` finds `topic_index` and `picked_line`. It runs on Data and when
the selection changes, never in `build`. When the selected topic is gone it takes
the first topic that can be selected and clears `picked`.

* **Selecting** a topic clears the picked line, the note and the scroll offset of
  the lines. Any change of topic or picked line withdraws an open prompt.
  Clicking a list gives it the focus. Header lines are not targets.
* **Keys.** Up and Down move in the focused list with `list_step`, and reveal the
  row. In the lines, step again past headers; if none is left, stay. Rows with key
  0 are passed over in the same way. Tab switches the list. Escape withdraws the
  prompt. Return confirms only when the prompt is `Ready` and the key is not a
  repeat. Ignore Function and Numeric_Pad in the modifiers, as `runs/view.odin:309`
  does.
* **Cancel** follows `runs/view.odin` line by line with `live` meaning
  `can_cancel` of the agent with key `confirm.run`. The button **Cancel task** is
  drawn for a picked agent with `can_cancel` and phase other than Sent. The prompt
  is "Cancel the <agent> task of <topic title>?" with **Yes, cancel** and, at the
  place of Cancel task, **Keep running**. `prompt_drawn` is set only if the
  prompt and both buttons were drawn. The prompt keeps its topic text when the
  data changes, because the agent is looked up by key.
* **Pause topic** is drawn for a listed Active topic, **Resume topic** for a
  listed Paused or Snoozed one; Settled and Archived have no button. In a header
  narrower or lower than the button it is left out, so it never covers the topic
  list or the bar. A click on a target whose key is not the selected topic does
  nothing. Lines, Pause, Resume and Cancel act only on a presented frame, and a
  cancel is armed only for the picked line of the selected topic. While `edit_ticket` is
  not 0 the button is not drawn and a click posts nothing. There is no
  confirmation, because the change is undone by the same button.
* **Bar.** The prompt first; else the note; else "Cancelling…" while Sent; else
  the picked row: a task shows title, lane and public id; an agent shows id,
  state, and reason if any, else its folder.
* **Outcome.** The ticket decides which action it belongs to; others are ignored.

  | Code | Cancel | Pause, Resume |
  | --- | --- | --- |
  | Done | "The task has ended." | "The topic is paused." / "The topic is active." |
  | Requested | "Cancel requested. The agent is being stopped." | not produced |
  | Gone | "This task is no longer there." | "This topic is no longer there." |
  | Busy | "The agent tasks are in use. Try again." | "The topics are in use. Try again." |
  | Refused | not produced | "The topic cannot be changed in its present state." |
  | Not_Due | not produced | "This topic is snoozed. It can be resumed later." |
  | Failed, others | "The task could not be cancelled. See: noko drone status <id>" | "The change could not be confirmed. Check the topic before trying again." |

  "Not produced" pairs use the Failed text. A refused post says "Too many
  requests are waiting. Try again."
* **Menu.** Runs after a publication. `badge += len(data.working)`, then one row
  for each agent of `data.menu`: "codex  side  Running", with the agent's key.
  `assemble` puts there the newest working agents, at most a menu's five, that
  have a key and a shown topic with a key, so every row opens something.
  `Open_Key` selects the agent's topic, picks the agent, focuses the lines and
  reveals it. An agent with topic -1 or an unknown key changes nothing.

## 7. Ownership and failure paths

| Thing | Owner | Released |
| --- | --- | --- |
| Reader, its scratch and six arenas | The source; worker thread | `reader_close`, also after a half-finished open |
| Kept slices and strings | `arenas[live]` of their part | The next successful read but one, or close |
| Everything in `Data` | The arena of the draft | The hub, when a newer snapshot replaces it |
| Folder handles, sessions, databases | One call in `store_darwin.odin` | `defer` in the same call |
| `Screen_State` | The shell; main thread | `screen_destroy` |

* `Data` holds no pointer into the reader. `assemble` copies every string, because
  the main thread still draws a snapshot while the worker reads the next one.
* The strings of `recent` live in the temporary allocator, which the hub empties
  after each job. Copy them before the call returns. Mark this with
  `// lifetime:`.
* A flip happens only after a complete read. A failed read leaves the spare arena
  to be reset next time.
* When a write to the draft fails, the hub frees the draft. Nothing is kept from
  it.
* An agent that ends between the click and the act: `request_cancel` changes
  nothing and the answer is `Done`.
* A database with a journal left by a killed writer cannot be recovered by the
  board's read-only open. The part says "cannot be read" and is tried on each
  pass until a `noko board` edit recovers it.

## 8. Files

| File | Content |
| --- | --- |
| `odin/delegate/store/recent_darwin.odin` | New: `recent` |
| `odin/appscreens/topics/topics.odin` | New: types, `SCREEN`, `key_of` |
| `odin/appscreens/topics/lines.odin` | New: `assemble`, group titles |
| `odin/appscreens/topics/reader.odin` | New: Reader |
| `odin/appscreens/topics/store_darwin.odin` | New: production store, source procedures |
| `odin/appscreens/topics/view.odin` | New: screen |
| `odin/appscreens/topics/reader_test.odin`, `view_test.odin` | New: the tests of section 10 |
| `tests/app_topics/driver/main.odin`, `check.py`, `mutants.py` | New |
| `odin/cmd/noko-app/screens.odin` | One import, one line |
| `mise.toml` | The task of section 11, one entry in `[tasks.test]` |
| `ODIN-PACKAGES.md` | One line in "Noko app": the topics screen, its document and its check |

Leave `build:noko-app` and `verify:app-shell` as they are. Every app slice would
conflict there, and this slice's task vets the new package itself.

## 9. Lean and Quint

No new model or proof. The screen has three pieces of logic that would warrant
one, and each is already covered or better tested directly:

* **The visible rows** are `appdecide.visible_rows`, proved in `Rows.lean`. Both
  lists use it through `appshell.list_range`.
* **The confirmation** is `appdecide.confirm_step`, modelled in `confirm.qnt` and
  replayed by `verify:app-shell`. The screen gives it an agent's key in place of a
  run number; the machine treats that value as opaque.
* **Grouping** is a bounded count and fill. A brute-force oracle over all small
  inputs (test 1) checks T4 on the production code itself.

The pause button's "one edit at a time" is one ticket with two transitions, and
test 16 covers them all.

## 10. Acceptance tests

Copy the helpers of `odin/appscreens/runs/runs_test.odin` (fake store, Rig,
feed, draw, press). The fake store counts its calls for each part. Expected values
are written by hand, never computed with the code under test. App sources must
not contain the words that `tests/app_shell/check.py source` forbids, so use
`.Codex` agents and "codex".

`reader_test.odin`:

1. `lines_match_filter`: for all 4^5 assignments of five entries to two topics and
   two groups, plus 200 seeded larger cases, each topic's lines equal those of a
   plain filter in the test: for each group in order, a header with the number of
   matches, then the matches in input order.
2. `lines_values`: a hand-written board and three agents give a hand-written list
   of lines, `open` and `working`. A folder is a line but not open. An anchor is
   neither.
3. `key_vector`: `key_of("a") == 0x63dc4c8601ec8c`, the low 56 bits of the
   published FNV-1a value `af63dc4c8601ec8c`. Two entries with the same id in one
   set give the later one key 0.
4. `parts_read_on_change`: after the first read, ten passes with equal stamps call
   no part again and return `.Unchanged`. A new board stamp reads only the board,
   once. `full` reads all three.
5. `topics_settle`: topic stamps A, B, C, C give no read at B or at the first C and
   one read at the second C. A pause reads at once.
6. `lost_agent`: a Running agent whose owner is Lost moves to Finished with
   `lost`; it is not in `working` and cannot be cancelled. It is asked about once
   until the stamp changes. A Queued agent is never asked about.
7. `union_of_topics`: stored b, a; board c, a; agents d, c give b, a, c, d. Only
   b and a are listed. An agent with topic "nonsense" makes no row.
8. `partial_failure`: a failing board leaves topics and agents, keeps the last
   tasks, sets "Task board: the data is damaged." and is tried again on the next
   pass. Success clears the text.
9. `busy_is_quiet`: with no prior problem, the first two consecutive Busy
   results leave the problem empty. The third sets it and a successful read
   clears it. `parts_read_on_change` covers interrupted Busy sequences,
   stopped retries, repeated failures, and recovery.
10. `limits`: 300 topics give 256 rows, `total_topics` 300, and tasks of a dropped
    topic have topic -1 but still count in `open`. A title of 239 bytes followed by
    a two-byte character is cut to 239.
11. `act_resolves`: two agents; a cancel of the second reaches the second id. An
    unknown key, key 0 and the key of an ended agent that left the list give
    `Gone` and no call. An unknown verb gives 255.
12. `native_store`: with a private HOME below TMPDIR. An empty HOME gives empty
    parts and stays empty. Then the test creates a topic with `apply_default` and
    two agent records with `delegatestore.insert`, the newer held by
    `lock_acquire`, the older with a free lock. The reader shows one working and
    one lost. The bytes of both files are the same after the read. Cancel of the
    newer gives `Requested` and sets its flag. Pause then Resume gives `Done` and
    the store agrees. A topics folder with mode 0755 gives the "not private" text
    and leaves the agents.
13. `recent_limit`: five inserted records: limit 3 gives the three newest, newest
    first, with `more`; limit 5 gives all without `more`; limit 0 gives none.

`view_test.odin`:

14. `select_and_draw`: the first topic is selected; a click selects another and
    its lines replace the old ones; new data that inserts a topic above keeps the
    selection; removing the selected topic selects the first.
15. `cancel_flow`: pick, Cancel task, a drawn frame, Yes gives exactly one action
    with the agent's key. Each outcome code gives its text. A prompt closes when
    the agent ends, when another row is picked and on Escape. Return before the
    prompt was drawn sends nothing.
16. `pause_flow`: one click posts one pause; a second click before the outcome
    posts nothing; the matching outcome allows the next; an outcome with another
    ticket does not. An unlisted, a Settled and an Archived topic have no button.
17. `double_click_is_safe`: two clicks at the same point on Cancel task send
    nothing and leave no prompt.
18. `visible_only`: 256 topics and 4,096 tasks in one lane draw 17 topic targets
    and 20 task targets (21 lines, of which one is the header). The number of
    commands and labels equals that with 100 topics and 100 tasks.
19. `keys`: Down passes over headers; Tab switches the list; the ends stay; Down
    with the Function and Numeric_Pad flags works.
20. `menu_rows`: seven working agents give badge 7 and five rows; `Open_Key`
    selects the topic and the agent; an unknown key changes nothing.
21. `allocation_failures`: with the failing allocator of
    `odin/appmodel/appmodel_test.odin:311`, limits 0 to 63 on open, read and
    `assemble` leak nothing and never publish a partial `Data`.

Later additions: `refused_setup_does_nothing`, `unread_board_claims_no_tasks`,
`failed_parts_claim_no_emptiness`, `unlisted_topic_after_failures`,
`menu_offers_what_it_can_show`, `work_follows_view` (the rows a build reads in
both lists, still, scrolled and after arrows, at both ends of 100 and 100 and of
256 and 4,096) and, in `reader_test.odin`, `refused_folder_runs_nothing`.

### Mutation controls

`tests/app_topics/mutants.py`: a clean run, then each mutant must fail exactly the
named tests, then a clean run, all through `tests/app_shell/harness.py`.

| `TOPICS_SCREEN_MUTANT` | Defect | Must fail |
| --- | --- | --- |
| `board_always` | The board is read on every pass (T3) | `parts_read_on_change` |
| `header_count` | Header counts are one too high (T4) | `lines_match_filter`, `lines_values` |
| `lost_is_working` | A dead owner is ignored (T5) | `lost_agent`, `native_store` |
| `any_key` | A cancel takes the first agent (T6) | `act_resolves` |
| `rescan` | An arrow searches its line again (T8) | `visible_only` |
| `prefix_scan` | A build reads the rows above the view (T8) | `work_follows_view` |

So that the lists are exact, no other test may assert board call counts after the
first read, header counts, lost agents, or a cancel of an agent that is not the
first. `native_store` cancels the newest agent, which is the first.

### Driver and `check.py run <driver> <noko-app> <noko> <dir>`

`tests/app_topics/driver/main.odin` prints JSON lines. Import `Box`, `content`,
`require`, `equal` and `private` from `tests/app_shell/check.py`. No mode shows a
window.

* **`pixels`**: publishes a synthetic `Data` to a shell with only this screen, and
  captures it offscreen at scale 1 and 2: 256 topics and 4,096 tasks, then 100 and
  100, then a dark theme. `check.py` expects size 1380 x 840 times the scale, 17
  topic and 20 task targets each time, equal command and label counts for both
  sizes of data, and no list ink in the bar.
* **`topics`**: `check.py` prepares a private HOME with the real `noko`:
  1. `topic create side`; `board create --topic side --title "Write the guide"
     --status todo`; the same with "Ship it" and `done`.
  2. Start `tests/delegate_agents/fake.py` as a held agent (scenario `gate`) the
     way `tests/delegate_agents/check.py` does: `send "say it" --authorize-launch
     --topic side …` with the fixture executable, as a foreground child that is
     always waited for or killed. Wait until `drone list` shows it running. The
     fixture ends itself after 40 seconds. `cleanup.py` ends a failed run through
     the fixture's release file and observes that the fixture is gone. It never
     signals the recorded process group. A release or reap that fails is
     reported and the later steps still run. Once the agent showed running, and
     on success, its launch record with a positive process number and a list of
     argument texts must be there. A record that names a child is told, as this
     scenario starts none; every valid number is still observed.
  3. Record the bytes of `tasks.sqlite`, then run the driver with the native
     store, a real hub and supervisor and `HOME` of the box. It refuses a HOME
     outside its base folder.
  4. The driver waits up to 10 seconds for a working agent, prints topics and
     lines, posts a cancel, prints the code, waits for an ended agent, prints the
     lines, posts a pause, prints the code and the topic row, and stops.

  Expected for `topic:side`: Agents working 1 with its row, "To do" 1 "Write the
  guide", "Done" 1 "Ship it"; `open` 1. Cancel gives `Requested`. After it the
  agent is under "Finished agent tasks" as Cancelled. Pause gives `Done`. Then
  `noko drone status <id> --output json` says Cancelled, `noko topic show`
  prints one complete UTF-8 row for the topic, with every field of the row once,
  that says paused, and `tasks.sqlite` is byte for byte the same. `<id>` is
  that of the one Running row of `topic:side` in `drone list`; the sender exits 1
  with `drone <id> ended: Cancelled`, and the status command exits 0.
* **`session`**: the shared HOME refusals and session control of
  `noko-app-shell.md`, section 10.
* **`empty`**: the driver on an empty HOME prints no topics and no problem, and
  HOME is still empty.
* **`entry`**: `noko-app --help` exits 0 with its usage line and leaves HOME empty.
  This proves that the app links with the screen.

## 11. mise task

Append `"verify:app-topics"` to the end of `depends` in `[tasks.test]`, and add
after `verify:app-shell`:

```toml
[tasks."verify:app-topics"]
description = "Verify the Topics screen of the Noko app: package boundaries, unit tests, offscreen pixels, real topics, board tasks and a real agent task shown, cancelled and paused, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/appscreens/topics --require odin/appshell --require odin/topics/store --require odin/workboard/localdb --require odin/delegate/store --forbid odin/cmd --forbid odin/runhost --forbid odin/flowrun --forbid odin/adapter --forbid odin/delegate/agent --forbid vendor/raven
python -B "$deps" odin/cmd/noko-app --require odin/appscreens/topics --forbid odin/cmd/noko --forbid vendor/raven
python -B tests/app_topics/cleanup_test.py
python -B tests/app_shell/check.py source
for mode in $check_modes; do
  mkdir "$d/$mode"
  fixture=$(mktemp -d "$d/$mode/topics.XXXXXXXX")
  python -B tests/app_shell/harness.py first-run appscreens/topics 32 "$fixture" odin test "$root/odin/appscreens/topics" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/appscreens-topics-tests" -keep-executable
  odin build tests/app_topics/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko-app -vet -vet-packages:main,topics_screen,delegatestore -o:"$mode" -out:"$d/$mode/noko-app"
  python -B tests/app_topics/check.py run "$d/$mode/driver" "$d/$mode/noko-app" "$check_noko" "$d/$mode/run"
done
python -B tests/app_topics/mutants.py "$d/mutants" "$d/$check_tool"
'''
```

## 12. Gekko gaps

This slice needs nothing that blocks it. Those of `noko-app-shell.md` section 12
remain. New:

| Missing | Needed API | Until then |
| --- | --- | --- |
| Wrapped text | `text.wrap(engine, text, width, max_lines)` with line ranges | One line, cut with an ellipsis; the bar shows the picked row again with more room |
| Splitter between two panes | A drag region with a resize cursor, `ui.splitter(rect, axis)` returning the change | A fixed 300-point topic list |

Seen more than once in Emaki, as the app shell noted: `visible_range` in
`terminal/view/geometry.odin:74` and `chart_view/interaction/pan.odin:56`, and
`visible_rows` in `page_catalog/grid.odin:407`. A row window like
`appshell/decide/rows.odin` belongs in Gekko. Bukko is not in this checkout and
was not compared.

Seen more than once in Noko: opening a private folder below `~/.noko/nokoapp`
(`odin/cmd/noko/delegate_darwin.odin:77`, `odin/workboard/localdb:142`, and now
`open_part`), and the SQLite binding (`odin/workboard/localdb`,
`odin/delegate/store`). A later slice should move the folder step into
`odin/approot`. Here it would touch packages other slices edit.

## 13. Left open

* Creating, editing and moving board tasks. `localdb` supports them, but a
  lane change needs the item's revision and an editor needs text input.
* Reading an agent's answer, and sending a message to a topic.
* Creating, renaming, pinning, ordering, snoozing, settling and archiving topics.
* Board nesting: tasks inside a folder or project are listed by lane, not
  indented.
* A history chart and remote servers. No store holds the data.
* VoiceOver, as for the whole app.
* Agent tasks older than the newest 512. The detail header
  says that older ones are not shown.

## 14. Instructions for the implementer

Only `odin check` and the type check script are allowed in this phase. Write
every test and check, and list each in `notes/implementation.md` as NOT RUN.

1. Read `noko-app-shell.md` sections 4 to 7, all of `odin/appscreens/runs`, and
   `.agents/odin-safety/GUIDE.md`.
2. Add `recent_darwin.odin` (6.1). Change nothing else in that package.
   `odin check odin/delegate/store -vet -no-entry-point`.
3. Write `topics.odin` (6.2). Import `odin/topics` as `tp`, `odin/workboard` as
   `wb`, so that the package name `topics_screen` and its types stay clear.
4. Write `lines.odin` (6.3) and tests 1, 2, 3, 7 and 10 against `assemble`.
5. Write `reader.odin` (6.4) with the four mutants and tests 4, 5, 6, 8, 9 and 11.
   Take the stamp before the read, and flip an arena only after success.
6. Write `store_darwin.odin` (6.5) and tests 12 and 13. Use a switch over every
   value of `tp.Reason`, `wblocal.Error` and `delegatestore.Status`, so that a new
   value stops the build.
7. Write `view.odin` (6.6) from `runs/view.odin`, then tests 14 to 21. `build`
   must use `topic_index` and `picked_line` and must not search. If `view.odin`
   passes 600 lines, move the drawing to `draw.odin`.
8. Register the screen after Runs:
   `import topics_screen "../../appscreens/topics"` and `topics_screen.SCREEN,`.
9. Write the driver, `check.py` and `mutants.py` (section 10). Take builds from
   `check_modes.tool()`. Never write the text `.raven/bin/noko`.
10. Add the mise task (section 11), its entry in `[tasks.test]`, and the line in
    `ODIN-PACKAGES.md`. If the number of tests changes, change 21 with it.
11. Check every handle and allocation on every path. No `defer` may free or assign
    a named result. Run `python3 -B <run>/shared/odin-safety/check.py --base
    b0366a8e906085b29c59431d95b6e66012c08ac1` and repair or explain each finding.
12. Run `odin check` with `-vet` on `odin/appscreens/topics`,
    `odin/delegate/store`, `odin/cmd/noko-app` and `tests/app_topics/driver` (the
    first two with `-no-entry-point`), then the type check script.
13. Update the status paragraph at the top: what is written, what differs from
    this text, and that nothing was run.
