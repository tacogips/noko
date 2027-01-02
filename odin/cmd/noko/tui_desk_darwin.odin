#+build darwin
package main

// `noko tui --topics`, `--topic SLUG` and `--needs-you`. This file binds HOME,
// the drone, topic, proposal and run stores and the two child commands to
// tui.Desk_Source (docs/migration/noko-tui-topics.md). Every store handle is
// opened and closed within one call.

import approot "../../approot"
import delegate "../../delegate"
import flowrun "../../flowrun"
import runhome "../../runhome"
import host "../../runhost"
import runstore "../../runstore"
import tp "../../topics"
import turn "../../turnproposal"
import topicstore "../../topics/store"
import tui "../../tui"
import tc "../../tuicontrol"
import wb "../../workboard"
import workstore "../../workboard/store"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

@(private = "file")
DESK_PREFIX :: "noko: tui: "
// The limits of one list.
@(private = "file")
DESK_TURNS :: 256
@(private = "file")
DESK_TOPIC_COUNTS :: 1024
@(private = "file")
DESK_RUNS :: 256
// The one MainBot of the local topic store.
@(private = "file")
DESK_BOT :: tp.MainBot_ID(1)

@(private)
Desk_Cli :: struct {
	// lifetime: home borrows the process environment and options borrow argv;
	// neither is changed while the process runs.
	home:    string,
	options: []string, // the options of `noko send`, or the grant of `continue`
	// Runs that have ended and are not read again. Owned, context allocator.
	ended:   map[u64]bool,
	// lifetime: owned by tui_desk_main, which frees it after the session.
	report:  ^host.Report,
	turn_review: Desk_Turn_Review,
}

tui_desk_claims :: proc(word: string) -> bool {
	return word == "--topics" || word == "--topic" || word == "--needs-you"
}

// --- entry ---

@(private = "file")
desk_usage :: proc() -> int {
	fmt.eprintln(tui.HELP)
	return 2
}

// Whether the rest is what `noko send` takes besides the text. Says why not.
@(private = "file")
desk_send_options :: proc(rest: []string) -> bool {
	for option in rest {
		switch option {
		case "--topic", "--detach", "--output", "--node", "--workflow", "--after":
			_ = desk_usage()
			return false
		}
	}
	full, err := make([]string, len(rest) + 1)
	if err != nil {
		default_say(DESK_PREFIX, "out of memory")
		return false
	}
	defer delete(full)
	full[0] = "x"
	copy(full[1:], rest)
	command, usage, unsupported := delegate.parse_send(full)
	if usage != .None {
		default_say(DESK_PREFIX, usage_message(usage))
		return false
	}
	_, launch := command.(delegate.Launch_Request)
	if !launch || unsupported != .None {
		_ = desk_usage()
		return false
	}
	return true
}

// Whether the rest is a grant that `noko workflow continue` takes.
@(private = "file")
desk_grant :: proc(rest: []string) -> bool {
	zeros := strings.repeat("0", host.QUESTION_ID_HEX_BYTES, context.temp_allocator)
	head := [?]string{"--store", "/x", "--run-id", "1", "--question-id", zeros, "--if-revision", "1", "--answer", "true"}
	tail: [host.MAX_CONTINUE_TAIL]string
	if len(rest) > len(tail) - len(head) {return false}
	n := copy(tail[:], head[:])
	n += copy(tail[n:], rest)
	request, kind := host.parse_request("continue", tail[:n])
	return kind == .Ok && (request.has_grant || request.profile_mode)
}

// args are the arguments after `tui`; the first one is claimed.
tui_desk_main :: proc(args: []string) -> int {
	if len(args) == 0 {return desk_usage()}
	screen := tui.Desk_Screen.Topics
	rest := args[1:]
	topic: wb.Topic_ID
	name := ""
	switch args[0] {
	case "--topics":
	case "--topic":
		if len(rest) == 0 {return desk_usage()}
		made, ok := delegate.topic_of(rest[0])
		if !ok {return desk_usage()}
		topic, rest = made, rest[1:]
		name = wb.topic_string(&topic)
		screen = .Topic
	case "--needs-you":
		screen = .Needs_You
	case:
		return desk_usage()
	}
	if len(rest) > 0 {
		if screen == .Needs_You {
			if !desk_grant(rest) {return desk_usage()}
		} else if !desk_send_options(rest) {
			return 2
		}
	}
	cli := Desk_Cli{home = process_home(), options = rest}
	if cli.home == "" {
		default_no_home_say(DESK_PREFIX)
		return 2
	}
	// Children inherit it, so one whose reader has gone finishes its work.
	flowrun.native_ignore_sigpipe()
	report, err := new(host.Report)
	if err != nil {
		default_say(DESK_PREFIX, "out of memory")
		return 1
	}
	defer free(report)
	cli.report = report
	defer delete(cli.ended)
	// lifetime: cli outlives the session below.
	return tui.desk_main(
		{
			user = &cli,
			permitted = len(rest) > 0,
			list = desk_list,
			detail = desk_detail,
			clear_detail = desk_clear_turn_review,
			act = desk_act,
			command = desk_command,
			unix_now = desk_unix_now,
		},
		screen,
		name,
	)
}

// --- the source ---

@(private = "file")
desk_unix_now :: proc() -> i64 {
	return time.time_to_unix(time.now())
}

// The parts joined with a.
@(private = "file")
desk_join :: proc(a: mem.Allocator, parts: ..string) -> (string, bool) {
	out, err := strings.concatenate(parts, a)
	return out, err == nil
}

// Stored text as one line of a row, with a.
@(private = "file")
desk_line_of :: proc(text: string, a: mem.Allocator) -> (string, bool) {
	valid := text
	if !utf8.valid_string(text) {
		replaced, err := strings.to_valid_utf8(text, "?", a)
		if err != nil {return "", false}
		valid = replaced
	}
	out, err := make([]u8, len(valid), a)
	if err != nil {return "", false}
	for i in 0 ..< len(valid) {
		c := valid[i]
		out[i] = ' ' if c == '\n' || c == '\r' || c == '\t' else c
	}
	return string(out), true
}

@(private = "file")
lifecycle_word :: proc(life: tp.Lifecycle) -> string {
	switch life {
	case .Active: return "active"
	case .Paused: return "paused"
	case .Snoozed: return "snoozed"
	case .Settled: return "settled"
	case .Archived: return "archived"
	}
	return ""
}

// The topic store in its order. A missing folder has no topic. topic_open_default
// is not used because it creates folders.
@(private = "file")
desk_policies :: proc(home: string, views: ^[tp.MAX_TOPICS]tp.View) -> (n: int, ok: bool) {
	root, status := approot.open(home, .App, false)
	#partial switch status {
	case .Absent: return 0, true
	case .Ready:
	case: return 0, false
	}
	defer posix.close(posix.FD(root))
	dir := posix.openat(posix.FD(root), "topics", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return 0, posix.errno() == .ENOENT}
	defer posix.close(dir)
	count, why := topicstore.list(i32(dir), DESK_BOT, views)
	if why != .None {return 0, false}
	return count, true
}

@(private = "file")
desk_topic_row :: proc(
	rows: ^[dynamic]tui.Desk_Row,
	id, life: string,
	active: i64,
	title: string,
	a: mem.Allocator,
) -> bool {
	count: [24]u8
	held, e1 := strings.clone(id, a)
	text, e2 := desk_join(a, id, "  ", life, "  ", fmt.bprintf(count[:], "%d", active), " active  ", title)
	if e1 != nil || !e2 {return false}
	_, err := append(rows, tui.Desk_Row{kind = .Topic, id = held, text = text})
	return err == nil
}

@(private = "file")
desk_list_topics :: proc(cli: ^Desk_Cli, a: mem.Allocator) -> (rows: []tui.Desk_Row, ok: bool) {
	views, err := new([tp.MAX_TOPICS]tp.View, a)
	if err != nil {return}
	n := desk_policies(cli.home, views) or_return
	counts, status := delegate_topics(DESK_TOPIC_COUNTS)
	if status != .Ok && status != .Absent {return}
	out, out_err := make([dynamic]tui.Desk_Row, a)
	if out_err != nil {return}
	general := false
	for &view in views[:n] {
		id := wb.topic_string(&view.id)
		if id == delegate.DEFAULT_TOPIC {general = true}
		active: i64
		for count in counts {
			if count.topic == id {active = count.active}
		}
		if !desk_topic_row(&out, id, lifecycle_word(view.life), active, tp.view_title(&view), a) {return}
	}
	for count in counts {
		if count.topic == delegate.DEFAULT_TOPIC {general = true}
	}
	if !general {
		if !desk_topic_row(&out, delegate.DEFAULT_TOPIC, "active", 0, "General", a) {return}
	}
	// Then the topics that only have turns, already by name.
	for count in counts {
		stored := false
		for &view in views[:n] {
			if wb.topic_string(&view.id) == count.topic {stored = true}
		}
		if stored {continue}
		if !desk_topic_row(&out, count.topic, "active", count.active, "", a) {return}
	}
	return out[:], true // safety: the entries live in the caller's arena, which is released whole; the slice is never deleted.
}

@(private = "file")
desk_list_turns :: proc(topic: string, a: mem.Allocator) -> (rows: []tui.Desk_Row, note: string, ok: bool) {
	turns, more, status := delegate_timeline(topic, DESK_TURNS)
	if status == .Absent {return nil, "", true}
	if status != .Ok {return}
	out, err := make([dynamic]tui.Desk_Row, a)
	if err != nil {return}
	for turn in turns {
		start := desk_line_of(turn.start, a) or_return
		id, e1 := strings.clone(turn.id, a)
		text, e2 := desk_join(a, delegate.agent_name(turn.agent), "  ", start)
		if e1 != nil || !e2 {return}
		open := !delegate.terminal(turn.state)
		row := tui.Desk_Row {
			kind     = .Turn,
			id       = id,
			state    = delegate.state_name(turn.state),
			text     = text,
			eligible = open,
			moving   = open,
		}
		if _, e := append(&out, row); e != nil {return}
	}
	if more {
		joined := desk_join(a, "older turns: noko drone list --topic ", topic) or_return
		note = joined
	}
	return out[:], note, true // safety: the entries live in the caller's arena, which is released whole; the slice is never deleted.
}

// HOME/.noko/nokoapp, the root of the proposal store, borrowed from buf.
@(private = "file")
desk_app_root :: proc(cli: ^Desk_Cli, buf: []u8) -> (string, bool) {
	return approot.locate(cli.home, .App, buf)
}

@(private = "file")
desk_approvals :: proc(cli: ^Desk_Cli, out: ^[dynamic]tui.Desk_Row, a: mem.Allocator) -> (note: string, ok: bool) {
	buf: [approot.MAX_PATH]u8
	root := desk_app_root(cli, buf[:]) or_return
	proposals, hidden, more, why := workstore.proposal_list_store(root, desk_unix_now(), a)
	if why != .None {return}
	for p in proposals {
		preview := desk_line_of(p.preview, a) or_return
		if !p.whole {preview = "(too large to show)"}
		text := desk_join(a, "drone ", p.drone_id, "  ", preview) or_return
		row := tui.Desk_Row {
			kind     = .Approval,
			id       = p.id,
			state    = "approval",
			text     = text,
			stamp    = u64(p.created_at),
			created  = p.created_at,
			// Invalid text would not be shown as it is stored.
			eligible = p.whole && utf8.valid_string(p.preview),
			hold_detail = turn.id_valid(p.id),
		}
		if _, e := append(out, row); e != nil {return}
	}
	if hidden > 0 {note = "some approvals cannot be shown"}
	if more {note = "only the oldest 256 approvals are shown"}
	return note, true
}

// One run, read now. present is false when its folder is gone.
@(private)
desk_run :: proc(cli: ^Desk_Cli, n: u64, local_answer := false) -> (row: Session_Row, present: bool) {
	// session_row leaves the report untouched when a run has no journal.
	cli.report.kind = .None
	return session_row(cli.home, n, cli.report, local_answer)
}

// Whether the report that desk_run filled holds an open question.
@(private = "file")
desk_waiting :: proc(cli: ^Desk_Cli, row: Session_Row) -> bool {
	return row.state == .Waiting && cli.report.kind == .View_Report && cli.report.view.has_pending
}

@(private = "file")
desk_prompt_of :: proc(view: ^host.View) -> string {
	return string(view.pending_prompt[:clamp(view.pending_prompt_len, 0, len(view.pending_prompt))])
}

// The waiting runs, newest first.
@(private)
desk_questions :: proc(cli: ^Desk_Cli, out: ^[dynamic]tui.Desk_Row, answers: tui.Desk_Answers, a: mem.Allocator) -> (note: string, ok: bool) {
	numbers, failure := runhome.numbers(cli.home, a)
	if failure.reason != .None {return}
	if len(numbers) > DESK_RUNS {note = "only the newest 256 runs are searched"}
	for n in numbers[:min(len(numbers), DESK_RUNS)] {
		if n in cli.ended {continue}
		digits: [runhome.MAX_NAME]u8
		number := runhome.number_text(n, &digits)
		row, present := desk_run(cli, n, tui.desk_answer_pending(answers, number))
		if !present {continue}
		#partial switch row.state {
		case .Completed, .Cancelled, .Failed:
			// A failed insert only means that the run is read again.
			cli.ended[n] = true
			continue
		}
		if !desk_waiting(cli, row) {continue}
		prompt := desk_line_of(desk_prompt_of(&cli.report.view), a) or_return
		workflow := string(row.workflow[:clamp(row.workflow_len, 0, len(row.workflow))])
		id, err := strings.clone(number, a)
		text := desk_join(a, workflow if workflow != "" else "-", "  ", prompt) or_return
		if err != nil {return}
		question := tui.Desk_Row {
			kind     = .Question,
			id       = id,
			state    = "question",
			text     = text,
			stamp    = cli.report.view.pending_revision,
			eligible = true,
		}
		if _, e := append(out, question); e != nil {return}
	}
	return note, true
}

@(private = "file")
desk_list :: proc(
	user: rawptr,
	screen: tui.Desk_Screen,
	topic: string,
	answers: tui.Desk_Answers,
	a: mem.Allocator,
) -> (
	rows: []tui.Desk_Row,
	note: string,
	ok: bool,
) {
	cli := (^Desk_Cli)(user)
	switch screen {
	case .Topics:
		rows, ok = desk_list_topics(cli, a)
		return
	case .Topic:
		return desk_list_turns(topic, a)
	case .Needs_You:
	}
	out, err := make([dynamic]tui.Desk_Row, a)
	if err != nil {return}
	// One half that cannot be read does not hide the other.
	approval_note, approvals := desk_approvals(cli, &out, a)
	question_note, questions := desk_questions(cli, &out, answers, a)
	switch {
	case !approvals && !questions:
		return
	case !approvals:
		note = "approvals cannot be read"
	case !questions:
		note = "questions cannot be read"
	case approval_note != "":
		note = approval_note
	case:
		note = question_note
	}
	return out[:], note, true // safety: the entries live in the caller's arena, which is released whole; the slice is never deleted.
}

@(private = "file")
desk_turn_detail :: proc(id: string, a: mem.Allocator) -> (text: string, ok: bool) {
	r, message, answer, status := delegate_turn(id)
	if status != .Ok {return "it cannot be read", false}
	said, reply: string
	said = desk_join(a, "you: ", message) or_return
	if r.state == .Completed || r.state == .Truncated {
		reply = desk_join(a, "\n\n", delegate.agent_name(r.agent), ": ", answer) or_return
	}
	// The reason and detail of a turn that did not simply complete.
	why := r.reason
	why_start := "" if why == "" else " ("
	why_end := "" if why == "" else ")"
	detail_start := "" if r.detail == "" || r.detail == why else "\n"
	detail := "" if r.detail == why else r.detail
	cancelling := "\ncancellation requested" if r.cancel_requested && !delegate.terminal(r.state) else ""
	return desk_join(
		a,
		said,
		reply,
		"\n\noutcome: ",
		delegate.state_name(r.state),
		why_start,
		why,
		why_end,
		detail_start,
		detail,
		cancelling,
	)
}

Desk_Turn_Review :: struct {
	id: [len(turn.ID_PREFIX) + 64]u8,
	review: [64]u8,
	topic: wb.Topic_ID,
	task: wb.Task_ID,
	version, revision: u64,
	held: bool,
}

@(private)
desk_turn_board :: proc(root: string) -> (string, bool) {
	path, err := strings.concatenate({root, "/turn-board"}, context.temp_allocator)
	return path, err == nil
}

@(private)
desk_turn_review_detail :: proc(cli: ^Desk_Cli, root, id: string, a: mem.Allocator) -> (string, bool) {
	path, ok := desk_turn_board(root)
	if !ok {return "", false}
	row, err := turn_local_read(path,id)
	if err != .None || row.proposal.status != .Pending {return "no longer open", false}
	b := &row.binding
	if !utf8.valid_string(b.preview) || strings.contains(b.preview,"\x00") {return "it cannot be read", false}
	topic, topic_ok := wb.topic_make(b.topic)
	task, task_ok := turn.positive_counter(b.task)
	version, version_ok := turn.positive_counter(b.board_version)
	revision, revision_ok := turn.positive_counter(b.task_revision)
	if !(topic_ok && task_ok && version_ok && revision_ok) {return "it cannot be read", false}
	detail, shown := desk_join(a, "drone ", b.drone, "\nproposal ", id, "\nreview ", b.review, "\n\n", b.preview)
	if !shown {return "", false}
	held := Desk_Turn_Review{topic = topic, task = wb.Task_ID(task), version = u64(version), revision = u64(revision), held = true}
	copy(held.id[:],id)
	copy(held.review[:],b.review)
	cli.turn_review = held
	return detail, true
}

@(private = "file")
desk_approval_detail :: proc(cli: ^Desk_Cli, id: string, a: mem.Allocator) -> (text: string, ok: bool) {
	buf: [approot.MAX_PATH]u8
	root := desk_app_root(cli, buf[:]) or_return
	if turn.id_valid(id) {return desk_turn_review_detail(cli,root,id,a)}
	proposals, _, _, why := workstore.proposal_list_store(root, desk_unix_now(), a)
	if why != .None {return "it cannot be read", false}
	for p in proposals {
		if p.id != id {continue}
		if !p.whole {
			long := desk_join(a, "too large to show; decide with: noko drone approve ", id, " --store ", root) or_return
			return long, false
		}
		shown := desk_join(a, "drone ", p.drone_id, "\norigin ", p.origin, "\n\n", p.preview) or_return
		return shown, utf8.valid_string(p.preview)
	}
	return "no longer open", false
}

@(private = "file")
desk_question_detail :: proc(cli: ^Desk_Cli, row: tui.Desk_Row, a: mem.Allocator) -> (text: string, ok: bool) {
	digits_ok: bool
	n: u64
	n, digits_ok = runhome.number_of(row.id)
	if !digits_ok {return}
	run, present := desk_run(cli, n)
	// Another revision is another question than the one of the row.
	if !present || !desk_waiting(cli, run) || cli.report.view.pending_revision != row.stamp {
		return "no longer open", false
	}
	prompt := desk_prompt_of(&cli.report.view)
	workflow := string(run.workflow[:clamp(run.workflow_len, 0, len(run.workflow))])
	shown := desk_join(a, "run ", row.id, "   ", workflow, "\n\n", prompt) or_return
	return shown, utf8.valid_string(prompt)
}

@(private = "file")
desk_clear_turn_review :: proc(user: rawptr) {
	cli := (^Desk_Cli)(user)
	cli.turn_review = {}
}

@(private = "file")
desk_detail :: proc(user: rawptr, row: tui.Desk_Row, a: mem.Allocator) -> (text: string, ok: bool) {
	cli := (^Desk_Cli)(user)
	cli.turn_review = {}
	switch row.kind {
	case .Turn: return desk_turn_detail(row.id, a)
	case .Approval: return desk_approval_detail(cli, row.id, a)
	case .Question: return desk_question_detail(cli, row, a)
	case .Topic:
	}
	return
}

@(private = "file")
desk_cancel :: proc(id: string) -> tui.Desk_Done {
	_, status := delegate_request_cancel(id)
	#partial switch status {
	case .Ok: return .Ok
	case .Stale, .Not_Found, .Absent: return .Gone
	case .Busy: return .Busy
	}
	return .Failed
}

// The same store, limit and at-most-once rule as `noko drone approve`.
@(private = "file")
desk_decide :: proc(cli: ^Desk_Cli, id: string, decision: wb.Proposal_Decision) -> tui.Desk_Done {
	buf: [approot.MAX_PATH]u8
	root, located := desk_app_root(cli, buf[:])
	if !located {return .Failed}
	held := cli.turn_review
	cli.turn_review = {}
	if turn.id_valid(id) {
		if !held.held || string(held.id[:]) != id {return .Gone}
		path, ok := desk_turn_board(root)
		if !ok {return .Failed}
		verb: Turn_Verb = .Confirm if decision == .Approve else .Dismiss
		call := Turn_Call{scope = {verb = verb, store = path, proposal = id, review = string(held.review[:]),
		                           topic = held.topic, task = held.task, version = held.version, revision = held.revision}}
		turn_apply(&call)
		#partial switch call.err {
		case .None: return .Ok
		case .Already_Decided, .Not_Found, .Expired, .Invalid_Proposal: return .Gone
		case .Busy: return .Busy
		}
		return .Failed
	}
	outcome := workstore.proposal_decide_store(root, id, decision, desk_unix_now())
	#partial switch outcome.err {
	case .None: return .Ok
	case .Not_Found, .Already_Decided, .Expired: return .Gone
	case .Busy: return .Busy
	}
	return .Failed
}

@(private = "file")
desk_act :: proc(user: rawptr, act: tc.Act, id: string) -> tui.Desk_Done {
	cli := (^Desk_Cli)(user)
	#partial switch act {
	case .Cancel: return desk_cancel(id)
	case .Approve: return desk_decide(cli, id, .Approve)
	case .Reject: return desk_decide(cli, id, .Reject)
	}
	return .Failed
}

@(private = "file")
desk_send_args :: proc(cli: ^Desk_Cli, topic, message: string, a: mem.Allocator) -> (args: []string, ok: bool) {
	out, err := make([]string, 4 + len(cli.options), a)
	if err != nil {return}
	out[0], out[1], out[2], out[3] = "send", message, "--topic", topic
	copy(out[4:], cli.options)
	return out, true
}

// `workflow continue` for the question that the run has now, if it is still the
// one of stamp. The id is built as question_token of odin/runhost builds it.
@(private = "file")
desk_answer_args :: proc(
	cli: ^Desk_Cli,
	id: string,
	stamp: u64,
	yes: bool,
	a: mem.Allocator,
) -> (
	args: []string,
	ok: bool,
) {
	n := runhome.number_of(id) or_return
	row, present := desk_run(cli, n)
	if !present || !desk_waiting(cli, row) || cli.report.view.pending_revision != stamp {return}
	path_buf: [approot.MAX_PATH]u8
	path := runhome.root(cli.home, n, path_buf[:]) or_return

	raw: [host.QUESTION_ID_HEX_BYTES / 2]u8
	#assert(len(raw) == runstore.KEY_BYTES + 8)
	key := runstore.key_bytes(cli.report.view.pending_key)
	copy(raw[:], key[:])
	for i in 0 ..< 8 {raw[runstore.KEY_BYTES + i] = u8(stamp >> uint(8 * i))}
	hex := "0123456789abcdef"
	token: [host.QUESTION_ID_HEX_BYTES]u8
	for b, i in raw {
		token[2 * i], token[2 * i + 1] = hex[b >> 4], hex[b & 15]
	}

	revision: [24]u8
	root, e1 := strings.clone(path, a)
	run_id, e2 := strings.clone(id, a)
	question, e3 := strings.clone(string(token[:]), a)
	at, e4 := strings.clone(fmt.bprintf(revision[:], "%d", stamp), a)
	out, e5 := make([]string, 12 + len(cli.options), a)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || e5 != nil {return}
	head := [?]string {
		"workflow", "continue", "--store", root, "--run-id", run_id,
		"--question-id", question, "--if-revision", at, "--answer", "true" if yes else "false",
	}
	#assert(len(head) == 12)
	copy(out, head[:])
	copy(out[len(head):], cli.options)
	return out, true
}

@(private = "file")
desk_command :: proc(
	user: rawptr,
	act: tc.Act,
	id: string,
	stamp: u64,
	message: string,
	a: mem.Allocator,
) -> (
	args: []string,
	ok: bool,
) {
	cli := (^Desk_Cli)(user)
	#partial switch act {
	case .Send: return desk_send_args(cli, id, message, a)
	case .Answer_Yes: return desk_answer_args(cli, id, stamp, true, a)
	case .Answer_No: return desk_answer_args(cli, id, stamp, false, a)
	}
	return
}
