#+build darwin
package researchcli

// Foreground composition of the five command forms. Each mutating command binds
// a fresh request, performs its effects and renders only from a matching Done
// receipt read back from the store.

import kn "../knowledge"
import kstore "../knowledge/store"
import rs "../research"
import store "../research/store"
import wb "../workboard"
import board "../workboard/store"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// Verification-only process cut after a named effect. A production build has
// this false and never reads the variable.
@(private)
CUTS :: #config(RESEARCH_CUTS, false)

@(private)
cut :: proc(name: string) {
	if !CUTS {return}
	value, found := os.lookup_env_alloc("RESEARCH_TEST_CUT", context.temp_allocator)
	if found && value == name {os.exit(70)}
}

@(private)
NOT_FOUND :: "research thread not found"
@(private)
NOT_WRITABLE :: "thread is closed or belongs to another topic"
@(private)
UNBOUND :: "research host binding unavailable"

@(private)
write_fd :: proc(fd: i32, data: string) -> bool {
	done := 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(remaining))
		if n < 0 {
			if posix.errno() == .EINTR {continue}
			return false
		}
		if n == 0 {return false}
		done += int(n)
	}
	return true
}

@(private)
fail :: proc(message: string, code := 1) -> int {
	_ = write_fd(2, "noko: ")
	_ = write_fd(2, message)
	_ = write_fd(2, "\n")
	return code
}

@(private)
now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private)
new_ref :: proc() -> rs.Thread_Ref {
	random: [10]u8
	crypto.rand_bytes(random[:])
	return rs.thread_ref_v7(u64(max(now_ms(), 0)), random)
}

@(private)
load_problem :: proc(e: store.Error) -> string {
	#partial switch e {
	case .Not_Found: return NOT_FOUND
	case .Busy: return "research store is busy"
	case .Corrupt: return "research store is corrupt"
	}
	return "research store failed"
}

@(private)
Run :: struct {
	binding: ^Binding,
	request: store.Request,
	id:      rs.Thread_Ref, // backing bytes of request.id
}

@(private)
request_start :: proc(r: ^Run, op: store.Operation, parts: []string) -> bool {
	r.id = new_ref()
	r.request = {
		id = string(r.id.bytes[:]), owner = r.binding.owner, op = op,
		input = strings.join(parts, "\x00", context.temp_allocator),
	}
	return store.request_begin(r.binding.dirs[.Store].path, r.request) == .None
}

@(private)
request_failed :: proc(r: ^Run, message: string) -> int {
	_ = store.request_fail(r.binding.dirs[.Store].path, r.request)
	return fail(message)
}

// Success exists only as a matching Done receipt. The executor has returned, so
// a Pending receipt means it stopped early.
@(private)
observe :: proc(r: ^Run, receipt: ^store.Receipt) -> string {
	got, err := store.receipt(r.binding.dirs[.Store].path, r.request.id)
	if err != .None {return "research receipt could not be read"}
	receipt^ = got
	matches := got.owner == r.request.owner && got.op == r.request.op && got.input == r.request.input
	switch rs.observe_receipt(got.status, matches, false) {
	case .Succeed: return ""
	case .Not_Found: return "inbox entry not found"
	case .Fail: return "research request failed"
	case .Wait, .Stopped: return "bot host stopped before inbox receipt"
	}
	return "research request failed"
}

// ---- Show -------------------------------------------------------------------

@(private)
show :: proc(b: ^Binding, ref: rs.Thread_Ref, format: string) -> int {
	id := ref
	s, err := store.load(b.dirs[.Store].path, b.owner, ref)
	if err != .None {return fail(load_problem(err))}
	defer store.snapshot_release(&s)
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	roles := [rs.Role]string{.User = "User", .Bot = "Bot", .DroneRef = "DroneRef"}
	if format == "text" {
		for t in s.turns {
			strings.write_string(&out, roles[t.role])
			strings.write_string(&out, ": ")
			strings.write_string(&out, t.text)
			strings.write_byte(&out, '\n')
		}
	} else {
		stamp: [rs.RFC3339_BYTES]u8
		strings.write_string(&out, `{"thread_ref":`)
		json_string(&out, string(id.bytes[:]))
		strings.write_string(&out, `,"topic":`)
		json_string(&out, s.thread.topic)
		strings.write_string(&out, `,"status":`)
		json_string(&out, s.thread.failed ? "Failed" : s.thread.status == .Closed ? "Closed" : "Open")
		strings.write_string(&out, `,"created_at":`)
		json_string(&out, rs.rfc3339(s.thread.created_ms, &stamp))
		strings.write_string(&out, `,"closed_at":`)
		if s.thread.status == .Closed {
			json_string(&out, rs.rfc3339(s.thread.closed_ms, &stamp))
		} else {
			strings.write_string(&out, "null")
		}
		strings.write_string(&out, `,"turns":[`)
		for t, i in s.turns {
			if i > 0 {strings.write_byte(&out, ',')}
			fmt.sbprintf(&out, `{{"seq":%d,"role":`, t.seq)
			json_string(&out, roles[t.role])
			strings.write_string(&out, `,"text":`)
			json_string(&out, t.text)
			strings.write_string(&out, `,"cited_doc_keys":`)
			json_strings(&out, t.cited)
			strings.write_string(&out, `,"drone_id":`)
			if t.drone == "" {
				strings.write_string(&out, "null")
			} else {
				json_string(&out, t.drone)
			}
			strings.write_byte(&out, '}')
		}
		strings.write_string(&out, "]}\n")
	}
	return write_fd(1, strings.to_string(out)) ? 0 : 1
}

// ---- Ask --------------------------------------------------------------------

@(private)
question_valid :: proc(q: string) -> bool {
	return kn.utf8_clean(q, rs.MAX_TURN_BYTES * 4) && len(strings.trim_space(q)) > 0
}

@(private)
ask :: proc(b: ^Binding, cmd: Command, ref: Maybe(rs.Thread_Ref)) -> int {
	root := b.dirs[.Store].path
	topic: wb.Topic_ID
	if t, ok := cmd.topic.?; ok {
		normalized, valid := rs.topic_normalize(t)
		if !valid {return fail("invalid topic")}
		topic = normalized
	}
	facts: rs.Thread_Facts
	existing, continuing := ref.?
	if continuing {
		s, err := store.load(root, b.owner, existing)
		if err != .None {return fail(load_problem(err))}
		defer store.snapshot_release(&s)
		stored, valid := rs.topic_normalize(s.thread.topic)
		if !valid {return fail("research store is corrupt")}
		if cmd.topic == nil {topic = stored}
		facts = {
			owner = b.owner, topic = stored, status = s.thread.status, failed = s.thread.failed,
			archived = s.thread.note_id != 0, conflict = s.thread.pending, revision = s.thread.revision, last_seq = s.thread.last_seq,
		}
		switch rs.admit_append(facts, {owner = b.owner, topic = topic, revision = facts.revision, width = 2}) {
		case .Admitted:
		case .Foreign: return fail(NOT_FOUND)
		case .Not_Writable, .Stale: return fail(NOT_WRITABLE)
		case .Overflow: return fail("research thread is full")
		}
	} else if cmd.topic == nil {
		topic, _ = rs.topic_normalize(rs.GENERAL_TOPIC)
	}
	if !question_valid(cmd.argument) {return fail("invalid research question")}
	question, qok := redacted(cmd.argument)
	if !qok {return fail("invalid research question")}
	defer delete(question)
	if len(question) > rs.MAX_TURN_BYTES {return fail("research turn exceeds 64 KiB")}

	general, _ := rs.topic_normalize(rs.GENERAL_TOPIC)
	if !topic_active(b, topic) {return fail("research topic is not available")}
	general_allowed := topic_active(b, general)
	sources, sok := gather(b, topic, general_allowed, question)
	if !sok {return fail("research retrieval failed")}
	defer sources_release(sources)

	thread := existing
	if !continuing {thread = new_ref()}
	topic_name := wb.topic_string(&topic)
	run := Run{binding = b}
	if !request_start(&run, .Ask, {"ask", cmd.argument, topic_name, cmd.thread.? or_else ""}) {
		return fail("research store failed")
	}
	trail: Drone_Trail
	defer trail_release(&trail)
	answer, problem := answer_rounds(b, run.request.id, question, topic, sources, &trail)
	if problem != "" {return request_failed(&run, problem)}
	defer answer_release(&answer)
	text, tok := redacted(answer.markdown)
	if !tok {return request_failed(&run, "research agent returned an invalid answer")}
	defer delete(text)
	if len(text) > rs.MAX_TURN_BYTES {return request_failed(&run, "research turn exceeds 64 KiB")}
	// Identity and topic policy are checked again at publication.
	if sync.atomic_load(&interrupted) {return request_failed(&run, "cancelled")}
	if !topic_active(b, topic) {return request_failed(&run, "research topic is not available")}

	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	strings.write_string(&out, `{"thread_ref":`)
	json_string(&out, string(thread.bytes[:]))
	strings.write_string(&out, `,"answer_markdown":`)
	json_string(&out, text)
	strings.write_string(&out, `,"citations":`)
	json_strings(&out, answer.cited)
	strings.write_string(&out, `,"drone_refs":`)
	json_strings(&out, trail.ids[:trail.count])
	strings.write_byte(&out, '}')

	cut("before_ask_commit")
	err := store.commit_ask(root, run.request, {
		ref = thread, topic = topic_name, create = !continuing, revision = facts.revision,
		question = question, answer = text, cited = answer.cited, drones = trail.ids[:trail.count], now_ms = now_ms(),
	}, {json = strings.to_string(out), body = text})
	if err == .Conflict {return request_failed(&run, NOT_WRITABLE)}
	if err != .None {return request_failed(&run, "research commit failed")}
	cut("after_ask_commit")

	receipt: store.Receipt
	defer store.receipt_release(&receipt)
	if why := observe(&run, &receipt); why != "" {return fail(why)}
	format := cmd.output.? or_else "text"
	if format == "text" {
		if !write_fd(2, "Thread: ") || !write_fd(2, receipt.thread) || !write_fd(2, "\n") {return 1}
		return write_fd(1, receipt.body) && write_fd(1, "\n") ? 0 : 1
	}
	return write_fd(1, receipt.json) && write_fd(1, "\n") ? 0 : 1
}

// ---- Archive ----------------------------------------------------------------

@(private)
transcript :: proc(s: ^store.Snapshot, ref: rs.Thread_Ref) -> string {
	id := ref
	out := strings.builder_make()
	roles := [rs.Role]string{.User = "User", .Bot = "Bot", .DroneRef = "DroneRef"}
	fmt.sbprintf(&out, "# Research conversation %s\n\nTopic: %s\n", string(id.bytes[:]), s.thread.topic)
	for t in s.turns {
		fmt.sbprintf(&out, "\n%s: %s\n", roles[t.role], t.text)
	}
	for t in s.turns {
		if t.role == .DroneRef {fmt.sbprintf(&out, "\nArtifact: %s\n", t.text)}
	}
	return strings.to_string(out)
}

@(private)
next_note_id :: proc(state: ^kn.State) -> u64 {
	top: u64
	for note in state.notes {top = max(top, u64(note.id))}
	for tomb in state.tombs {top = max(top, u64(tomb.id))}
	return top + 1
}

// Publish the frozen transcript once. Every attempt reads the knowledge store
// again before it publishes.
@(private)
ensure_archive :: proc(b: ^Binding, ref: rs.Thread_Ref, s: ^store.Snapshot) -> (note_id: u64, problem: string) {
	if s.thread.note_id != 0 {return s.thread.note_id, ""}
	failed :: "research archive failed"
	root := b.dirs[.Store].path
	dir := &b.dirs[.Knowledge]
	body := transcript(s, ref)
	defer delete(body)
	prepared, pok := redacted(body)
	if !pok {return 0, failed}
	defer delete(prepared)
	digest := ([32]u8)(kn.content_id_of(transmute([]u8)prepared))

	intent, found, ierr := store.archive_intent(root, b.owner, ref)
	if ierr != .None {return 0, load_problem(ierr)}
	if found && (intent.dir_dev != dir.device || intent.dir_ino != dir.ino) {return 0, UNBOUND}
	storage, why := kstore.open(dir.fd)
	if why != .None {return 0, failed}
	defer kstore.close(storage)
	state, swhy := kstore.snapshot(storage)
	if swhy != .None {return 0, failed}
	defer kn.state_release(&state)

	replace := !found
	if found {
		facts: rs.Archive_Facts
		if at := kn.find_note(&state, kn.Note_ID(intent.note_id)); at >= 0 {
			note := &state.notes[at]
			facts.live = true
			facts.match = note.category == .Chat_Log && note.library == CHAT_LIBRARY && note.notebook == CHAT_NOTEBOOK &&
				note.has_topic && note.topic == s.thread.topic && note.markdown == prepared
		}
		facts.tombstone = kn.find_tomb(&state, kn.Note_ID(intent.note_id)) >= 0
		switch rs.recover_archive(facts) {
		case .Publish:
		case .Record:
			if store.record_archive(root, b.owner, ref, intent.note_id) != .None {return 0, failed}
			return intent.note_id, ""
		case .Replace: replace = true
		case .Indeterminate: return 0, "research archive outcome is indeterminate"
		}
	}
	if replace {
		intent = {note_id = next_note_id(&state), dir_dev = dir.device, dir_ino = dir.ino, digest = digest}
		if store.put_archive_intent(root, b.owner, ref, s.thread.revision, intent) != .None {return 0, failed}
	}
	cut("after_archive_intent")
	result := kstore.ingest(storage, state.version, kn.System_Grant{trusted = true}, kn.Ingest{
		id = kn.Note_ID(intent.note_id), library = CHAT_LIBRARY, notebook = CHAT_NOTEBOOK,
		topic = s.thread.topic, category = .Chat_Log, markdown = body,
	})
	if result.reason != .None {return 0, failed}
	cut("after_archive_publish")
	if store.record_archive(root, b.owner, ref, intent.note_id) != .None {return 0, failed}
	return intent.note_id, ""
}

@(private)
close_thread :: proc(b: ^Binding, ref: rs.Thread_Ref) -> int {
	root := b.dirs[.Store].path
	id := ref
	s, err := store.load(root, b.owner, ref)
	if err != .None {return fail(load_problem(err))}
	defer store.snapshot_release(&s)
	run := Run{binding = b}
	if !request_start(&run, .Close, {"close", string(id.bytes[:])}) {return fail("research store failed")}
	note, problem := ensure_archive(b, ref, &s)
	if problem != "" {return request_failed(&run, problem)}
	body := fmt.tprintf("%d", note)
	json := fmt.tprintf(`{{"note_id":"%d"}}`, note)
	if store.commit_close(root, run.request, ref, now_ms(), {json = json, body = body}) != .None {
		return request_failed(&run, "research commit failed")
	}
	cut("after_close_commit")
	receipt: store.Receipt
	defer store.receipt_release(&receipt)
	if why := observe(&run, &receipt); why != "" {return fail(why)}
	return write_fd(1, receipt.body) && write_fd(1, "\n") ? 0 : 1
}

// ---- Promote ----------------------------------------------------------------

@(private)
board_facts :: proc(state: ^wb.State, intent: store.Promote_Intent, topic: wb.Topic_ID, title: string) -> rs.Board_Facts {
	f := rs.Board_Facts{version = state.version}
	at := wb.find_task(state, wb.Task_ID(intent.task_id))
	if at < 0 {return f}
	task := &state.tasks[at]
	f.present = true
	f.edit_version = task.edit_version
	f.revision = task.revision
	primary := wb.primary_index(task)
	f.content_match = task.topic == topic && task.kind == .Task && task.title == title &&
		primary >= 0 && u64(task.locations[primary].parent) == intent.parent
	return f
}

// Create the planned card, or adopt it when an earlier attempt already did.
@(private)
publish_card :: proc(b: ^Binding, ref: rs.Thread_Ref, topic: wb.Topic_ID, title: string, note: u64) -> (task: u64, problem: string) {
	failed :: "research promotion failed"
	root := b.dirs[.Store].path
	dir := &b.dirs[.Board]
	intent, found, ierr := store.promote_intent(root, b.owner, ref, title)
	if ierr != .None {return 0, load_problem(ierr)}
	if found && (intent.dir_dev != dir.device || intent.dir_ino != dir.ino) {return 0, UNBOUND}
	storage, why := board.open(dir.fd)
	if why != .None {return 0, failed}
	defer board.close(storage)
	for _ in 0 ..< 3 {
		state, swhy := board.snapshot(storage)
		if swhy != .None {return 0, failed}
		defer wb.state_release(&state)
		replace := !found
		if found {
			switch rs.recover_promotion(intent.board_version, board_facts(&state, intent, topic, title)) {
			case .Apply:
			case .Replace: replace = true
			case .Adopt: return intent.task_id, ""
			case .Corrupt: return 0, failed
			case .Indeterminate: return 0, "research promotion outcome is indeterminate"
			}
		}
		if replace {
			lookup, anchor := wb.topic_lookup(&state, topic)
			if lookup != .Anchored {return 0, "topic has no board item"}
			intent = {
				note_id = note, dir_dev = dir.device, dir_ino = dir.ino,
				parent = u64(anchor), board_version = state.version, task_id = state.next_task,
			}
			if store.put_promote_intent(root, b.owner, ref, title, intent) != .None {return 0, failed}
			found = true
		}
		cut("after_promote_intent")
		result := board.apply(storage, intent.board_version, wb.Create{topic = topic, kind = .Task, title = title, parent = wb.Task_ID(intent.parent)})
		// A stale version applied nothing. The next pass plans from a fresh read.
		if result.reason == .Stale_Version {continue}
		if result.reason != .None || u64(result.task) != intent.task_id {return 0, failed}
		cut("after_board_apply")
		return intent.task_id, ""
	}
	return 0, failed
}

@(private)
promote_receipt :: proc(run: ^Run) -> int {
	receipt: store.Receipt
	defer store.receipt_release(&receipt)
	if why := observe(run, &receipt); why != "" {return fail(why)}
	return write_fd(1, receipt.body) && write_fd(1, "\n") ? 0 : 1
}

@(private)
promote :: proc(b: ^Binding, ref: rs.Thread_Ref, title: string) -> int {
	root := b.dirs[.Store].path
	id := ref
	if !rs.title_valid(title) {return fail("invalid title")}
	s, err := store.load(root, b.owner, ref)
	if err != .None {return fail(load_problem(err))}
	defer store.snapshot_release(&s)
	topic, valid := rs.topic_normalize(s.thread.topic)
	if !valid {return fail("research store is corrupt")}
	link, linked, lerr := store.link_get(root, b.owner, ref, title)
	if lerr != .None {return fail(load_problem(lerr))}
	defer store.link_release(&link)
	run := Run{binding = b}
	parts := []string{"promote", string(id.bytes[:]), title}
	if rs.repeat_promotion(linked) {
		if !request_start(&run, .Promote, parts) {return fail("research store failed")}
		result := store.Result{json = fmt.tprintf(`{{"work_item_id":"%d"}}`, link.task_id), body = fmt.tprintf("%d", link.task_id)}
		if store.commit_repeat(root, run.request, ref, result) != .None {return request_failed(&run, "research commit failed")}
		return promote_receipt(&run)
	}
	// Refuse a topic without a board item before any effect.
	{
		storage, why := board.open(b.dirs[.Board].fd)
		if why != .None {return fail("research promotion failed")}
		defer board.close(storage)
		state, swhy := board.snapshot(storage)
		if swhy != .None {return fail("research promotion failed")}
		defer wb.state_release(&state)
		if lookup, _ := wb.topic_lookup(&state, topic); lookup != .Anchored {return fail("topic has no board item")}
	}
	if !request_start(&run, .Promote, parts) {return fail("research store failed")}
	note, problem := ensure_archive(b, ref, &s)
	if problem != "" {return request_failed(&run, problem)}
	task, card_problem := publish_card(b, ref, topic, title, note)
	if card_problem != "" {return request_failed(&run, card_problem)}
	topic_id := topic
	recorded := store.Link{
		owner = b.owner, thread = ref, title = title, note_id = note, task_id = task,
		handback_key = fmt.tprintf("research-promote:%s:%d", string(id.bytes[:]), task),
		handback_text = fmt.tprintf("[board:%d] %s", task, title),
		handback_topic = wb.topic_string(&topic_id),
	}
	result := store.Result{json = fmt.tprintf(`{{"work_item_id":"%d"}}`, task), body = fmt.tprintf("%d", task)}
	if store.commit_promotion(root, run.request, recorded, result) != .None {
		return request_failed(&run, "research commit failed")
	}
	cut("after_promote_commit")
	return promote_receipt(&run)
}

// ---- Entry ------------------------------------------------------------------

// tail is argv after "research". Usage is decided before the host binding is
// read, any store is opened or anything is dispatched.
// resolve supplies the configured claude-code model for ask. A nonzero exit
// means it has already reported why there is none.
process_main :: proc(tail: []string, resolve: proc() -> (model: string, exit: int)) -> int {
	posix.signal(.SIGPIPE, on_pipe)
	cmd, diag := parse(tail, context.temp_allocator)
	if diag != "" {return fail(diag, 2)}
	binding: Binding
	defer binding_release(&binding)
	if !binding_load(&binding, cmd.op) {return fail(UNBOUND)}

	ref: Maybe(rs.Thread_Ref)
	text := cmd.op == .Ask ? cmd.thread : Maybe(string)(cmd.argument)
	if value, ok := text.?; ok {
		parsed, valid := rs.thread_ref_parse(value)
		if !valid {return fail("invalid ThreadRef")}
		ref = parsed
	}
	thread_ref, _ := ref.?
	switch cmd.op {
	case .Show:
		return show(&binding, thread_ref, cmd.output.? or_else "text")
	case .Ask:
		model, refused := resolve()
		if refused != 0 {return refused}
		binding.model = model
		posix.signal(.SIGINT, on_signal)
		posix.signal(.SIGTERM, on_signal)
		return ask(&binding, cmd, ref)
	case .Close:
		return close_thread(&binding, thread_ref)
	case .Promote:
		return promote(&binding, thread_ref, cmd.title.? or_else "")
	}
	return 1
}
