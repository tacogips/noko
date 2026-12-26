# noko-tui-topics: talk to a topic, approve, answer and cancel in `noko tui`

Status: implemented, not verified. Slice N58. Base `0b14e4c`. Rust reference
`3c7ee38`, read with `git show`. The code, consumer tests, model, mutants, PTY
cases and `verify:tui-topics` are written. Only `odin check -vet`, the type check
and the safety scan were run. Nothing was built, tested, modelled or run.

The implementation differs from the text below in these points:

- `desk_arm` also refuses an empty subject.
- A topic row shows the full topic ID, such as `topic:general`.
- The message for an approval too large to show adds `--store ROOT`, which the
  command needs.
- The seconds left of an approval row are aligned to the right edge.
- The finished lines of a draft are painted above the footer.

## 1. Verified gap

| Fact | Evidence |
| --- | --- |
| `noko tui` shows runs only. Any other first word goes to the one-run view or `--control` | `odin/cmd/noko/main.odin:445-448`, `odin/tui/status_darwin.odin:92` `process_main` |
| No TUI screen shows a topic, an agent's answer or an approval | `odin/tui` has `runs_darwin.odin`, `status_darwin.odin`, `control_darwin.odin` and no other screen |
| The TUI prints the question of a waiting run and cannot answer it | `odin/tui/runs_paint_darwin.odin` `paint_run`, `QUESTION` |
| `--control` cancels a run in an explicit profile. It cannot cancel an agent turn | `odin/tui/control_worker_darwin.odin` `serve_cancel` |
| Agent turns with a topic, cancel and stored answers exist, as commands | `odin/cmd/noko/delegate_darwin.odin` `delegate_send_main`, `drone_cancel`; `odin/delegate/parse.odin` `parse_send` |
| The user's message is stored but no reader returns it | `odin/delegate/store/store_darwin.odin` `SCHEMA` column `text`, read only in `claim` |
| A proposal can be decided by ID. Nothing lists proposals | `odin/workboard/store/delegation_darwin.odin` `proposal_decide_store`; no `SELECT` without an ID |
| A question is answered by `noko workflow continue` with the grant that sealed the run | `odin/runhost/wait_parse.odin`, `odin/runhost/execute.odin` "A continue always launches" |
| `nav_step` must not be used for keys that act | `docs/migration/noko-tui-list.md` 4.2 |

The audit row is correct. `tui` and `tuicontrol` are not enough: the keys need an
additive file in `odin/terminalinput`, and two stores need one additive reader each.
`flowplan`, `flowrun`, `runhost`, `runstate` and `planhost` are not edited. Their
public procedures are enough.

### Rust behaviour and the differences

| Rust | Odin | Why |
| --- | --- | --- |
| "Bot Chat" prints `{speaker}: {text}` and a drone answer only as `[DroneOutputRef #id] summary`; empty is `No data available` | A topic lists its turns. Opening one shows `you: ...` and `<agent>: ...` with the stored answer | There is no bot conversation store in Odin. The drone record holds both texts |
| The Rust TUI had no working way to send a chat turn | Sending starts `noko send` | This is the point of the slice |
| "Needs You" cards: Question, Permission, LaunchApproval, DiscoveryApproval, Blocked, StalledBacklog | Two kinds: approval and question | Only these two have an Odin store. The other four have no producer |
| Line `#id/attempt Kind: summary \| pending \| Ns remaining`, countdown stops at 0 | `approval`/`question`, id, summary, `Ns remaining`, countdown stops at 0 | Same facts. An attempt number does not exist for either kind |
| A failed decision leaves the card pending | Same: the row is read again from the store | |
| `/approve`, `/answer`, `/cancel` typed into a control bar | One key, a prompt, then `y` | No ID has to be typed. The act is confirmed against what is on the screen |
| `tui.answer` answers a drone question by option or text | Answers a workflow question with yes or no | An Odin drone turn never asks. A workflow question is boolean |
| `tui.approve` | Same store, table, 24 h limit and at-most-once rule | |
| `tui.cancel_drone`: "cancellation requested" | Same text, then the state on the next read | |
| Refresh every 2 s | Same | |
| The server owns the turn, so it survives the TUI | The child process owns it, so it survives the TUI | No server is needed |

## 2. User journey

```text
noko tui --topics [SEND]
noko tui --topic SLUG [SEND]
noko tui --needs-you [GRANT]
```

- `SEND` is the options of `noko send` without the text: `--authorize-launch
  --agent PROFILE --executable EXE [--home DIR] [--model M] [--access L]
  [--working-dir DIR] [--deadline-ms N] [--local]`. Without `SEND`, topics can be
  read and turns can be cancelled, but no message can be sent.
- `GRANT` is the grant of `noko workflow continue`. Without it, approvals can be
  decided and questions can only be read.
- No model is hardcoded and access defaults to full access, both because the
  existing `noko send` and `noko workflow continue` code decides them.

Talking:

1. `noko tui --topics ...` lists topics. Enter opens one.
2. The topic lists its turns, oldest first, with the newest selected.
3. `m` starts a message. Tab ends a line and starts the next. Enter sends. Esc drops it.
4. The new turn appears as Queued or Starting, then Running, then Completed.
5. Enter opens a turn and shows the message, the answer and the outcome. `j`/`k` scroll.
6. `c` on an active turn asks `Cancel turn <first 13 characters of the ID>? y yes / n no`.
7. `q` quits. A turn that is running goes on, and the last line on the normal
   screen says so.

Deciding:

1. `noko tui --needs-you` lists open approvals, oldest first, then waiting runs, newest first.
2. Enter opens one and shows everything there is to decide on.
3. `a` (approve, or answer yes) or `x` (reject, or answer no) shows the prompt.
4. `y` does it. `n` or Esc goes back. Any other key goes back too.

## 3. Invariants

- I1. One confirmation or Enter causes at most one act. Nothing is ever repeated by the program.
- I2. An act counts only after its whole prompt was painted with no input waiting,
  and only when its key is the only byte of its read.
- I3. No byte of a paste, an escape sequence or a Unicode character is a key, at
  any split and after any pause.
- I4. The act applies to the subject in the prompt. If a refresh no longer offers
  that subject, the prompt closes and nothing happens.
- I5. An approval or an answer can only be asked for from the opened screen that shows it whole.
- I6. While an answer to a question runs, the same question cannot be answered again here.
- I7. At most four children live at once.
- I8. Without launch options nothing is launched. The check is made before the
  terminal changes and again by the child.
- I9. Reading creates and changes nothing, except that a turn whose owner died is
  recorded as lost, exactly as `noko drone list` does.
- I10. The terminal is restored on every path after it was opened.

I1, I2, I4, I6 and I7 belong to `tuicontrol/desk.odin` and its model. I3 belongs to
`terminalinput/desk.odin`. The stores stay the final fence: a proposal is decided
once, a cancel is a flag, and a question ID plus revision can be spent once.

## 4. Packages and public API

| Package | Change | Must not import |
| --- | --- | --- |
| `odin/tuicontrol` | new `desk.odin`, `desk.qnt` | `odin/tui`, stores, `odin/cmd`, `vendor` |
| `odin/terminalinput` | new `desk.odin` | unchanged |
| `odin/tui` | new `desk_darwin.odin`, `desk_paint_darwin.odin`, `desk_child_darwin.odin`; `HELP` | `odin/cmd`, `odin/delegate`, `odin/workboard`, `odin/topics` |
| `odin/delegate/store` | new `timeline_darwin.odin` | unchanged |
| `odin/workboard/store` | new `proposal_list_darwin.odin` | unchanged |
| `odin/cmd/noko` | new `tui_desk_darwin.odin`; four procedures at the end of `delegate_darwin.odin`; one line in `main.odin` | |

### 4.1 `odin/tuicontrol/desk.odin` (type checked)

```odin
// Pure decisions of the topic and Needs You screens of `noko tui`: what may be
// asked, when a confirmation counts and which child processes are live. No act
// happens here. Contract: docs/migration/noko-tui-topics.md
package tuicontrol

DESK_CHILDREN :: 4 // sends and answers this session started and that still run
SUBJECT_BYTES :: 128

Act :: enum u8 {None, Send, Cancel, Approve, Reject, Answer_Yes, Answer_No}

// What an act is about. stamp separates two versions of one id: the creation
// time of a proposal, the park revision of a question, else zero.
Subject :: struct {
	id:    [SUBJECT_BYTES]u8,
	used:  int,
	stamp: u64,
}

// Armed waits until its prompt is on the screen. Only Ready can be confirmed.
Desk_Phase :: enum u8 {Idle, Armed, Ready}

Desk_Notice :: enum u8 {
	None,
	Not_Done, // the operator went back
	Changed, // the subject is no longer offered
	Not_Eligible,
	In_Progress, // an answer to this very question is running
	Full, // every child place is taken
	Repeat_Key, // the key came together with other input
	No_Launch, // started without launch options
	Empty,
	Not_Started,
}

Desk_Child :: struct {
	act:     Act, // None is a free place
	subject: Subject,
}

Desk :: struct {
	phase:    Desk_Phase,
	act:      Act,
	subject:  Subject,
	notice:   Desk_Notice,
	children: [DESK_CHILDREN]Desk_Child,
}

// False when id is empty or too long.
subject_make :: proc "contextless" (id: string, stamp: u64) -> (s: Subject, ok: bool) {
	if len(id) == 0 || len(id) > SUBJECT_BYTES {return}
	s.used = copy(s.id[:], id)
	s.stamp = stamp
	return s, true
}

@(private)
is_answer :: proc "contextless" (a: Act) -> bool {
	return a == .Answer_Yes || a == .Answer_No
}

@(private)
desk_place :: proc "contextless" (d: ^Desk, act: Act, subject: Subject) -> int {
	for &child, i in d.children {
		if child.act == .None {
			child = {act, subject}
			return i
		}
	}
	d.notice = .Full
	return -1
}

// Ask for a decision. permitted is false when the act needs launch options that
// were not given. Send never comes here.
desk_arm :: proc "contextless" (d: ^Desk, act: Act, subject: Subject, eligible, permitted: bool) -> bool {
	if d.phase != .Idle || act == .None || act == .Send {return false}
	d.notice = .None
	switch {
	case !eligible: d.notice = .Not_Eligible
	case !permitted: d.notice = .No_Launch
	case is_answer(act):
		for child in d.children {
			if is_answer(child.act) && child.subject == subject {d.notice = .In_Progress}
		}
	}
	if d.notice != .None {return false}
	d.phase, d.act, d.subject = .Armed, act, subject
	return true
}

// After every paint. shown: the whole prompt is on the screen and no input was
// waiting when it was drawn.
desk_drawn :: proc "contextless" (d: ^Desk, shown: bool) {
	if d.phase != .Idle {d.phase = .Ready if shown else .Armed}
}

@(private)
desk_close :: proc "contextless" (d: ^Desk, notice: Desk_Notice) {
	d.phase, d.act, d.subject, d.notice = .Idle, .None, {}, notice
}

desk_back :: proc "contextless" (d: ^Desk) {
	if d.phase != .Idle {desk_close(d, .Not_Done)}
}

// After every refresh. offered: the subject is still there and eligible.
desk_refreshed :: proc "contextless" (d: ^Desk, offered: bool) {
	if d.phase != .Idle && !offered {desk_close(d, .Changed)}
}

// The act to carry out now, exactly once, or None. alone: the key was the only
// byte of its read and no input was waiting. An answer also takes a place.
desk_confirm :: proc "contextless" (d: ^Desk, alone: bool) -> (act: Act, subject: Subject, place: int) {
	place = -1
	if d.phase != .Ready {return}
	if !alone {
		d.notice = .Repeat_Key
		return
	}
	act, subject = d.act, d.subject
	desk_close(d, .None)
	if is_answer(act) {
		place = desk_place(d, act, subject)
		if place < 0 {return .None, {}, -1}
	}
	return
}

// Submit a message to a topic. The place of the child to start, or -1.
desk_send :: proc "contextless" (d: ^Desk, topic: Subject, bytes: int, permitted, alone: bool) -> int {
	if d.phase != .Idle {return -1}
	d.notice = .None
	switch {
	case !permitted: d.notice = .No_Launch
	case bytes <= 0: d.notice = .Empty
	case !alone: d.notice = .Repeat_Key
	}
	if d.notice != .None {return -1}
	return desk_place(d, .Send, topic)
}

// The child of this place ended, or never started. A second call does nothing.
desk_ended :: proc "contextless" (d: ^Desk, place: int, started: bool) {
	if place < 0 || place >= len(d.children) || d.children[place].act == .None {return}
	d.children[place] = {}
	if !started {d.notice = .Not_Started}
}

// Seconds before a proposal expires, as the store decides it: a clock behind
// the creation time does not expire it.
expiry_left :: proc "contextless" (created, now, lifetime: i64) -> i64 {
	if now < created {return lifetime}
	age := u64(now) - u64(created)
	return 0 if age >= u64(lifetime) else lifetime - i64(age)
}
```

### 4.2 `odin/terminalinput/desk.odin` (type checked)

`State` does not change. `sequence_byte` and `refuse` are the existing private procedures.

```odin
// Keys of the topic and Needs You screens, which act. Unlike nav_step, no byte
// of an escape sequence or paste can become a key, however its bytes are split.
// Contract: docs/migration/noko-tui-topics.md
package terminalinput

Desk_Key :: enum u8 {Other, Open, Back, Message, Line, Submit, Cancel, Yes, No, Confirm, Deny}

Desk_State :: struct {
	using keys: State,
	escaped:    bool, // a lone escape acted; the rest of a sequence may follow
}

// Start the message draft. Browse focus only.
desk_edit :: proc(d: ^Desk_State) {
	if d.fault != .None || d.focus != .Browse {return}
	d.focus, d.used, d.notice = .Edit, 0, .None
}

// Drop the draft. With close the focus returns to browse.
desk_clear :: proc(d: ^Desk_State, close: bool) {
	d.used, d.notice = 0, .None
	if close {d.focus = .Browse}
}

// Call on every read and idle poll. Only a paste can time out.
desk_tick :: proc(d: ^Desk_State, now_ms: i64) -> (effect: Effect, key: Desk_Key) {
	if d.fault != .None || d.pasting {return tick(d, now_ms), .Other}
	if d.skip == .None && d.marker_used == 1 && now_ms - d.since_ms >= ESCAPE_MS {
		d.marker_used, d.escaped = 0, true
		return .None, .Back
	}
	if d.scalar_need > 0 && now_ms - d.since_ms >= ESCAPE_MS {
		d.scalar_need = 0
		return refuse(d), .Other
	}
	return .None, .Other
}

desk_step :: proc(d: ^Desk_State, b: u8, now_ms: i64) -> (effect: Effect, key: Desk_Key) {
	if d.fault != .None || d.pasting {return step(d, b, now_ms), .Other}
	if d.escaped {
		d.escaped = false
		if b == '[' || b == 'O' {d.marker_used = 1}
	}
	if d.skip != .None || d.marker_used > 0 {
		// An unfinished sequence waits for its end without a time limit.
		d.since_ms = now_ms
		return sequence_byte(d, b, now_ms), .Other
	}
	if d.scalar_need > 0 {return step(d, b, now_ms), .Other}
	if d.focus == .Edit {
		switch b {
		case '\t': return .None, .Line
		case '\r', '\n': return .None, .Submit
		}
		return step(d, b, now_ms), .Other
	}
	switch b {
	case '/': return .None, .Other
	case '\r', '\n': return .None, .Open
	case 'b': return .None, .Back
	case 'm': return .None, .Message
	case 'c': return .None, .Cancel
	case 'a': return .None, .Yes
	case 'x': return .None, .No
	case 'y': return .None, .Confirm
	case 'n': return .None, .Deny
	}
	return step(d, b, now_ms), .Other
}
```

Why a lone Esc is safe here: it acts after 500 ms, and `escaped` remembers it. If
the rest of a slow sequence follows, its first byte is `[` or `O`, which are not
keys, and the decoder continues the sequence, including the start of a paste.

### 4.3 `odin/tui`

```odin
// desk_child_darwin.odin
Child :: struct {
	pid:  posix.pid_t,
	err:  posix.FD, // read end of its stderr, non-blocking
	live: bool,
	line: [160]u8, // its last complete, non-empty stderr line
	used: int,
	// private: bytes of the line being read
}
// Start this program with args. args[0] is the first word after the program name.
child_start :: proc(args: []string, c: ^Child) -> bool
// Read stderr without waiting and reap. ended is true once.
child_poll :: proc(c: ^Child) -> (ended: bool, code: int)
// Close the pipe and leave the process running.
child_leave :: proc(c: ^Child)

// desk_darwin.odin
Desk_Kind :: enum u8 {Topic, Turn, Approval, Question}
Desk_Screen :: enum u8 {Topics, Topic, Needs_You}

Desk_Row :: struct {
	kind:     Desk_Kind,
	id:       string, // topic:slug, drone ID, proposal ID or run number
	state:    string,
	text:     string,
	stamp:    u64, // see tuicontrol.Subject
	created:  i64, // Approval: Unix seconds
	eligible: bool, // Turn: may be cancelled. Approval, Question: may be decided
	moving:   bool, // its detail may change by itself
}

Desk_Done :: enum u8 {Ok, Gone, Busy, Failed}

Desk_Source :: struct {
	// lifetime: owned by the caller and outlives desk_main.
	user:      rawptr,
	permitted: bool, // launch options were given and are well formed
	// Rows, their strings and note are allocated with a, which is an arena.
	// note is a warning for the second line, or empty.
	list:      proc(user: rawptr, screen: Desk_Screen, topic: string, a: mem.Allocator) -> (rows: []Desk_Row, note: string, ok: bool),
	// The whole text of an opened row. ok is false when it cannot be shown whole.
	detail:    proc(user: rawptr, row: Desk_Row, a: mem.Allocator) -> (text: string, ok: bool),
	// Cancel, Approve and Reject. Called on the main thread.
	act:       proc(user: rawptr, act: tc.Act, id: string) -> Desk_Done,
	// The arguments of the child for Send (id is the topic) and for an answer.
	// ok is false when the question is no longer the one of stamp.
	command:   proc(user: rawptr, act: tc.Act, id: string, stamp: u64, message: string, a: mem.Allocator) -> (args: []string, ok: bool),
	unix_now:  proc() -> i64,
}

// screen is the first one. topic is used by .Topic only. Returns the exit status.
desk_main :: proc(source: Desk_Source, screen: Desk_Screen, topic: string) -> int
```

`run_desk :: proc(h: Host, source: Desk_Source, screen: Desk_Screen, topic: string) -> bool`
is public so that the consumer tests can drive it with a fake `Host`, as `run_runs` is.

### 4.4 `odin/delegate/store/timeline_darwin.odin`

```odin
MESSAGE_START :: 400 // characters of the message in a row

Timeline_Row :: struct {
	using record: Record,
	start:        string, // the first MESSAGE_START characters of the message
}
Topic_Row :: struct {
	topic:        string,
	turns, active: i64,
}

// The newest limit turns of a topic, oldest first. more: there are older ones.
timeline :: proc(s: ^Store, topic: string, limit: int) -> (rows: []Timeline_Row, more: bool, status: Status)
// The message of one drone.
message :: proc(s: ^Store, id: string) -> (text: string, status: Status)
// At most limit topics that have turns, by name.
topics :: proc(s: ^Store, limit: int) -> (rows: []Topic_Row, status: Status)
```

```sql
SELECT <COLUMNS>,substr(text,1,400) FROM drones WHERE topic=?1 ORDER BY id DESC LIMIT ?2
SELECT text FROM drones WHERE id=?
SELECT topic,COUNT(*),SUM(state<=2) FROM drones GROUP BY topic ORDER BY topic LIMIT ?1
```

`timeline` asks for `limit+1`, drops the extra row and reverses. The start is column
20. `2` is `State.Running`; write `#assert(int(delegate.State.Running) == 2)` beside it.
Drone IDs are UUIDv7, so ID order is time order. The comment on `Launch`
("Read only by the process that owns the drone") still holds for `executable` and
`home`; `message` must not return those. No schema change.

### 4.5 `odin/workboard/store/proposal_list_darwin.odin`

```odin
MAX_PROPOSAL_LIST :: 256
MAX_PREVIEW_BYTES :: 64 * 1024

Proposal_Row :: struct {
	id, drone_id, origin: string,
	preview:              string, // empty when it is not whole
	whole:                bool,
	created_at:           i64,
}

// Pending proposals that have not expired at now_sec, oldest first, with a. A
// missing store is an empty list. hidden counts rows that cannot be decided or
// shown. more: there are over MAX_PROPOSAL_LIST. Creates and changes nothing.
proposal_list_store :: proc(root: string, now_sec: i64, a: mem.Allocator) -> (rows: []Proposal_Row, hidden: int, more: bool, why: wb.Proposal_Error)
```

It calls the private `proposal_open_files(root, false)`, opens the same path with
`PROPOSAL_OPEN_FLAGS` (a hot journal may have to be rolled back), repeats the inode
and device check of `proposal_open`, sets a busy time of 250 ms and
`PRAGMA trusted_schema = OFF`, and runs one statement. No `BEGIN IMMEDIATE`, no
`CREATE TABLE`.

```sql
SELECT proposal_id,drone_id,origin,created_at,length(CAST(preview_json AS BLOB)),
       CASE WHEN length(CAST(preview_json AS BLOB))<=65536 THEN preview_json ELSE '' END
FROM proposals WHERE status='Pending' AND created_at>?1
ORDER BY created_at,proposal_id LIMIT 257
```

`?1` is `now_sec - wb.PROPOSAL_EXPIRY_SECONDS`. `proposal_decide` calls a proposal
expired from an age of exactly 86400 s, so `created_at > now - 86400` is the same
boundary. A row with a wrong column type or an ID that `wb.proposal_id_valid`
refuses is counted in `hidden`. `.Not_Found` from opening means an empty list. A
database without the table gives `.Corrupt`.

### 4.6 `odin/cmd/noko`

At the end of `delegate_darwin.odin`. They reuse `open_read`, `observe` and `look`,
which stay file private. Each call opens and closes the store. Results are temporary memory.

```odin
// For tui_desk_darwin.odin. A missing store gives .Absent.
delegate_timeline :: proc(topic: string, limit: int) -> (rows: []dstore.Timeline_Row, more: bool, status: dstore.Status)
delegate_topics :: proc(limit: int) -> (rows: []dstore.Topic_Row, status: dstore.Status)
delegate_turn :: proc(id: string) -> (r: dstore.Record, message, answer: string, status: dstore.Status)
delegate_request_cancel :: proc(id: string) -> (state: delegate.State, status: dstore.Status)
```

`delegate_timeline` first calls `observe` for every ID of `dstore.active`, as
`drone_list` does. `delegate_request_cancel` is `look`, then `request_cancel` if the
state is not terminal, without the 15 s wait of `drone_cancel`.

`tui_desk_darwin.odin` has two public procedures:

```odin
tui_desk_claims :: proc(word: string) -> bool // --topics, --topic, --needs-you
tui_desk_main :: proc(args: []string) -> int // args after `tui`
```

`main.odin`, inside the existing `tui` branch, after its `len(args) == 2` line:

```odin
		if tui_desk_claims(args[2]) { os.exit(tui_desk_main(args[2:])) }
```

## 5. Behaviour

### 5.1 Entry, in order

1. First word: `--topics`, `--topic SLUG` or `--needs-you`. `delegate.topic_of`
   checks the slug. A wrong one is usage.
2. The rest, if any, is checked before the terminal or a store is touched:
   - Topics: `delegate.parse_send({"x", rest...})` must give a `Launch_Request`.
     `--topic`, `--detach`, `--output`, `--node`, `--workflow` and `--after`
     anywhere in the rest as an option are usage. A failure prints
     `noko: tui: ` plus the text of `usage_message`, which becomes package visible.
   - Needs You: `runhost.parse_request("continue", tail)` must be `.Ok` with
     `has_grant || profile_mode`, where `tail` is `--store /x --run-id 1
     --question-id <224 zeros> --if-revision 1 --answer true` plus the rest.
     `--question-id`, `--if-revision` and `--answer` in the rest are then refused as repeated.
   - Usage prints `tui.HELP` on stderr, exit 2.
3. No HOME: `default_no_home_say("noko: tui: ")`, exit 2.
4. `flowrun.native_ignore_sigpipe()`. Children inherit it, so a child whose reader
   has gone finishes its work.
5. Without a terminal on both ends: `noko: tui: this screen needs a terminal`, exit 1.
6. `tui.desk_main`.

### 5.2 Loop

One thread. Each pass, in this order:

1. Size. Paint if something changed or the size changed. After painting call
   `tc.desk_drawn(&core, prompt_whole && !h.waiting(h.user))`. If a prompt is still
   `Armed`, paint again on the next pass.
2. `h.read`. It returns after its short terminal timeout when nothing is typed.
   `alone := n == 1 && !h.waiting(h.user)`.
3. `desk_tick` once, then `desk_step` for each byte. `.Fail` ends the session with
   exit 1, `.Quit` with 0.
4. `child_poll` for every live child. When one ends: `tc.desk_ended(&core, i, true)`
   and refresh now. A send that did not exit 0 and left a line shows `send: <line>`.
   An answer that exited 0 shows `answer sent; the run goes on`. One that exited with
   another status shows `answer: <line>`, or `answer: failed with status N; see the
   list` without a line. After a signal or a failed wait it shows `answer: the result
   is unknown; see the list`. Nothing is tried again.
   A failure or an unknown result stays until the operator acts; a later success
   does not replace it. A further failure adds `[another failed]` and an answer that
   still runs adds `[answer pending]` in front of the line.
5. Refresh if 2000 ms have passed, on `r`, after an act and after a screen change.
6. `free_all(context.temp_allocator)`.

A refresh lists into a new `virtual.Arena`. On success the old arena is destroyed
and the selection stays on the same `id`, else on the nearest index. On failure the
old rows stay and line 2 says `cannot be read; showing the last list`. Then
`tc.desk_refreshed(&core, offered)`, where `offered` means a row with the same id
and stamp is present and `eligible`. If the list failed, `offered` is false.

An opened row keeps its own arena with a copy of the row and the detail text. The
detail is read again after a refresh when the row was or is `moving`, or its state
changed. The scroll place is kept and clamped.

### 5.3 Keys

| Key | List | Opened row | Message | Prompt |
| --- | --- | --- | --- | --- |
| `j` `k` arrows | move | scroll | text | back |
| Enter | open | | send | back |
| `b`, lone Esc | up one screen; nothing on the first | back to the list | Esc drops the message | back |
| `m` | Topic: write | Turn: write | text | back |
| `c` | Turn: ask to cancel | same | text | back |
| `a` `x` | `open it first` | ask yes / no | text | back |
| `y` | | | text | do it |
| `n` | | | text | back |
| `r` | refresh | refresh | text | back |
| `q`, Ctrl-C | quit | quit | Ctrl-C quits | quit |

An arrow is `Effect.Up` or `Effect.Down`. In the Prompt column "back" is `tc.desk_back`.
A key that arrives while the prompt is `Armed` and is `y` does nothing.

### 5.4 Sending

- The message is a host buffer `[4096]u8` of finished lines plus the draft of up to
  256 bytes. Tab appends the draft and `\n` and calls `desk_clear(keys, false)`. If
  it does not fit, `the message is full` and nothing is lost.
- Submit calls `tc.desk_send(&core, topic, bytes, source.permitted, alone)`, where
  `bytes` is the size after trimming white space.
- A message that begins with `-` is refused with `a message cannot start with -`
  before `desk_send`, because `noko send` reads that as an option.
- With a place: `command` gives `send TEXT --topic TOPIC <the given SEND options>`,
  then `child_start`. If that fails, `tc.desk_ended(&core, place, false)` and the
  draft stays. If it works, the message and the draft are cleared and the topic is refreshed.
- The child is the one owner of the turn: it records first, launches once and
  settles, or hands the turn to a running `noko send --serve`.
- The text is in the argument list of the child, as with `noko send` typed by hand.

### 5.5 Deciding

`tc.desk_arm(&core, act, subject, row.eligible, act_is_answer ? source.permitted : true)`.
On `Confirm`, `tc.desk_confirm(&core, alone)` returns the act:

- Cancel, Approve, Reject: `source.act(user, act, id)`, with the ID from the returned
  subject and never from the selection. Approve and Reject call
  `proposal_decide_store(<HOME>/.noko/nokoapp, id, decision, now)`, the root of
  `approot.locate(home, .App, buf)`.
- Answers: `source.command`, then `child_start`. `command` reads the run again with
  `session_row`, requires `has_pending && pending_revision == stamp`, and builds
  `workflow continue --store <runhome.root> --run-id N --question-id Q --if-revision STAMP
  --answer true|false <GRANT>`. `Q` is the lowercase hex of
  `runstore.key_bytes(view.pending_key)` followed by the revision as eight little-endian
  bytes: 224 digits, as `question_token` in `odin/runhost/wait_host.odin` builds it.

| Result | Footer |
| --- | --- |
| Cancel Ok | `cancellation requested` |
| Approve Ok | `approved` |
| Reject Ok | `rejected` |
| Gone (`Not_Found`, `Already_Decided`, `Expired`, or the turn had ended) | `no longer open; nothing changed` |
| Busy | `the store is busy; nothing changed` |
| Failed | `the result is unknown; see the list` |
| Answer running | `answer pending` |
| Answer ended with status 0 | `answer sent; the run goes on` |

`Failed` covers an I/O error, where a commit may have happened. The refresh that
follows shows the truth, and trying again is safe because the store decides once.

### 5.6 Lists

- Topics: the topic store of `HOME/.noko/nokoapp/topics`, bot 1, in its order with
  its title and lifecycle, then topics that only have turns, by name. `topic:general`
  is always there. The folder is opened with `approot.open(home, .App, false)` and
  `openat`; `topic_open_default` is not used because it creates folders. A missing
  folder is no topic. `topics/store.list` writes nothing.
  Row: `<slug>  <lifecycle>  <n> active  <title>`.
- A topic: the newest 256 turns. Row: `<state>  <agent>  <start of the message on one
  line>`. If there are older ones, line 2 says `older turns: noko drone list --topic SLUG`.
- Approvals: `text` is `drone <drone_id>  <preview on one line>`. The remaining time
  is painted from `tc.expiry_left(created, unix_now(), 86400)` on every paint. At 0 a
  row is not eligible. A preview that is not whole makes the row not eligible, and
  its detail says `too large to show; decide with: noko drone approve ID`.
- Questions: the newest 256 numbers of `runhome.numbers`, read by `session_row`. A
  number whose state was Completed, Cancelled or Failed is remembered in the source
  and not read again. Only `.Waiting` with `has_pending` is listed. If there are
  more runs, the note is `only the newest 256 runs are searched`.

Line 1 is the title: `Noko   Topics   N`, `Noko   <topic>   N`, `Noko   Needs You   N`.
Line 2 is the warning, else `newest last`, `oldest approval first` or empty. Empty
lists say `No turns yet. Press m to write.` (without launch options:
`No turns yet. Start with --authorize-launch to write.`) and `Nothing needs you.`

Text from a store reaches the screen only through `ui.line`, which replaces control
characters. Newlines split lines, a tab becomes one space, and lines wrap at whole
grapheme clusters. The wrap table is built once per detail and width.

### 5.7 Footer texts of `Desk_Notice`

| Notice | Text |
| --- | --- |
| `Not_Done` | `nothing was done` |
| `Changed` | `it changed; nothing was done` |
| `Not_Eligible` | `not possible now` |
| `In_Progress` | `this answer is already running` |
| `Full` | `four are running; wait for one to end` |
| `Repeat_Key` | `press the key again` |
| `No_Launch` | `start with --authorize-launch to do this` |
| `Empty` | `the message is empty` |
| `Not_Started` | `could not start; nothing was sent` |

Prompts, all with ` y yes / n no` at the end: `Cancel turn ID13?`,
`Approve ID?`, `Reject ID?`, `Answer yes to run N?`, `Answer no to run N?`. If a
prompt does not fit the width, it is never `Ready`. While a prompt is open it fills
the footer, and a notice is shown on line 2 instead.

## 6. Ownership and failure

| Resource | Owner | Released |
| --- | --- | --- |
| Terminal, paste mode | `run_desk` | both restored on every path after `open` |
| List arena, detail arena | `Desk_View` in `run_desk` | replaced on refresh, destroyed at the end |
| `[4]Child` | `Desk_View`, same index as `core.children` | `child_poll` reaps; `child_leave` at the end |
| Store handles | the procedure that opens them | before it returns, never kept between keys |
| Launch options | process arguments | live as long as the process |

There is no thread. `child_start` copies every argument to C strings, checks each
allocation and frees them after the spawn. It uses `executable_path`, the existing
spawn declarations of `control_darwin.odin` plus `posix_spawnattr_setpgroup`, the
flags `SPAWN_CLOEXEC_DEFAULT | 0x0002` (own process group, so closing the terminal
does not signal it), `/dev/null` for 0 and 1, the pipe for 2, and the environment
from `_NSGetEnviron`. It does not change the working directory.

| Failure | Result |
| --- | --- |
| No memory for a refresh | old rows stay, warning |
| Store busy, unsafe or corrupt | the same; the other half of Needs You is still shown, with a note |
| Child refused (model, grant, path) | its last stderr line in the footer, nothing recorded or answered |
| Wrong grant for this run | `noko: workflow continue: denied`; the question stays open |
| Terminal closed | the loop ends; children go on |
| TUI killed | the same; no act is half done, because each act is one store call or one child |

At the end, if children are live, stdout gets `N still running: noko drone list` for
sends and `N still running: noko session list` for answers.

## 7. Model

`odin/tuicontrol/desk.qnt`. The state machine has a race between painting, input and
refresh, so it gets a model. No Lean: `expiry_left` is the only arithmetic, and its
boundaries are covered by a test.

State: `phase`, `act`, `subject` (`{id: int, stamp: int}`, id 0 is none), `notice`,
`children: List[{act, subject}]` of length 4, `fired` (what the last step returned:
act, subject, place) and `answers` (the set of live answer subjects, a history value).
Subjects are ids 1..2 with stamps 1..2.

Actions, one for each public procedure: `arm(act, subject, eligible, permitted)`,
`drawn(shown)`, `back`, `refreshed(offered)`, `confirm(alone)`,
`send(topic, bytes in 0..1, permitted, alone)`, `ended(place in -1..4, started)`.
Input is recorded in `inp`, the previous state in `was`.

`safe` is the conjunction of:

- `fired.act` in Cancel, Approve, Reject, Answer_Yes, Answer_No implies
  `was.phase == Ready`, `was.act == fired.act`, `was.subject == fired.subject`, `inp.alone`;
- after a fired act or a send, `phase == Idle`;
- `phase == Idle` exactly when `act == None` and `subject.id == 0`;
- no two live answers have the same subject, and `answers` equals the live ones;
- a fired answer has a place that was free before;
- `phase == Ready` implies the last step was `drawn(true)`, or was an action that changed nothing in `phase`.

Witnesses (`_run`): `confirmBeforeDrawn_run`, `drawnThenConfirm_run`,
`repeatedConfirm_run`, `changedSubject_run`, `sameAnswerTwice_run`,
`fifthChild_run`, `notAlone_run`. Eight seeded traces of 20 steps. The replay
(`tests/tui_topics/replay/main.odin`) drives only the public procedures and compares
every state field and the returned values.

## 8. Tests

`tests/tui_topics/`: `check.py`, `consumer/consumer_test.odin`, `replay/main.odin`,
`pty_check.py`, `seed/main.odin` (a proposal with a given preview, through
`proposal_seed_store`). Copy the structure of `tests/tui_list`.

### 8.1 Consumer tests (12)

| Test | Expectation, and where it comes from |
| --- | --- |
| `late_escape_tail_is_no_key` | ESC, 600 ms, `[B` gives Back once and no other key. The same with `[1;2c`, whose last byte is the cancel key |
| `late_paste_stays_a_paste` | ESC, 600 ms, `[200~yca`, `ESC[201~` in browse focus gives only `Paste_Ignored` |
| `every_split_is_equal` | `ESC[1;2c`, `ESC Oa`, `ESC[200~y ESC[201~` cut at every place, with 0 and 600 ms between, never give Cancel, Confirm, Yes or No |
| `draft_keys` | `a`, `y`, `c`, `/` are text in a draft; Tab is Line; Enter is Submit; a two-line paste is rejected whole |
| `expiry_boundaries` | created 1000: now 999 gives 86400, 1000 gives 86400, 87399 gives 1, 87400 gives 0; created `min(i64)`, now `max(i64)` gives 0. From the rule in `wb.proposal_decide` |
| `subject_limits` | IDs of 0 and 129 bytes are refused, 128 is accepted |
| `desk_confirms_only_the_shown_subject` | Fake `Host` and source: the row changes its stamp between prompt and `y`; `act` is never called |
| `desk_sends_once` | Fake source whose `command` counts: Enter with other bytes in one read calls it 0 times, a lone Enter once |
| `desk_restores_the_terminal` | Failing `read`, `draw`, `size` and `list`: paste off and close happen once each |
| `timeline_reads` | Three drones inserted through the public store, one in another topic: limit 1 gives the newest and `more`; the message is byte equal; a 401 character message starts with its first 400 |
| `proposals_listed` | Ages 0, 86399 and 86400 s, one rejected: two rows, oldest first. The database bytes are equal before and after |
| `proposals_absent_and_unsafe` | A missing root is empty and nothing is created; a `bot` folder with mode 0755 gives `Unsafe_Store`; a 65537 byte preview is not whole |

The `desk_*` tests use a source that returns `command` with `ok = false` after
counting, so no process is started. Run with one thread.

### 8.2 PTY cases on the real CLI (11)

Private HOME, fixture agents from `tests/delegate_agents/fake.py` and
`odin/flowrun/tests/claude_fixture.py`, no network. The expected records are read
with Python's `sqlite3` in read-only mode, not with Noko.

| Case | Checks |
| --- | --- |
| a | Empty HOME: `--topics` shows `topic:general`, `--needs-you` shows `Nothing needs you.`; the HOME tree stays empty |
| b | `m`, `say it`, Enter: exactly one row with that text and topic, one launch in the fixture log, the state becomes Completed, and the opened turn shows `you: say it` and the fixture's answer |
| c | A two-line message with Tab: the stored text is `one\ntwo` |
| d | A gated turn: `c`, prompt, `y`: `cancel_requested` is 1, the state becomes Cancelled, the fixture's process group is gone |
| e | A gated turn: `c` then `n`, and `c` with `y` in the same write: `cancel_requested` stays 0 |
| f | Quit while a gated turn runs: exit 0, then release: the row becomes Completed |
| g | Without SEND: `m`, text, Enter gives the `--authorize-launch` notice, no database is created |
| h | Two proposals: open, `a`, `y`: `Approved`, one token, one `ContinueApproved`; open the other, `x`, `y`: `Rejected`, still one token |
| i | The proposal is decided with `noko drone approve` while the prompt is open: `it changed`, and the row in the database is the other decision |
| j | A run made by `noko workflow run --store HOME/.noko/nokoapp/runs/1 --run-id 1 GRANT wf.json` with `waiting_workflow()`: `a`, `y` completes it; the pass step output contains the answer `true`; the ID built by the TUI is accepted. A second waiting run with another `--workdir` in the grant shows `denied` and its journal is unchanged |
| k | Usage: `--topics --detach`, `--topic Bad!`, `--needs-you --authorize-launch` alone, `--topic` alone: exit 2, no terminal bytes, no files. Piped output: exit 1 |

Every case ends with the terminal attributes restored (`Terminal.finish`). In case
j, create `runs` and `runs/1` with mode 0700 first. Case f adds one line to stdout.

### 8.3 Mutation controls (5)

| Name | File | Text, replacement | Rejected by |
| --- | --- | --- | --- |
| `confirm-unseen` | `tuicontrol/desk.odin` | `if d.phase != .Ready {return}` to `if d.phase == .Idle {return}` | replay of `confirmBeforeDrawn_run`, field `fired` |
| `answer-twice` | `tuicontrol/desk.odin` | `child.subject == subject {d.notice = .In_Progress}` to `child.subject == subject {}` | replay of `sameAnswerTwice_run`, field `phase` |
| `not-alone` | `tuicontrol/desk.odin` | `case !alone: d.notice = .Repeat_Key` to `case false: d.notice = .Repeat_Key` | `desk_sends_once` |
| `escape-tail` | `terminalinput/desk.odin` | `if b == '[' \|\| b == 'O' {d.marker_used = 1}` to `if b == 'O' {d.marker_used = 1}` | `late_escape_tail_is_no_key` |
| `expired-listed` | `workboard/store/proposal_list_darwin.odin` | `created_at>?1` to `created_at>=?1` | `proposals_listed` |

`check.py` requires each text to occur exactly once, a clean build of the mutant and
a failure in the named test or field.

## 9. Task

In `mise.toml`, directly after `[tasks."verify:tui-list"]`. In `[tasks.test] depends`
add `"verify:tui-topics"` once, directly after `"verify:tui-list"`.

```toml
[tasks."verify:tui-topics"]
description = "Verify the topic and Needs You screens of noko tui: boundaries, public consumer tests, Quint witnesses and seeded traces with production replay, mutation controls and the real CLI on headless PTYs with fixture agents"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
python -B tests/tui_topics/check.py
'''
```

`check.py` constants: `CONSUMER_TESTS = 12`, `WITNESSES = 7`, `SEEDS = range(1, 9)`,
`PTY_CASES = 11`. Package checks with `deps.py`:

- `odin/tuicontrol`: forbid `odin/tui`, `odin/runhome`, `odin/runhost`, `odin/delegate`, `odin/workboard`, `odin/cmd`, `vendor`.
- `odin/tui`: require `odin/tuicontrol`, `odin/terminalinput`; forbid `odin/cmd`, `odin/delegate`, `odin/workboard/store`, `odin/topics`, `tests`.
- `odin/cmd/noko`: require `odin/tui`, `odin/delegate/store`, `odin/workboard/store`.

The `odin/tui` and `odin/cmd/noko` rules already hold on the base commit (`deps.py` was run on both).

## 10. Files

| File | Change |
| --- | --- |
| `odin/tuicontrol/desk.odin`, `desk.qnt` | add |
| `odin/terminalinput/desk.odin` | add |
| `odin/tui/desk_darwin.odin`, `desk_paint_darwin.odin`, `desk_child_darwin.odin` | add |
| `odin/tui/status_darwin.odin` | `HELP` gets three forms |
| `odin/delegate/store/timeline_darwin.odin` | add |
| `odin/workboard/store/proposal_list_darwin.odin` | add |
| `odin/cmd/noko/tui_desk_darwin.odin` | add |
| `odin/cmd/noko/delegate_darwin.odin` | four procedures at the end; `usage_message` loses `private="file"` |
| `odin/cmd/noko/main.odin` | one line |
| `odin/operator/tests/check.py`, `tests/tui_list/pty_check.py` | the pinned help text |
| `tests/tui_topics/*` | add |
| `mise.toml` | the task and one dependency |
| `docs/migration/noko-tui-topics.md` | the status line at the end of the work |

Do not put tests into `odin/tui`, `odin/delegate/store` or `odin/workboard/store`:
other gates count the tests of those packages.

## 11. Implementation instructions

1. Read the odin-coding skill and its safety guide, this document,
   `odin/tui/runs_darwin.odin`, `odin/tui/control_darwin.odin` and
   `tests/tui_list/check.py`.
2. Add 4.1 and 4.2 as they are. Run `odin check` with `-vet -no-entry-point` on both packages.
3. Write `desk.qnt` after `runs.qnt` (section 7), then the replay after
   `tests/tui_list/replay/main.odin`.
4. Add 4.4. Return only temporary memory, finalize every statement with `defer`, and
   check the result of `make` and `append`.
5. Add 4.5. Copy strings with `a` and check each error. On any failure return no
   rows; the arena of the caller owns what was allocated. Close the connection with
   the existing `proposal_close`, which accepts a connection without a transaction.
6. Add `desk_child_darwin.odin`. Follow `launch_worker`: close-on-exec pipe, a copy of
   the write end above 2, publish `Child` only after the spawn. Set the read end to
   non-blocking. In `child_poll`, use `waitpid` with `NOHANG`, retry `EINTR`, read the
   pipe until `EAGAIN` or end, and read once more after the child was reaped. Never
   call `waitpid` with a pid of zero or less.
7. Add `desk_darwin.odin` (section 5.2 to 5.5) and `desk_paint_darwin.odin` (5.6, 5.7).
   Put every decision to act through `tuicontrol`. `paint` returns whether the prompt
   is whole, as `paint_control` does. Use `live_*` and `live_waiting` for the real `Host`.
8. Extend `HELP`. After the first two lines (`noko tui` and its key line) insert:

   ```text
   noko tui --topics [SEND]   noko tui --topic SLUG [SEND]
     Enter open   m write   Tab next line   c cancel a turn   b back   SEND: options of noko send
   noko tui --needs-you [GRANT]
     Enter open   a yes   x no   b back   GRANT: grant of noko workflow continue
   ```

   Make the same change in the two pinned texts.
9. Add the four procedures to `delegate_darwin.odin`.
10. Add `tui_desk_darwin.odin`: entry (5.1), the source procedures (5.5, 5.6) and the
    `Seen` table of ended runs. Declare `// lifetime:` for the source and the options.
    Copy everything that must outlive the call from temporary memory into `a`.
11. Add the line in `main.odin`, the task and the dependency.
12. Write the consumer tests, the seed program, the PTY cases and `check.py`.
13. Run the safety check with `--base 0b14e4cd4967626c16467aefd1e09ad56c171142` and the
    type check of this phase. Repair every finding on a changed line, or explain it
    with a `// safety:` comment.
14. In the build-free phase write `notes/implementation.md`: every test, the model, the
    mutants and the PTY cases as NOT RUN, and the points of section 12 marked "watch".
    Change the status line of this document to "implemented, not verified".

## 12. Open

- A message line holds 256 bytes, the limit of the shared decoder, which is about 85
  Japanese characters. Tab adds lines up to 4096 bytes. Longer text: `noko send`.
- Nothing in Odin creates proposals yet, and nothing consumes `ContinueApproved`. An
  approval is recorded and has no further effect. Both belong to the producer.
- Permission, discovery, blocked and stalled cards have no Odin source.
- A turn is one agent call. It does not remember earlier turns of the topic, as with `noko send`.
- Finding text, switching between runs, topics and Needs You with a key, and a plain
  output for pipes are not included. `noko drone list` covers pipes for turns.
- Creating, pausing and archiving topics stays in `noko topic`.
- Watch: a run started by `noko run NAME` (catalog) uses the same `continue` route by
  reading `execute_reopen`, but no existing test answers such a run. Case j covers a file run only.
- Watch: deciding a proposal can block the screen for up to 5 s, the busy time of
  `proposal_open`. Keys typed meanwhile are read afterwards and are not `alone`.

## 13. Gekko gaps

None. This slice uses no Metal and no framework binding.
