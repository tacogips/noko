#+build darwin
package researchcli

// Foreground composition of the research command forms. Each mutating command binds
// a fresh request, performs its effects and renders only from a matching Done
// receipt read back from the store.

import kn "../knowledge"
import kstore "../knowledge/store"
import rs "../research"
import store "../research/store"
import wb "../workboard"
import board "../workboard/store"
import "core:crypto"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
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

when ODIN_TEST {
	// A test runs a rival writer at a named point. No product build has this.
	@(private, thread_local)
	rival: proc(point: string)
	// A test may arm the read barrier of the board handle it is given.
	@(private, thread_local)
	board_opened: proc(storage: ^board.Store)
}

// An ask receipt binds this version tag and the SHA-256 of the exact framed
// input, so an unredacted question is never stored.
@(private)
INPUT_VERSION :: "sha256-v1:"
@(private)
INPUT_DIGEST_BYTES :: len(INPUT_VERSION) + 64

// The store bounds the transcript by the knowledge limit. Redaction replaces at
// least 11 bytes ("sk-" and eight more) by REDACTED, so it never grows one.
#assert(rs.TRANSCRIPT_MAX == kn.MAX_MARKDOWN)
#assert(len(kn.REDACTED) <= 11)

@(private)
THREAD_FULL :: "research thread is full"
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
	thread:  rs.Thread_Ref,
	tracked: bool,
	id:      rs.Thread_Ref, // backing bytes of request.id
	digest:  [INPUT_DIGEST_BYTES]u8, // backing bytes of an ask's request.input
}

// The parts are framed with one NUL between them; an argument cannot hold one.
@(private)
input_digest :: proc(parts: []string, out: ^[INPUT_DIGEST_BYTES]u8) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	separator: [1]u8
	for part, i in parts {
		if i > 0 {sha2.update(&ctx, separator[:])}
		sha2.update(&ctx, transmute([]u8)part)
	}
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	n := copy(out[:], INPUT_VERSION)
	digits := "0123456789abcdef"
	for b in sum {
		out[n], out[n + 1] = digits[b >> 4], digits[b & 15]
		n += 2
	}
	return string(out[:])
}

@(private)
request_start :: proc(r: ^Run, op: store.Operation, parts: []string) -> bool {
	r.id = new_ref()
	input: string
	if op == .Ask {
		input = input_digest(parts, &r.digest)
	} else {
		joined, err := strings.join(parts, "\x00", context.temp_allocator)
		if err != nil {return false}
		input = joined
	}
	r.request = {id = string(r.id.bytes[:]), owner = r.binding.owner, op = op, input = input}
	return store.request_begin(r.binding.dirs[.Store].path, r.request) == .None
}

@(private)
request_failed :: proc(r: ^Run, message: string) -> int {
	root := r.binding.dirs[.Store].path
	if r.tracked {
		_ = store.fail_attempt(root, r.request, r.thread)
		return ask_error(r.binding, message)
	}
	_ = store.request_fail(root, r.request)
	return fail(message)
}

@(private)
receipt_matches :: proc(got: store.Receipt, q: store.Request) -> bool {
	return got.owner == q.owner && got.op == q.op && got.input == q.input
}

// Success exists only as a matching Done receipt. The executor has returned, so
// a Pending receipt means it stopped early.
@(private)
observe :: proc(r: ^Run, receipt: ^store.Receipt) -> string {
	got, err := store.receipt(r.binding.dirs[.Store].path, r.request.id)
	if err != .None {return "research receipt could not be read"}
	receipt^ = got
	switch rs.observe_receipt(got.status, receipt_matches(got, r.request), false) {
	case .Succeed: return ""
	case .Not_Found: return "inbox entry not found"
	case .Fail: return "research request failed"
	case .Wait, .Stopped: return "bot host stopped before inbox receipt"
	}
	return "research request failed"
}

// ---- Show -------------------------------------------------------------------

// Render one thread. o.failed marks output that did not fit.
@(private)
render_thread :: proc(o: ^Out, s: ^store.Snapshot, ref: rs.Thread_Ref, format: string) {
	id := ref
	if format == "text" {
		for t in s.turns {
			put(o, rs.ROLE_NAMES[t.role])
			put(o, ": ")
			put(o, t.text)
			put(o, "\n")
			for citation in t.cited {
				if rs.run_key_valid(citation) {
					put(o, citation)
					put(o, "\n")
				}
			}
		}
		return
	}
	stamp: [rs.RFC3339_BYTES]u8
	put(o, `{"thread_ref":`)
	json_string(o, string(id.bytes[:]))
	put(o, `,"topic":`)
	json_string(o, s.thread.topic)
	put(o, `,"status":`)
	json_string(o, rs.page_status(s.thread.status, s.thread.failed))
	put(o, `,"created_at":`)
	json_string(o, rs.rfc3339(s.thread.created_ms, &stamp))
	put(o, `,"closed_at":`)
	if s.thread.status == .Closed {
		json_string(o, rs.rfc3339(s.thread.closed_ms, &stamp))
	} else {
		put(o, "null")
	}
	put(o, `,"turns":[`)
	for t, i in s.turns {
		if i > 0 {put(o, ",")}
		digits: [32]u8
		put(o, `{"seq":`)
		put(o, strconv.write_uint(digits[:], t.seq, 10))
		put(o, `,"role":`)
		json_string(o, rs.ROLE_NAMES[t.role])
		put(o, `,"text":`)
		json_string(o, t.text)
		put(o, `,"cited_doc_keys":`)
		json_strings(o, t.cited)
		put(o, `,"drone_id":`)
		if t.drone == "" {
			put(o, "null")
		} else {
			json_string(o, t.drone)
		}
		put(o, "}")
	}
	put(o, "]}\n")
}

@(private)
show :: proc(b: ^Binding, ref: rs.Thread_Ref, format: string) -> int {
	s, err := store.load(b.dirs[.Store].path, b.owner, ref)
	if err != .None {return fail(load_problem(err))}
	defer store.snapshot_release(&s)
	out := out_make(context.allocator)
	defer out_release(&out)
	render_thread(&out, &s, ref, format)
	if out.failed {return fail("research output did not fit in memory")}
	return write_fd(1, out_string(&out)) ? 0 : 1
}

// ---- Ask --------------------------------------------------------------------

@(private)
question_valid :: proc(q: string) -> bool {
	return kn.utf8_clean(q, rs.MAX_TURN_BYTES * 4) && len(strings.trim_space(q)) > 0
}

// True when the receipt of this identity now binds another request.
@(private)
receipt_replaced :: proc(root: string, q: store.Request) -> bool {
	got, err := store.receipt(root, q.id)
	if err != .None {return false}
	defer store.receipt_release(&got)
	return got.status != .Missing && !receipt_matches(got, q)
}

// Render the reply and commit it with the turns. A reply that did not fit
// commits nothing.
@(private)
publish_answer :: proc(root: string, q: store.Request, commit: store.Ask_Commit, allocator: mem.Allocator, b: ^Binding = nil, topic: wb.Topic_ID = {}) -> (problem: string) {
	c := commit
	out := out_make(allocator)
	defer out_release(&out)
	put(&out, `{"thread_ref":`)
	json_string(&out, string(c.ref.bytes[:]))
	put(&out, `,"answer_markdown":`)
	json_string(&out, c.answer)
	put(&out, `,"citations":`)
	json_strings(&out, c.cited)
	put(&out, `,"drone_refs":`)
	json_strings(&out, c.drones)
	put(&out, "}")
	if out.failed {return "research answer did not fit in memory"}

	cut("before_ask_commit")
	result := store.Result{json = out_string(&out), body = c.answer}
	commit_error: store.Error
	if b != nil {
		if why := attempt_problem(b); why != "" {return why}
		if !policy_admit(b, topic) {return "research topic is not available"}
		if why := confirm_answer_run(b, topic); why != "" {return why}
		commit_error = store.commit_tracked_ask(root, q, c, result)
	} else {
		commit_error = store.commit_ask(root, q, c, result)
	}
	#partial switch commit_error {
	case .None: return ""
	case .Conflict: return receipt_replaced(root, q) ? "research request failed" : NOT_WRITABLE
	case .Full: return THREAD_FULL
	case .Cancelled: return "cancelled"
	case .Expired: return "research attempt expired"
	}
	return "research commit failed"
}

@(private)
ask :: proc(b: ^Binding, cmd: Command, ref: Maybe(rs.Thread_Ref), reader: rs.Run_Reader = nil) -> int {
	root := b.dirs[.Store].path
	topic: wb.Topic_ID
	if t, ok := cmd.topic.?; ok {
		normalized, valid := rs.topic_normalize(t)
		if !valid {return ask_error(b, "invalid topic")}
		topic = normalized
	}
	facts: rs.Thread_Facts
	existing, continuing := ref.?
	if continuing {
		s, err := store.load(root, b.owner, existing)
		if err != .None {return ask_error(b, load_problem(err))}
		defer store.snapshot_release(&s)
		stored, valid := rs.topic_normalize(s.thread.topic)
		if !valid {return ask_error(b, "research store is corrupt")}
		if cmd.topic == nil {topic = stored}
		facts = {
			owner = b.owner, topic = stored, status = s.thread.status, failed = s.thread.failed,
			archived = s.thread.note_id != 0, conflict = s.thread.pending, revision = s.thread.revision, last_seq = s.thread.last_seq,
			bytes = transcript_size(&s),
		}
		// The least any answer adds. The commit checks the exact batch.
		admission := rs.Admission{owner = b.owner, topic = topic, revision = facts.revision, width = 2, added = rs.transcript_turn_bytes(.Bot, 1)}
		switch rs.admit_append(facts, admission) {
		case .Admitted:
		case .Foreign: return ask_error(b, NOT_FOUND)
		case .Not_Writable, .Stale: return ask_error(b, NOT_WRITABLE)
		case .Overflow: return ask_error(b, THREAD_FULL)
		}
	} else if cmd.topic == nil {
		topic, _ = rs.topic_normalize(rs.GENERAL_TOPIC)
	}
	if cmd.run_id != 0 && len(cmd.argument) > rs.MAX_TURN_BYTES * 4 {return ask_error(b, "research turn exceeds 64 KiB")}
	if !question_valid(cmd.argument) {return ask_error(b, "invalid research question")}
	question, qok := redacted(cmd.argument)
	if !qok {return ask_error(b, "invalid research question")}
	defer delete(question)
	if len(question) > rs.MAX_TURN_BYTES {return ask_error(b, "research turn exceeds 64 KiB")}

	if !topic_active(b, topic) {return ask_error(b, "research topic is not available")}
	sources: []Source
	sok: bool
	run_source := Run_Source{reader = reader, id = cmd.run_id}
	defer delete(run_source.path)
	defer b.run = nil
	if cmd.run_id != 0 {
		path, found := env("NOKO_RESEARCH_RUN_GRANT")
		run_source.path = path
		if !found || !bind_dir(b, .Runs) {return ask_error(b, RUN_UNAVAILABLE)}
		sources, sok = gather_run(b, &run_source, topic)
		if !sok {return ask_error(b, RUN_UNAVAILABLE)}
		b.run = &run_source
	} else {
		general, _ := rs.topic_normalize(rs.GENERAL_TOPIC)
		general_allowed := topic_active(b, general)
		sources, sok = gather(b, topic, general_allowed, question)
		if !sok {return ask_error(b, "research retrieval failed")}
	}
	defer sources_release(sources)

	thread := existing
	if !continuing {thread = new_ref()}
	topic_name := wb.topic_string(&topic)
	run := Run{binding = b, id = new_ref(), thread = thread, tracked = true}
	key := string(run_source.key[:run_source.key_size])
	input: string
	if cmd.run_id != 0 {
		generation: [20]u8
		input = input_digest({"ask-run-v1", cmd.argument, topic_name, cmd.thread.? or_else "", key,
			strconv.write_uint(generation[:], run_source.generation, 10)}, &run.digest)
	} else {
		input = input_digest({"ask", cmd.argument, topic_name, cmd.thread.? or_else ""}, &run.digest)
	}
	run.request = {id = string(run.id.bytes[:]), owner = b.owner, op = .Ask, input = input}
	err := store.begin_attempt(root, run.request, thread, topic_name, facts.revision, !continuing, key)
	if err == .Conflict {return ask_error(b, NOT_WRITABLE)}
	if err != .None {return ask_error(b, "research store failed")}
	b.active = &run
	defer b.active = nil
	trail: Drone_Trail
	defer trail_release(&trail)
	answer, problem := answer_rounds(b, run.request.id, question, topic, sources, &trail)
	if problem != "" {return request_failed(&run, problem)}
	defer answer_release(&answer)
	text, tok := redacted(answer.markdown)
	if !tok {return request_failed(&run, "research agent returned an invalid answer")}
	defer delete(text)
	if len(text) > rs.MAX_TURN_BYTES {return request_failed(&run, "research turn exceeds 64 KiB")}
	problem = publish_answer(root, run.request, {
		ref = thread, topic = topic_name, create = !continuing, revision = facts.revision,
		question = question, answer = text, cited = answer.cited, drones = trail.ids[:trail.count], now_ms = now_ms(),
	}, context.allocator, b, topic)
	if problem != "" {return request_failed(&run, problem)}
	cut("after_ask_commit")

	receipt: store.Receipt
	defer store.receipt_release(&receipt)
	if why := observe(&run, &receipt); why != "" {return ask_error(b, why)}
	format := cmd.output.? or_else "text"
	if format == "text" {
		if !write_fd(2, "Thread: ") || !write_fd(2, receipt.thread) || !write_fd(2, "\n") {return 1}
		if !write_fd(1, receipt.body) || !write_fd(1, "\n") {return 1}
		if key != "" && (!write_fd(1, key) || !write_fd(1, "\n")) {return 1}
		return 0
	}
	return write_fd(1, receipt.json) && write_fd(1, "\n") ? 0 : 1
}

// ---- Archive ----------------------------------------------------------------

@(private)
write_transcript :: proc(t: ^rs.Transcript, s: ^store.Snapshot, ref: rs.Thread_Ref) {
	id := ref
	rs.transcript_header(t, string(id.bytes[:]), s.thread.topic)
	for turn in s.turns {
		rs.transcript_turn(t, turn.role, turn.text)
	}
	for turn in s.turns {
		if turn.role == .DroneRef {rs.transcript_artifact(t, turn.text)}
	}
}

@(private)
transcript_size :: proc(s: ^store.Snapshot) -> u64 {
	size := rs.transcript_header_bytes(len(s.thread.topic))
	for turn in s.turns {
		added := rs.transcript_turn_bytes(turn.role, len(turn.text))
		if !rs.transcript_fits(size, added) {return rs.TRANSCRIPT_MAX + 1}
		size += added
	}
	return size
}

@(private)
ARCHIVE_FAILED :: "research archive failed"

// The complete note in storage of exactly its size, owned by the caller. A note
// over the knowledge limit, which only history written before appends were
// bounded can reach, is refused before any storage is asked for.
@(private)
transcript :: proc(s: ^store.Snapshot, ref: rs.Thread_Ref, allocator := context.allocator) -> (body: string, problem: string) {
	size := transcript_size(s)
	if size > rs.TRANSCRIPT_MAX {return "", THREAD_FULL}
	out, err := make([]u8, int(size), allocator)
	if err != nil {return "", ARCHIVE_FAILED}
	filled := rs.Transcript{out = out}
	write_transcript(&filled, s, ref)
	return string(out), ""
}

@(private)
next_note_id :: proc(state: ^kn.State, limit: u64 = max(u64)) -> u64 {
	top: u64
	for note in state.notes {top = max(top, u64(note.id))}
	for tomb in state.tombs {top = max(top, u64(tomb.id))}
	return top < limit ? top + 1 : 0
}

// Attempts of one publication against rival writers, and the pause after a busy
// knowledge store.
@(private)
PUBLISH_ATTEMPTS :: 4
@(private)
BUSY_PAUSE :: 50 * time.Millisecond

// Publish the frozen transcript once and return the recorded note. Every attempt
// reads the intent and the knowledge store again, so a rival's publication is
// adopted instead of repeated. allocator owns the frozen transcript of one
// attempt.
//
// loaded is an optional history the caller already read and validated. The first
// attempt borrows it, and it is released and cleared after every attempt, so a
// retry reads a fresh one and two are never held together. The caller may release
// the cleared value again.
@(private)
ensure_archive :: proc(b: ^Binding, ref: rs.Thread_Ref, allocator := context.allocator, loaded: ^store.Snapshot = nil) -> (note_id: u64, problem: string) {
	own: store.Snapshot
	// lifetime: history is the caller's loaded or own, both outlive this call.
	history := loaded != nil ? loaded : &own
	for _ in 0 ..< PUBLISH_ATTEMPTS {
		if history.allocator.procedure == nil {
			s, lerr := store.load(b.dirs[.Store].path, b.owner, ref)
			if lerr != .None {return 0, load_problem(lerr)}
			history^ = s
		}
		note, again, why := archive_attempt(b, ref, history, allocator)
		store.snapshot_release(history)
		if !again {return note, why}
	}
	return 0, ARCHIVE_FAILED
}

// again: another writer moved the thread, the intent or the knowledge store. s is
// borrowed and may be older than the store: every write compares its revision or
// intent.
@(private)
archive_attempt :: proc(b: ^Binding, ref: rs.Thread_Ref, s: ^store.Snapshot, allocator: mem.Allocator) -> (note_id: u64, again: bool, problem: string) {
	failed :: ARCHIVE_FAILED
	root := b.dirs[.Store].path
	dir := &b.dirs[.Knowledge]
	when ODIN_TEST {
		if rival != nil {rival("archive_loaded")}
	}
	intent, found, ierr := store.ordinary_archive(root, b.owner, ref)
	if ierr == .Conflict {return 0, false, handover_problem(.Conflict)}
	if ierr != .None {return 0, false, load_problem(ierr)}
	if s.thread.note_id != 0 {return s.thread.note_id, false, ""}
	// Nothing is claimed or published from a transcript that is not complete.
	body, unfit := transcript(s, ref, allocator)
	if unfit != "" {return 0, false, unfit}
	defer delete(body, allocator)
	prepared, pok := redacted(body, allocator)
	if !pok {return 0, false, failed}
	defer delete(prepared, allocator)
	digest := ([32]u8)(kn.content_id_of(transmute([]u8)prepared))

	if found && (intent.dir_dev != dir.device || intent.dir_ino != dir.ino) {return 0, false, UNBOUND}
	// The intent freezes one transcript. Another one means a writer appended and
	// claimed after this load: publish nothing and read both again.
	if found && intent.digest != digest {return 0, true, ""}
	when ODIN_TEST {
		if rival != nil {rival("archive_intent_read")}
	}
	storage, why := kstore.open(dir.fd)
	if why != .None {return 0, false, failed}
	defer kstore.close(storage)
	state, swhy := kstore.snapshot(storage)
	if swhy != .None {return 0, false, failed}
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
			err := store.record_archive(root, b.owner, ref, intent)
			if err == .Conflict {return 0, true, ""}
			if err != .None {return 0, false, failed}
			return intent.note_id, false, ""
		case .Replace: replace = true
		case .Indeterminate: return 0, false, "research archive outcome is indeterminate"
		}
	}
	if replace {
		prior: Maybe(store.Archive_Intent)
		if found {prior = intent}
		intent = {note_id = next_note_id(&state), dir_dev = dir.device, dir_ino = dir.ino, digest = digest}
		err := store.put_archive_intent(root, b.owner, ref, s.thread.revision, prior, intent)
		if err == .Conflict {return 0, true, ""}
		if err != .None {return 0, false, failed}
	}
	cut("after_archive_intent")
	result := kstore.ingest(storage, state.version, kn.System_Grant{trusted = true}, kn.Ingest{
		id = kn.Note_ID(intent.note_id), library = CHAT_LIBRARY, notebook = CHAT_NOTEBOOK,
		topic = s.thread.topic, category = .Chat_Log, markdown = body,
	})
	#partial switch result.reason {
	case .None:
	case .Stale_Version, .Exists:
		return 0, true, ""
	case .Busy:
		time.sleep(BUSY_PAUSE)
		return 0, true, ""
	case:
		return 0, false, failed
	}
	cut("after_archive_publish")
	err := store.record_archive(root, b.owner, ref, intent)
	if err == .Conflict {return 0, true, ""}
	if err != .None {return 0, false, failed}
	return intent.note_id, false, ""
}

@(private)
close_thread :: proc(b: ^Binding, ref: rs.Thread_Ref) -> int {
	root := b.dirs[.Store].path
	id := ref
	// The whole history is validated before a receipt exists. The first archive
	// attempt borrows this read and releases it.
	history, err := store.load(root, b.owner, ref)
	if err != .None {return fail(load_problem(err))}
	defer store.snapshot_release(&history)
	if _, _, e := store.ordinary_archive(root, b.owner, ref); e != .None {
		if e == .Conflict {return fail(handover_problem(.Conflict))}
		return fail(load_problem(e))
	}
	run := Run{binding = b}
	if !request_start(&run, .Close, {"close", string(id.bytes[:])}) {return fail("research store failed")}
	note, problem := ensure_archive(b, ref, loaded = &history)
	if problem != "" {return request_failed(&run, problem)}
	body := fmt.tprintf("%d", note)
	json := fmt.tprintf(`{{"note_id":"%d"}}`, note)
	if store.commit_close(root, run.request, ref, note, now_ms(), {json = json, body = body}) != .None {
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

@(private)
Card :: struct {
	task:   u64,
	intent: Maybe(store.Promote_Intent), // nil: the link is already recorded
}

// Create the planned card, or adopt what an earlier or rival writer did. Each
// pass reads the link, the intent and the board again, and the board is changed
// only under an intent this writer read or claimed.
@(private)
publish_card :: proc(b: ^Binding, ref: rs.Thread_Ref, topic: wb.Topic_ID, title: string, note: u64) -> (card: Card, problem: string) {
	failed :: "research promotion failed"
	root := b.dirs[.Store].path
	dir := &b.dirs[.Board]
	storage, why := board.open(dir.fd)
	if why != .None {return {}, failed}
	defer board.close(storage)
	when ODIN_TEST {
		if board_opened != nil {board_opened(storage)}
	}
	for _ in 0 ..< PUBLISH_ATTEMPTS {
		link, linked, lerr := store.link_get(root, b.owner, ref, title)
		if lerr != .None {return {}, load_problem(lerr)}
		if linked {
			done := link.task_id
			store.link_release(&link)
			return {task = done}, ""
		}
		intent, found, ierr := store.promote_intent(root, b.owner, ref, title)
		if ierr != .None {return {}, load_problem(ierr)}
		if found && (intent.dir_dev != dir.device || intent.dir_ino != dir.ino) {return {}, UNBOUND}
		// An intent for another archived note is refused before any board write.
		if found && intent.note_id != note {return {}, failed}
		when ODIN_TEST {
			if rival != nil {rival("promote_intent_read")}
		}
		state, replaced, swhy := board.snapshot_or_replaced(storage)
		// A writer published while the board was read. Plan again from the link.
		if replaced {continue}
		if swhy != .None {return {}, failed}
		defer wb.state_release(&state)
		replace := !found
		if found {
			switch rs.recover_promotion(intent.board_version, board_facts(&state, intent, topic, title)) {
			case .Apply:
			case .Replace: replace = true
			case .Adopt: return {intent.task_id, intent}, ""
			case .Corrupt: return {}, failed
			case .Indeterminate: return {}, "research promotion outcome is indeterminate"
			}
		}
		if replace {
			lookup, anchor := wb.topic_lookup(&state, topic)
			if lookup != .Anchored {return {}, "topic has no board item"}
			prior: Maybe(store.Promote_Intent)
			if found {prior = intent}
			intent = {
				note_id = note, dir_dev = dir.device, dir_ino = dir.ino,
				parent = u64(anchor), board_version = state.version, task_id = state.next_task,
			}
			err := store.put_promote_intent(root, b.owner, ref, title, prior, intent)
			if err == .Conflict {continue}
			if err != .None {return {}, failed}
		}
		cut("after_promote_intent")
		result := board.apply(storage, intent.board_version, wb.Create{topic = topic, kind = .Task, title = title, parent = wb.Task_ID(intent.parent)})
		// A stale version applied nothing. The next pass plans from a fresh read.
		if result.reason == .Stale_Version {continue}
		if result.reason != .None || u64(result.task) != intent.task_id {return {}, failed}
		cut("after_board_apply")
		return {intent.task_id, intent}, ""
	}
	return {}, failed
}

// Link, hand-back and the Done receipt of one published card.
@(private)
record_promotion :: proc(b: ^Binding, q: store.Request, ref: rs.Thread_Ref, topic: wb.Topic_ID, title: string, note: u64, card: Card) -> store.Error {
	task := card.task
	id := ref
	topic_id := topic
	recorded := store.Link{
		owner = b.owner, thread = ref, title = title, note_id = note, task_id = task,
		handback_key = fmt.tprintf("research-promote:%s:%d", string(id.bytes[:]), task),
		handback_text = fmt.tprintf("[board:%d] %s", task, title),
		handback_topic = wb.topic_string(&topic_id),
	}
	result := store.Result{json = fmt.tprintf(`{{"work_item_id":"%d"}}`, task), body = fmt.tprintf("%d", task)}
	return store.commit_promotion(b.dirs[.Store].path, q, recorded, card.intent, result)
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
	// The whole history is validated before any receipt or effect. A fresh
	// promotion lends this read to its first archive attempt.
	history, err := store.load(root, b.owner, ref)
	if err != .None {return fail(load_problem(err))}
	defer store.snapshot_release(&history)
	topic, valid := rs.topic_normalize(history.thread.topic)
	if !valid {return fail("research store is corrupt")}
	if _, _, e := store.ordinary_archive(root, b.owner, ref); e != .None {
		if e == .Conflict {return fail(handover_problem(.Conflict))}
		return fail(load_problem(e))
	}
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
	note, problem := ensure_archive(b, ref, loaded = &history)
	if problem != "" {return request_failed(&run, problem)}
	card, card_problem := publish_card(b, ref, topic, title, note)
	if card_problem != "" {return request_failed(&run, card_problem)}
	if record_promotion(b, run.request, ref, topic, title, note, card) != .None {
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
process_main :: proc(tail: []string, resolve: proc(quiet: bool) -> (model: string, exit: int), reader: rs.Run_Reader = nil) -> int {
	posix.signal(.SIGPIPE, on_pipe)
	cmd: Command
	if len(tail) > 0 && tail[0] == "--tool" {
		if len(tail) != 1 {return tool_error("invalid_request")}
		decoded, problem := read_tool(context.temp_allocator)
		if problem != "" {return tool_error(problem)}
		cmd = decoded
	} else {
		parsed, diag := parse(tail, context.temp_allocator)
		if diag != "" {return fail(diag, 2)}
		cmd = parsed
	}
	binding := Binding{tool = cmd.tool, reading_run = cmd.run_id != 0}
	defer binding_release(&binding)
	if !binding_load(&binding, cmd.op) {return ask_error(&binding, UNBOUND)}
	if request, ok := cmd.page.?; ok {
		return list_page(binding.dirs[.Store], binding.owner, request)
	}

	ref: Maybe(rs.Thread_Ref)
	text := cmd.op == .Ask ? cmd.thread : Maybe(string)(cmd.argument)
	if value, ok := text.?; ok {
		parsed, valid := rs.thread_ref_parse(value)
		if !valid {return fail("invalid ThreadRef", binding.reading_run ? 2 : 1)}
		ref = parsed
	}
	thread_ref, _ := ref.?
	switch cmd.op {
	case .Show:
		return show(&binding, thread_ref, cmd.output.? or_else "text")
	case .Ask:
		configured, refused := resolve(cmd.tool || cmd.run_id != 0)
		if refused != 0 {
			if cmd.tool || cmd.run_id != 0 {return ask_error(&binding, UNBOUND)}
			return refused
		}
		defer delete(configured)
		binding.model = configured
		posix.signal(.SIGINT, on_signal)
		posix.signal(.SIGTERM, on_signal)
		return ask(&binding, cmd, ref, reader)
	case .Close:
		if selection, selected := cmd.sink.?; selected {return close_handover(&binding, thread_ref, selection)}
		return close_thread(&binding, thread_ref)
	case .Promote:
		return promote(&binding, thread_ref, cmd.title.? or_else "")
	case .Pending, .Cancel, .Remove:
		return control_main(&binding, cmd, thread_ref)
	}
	return 1
}
