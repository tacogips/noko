#+test
#+build darwin
package researchcli

// Receipt binding, rival publications and failed allocations of one answer,
// over private stores. A rival runs at a named point of the production code.

import kn "../knowledge"
import kstore "../knowledge/store"
import rs "../research"
import store "../research/store"
import wb "../workboard"
import board "../workboard/store"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
OWNER :: u64(7)
@(private = "file")
THREAD :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a50"
@(private = "file")
TITLE :: "promoted card"

@(private = "file")
Fixture :: struct {
	root:    string, // owned
	binding: Binding,
	ref:     rs.Thread_Ref,
}

@(private = "file")
fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	made, err := os.make_directory_temp("", "research-cli-*", context.allocator)
	if !testing.expect(t, err == nil) {return false}
	f.root = made
	f.binding.owner = OWNER
	for &d in f.binding.dirs {d.fd = -1}
	names := [?]struct {
		which: Dir_Name,
		leaf:  string,
	}{{.Store, "store"}, {.Knowledge, "knowledge"}, {.Board, "board"}}
	for name in names {
		path := strings.concatenate({made, "/", name.leaf}, context.temp_allocator)
		c := strings.clone_to_cstring(path, context.temp_allocator)
		if !testing.expect(t, posix.mkdir(c, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return false}
		fd := posix.open(c, {.DIRECTORY, .CLOEXEC}, {})
		st: posix.stat_t
		if !testing.expect(t, fd >= 0 && posix.fstat(fd, &st) == .OK) {return false}
		f.binding.dirs[name.which] = Dir{path = path, fd = i32(fd), device = u64(u32(st.st_dev)), ino = u64(st.st_ino)}
	}
	ref, ok := rs.thread_ref_parse(THREAD)
	f.ref = ref
	return testing.expect(t, ok) &&
		testing.expect_value(t, store.create_handoff(f.binding.dirs[.Store].path, OWNER, ref, "ops", "why", 1), store.Error.None)
}

@(private = "file")
discard :: proc(f: ^Fixture) {
	for d in f.binding.dirs {
		if d.fd >= 0 {_ = posix.close(posix.FD(d.fd))}
	}
	_ = os.remove_all(f.root)
	delete(f.root)
}

@(private = "file")
note_count :: proc(t: ^testing.T, f: ^Fixture) -> int {
	s, why := kstore.open(f.binding.dirs[.Knowledge].fd)
	if !testing.expect_value(t, why, kn.Reason.None) {return -1}
	defer kstore.close(s)
	state, swhy := kstore.snapshot(s)
	if !testing.expect_value(t, swhy, kn.Reason.None) {return -1}
	defer kn.state_release(&state)
	return len(state.notes)
}

@(private = "file")
rival_test: ^testing.T
@(private = "file")
rival_fixture: ^Fixture
@(private = "file")
rival_runs: int
@(private = "file")
rival_task: u64

// The other writer up to its publication: it claims the intent and ingests the
// transcript, and has not recorded yet.
@(private = "file")
rival_archives :: proc(point: string) {
	if point != "archive_intent_read" || rival_runs != 0 {return}
	rival_runs += 1
	t, f := rival_test, rival_fixture
	root := f.binding.dirs[.Store].path
	s, err := store.load(root, OWNER, f.ref)
	if !testing.expect_value(t, err, store.Error.None) {return}
	defer store.snapshot_release(&s)
	body := transcript(&s, f.ref)
	defer delete(body)
	dir := &f.binding.dirs[.Knowledge]
	intent := store.Archive_Intent{note_id = 1, dir_dev = dir.device, dir_ino = dir.ino,
		digest = ([32]u8)(kn.content_id_of(transmute([]u8)body))}
	testing.expect_value(t, store.put_archive_intent(root, OWNER, f.ref, s.thread.revision, nil, intent), store.Error.None)
	storage, why := kstore.open(dir.fd)
	if !testing.expect_value(t, why, kn.Reason.None) {return}
	defer kstore.close(storage)
	state, swhy := kstore.snapshot(storage)
	if !testing.expect_value(t, swhy, kn.Reason.None) {return}
	defer kn.state_release(&state)
	result := kstore.ingest(storage, state.version, kn.System_Grant{trusted = true}, kn.Ingest{
		id = 1, library = CHAT_LIBRARY, notebook = CHAT_NOTEBOOK, topic = s.thread.topic, category = .Chat_Log, markdown = body,
	})
	testing.expect_value(t, result.reason, kn.Reason.None)
}

@(test)
a_rival_archive_is_adopted_and_publishes_one_note :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	rival_test, rival_fixture, rival_runs = t, &f, 0
	rival = rival_archives
	note, problem := ensure_archive(&f.binding, f.ref)
	rival = nil
	testing.expect_value(t, rival_runs, 1)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, note, u64(1))
	testing.expect_value(t, note_count(t, &f), 1)
	root := f.binding.dirs[.Store].path
	// The rival resumes: recording the same note succeeds, another is refused.
	testing.expect_value(t, store.record_archive(root, OWNER, f.ref, {note_id = 1}), store.Error.None)
	testing.expect_value(t, store.record_archive(root, OWNER, f.ref, {note_id = 2}), store.Error.Conflict)
	_, pending, ierr := store.archive_intent(root, OWNER, f.ref)
	testing.expect(t, ierr == .None && !pending)
	free_all(context.temp_allocator)
}

@(private = "file")
ASK_REQUEST :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a61"
@(private = "file")
CLOSE_B :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a62"
@(private = "file")
CLOSE_A :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a63"
// The frozen transcript after the fixture's question was answered.
@(private = "file")
ANSWERED :: "# Research conversation " + THREAD + "\n\nTopic: topic:ops\n\nUser: why\n\nBot: because\n"
// The knowledge version writer A read before it paused.
@(private = "file")
rival_version: u64

@(private = "file")
close_request :: proc(id: string) -> store.Request {
	return {id = id, owner = OWNER, op = .Close, input = "close"}
}

// After B loaded the unanswered thread: an ask commits its answer, then writer A
// claims the new transcript and pauses before its ingest.
@(private = "file")
rival_claims_new_answer :: proc(point: string) {
	if point != "archive_loaded" || rival_runs != 0 {return}
	rival_runs += 1
	t, f := rival_test, rival_fixture
	root := f.binding.dirs[.Store].path
	ask := store.Request{id = ASK_REQUEST, owner = OWNER, op = .Ask, input = "ask"}
	testing.expect_value(t, store.request_begin(root, ask), store.Error.None)
	testing.expect_value(t, store.commit_ask(root, ask,
		{ref = f.ref, topic = "topic:ops", question = "why", answer = "because", now_ms = 2},
		{json = "{}", body = "because"}), store.Error.None)
	testing.expect_value(t, store.request_begin(root, close_request(CLOSE_A)), store.Error.None)
	s, err := store.load(root, OWNER, f.ref)
	if !testing.expect_value(t, err, store.Error.None) {return}
	defer store.snapshot_release(&s)
	dir := &f.binding.dirs[.Knowledge]
	intent := store.Archive_Intent{note_id = 1, dir_dev = dir.device, dir_ino = dir.ino,
		digest = ([32]u8)(kn.content_id_of(transmute([]u8)string(ANSWERED)))}
	testing.expect_value(t, store.put_archive_intent(root, OWNER, f.ref, s.thread.revision, nil, intent), store.Error.None)
	storage, why := kstore.open(dir.fd)
	if !testing.expect_value(t, why, kn.Reason.None) {return}
	defer kstore.close(storage)
	state, swhy := kstore.snapshot(storage)
	if !testing.expect_value(t, swhy, kn.Reason.None) {return}
	rival_version = state.version
	kn.state_release(&state)
}

@(test)
an_archive_claimed_after_the_load_publishes_the_new_transcript :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	root := f.binding.dirs[.Store].path
	testing.expect_value(t, store.request_begin(root, close_request(CLOSE_B)), store.Error.None)
	rival_test, rival_fixture, rival_runs, rival_version = t, &f, 0, 0
	rival = rival_claims_new_answer
	note, problem := ensure_archive(&f.binding, f.ref)
	rival = nil
	testing.expect_value(t, rival_runs, 1)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, note, u64(1))
	testing.expect_value(t, store.commit_close(root, close_request(CLOSE_B), f.ref, note, 10, {json = "{}", body = "1"}), store.Error.None)

	// A resumes: its ingest is stale, and its retry reads the recorded note.
	{
		storage, why := kstore.open(f.binding.dirs[.Knowledge].fd)
		if !testing.expect_value(t, why, kn.Reason.None) {return}
		defer kstore.close(storage)
		result := kstore.ingest(storage, rival_version, kn.System_Grant{trusted = true}, kn.Ingest{
			id = 1, library = CHAT_LIBRARY, notebook = CHAT_NOTEBOOK, topic = "topic:ops", category = .Chat_Log, markdown = ANSWERED,
		})
		testing.expect_value(t, result.reason, kn.Reason.Stale_Version)
		state, swhy := kstore.snapshot(storage)
		if !testing.expect_value(t, swhy, kn.Reason.None) {return}
		defer kn.state_release(&state)
		if testing.expect_value(t, len(state.notes), 1) {
			testing.expect_value(t, state.notes[0].id, kn.Note_ID(1))
			testing.expect_value(t, state.notes[0].category, kn.Category.Chat_Log)
			testing.expect_value(t, state.notes[0].markdown, ANSWERED)
		}
	}
	again, why := ensure_archive(&f.binding, f.ref)
	testing.expect_value(t, why, "")
	testing.expect_value(t, again, u64(1))
	testing.expect_value(t, store.commit_close(root, close_request(CLOSE_A), f.ref, again, 20, {json = "{}", body = "1"}), store.Error.None)

	for id in ([]string{CLOSE_A, CLOSE_B}) {
		receipt, err := store.receipt(root, id)
		testing.expect(t, err == .None && receipt.status == .Done)
		testing.expect_value(t, receipt.thread, THREAD)
		testing.expect_value(t, receipt.body, "1")
		store.receipt_release(&receipt)
	}
	s, err := store.load(root, OWNER, f.ref)
	testing.expect_value(t, err, store.Error.None)
	testing.expect_value(t, s.thread.note_id, u64(1))
	testing.expect_value(t, s.thread.closed_ms, i64(10))
	testing.expect(t, !s.thread.pending)
	store.snapshot_release(&s)
	hooked, found, herr := store.close_hook(root, OWNER, f.ref)
	testing.expect(t, herr == .None && found && hooked == 1)
	free_all(context.temp_allocator)
}

@(private = "file")
rival_counts_loads :: proc(point: string) {
	if point == "archive_loaded" {rival_runs += 1}
}

@(test)
an_intent_for_another_transcript_publishes_nothing :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	root := f.binding.dirs[.Store].path
	dir := &f.binding.dirs[.Knowledge]
	// No transcript has an all zero digest.
	wrong := store.Archive_Intent{note_id = 1, dir_dev = dir.device, dir_ino = dir.ino}
	testing.expect_value(t, store.put_archive_intent(root, OWNER, f.ref, 0, nil, wrong), store.Error.None)
	rival_runs = 0
	rival = rival_counts_loads
	note, problem := ensure_archive(&f.binding, f.ref)
	rival = nil
	testing.expect_value(t, rival_runs, PUBLISH_ATTEMPTS)
	testing.expect_value(t, problem, "research archive failed")
	testing.expect_value(t, note, u64(0))
	testing.expect_value(t, note_count(t, &f), 0)
	kept, found, ierr := store.archive_intent(root, OWNER, f.ref)
	testing.expect(t, ierr == .None && found && kept == wrong)
	free_all(context.temp_allocator)
}

// What promote does between request_start and the receipt.
@(private = "file")
promote_steps :: proc(t: ^testing.T, f: ^Fixture, request: string) -> (task: u64) {
	root := f.binding.dirs[.Store].path
	q := store.Request{id = request, owner = OWNER, op = .Promote, input = "promote"}
	testing.expect_value(t, store.request_begin(root, q), store.Error.None)
	note, problem := ensure_archive(&f.binding, f.ref)
	if !testing.expect_value(t, problem, "") {return}
	topic, _ := rs.topic_normalize("ops")
	card, why := publish_card(&f.binding, f.ref, topic, TITLE, note)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, record_promotion(&f.binding, q, f.ref, topic, TITLE, note, card), store.Error.None)
	return card.task
}

// The other writer finishes its whole promotion after this one missed both the
// link and the intent.
@(private = "file")
rival_promotes :: proc(point: string) {
	if point != "promote_intent_read" || rival_runs != 0 {return}
	rival_runs += 1
	rival = nil
	rival_task = promote_steps(rival_test, rival_fixture, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a51")
}

@(test)
a_rival_promotion_publishes_one_card :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	topic, _ := rs.topic_normalize("ops")
	storage, why := board.open(f.binding.dirs[.Board].fd)
	if !testing.expect_value(t, why, wb.Reason.None) {return}
	defer board.close(storage)
	state, swhy := board.snapshot(storage)
	if !testing.expect_value(t, swhy, wb.Reason.None) {return}
	version := state.version
	wb.state_release(&state)
	made := board.apply(storage, version, wb.Create{topic = topic, kind = .Task, title = "anchor"})
	testing.expect_value(t, made.reason, wb.Reason.None)

	rival_test, rival_fixture, rival_runs, rival_task = t, &f, 0, 0
	rival = rival_promotes
	mine := promote_steps(t, &f, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a52")
	rival = nil
	testing.expect_value(t, rival_runs, 1)
	testing.expect(t, mine != 0 && mine == rival_task)

	after, awhy := board.snapshot(storage)
	if !testing.expect_value(t, awhy, wb.Reason.None) {return}
	defer wb.state_release(&after)
	cards := 0
	for task in after.tasks {
		if task.title == TITLE {cards += 1}
	}
	testing.expect_value(t, cards, 1)
	root := f.binding.dirs[.Store].path
	link, linked, lerr := store.link_get(root, OWNER, f.ref, TITLE)
	testing.expect(t, lerr == .None && linked)
	testing.expect_value(t, link.task_id, mine)
	testing.expect_value(t, link.note_id, u64(1))
	testing.expect_value(t, link.handback_key, fmt.tprintf("research-promote:%s:%d", THREAD, mine))
	testing.expect_value(t, link.handback_text, fmt.tprintf("[board:%d] promoted card", mine))
	testing.expect_value(t, link.handback_topic, "topic:ops")
	store.link_release(&link)
	for id in ([]string{"0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a51", "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a52"}) {
		receipt, rerr := store.receipt(root, id)
		testing.expect(t, rerr == .None && receipt.status == .Done)
		testing.expect_value(t, receipt.thread, THREAD)
		testing.expect_value(t, receipt.body, fmt.tprintf("%d", mine))
		store.receipt_release(&receipt)
	}
	s, serr := store.load(root, OWNER, f.ref)
	testing.expect_value(t, serr, store.Error.None)
	testing.expect_value(t, s.thread.note_id, u64(1))
	testing.expect(t, !s.thread.pending)
	store.snapshot_release(&s)
	_, pending, ierr := store.promote_intent(root, OWNER, f.ref, TITLE)
	testing.expect(t, ierr == .None && !pending)
	testing.expect_value(t, note_count(t, &f), 1)
	free_all(context.temp_allocator)
}

@(test)
an_ask_receipt_binds_a_digest_and_not_the_question :: proc(t: ^testing.T) {
	a, b: [INPUT_DIGEST_BYTES]u8
	// Both questions redact to the same text and still bind differently.
	first := input_digest({"ask", "key sk-aaaaaaaa11111111", "topic:ops", ""}, &a)
	second := input_digest({"ask", "key sk-bbbbbbbb22222222", "topic:ops", ""}, &b)
	testing.expect(t, first != second)
	testing.expect(t, strings.has_prefix(first, "sha256-v1:"))
	testing.expect_value(t, len(first), 74)
	testing.expect(t, !strings.contains(first, "sk-"))
	// The parts are framed by one NUL, so moving a boundary changes the digest.
	c, d: [INPUT_DIGEST_BYTES]u8
	testing.expect_value(t, input_digest({"a", "b"}, &c), input_digest({"a\x00b"}, &d))
	testing.expect(t, input_digest({"a", "b"}, &c) != input_digest({"ab"}, &d))

	q := store.Request{owner = OWNER, op = .Ask, input = first}
	got := store.Receipt{owner = OWNER, op = .Ask, input = first}
	testing.expect(t, receipt_matches(got, q))
	got.input = second
	testing.expect(t, !receipt_matches(got, q))
}

@(private = "file")
Failing :: struct {
	backing:    mem.Allocator,
	left, live: int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size > 0 {
			if f.left == 0 {return nil, .Out_Of_Memory}
			f.left -= 1
			f.live += 1
		}
	case .Resize, .Resize_Non_Zeroed:
		if size > old_size {
			if f.left == 0 {return nil, .Out_Of_Memory}
			f.left -= 1
			if old == nil {f.live += 1}
		}
	case .Free:
		if old != nil {f.live -= 1}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
KEY_A :: "note:00000000000000000001"
@(private = "file")
KEY_B :: "item:00000000000000000002"

// One commit under a temporary allocator that fails after limit allocations. The
// attempt's arena reclaims whatever a failed commit leaves behind. allocated
// counts the allocations that succeeded.
@(private = "file")
injected_commit :: proc(t: ^testing.T, root: string, q: store.Request, commit: store.Ask_Commit, limit: int) -> (err: store.Error, allocated: int, ran: bool) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	f := Failing{backing = virtual.arena_allocator(&arena), left = limit}
	held := context.temp_allocator
	context.temp_allocator = mem.Allocator{failing_proc, &f}
	err = store.commit_ask(root, q, commit, {json = "{}", body = "both"})
	context.temp_allocator = held
	return err, f.live, true
}

@(test)
a_failed_allocation_never_publishes_an_altered_answer :: proc(t: ^testing.T) {
	sources := []Source{{key = KEY_A}, {key = KEY_B}}
	reply := `{"answer_markdown":"both","cited_doc_keys":["` + KEY_A + `","` + KEY_B + `"],"needs_research_drone":false,"research_plan":""}`
	decoded := false
	for limit in 0 ..< 128 {
		f := Failing{backing = context.allocator, left = limit}
		out, plan, problem := decode_answer(reply, sources, mem.Allocator{failing_proc, &f})
		testing.expect_value(t, plan, "")
		if problem == "" {
			decoded = true
			testing.expect_value(t, out.markdown, "both")
			if testing.expect_value(t, len(out.cited), 2) {
				testing.expect_value(t, out.cited[0], KEY_A)
				testing.expect_value(t, out.cited[1], KEY_B)
			}
			answer_release(&out)
		} else {
			testing.expect_value(t, out.markdown, "")
			testing.expect_value(t, len(out.cited), 0)
		}
		testing.expect_value(t, f.live, 0)
		if decoded {break}
	}
	testing.expect(t, decoded)
	_, _, unknown := decode_answer(reply, sources[:1])
	testing.expect_value(t, unknown, "answer cites a document outside retrieved sources")

	// The commit: its temporary allocations fail one by one and publish nothing.
	fx: Fixture
	if !fixture(t, &fx) {return}
	defer discard(&fx)
	root := fx.binding.dirs[.Store].path
	q := store.Request{id = "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a53", owner = OWNER, op = .Ask, input = "ask"}
	testing.expect_value(t, store.request_begin(root, q), store.Error.None)
	commit := store.Ask_Commit{ref = fx.ref, topic = "topic:ops", revision = 0, question = "why", answer = "both",
		cited = []string{KEY_A, KEY_B}, now_ms = 2}
	join_failed, later_failures, committed := false, 0, false
	for limit in 0 ..< 64 {
		err, allocated, ran := injected_commit(t, root, q, commit, limit)
		if !ran {return}
		if err == .None {
			committed = true
			break
		}
		// The join of the cited keys allocates first. Nothing allocated: it failed.
		if allocated == 0 {join_failed = true} else {later_failures += 1}
		testing.expect_value(t, err, store.Error.Resource)
		s, lerr := store.load(root, OWNER, fx.ref)
		testing.expect_value(t, lerr, store.Error.None)
		testing.expect_value(t, s.thread.revision, u64(0))
		if testing.expect_value(t, len(s.turns), 1) {testing.expect_value(t, s.turns[0].text, "why")}
		store.snapshot_release(&s)
		receipt, rerr := store.receipt(root, q.id)
		testing.expect(t, rerr == .None && receipt.status == .Pending)
		store.receipt_release(&receipt)
	}
	testing.expect(t, join_failed && later_failures > 0 && committed)
	receipt, rerr := store.receipt(root, q.id)
	testing.expect(t, rerr == .None && receipt.status == .Done)
	store.receipt_release(&receipt)
	s, err := store.load(root, OWNER, fx.ref)
	testing.expect_value(t, err, store.Error.None)
	defer store.snapshot_release(&s)
	if testing.expect_value(t, len(s.turns), 2) && testing.expect_value(t, len(s.turns[1].cited), 2) {
		testing.expect_value(t, s.turns[0].text, "why")
		testing.expect_value(t, s.turns[1].cited[0], KEY_A)
		testing.expect_value(t, s.turns[1].cited[1], KEY_B)
		testing.expect_value(t, s.turns[1].text, "both")
	}
	free_all(context.temp_allocator)
}
