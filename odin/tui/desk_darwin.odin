#+build darwin
package tui

// The topic and Needs You screens of `noko tui`. There is one thread: rows are
// read between keys and a turn or an answer runs in a child process. What may
// be asked and when a confirmation counts is odin/tuicontrol's, what a byte
// means is odin/terminalinput's. Contract: docs/migration/noko-tui-topics.md

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import ui "../../vendor/neko"
import tty "../../vendor/neko/tty"
import input "../terminalinput"
import tc "../tuicontrol"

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
	hold_detail: bool, // a review must be reopened if its detail changes
}

Desk_Done :: enum u8 {Ok, Gone, Busy, Failed}

Desk_Answers :: [tc.DESK_CHILDREN]tc.Subject

// The store owner covers every revision of a run.
desk_answer_pending :: proc(answers: Desk_Answers, id: string) -> bool {
	for entry in answers {
		answer := entry
		if answer.used > 0 && string(answer.id[:answer.used]) == id {return true}
	}
	return false
}

Desk_Source :: struct {
	// lifetime: owned by the caller and outlives desk_main.
	user:      rawptr,
	permitted: bool, // launch options were given and are well formed
	// Rows, their strings and note are allocated with a, which is an arena.
	// note is a warning for the second line, or empty.
	list:      proc(user: rawptr, screen: Desk_Screen, topic: string, answers: Desk_Answers, a: mem.Allocator) -> (rows: []Desk_Row, note: string, ok: bool),
	// The whole text of an opened row. ok is false when it cannot be shown whole.
	detail:    proc(user: rawptr, row: Desk_Row, a: mem.Allocator) -> (text: string, ok: bool),
	// Release any value copied by detail when the displayed selection is lost.
	clear_detail: proc(user: rawptr),
	// Cancel, Approve and Reject. Called on the main thread.
	act:       proc(user: rawptr, act: tc.Act, id: string) -> Desk_Done,
	// The arguments of the child for Send (id is the topic) and for an answer.
	// ok is false when the question is no longer the one of stamp.
	command:   proc(user: rawptr, act: tc.Act, id: string, stamp: u64, message: string, a: mem.Allocator) -> (args: []string, ok: bool),
	unix_now:  proc() -> i64,
}

// The lines of a message that Tab finished.
@(private)
MESSAGE_BYTES :: 4096
// An approval older than this cannot be decided (odin/workboard).
@(private)
APPROVAL_SECONDS :: i64(24 * 60 * 60)
@(private)
DESK_POLL_MS :: i64(2000)
@(private)
DESK_NOTE_BYTES :: 256
// The footer while an answer's child runs, and after it ended well.
@(private)
ANSWER_PENDING :: "answer pending"
@(private)
ANSWER_SENT :: "answer sent; the run goes on"
// Put before a child's outcome, where a long line cannot cut them off.
@(private)
MORE_FAILED :: "[another failed] "
@(private)
PEER_PENDING :: "[answer pending] "

// What the footer note reports about a child of this session, if anything.
@(private)
Desk_Outcome :: enum u8 {None, Good, Failed}

@(private)
Desk_View :: struct {
	// lifetime: source.user is the caller's and outlives the session.
	source:        Desk_Source,
	core:          tc.Desk,
	keys:          input.Desk_State,
	first:         Desk_Screen, // back does nothing here
	screen:        Desk_Screen,
	topic:         [tc.SUBJECT_BYTES]u8, // the topic of the Topic screen
	topic_n:       int,
	// The list. rows and note borrow arenas[current].
	arenas:        [2]virtual.Arena,
	current:       int,
	rows:          []Desk_Row,
	warning:       string,
	list:          ui.List,
	unread:        bool, // the last list failed
	// The opened row. row and detail borrow held[holding].
	held:          [2]virtual.Arena,
	holding:       int,
	open:          bool,
	row:           Desk_Row,
	detail:        string,
	whole:         bool,
	// The detail cut into lines of wrapped_width columns, owned by wrap_arena.
	// A width of zero means they are to be made again.
	wrap_arena:    virtual.Arena,
	lines:         []string,
	wrapped_width: int,
	scroll:        int,
	page:          int, // lines of the detail on the screen at the last paint
	// Same index as core.children.
	children:      [tc.DESK_CHILDREN]Child,
	// What a child runs. nil is this program; a test sets a synthetic one.
	// lifetime: the setter's, and outlives the view.
	program:       cstring,
	message:       [MESSAGE_BYTES]u8,
	message_n:     int,
	note:          [DESK_NOTE_BYTES]u8, // what the last act said
	note_n:        int,
	outcome:       Desk_Outcome,
	failed_more:   bool, // a second failure behind the one in note
	status_line:   [len(MORE_FAILED) + len(PEER_PENDING) + DESK_NOTE_BYTES]u8,
	stale:         bool, // list again now
	listed_at:     i64,
	painted_at:    i64, // Unix second of the last countdown
}

@(private)
desk_topic :: proc(v: ^Desk_View) -> string {
	return string(v.topic[:v.topic_n])
}

@(private)
desk_note :: proc(v: ^Desk_View) -> string {
	return string(v.note[:v.note_n])
}

// A new footer message replaces the one of the pure core.
@(private)
desk_say :: proc(v: ^Desk_View, parts: ..string) {
	v.note_n = 0
	v.outcome, v.failed_more = .None, false
	for part in parts {v.note_n += copy(v.note[v.note_n:], part)}
	// A cut may end inside a character, and a row must be valid text.
	for v.note_n > 0 && !utf8.valid_string(string(v.note[:v.note_n])) {v.note_n -= 1}
	v.core.notice = .None
}

@(private)
desk_quiet :: proc(v: ^Desk_View) {
	v.note_n = 0
	v.core.notice = .None
}

@(private)
desk_answers :: proc(v: ^Desk_View) -> (answers: Desk_Answers) {
	for child, i in v.children {
		place := v.core.children[i]
		if child.live && (place.act == .Answer_Yes || place.act == .Answer_No) {
			answers[i] = place.subject
		}
	}
	return
}

// An approval also ends by the clock, between two reads of the store.
@(private)
desk_eligible :: proc(v: ^Desk_View, row: Desk_Row) -> bool {
	if !row.eligible {return false}
	if row.kind == .Question && desk_answer_pending(desk_answers(v), row.id) {return false}
	return row.kind != .Approval || tc.expiry_left(row.created, v.source.unix_now(), APPROVAL_SECONDS) > 0
}

@(private)
desk_find :: proc(rows: []Desk_Row, id: string) -> int {
	for row, i in rows {
		if row.id == id {return i}
	}
	return -1
}

// Whether the open prompt's subject can still be acted on.
@(private)
desk_offered :: proc(v: ^Desk_View) -> bool {
	for row in v.rows {
		subject, ok := tc.subject_make(row.id, row.stamp)
		if !ok || subject != v.core.subject || !desk_eligible(v, row) {continue}
		if v.core.act == .Cancel {return true}
		// A decision needs the opened screen to still show it whole.
		return v.open && v.whole && v.row.id == row.id
	}
	return false
}

// A copy of row whose strings belong to a.
@(private)
desk_row_clone :: proc(row: Desk_Row, a: mem.Allocator) -> (out: Desk_Row, ok: bool) {
	copied := row
	e1, e2, e3: mem.Allocator_Error
	copied.id, e1 = strings.clone(row.id, a)
	copied.state, e2 = strings.clone(row.state, a)
	copied.text, e3 = strings.clone(row.text, a)
	if e1 != nil || e2 != nil || e3 != nil {return {}, false}
	return copied, true
}

@(private)
desk_clear_detail :: proc(v: ^Desk_View) {
	if v.source.clear_detail != nil {v.source.clear_detail(v.source.user)}
}

// Read the detail of row into the spare arena and show it. row may borrow the
// list or the shown detail. On failure what is shown stays, not to be decided.
@(private)
desk_load :: proc(v: ^Desk_View, row: Desk_Row) -> bool {
	desk_clear_detail(v)
	if row.kind == .Question && desk_answer_pending(desk_answers(v), row.id) {
		v.whole = false
		return false
	}
	spare := 1 - v.holding
	virtual.arena_destroy(&v.held[spare])
	if virtual.arena_init_growing(&v.held[spare]) != nil {
		v.whole = false
		return false
	}
	a := virtual.arena_allocator(&v.held[spare])
	copied, ok := desk_row_clone(row, a)
	if !ok {
		v.whole = false
		return false
	}
	text, whole := v.source.detail(v.source.user, copied, a)
	if text == "" && !whole {
		v.whole = false
		return false
	}
	v.row, v.detail, v.whole, v.holding = copied, text, whole, spare
	v.wrapped_width = 0
	return true
}

// Follow the opened row in a new list.
@(private)
desk_follow :: proc(v: ^Desk_View) {
	if !v.open {return}
	index := desk_find(v.rows, v.row.id)
	if index < 0 {
		// A turn may only have left the newest ones; a card is gone.
		if v.row.kind != .Turn {v.row.eligible = false}
		if v.row.hold_detail {desk_clear_detail(v)}
		return
	}
	found := v.rows[index]
	// A new stamp is a new question: what is shown must be what is answered.
	if v.row.moving || found.moving || found.state != v.row.state || found.stamp != v.row.stamp || !v.whole {
		if v.row.hold_detail {
			v.whole, v.row.eligible = false, false
			desk_clear_detail(v)
			return
		}
		if !desk_load(v, found) {
			// The shown text stays, and the row keeps the stamp that it shows.
			v.row.eligible = false
		}
		return
	}
	v.row.eligible, v.row.created, v.row.moving = found.eligible, found.created, found.moving
}

@(private)
desk_refresh :: proc(v: ^Desk_View) {
	spare := 1 - v.current
	virtual.arena_destroy(&v.arenas[spare])
	rows: []Desk_Row
	warning: string
	ok := virtual.arena_init_growing(&v.arenas[spare]) == nil
	if ok {
		a := virtual.arena_allocator(&v.arenas[spare])
		rows, warning, ok = v.source.list(v.source.user, v.screen, desk_topic(v), desk_answers(v), a)
	}
	v.unread = !ok
	if !ok && v.open && v.row.hold_detail {
		v.whole, v.row.eligible = false, false
		desk_clear_detail(v)
	}
	if ok {
		// The same row, else the nearest place. A topic whose newest turn is
		// selected, or that was empty, goes on with the newest.
		old := v.list.selected
		selected := 0
		if v.screen == .Topic && old >= len(v.rows) - 1 {
			selected = max(0, len(rows) - 1)
		} else if old >= 0 && old < len(v.rows) {
			found := desk_find(rows, v.rows[old].id)
			selected = found if found >= 0 else clamp(old, 0, max(0, len(rows) - 1))
		}
		v.rows, v.warning, v.current = rows, warning, spare
		v.list.selected = selected
		desk_follow(v)
	}
	tc.desk_refreshed(&v.core, ok && desk_offered(v))
}

// Show another list. The old rows are not those of the new screen.
@(private)
desk_enter :: proc(v: ^Desk_View, screen: Desk_Screen) {
	desk_clear_detail(v)
	v.screen = screen
	v.rows, v.warning, v.unread = nil, "", false
	v.list = {}
	v.open = false
	v.stale = true
}

@(private)
desk_selected :: proc(v: ^Desk_View) -> (row: Desk_Row, found: bool) {
	if v.list.selected < 0 || v.list.selected >= len(v.rows) {return}
	return v.rows[v.list.selected], true
}

@(private)
desk_open :: proc(v: ^Desk_View) {
	row, found := desk_selected(v)
	if v.open || !found {return}
	desk_quiet(v)
	if row.kind == .Topic {
		if len(row.id) > len(v.topic) {return}
		v.topic_n = copy(v.topic[:], row.id)
		desk_enter(v, .Topic)
		return
	}
	// Nothing of an earlier row may be shown under this one.
	v.detail, v.whole, v.scroll = "", false, 0
	v.row, v.wrapped_width = {}, 0
	if !desk_load(v, row) {
		desk_say(v, "it cannot be read")
		return
	}
	v.open = true
}

@(private)
desk_go_back :: proc(v: ^Desk_View) {
	switch {
	case v.open:
		v.open = false
		desk_clear_detail(v)
		desk_quiet(v)
	case v.screen != v.first:
		desk_quiet(v)
		desk_enter(v, v.first)
	}
}

@(private)
desk_move :: proc(v: ^Desk_View, by: int) {
	desk_quiet(v)
	if v.open {
		v.scroll = clamp(v.scroll + by, 0, max(0, len(v.lines) - max(1, v.page)))
		return
	}
	v.list.selected = clamp(v.list.selected + by, 0, max(0, len(v.rows) - 1))
}

// Ask for one of the acts of a key. Nothing happens before the confirmation.
@(private)
desk_ask :: proc(v: ^Desk_View, key: input.Desk_Key) {
	row, found := v.row, v.open
	if !found {row, found = desk_selected(v)}
	act: tc.Act
	#partial switch key {
	case .Cancel:
		if !found || row.kind != .Turn {return}
		act = .Cancel
	case .Yes, .No:
		if v.screen != .Needs_You || !found {return}
		if !v.open {
			desk_say(v, "open it first")
			return
		}
		yes := key == .Yes
		if row.kind == .Approval {
			act = .Approve if yes else .Reject
		} else {
			act = .Answer_Yes if yes else .Answer_No
		}
	}
	subject, ok := tc.subject_make(row.id, row.stamp)
	if !ok {return}
	answer := act == .Answer_Yes || act == .Answer_No
	eligible := desk_eligible(v, row) && (act == .Cancel || v.whole)
	v.note_n = 0
	tc.desk_arm(&v.core, act, subject, eligible, v.source.permitted if answer else true)
}

@(private)
desk_done_text :: proc(act: tc.Act, done: Desk_Done) -> string {
	switch done {
	case .Ok:
		#partial switch act {
		case .Cancel: return "cancellation requested"
		case .Approve: return "approved"
		case .Reject: return "rejected"
		}
	case .Gone:
		return "no longer open; nothing changed"
	case .Busy:
		return "the store is busy; nothing changed"
	case .Failed:
	}
	return "the result is unknown; see the list"
}

// The one place where a confirmed act happens. The id comes from the prompt's
// subject, never from the selection.
@(private)
desk_commit :: proc(v: ^Desk_View, alone: bool) {
	act, subject, place := tc.desk_confirm(&v.core, alone)
	id := string(subject.id[:subject.used])
	switch act {
	case .None, .Send:
		return
	case .Cancel, .Approve, .Reject:
		desk_say(v, desk_done_text(act, v.source.act(v.source.user, act, id)))
	case .Answer_Yes, .Answer_No:
		args, ok := v.source.command(v.source.user, act, id, subject.stamp, "", context.temp_allocator)
		if !ok {
			tc.desk_ended(&v.core, place, false)
			desk_say(v, "no longer open; nothing changed")
		} else if child_start(args, &v.children[place], v.program) {
			// Nothing is said to be sent before the child has ended well.
			desk_quiet(v)
		} else {
			tc.desk_ended(&v.core, place, false)
		}
	}
	v.stale = true
}

// Enter in a draft: the finished lines and the draft become one new turn.
@(private)
desk_submit :: proc(v: ^Desk_View, alone: bool) {
	draft := input.draft(&v.keys)
	total: [MESSAGE_BYTES + input.MAX_TEXT]u8
	n := copy(total[:], v.message[:v.message_n])
	n += copy(total[n:], draft)
	if n > MESSAGE_BYTES {
		desk_say(v, "the message is full")
		return
	}
	text := strings.trim_space(string(total[:n]))
	// `noko send` reads a first word that begins with a dash as an option.
	if len(text) > 0 && text[0] == '-' {
		desk_say(v, "a message cannot start with -")
		return
	}
	topic, ok := tc.subject_make(desk_topic(v), 0)
	if !ok {return}
	v.note_n = 0
	place := tc.desk_send(&v.core, topic, len(text), v.source.permitted, alone)
	if place < 0 {return}
	args, made := v.source.command(v.source.user, .Send, desk_topic(v), 0, text, context.temp_allocator)
	if !made || !child_start(args, &v.children[place], v.program) {
		tc.desk_ended(&v.core, place, false)
		return
	}
	v.message_n = 0
	input.desk_clear(&v.keys, true)
	desk_quiet(v)
	v.open = false
	// The new turn is the newest.
	v.list.selected = max(0, len(v.rows) - 1)
	v.stale = true
}

// Tab: the draft becomes a finished line.
@(private)
desk_line :: proc(v: ^Desk_View) {
	draft := input.draft(&v.keys)
	if len(draft) + 1 > MESSAGE_BYTES - v.message_n {
		desk_say(v, "the message is full")
		return
	}
	v.message_n += copy(v.message[v.message_n:], draft)
	v.message[v.message_n] = '\n'
	v.message_n += 1
	input.desk_clear(&v.keys, false)
	desk_quiet(v)
}

// One effect and key. drafting: a draft was open before this byte. plain: the
// byte was not part of a paste, escape sequence or character already begun.
@(private)
desk_handle :: proc(v: ^Desk_View, effect: input.Effect, key: input.Desk_Key, drafting, plain, alone: bool) -> Turn {
	#partial switch effect {
	case .Quit:
		return .Quit
	case .Fail:
		return .Fail
	}
	if drafting {
		#partial switch key {
		case .Line:
			desk_line(v)
		case .Submit:
			desk_submit(v, alone)
		case .Back:
			v.message_n = 0
			input.desk_clear(&v.keys, true)
			desk_quiet(v)
		case:
			// Ctrl-G closes the draft inside the decoder.
			if v.keys.focus == .Browse {
				v.message_n = 0
				desk_quiet(v)
			}
			if effect == .None {return .Same}
		}
		return .Redraw
	}
	if v.core.phase != .Idle {
		moved := effect == .Up || effect == .Down || effect == .Refresh
		switch {
		case key == .Confirm:
			desk_commit(v, alone)
		case key != .Other || moved || plain:
			tc.desk_back(&v.core)
		case:
			return .Same
		}
		return .Redraw
	}
	#partial switch effect {
	case .Up:
		desk_move(v, -1)
		return .Redraw
	case .Down:
		desk_move(v, 1)
		return .Redraw
	case .Refresh:
		desk_quiet(v)
		v.stale = true
		return .Redraw
	}
	switch key {
	case .Open:
		desk_open(v)
	case .Back:
		desk_go_back(v)
	case .Message:
		if v.screen == .Topic {
			desk_quiet(v)
			v.message_n = 0
			input.desk_edit(&v.keys)
		}
	case .Cancel, .Yes, .No:
		desk_ask(v, key)
	case .Other, .Line, .Submit, .Confirm, .Deny:
		return .Redraw if effect != .None else .Same
	}
	return .Redraw
}

// Whether an answer of this session is still being given.
@(private)
desk_answering :: proc(v: ^Desk_View) -> bool {
	for &child, i in v.children {
		if child.live && v.core.children[i].act != .Send {return true}
	}
	return false
}

// The footer's message: what the last act said, else that an answer runs. A
// child's outcome also says that another one failed or has not ended. The result
// borrows v until the next call or note.
@(private)
desk_status :: proc(v: ^Desk_View) -> string {
	if v.note_n == 0 {return ANSWER_PENDING if desk_answering(v) else ""}
	if v.outcome == .None {return desk_note(v)}
	pending := desk_answering(v)
	if !pending && !v.failed_more {return desk_note(v)}
	n := 0
	if v.failed_more {n += copy(v.status_line[n:], MORE_FAILED)}
	if pending {n += copy(v.status_line[n:], PEER_PENDING)}
	n += copy(v.status_line[n:], desk_note(v))
	return string(v.status_line[:n])
}

// Say how a child ended. A failure or an unknown result stays in the footer
// until the operator acts: no later child of this poll or the next replaces it.
@(private)
desk_outcome :: proc(v: ^Desk_View, outcome: Desk_Outcome, parts: ..string) {
	if v.note_n > 0 && v.outcome == .Failed {
		if outcome == .Failed {v.failed_more = true}
		v.core.notice = .None
		return
	}
	desk_say(v, ..parts)
	v.outcome = outcome
}

// How an answer's child ended. Only status zero is success. A signal (above
// 128) or a failed wait (negative) leaves it unknown whether it was recorded.
// Nothing is tried again.
@(private)
desk_answered :: proc(v: ^Desk_View, child: ^Child, code: int) {
	switch {
	case code == 0:
		desk_outcome(v, .Good, ANSWER_SENT)
	case code < 0 || code > 128:
		desk_outcome(v, .Failed, "answer: the result is unknown; see the list")
	case child.used > 0:
		desk_outcome(v, .Failed, "answer: ", string(child.line[:child.used]))
	case:
		buf: [64]u8
		desk_outcome(v, .Failed, fmt.bprintf(buf[:], "answer: failed with status %d; see the list", code))
	}
}

// Reap what has ended and say how it ended.
@(private)
desk_children :: proc(v: ^Desk_View) -> (redraw: bool) {
	for &child, i in v.children {
		if !child.live {continue}
		ended, code := child_poll(&child)
		if !ended {continue}
		act := v.core.children[i].act
		tc.desk_ended(&v.core, i, true)
		if act != .Send {
			desk_answered(v, &child, code)
		} else if code != 0 && child.used > 0 {
			desk_outcome(v, .Failed, "send: ", string(child.line[:child.used]))
		}
		v.stale = true
		redraw = true
	}
	return
}

@(private)
desk_update :: proc(h: Host, v: ^Desk_View) -> bool {
	redraw := desk_children(v)
	if !v.stale && h.now(h.user) - v.listed_at < DESK_POLL_MS {return redraw}
	v.stale = false
	desk_refresh(v)
	v.listed_at = h.now(h.user)
	return true
}

@(private)
desk_loop :: proc(h: Host, v: ^Desk_View) -> bool {
	s: ui.Screen
	defer ui.destroy(&s)
	keys: [64]byte
	redraw := true
	// The first list comes before the first paint: empty means there is nothing.
	desk_refresh(v)
	v.listed_at, v.stale = h.now(h.user), false
	for {
		width, height, ok := h.size(h.user)
		if !ok {return false}
		// The countdown of an approval moves each second.
		if v.screen == .Needs_You && v.source.unix_now() != v.painted_at {redraw = true}
		if redraw || width != s.width || height != s.height {
			if !ui.resize(&s, width, height) {return false}
			v.painted_at = v.source.unix_now()
			whole := paint_desk(&s, v)
			if !h.draw(h.user, &s) {return false}
			redraw = false
			tc.desk_drawn(&v.core, whole && !h.waiting(h.user))
			// A prompt held back by queued input is offered again.
			if v.core.phase == .Armed {redraw = true}
		}
		n, read_ok := h.read(h.user, keys[:])
		if !read_ok || n < 0 || n > len(keys) {return false}
		alone := n == 1 && !h.waiting(h.user)
		now := h.now(h.user)
		for i in -1 ..< n {
			drafting := v.keys.focus == .Edit
			plain := false
			effect: input.Effect
			key: input.Desk_Key
			// The clock is applied once before the bytes of this read.
			if i < 0 {
				effect, key = input.desk_tick(&v.keys, now)
			} else {
				b := keys[i]
				plain = !v.keys.pasting && v.keys.marker_used == 0 && v.keys.skip == .None &&
				        v.keys.scalar_need == 0 && !v.keys.escaped && b != 0x1b
				effect, key = input.desk_step(&v.keys, b, now)
			}
			switch desk_handle(v, effect, key, drafting, plain, alone) {
			case .Same:
			case .Redraw:
				redraw = true
			case .Quit:
				return true
			case .Fail:
				return false
			}
		}
		if desk_update(h, v) {redraw = true}
		free_all(context.temp_allocator)
	}
}

// One session. The counts are the children of each kind that still run; they are
// left running.
@(private)
desk_session :: proc(h: Host, source: Desk_Source, screen: Desk_Screen, topic: string) -> (ok: bool, sends, answers: int) {
	v, err := new(Desk_View)
	if err != nil {return}
	defer free(v)
	if len(topic) > len(v.topic) {return}
	v.source = source
	v.first, v.screen = screen, screen
	v.topic_n = copy(v.topic[:], topic)
	defer {
		for i in 0 ..< 2 {
			virtual.arena_destroy(&v.arenas[i])
			virtual.arena_destroy(&v.held[i])
		}
		virtual.arena_destroy(&v.wrap_arena)
	}
	if !h.open(h.user) {return}
	ran := send(h, PASTE_ON)
	if ran {ran = desk_loop(h, v)}
	disabled := send(h, PASTE_OFF)
	closed := h.close(h.user)
	for &child, i in v.children {
		if !child.live {continue}
		if ended, _ := child_poll(&child); ended {continue}
		if v.core.children[i].act == .Send {sends += 1} else {answers += 1}
		child_leave(&child)
	}
	return ran && disabled && closed, sends, answers
}

// One interactive session over any Host. h.waiting is required. The paste mode
// and the terminal are restored on every path after open.
run_desk :: proc(h: Host, source: Desk_Source, screen: Desk_Screen, topic: string) -> bool {
	ok, _, _ := desk_session(h, source, screen, topic)
	return ok
}

// screen is the first one. topic is used by .Topic only. Returns the exit status.
desk_main :: proc(source: Desk_Source, screen: Desk_Screen, topic: string) -> int {
	if !tty.available() {
		fmt.eprintln("noko: tui: this screen needs a terminal")
		return 1
	}
	live: Live
	live.start = time.tick_now()
	// lifetime: live outlives the session, which ends before desk_session returns.
	ok, sends, answers := desk_session(Host{
		user = &live,
		open = live_open,
		write = live_write,
		size = live_size,
		read = live_read,
		draw = live_draw,
		now = live_now,
		close = live_close,
		waiting = live_waiting,
	}, source, screen, topic)
	if sends > 0 {fmt.printfln("%d still running: noko drone list", sends)}
	if answers > 0 {fmt.printfln("%d still running: noko session list", answers)}
	if !ok {
		fmt.eprintln("noko: tui: terminal failed")
		return 1
	}
	return 0
}
