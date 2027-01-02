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
import "core:encoding/json"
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
	root:      string, // owned by allocator, as is every bound path
	allocator: mem.Allocator,
	binding:   Binding,
	ref:       rs.Thread_Ref,
}

// Counts the fallible steps of one setup and fails the one numbered at; zero
// fails none.
@(private = "file")
Setup_Fault :: struct {
	at, n: int,
}

@(private = "file")
step_allowed :: proc(f: ^Setup_Fault) -> bool {
	f.n += 1
	return f.n != f.at
}

@(private = "file")
no_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(private = "file")
step_allocator :: proc(f: ^Setup_Fault, allocator: mem.Allocator) -> mem.Allocator {
	return step_allowed(f) ? allocator : mem.Allocator{no_memory, nil}
}

// Each resource is owned by f as soon as it exists. A failed setup releases all
// of them and leaves nothing for the caller to release.
@(private = "file")
build_fixture :: proc(f: ^Fixture, fault: ^Setup_Fault, allocator: mem.Allocator) -> bool {
	f^ = {allocator = allocator}
	f.binding.owner = OWNER
	for &d in f.binding.dirs {d.fd = -1}
	published := false
	defer if !published {discard(f)}
	// Creation of the root.
	if !step_allowed(fault) {return false}
	made, err := os.make_directory_temp("", "research-cli-*", allocator)
	if err != nil {return false}
	f.root = made
	names := [?]struct {
		which: Dir_Name,
		leaf:  string,
	}{{.Store, "store"}, {.Knowledge, "knowledge"}, {.Board, "board"}}
	for name in names {
		path, perr := strings.concatenate({made, "/", name.leaf}, step_allocator(fault, allocator))
		if perr != nil {return false}
		f.binding.dirs[name.which].path = path
		c, cerr := strings.clone_to_cstring(path, step_allocator(fault, context.temp_allocator))
		if cerr != nil {return false}
		if !step_allowed(fault) || posix.mkdir(c, {.IRUSR, .IWUSR, .IXUSR}) != .OK {return false}
		if !step_allowed(fault) {return false}
		fd := posix.open(c, {.DIRECTORY, .CLOEXEC}, {})
		if fd < 0 {return false}
		f.binding.dirs[name.which].fd = i32(fd)
		st: posix.stat_t
		if !step_allowed(fault) || posix.fstat(fd, &st) != .OK {return false}
		f.binding.dirs[name.which].device, f.binding.dirs[name.which].ino = u64(u32(st.st_dev)), u64(st.st_ino)
	}
	ref, ok := rs.thread_ref_parse(THREAD)
	if !ok {return false}
	f.ref = ref
	// The handoff.
	if !step_allowed(fault) || store.create_handoff(f.binding.dirs[.Store].path, OWNER, ref, "ops", "why", 1) != .None {return false}
	published = true
	return true
}

@(private = "file")
fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	fault: Setup_Fault
	return testing.expect(t, build_fixture(f, &fault, context.allocator))
}

@(private = "file")
discard :: proc(f: ^Fixture) {
	for &d in f.binding.dirs {
		if d.fd >= 0 {_ = posix.close(posix.FD(d.fd))}
		if d.path != "" {delete(d.path, f.allocator)}
		d = {fd = -1}
	}
	if f.root != "" {
		_ = os.remove_all(f.root)
		delete(f.root, f.allocator)
		f.root = ""
	}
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
	body, unfit := transcript(&s, f.ref)
	if !testing.expect_value(t, unfit, "") {return}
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
	note: u64
	problem: string
	{
		rival_test, rival_fixture, rival_runs = t, &f, 0
		defer rival_test = nil
		defer rival_fixture = nil
		defer rival = nil
		rival = rival_archives
		note, problem = ensure_archive(&f.binding, f.ref)
		rival = nil
	}
	testing.expect(t, rival == nil)
	testing.expect(t, rival_fixture == nil)
	testing.expect(t, rival_test == nil)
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
	note: u64
	problem: string
	{
		rival_test, rival_fixture, rival_runs, rival_version = t, &f, 0, 0
		defer rival_test = nil
		defer rival_fixture = nil
		defer rival = nil
		rival = rival_claims_new_answer
		store.full_loads = 0
		note, problem = ensure_archive(&f.binding, f.ref)
		rival = nil
	}
	testing.expect(t, rival == nil)
	testing.expect(t, rival_fixture == nil)
	testing.expect(t, rival_test == nil)
	// The stale attempt, the rival's own read and one fresh read.
	testing.expect_value(t, store.full_loads, 3)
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

	mine: u64
	{
		rival_test, rival_fixture, rival_runs, rival_task = t, &f, 0, 0
		defer rival_test = nil
		defer rival_fixture = nil
		defer rival = nil
		rival = rival_promotes
		mine = promote_steps(t, &f, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a52")
		rival = nil
	}
	testing.expect(t, rival == nil)
	testing.expect(t, rival_fixture == nil)
	testing.expect(t, rival_test == nil)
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
	promotion_under_replacement(t)
	free_all(context.temp_allocator)
}

// The board is replaced while one pass reads it: once, on every pass, and by an
// unsafe file. Needs -define:WORKBOARD_READ_BARRIER=true, which the research
// mesh gate sets.
@(private = "file")
promotion_under_replacement :: proc(t: ^testing.T) {
	when board.READ_BARRIER {
		for how in Board_Change {
			f: Fixture
			if !fixture(t, &f) {return}
			defer discard(&f)
			writer, why := board.open(f.binding.dirs[.Board].fd)
			if !testing.expect_value(t, why, wb.Reason.None) {return}
			defer board.close(writer)
			topic, _ := rs.topic_normalize("ops")
			if !testing.expect_value(t, board.apply(writer, 0, wb.Create{topic = topic, kind = .Task, title = "anchor"}).reason, wb.Reason.None) {return}
			note, problem := ensure_archive(&f.binding, f.ref)
			if !testing.expect_value(t, problem, "") {return}

			change = {how = how, writer = writer, image = fmt.ctprintf("%s/board.img", f.binding.dirs[.Board].path)}
			board_opened = arm_change
			rival = count_pass
			card, failure := publish_card(&f.binding, f.ref, topic, TITLE, note)
			board_opened, rival = nil, nil

			if how == .Once {
				testing.expect_value(t, failure, "")
				testing.expect(t, card.task != 0)
				testing.expect_value(t, change.passes, 2)
			} else {
				testing.expect_value(t, failure, "research promotion failed")
				testing.expect_value(t, card.task, u64(0))
				// An unsafe file is not retried.
				testing.expect_value(t, change.passes, how == .Always ? PUBLISH_ATTEMPTS : 1)
			}
			if how == .Unsafe {
				testing.expect(t, posix.chmod(change.image, transmute(posix.mode_t)u16(0o600)) == .OK)
			}
			after, awhy := board.snapshot(writer)
			if !testing.expect_value(t, awhy, wb.Reason.None) {return}
			defer wb.state_release(&after)
			cards := 0
			for task in after.tasks {
				if task.title == TITLE {cards += 1}
			}
			testing.expect_value(t, cards, how == .Once ? 1 : 0)
		}
	}
}

when board.READ_BARRIER {
	@(private = "file")
	Board_Change :: enum {Once, Always, Unsafe}

	// lifetime: writer and image live until publish_card returns, and the armed
	// handle belongs to that call.
	@(private = "file")
	Change :: struct {
		how:            Board_Change,
		writer, target: ^board.Store,
		image:          cstring,
		passes:         int,
	}

	@(private = "file", thread_local)
	change: Change

	@(private = "file")
	arm_change :: proc(storage: ^board.Store) {
		change.target = storage
		board.set_read_barrier(storage, change_board, nil)
	}

	@(private = "file")
	count_pass :: proc(point: string) {
		if point == "promote_intent_read" {change.passes += 1}
	}

	@(private = "file")
	change_board :: proc(_: rawptr) {
		if change.how == .Unsafe {
			posix.chmod(change.image, transmute(posix.mode_t)u16(0o644))
			return
		}
		state, why := board.snapshot(change.writer)
		if why != .None {return}
		version := state.version
		wb.state_release(&state)
		topic, _ := rs.topic_normalize("ops")
		board.apply(change.writer, version, wb.Create{topic = topic, kind = .Task, title = "bystander"})
		if change.how == .Always {board.set_read_barrier(change.target, change_board, nil)}
	}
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

@(private = "file")
open_descriptors :: proc() -> (n: int) {
	for fd in 0 ..< 512 {
		if posix.fcntl(posix.FD(fd), .GETFD) != -1 {n += 1}
	}
	return
}

@(test)
a_partly_built_fixture_unwinds :: proc(t: ^testing.T) {
	baseline := open_descriptors()
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	failures := 0
	complete := false
	for at in 1 ..< 64 {
		f: Fixture
		fault := Setup_Fault{at = at}
		ok := build_fixture(&f, &fault, mem.tracking_allocator(&track))
		if ok {
			testing.expect(t, fault.n < at, "a failed step was ignored")
			discard(&f)
			complete = true
		} else {
			failures += 1
		}
		testing.expect_value(t, open_descriptors(), baseline)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		if complete {break}
	}
	// The root, five steps for each of three directories and the handoff.
	testing.expect_value(t, failures, 17)
	testing.expect(t, complete)

	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	testing.expect_value(t, note_count(t, &f), 0)
	free_all(context.temp_allocator)
}

// A topic needs a task on the board before a card can be planned under it.
@(private = "file")
anchor_topic :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	topic, _ := rs.topic_normalize("ops")
	storage, why := board.open(f.binding.dirs[.Board].fd)
	if !testing.expect_value(t, why, wb.Reason.None) {return false}
	defer board.close(storage)
	state, swhy := board.snapshot(storage)
	if !testing.expect_value(t, swhy, wb.Reason.None) {return false}
	version := state.version
	wb.state_release(&state)
	made := board.apply(storage, version, wb.Create{topic = topic, kind = .Task, title = "anchor"})
	return testing.expect_value(t, made.reason, wb.Reason.None)
}

@(test)
close_and_promotion_read_the_history_once :: proc(t: ^testing.T) {
	closing: Fixture
	if !fixture(t, &closing) {return}
	defer discard(&closing)
	store.full_loads = 0
	testing.expect_value(t, close_thread(&closing.binding, closing.ref), 0)
	testing.expect_value(t, store.full_loads, 1)

	promoting: Fixture
	if !fixture(t, &promoting) {return}
	defer discard(&promoting)
	if !anchor_topic(t, &promoting) {return}
	store.full_loads = 0
	testing.expect_value(t, promote(&promoting.binding, promoting.ref, TITLE), 0)
	testing.expect_value(t, store.full_loads, 1)
	free_all(context.temp_allocator)
}

// Allows left allocations and checks that each block is freed with its size.
@(private = "file")
Sized :: struct {
	backing:          mem.Allocator,
	left, live, odd:  int,
	at:               [16]rawptr,
	size:             [16]int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Sized)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
		out, err := f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
		if err == nil && size > 0 {
			for &slot, i in f.at {
				if slot == nil {
					slot, f.size[i] = raw_data(out), size
					f.live += 1
					break
				}
			}
		}
		return out, err
	case .Free:
		if old != nil {
			found := false
			for &slot, i in f.at {
				if slot == old {
					found = f.size[i] == old_size
					slot = nil
					f.live -= 1
					break
				}
			}
			if !found {f.odd += 1}
		}
	case .Resize, .Resize_Non_Zeroed:
		return nil, .Mode_Not_Implemented
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
DRONE_ID :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b"

@(test)
the_frozen_transcript_is_exact_or_absent :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	root := f.binding.dirs[.Store].path
	HEADER :: "# Research conversation " + THREAD + "\n\nTopic: topic:ops\n"
	{
		s, err := store.load(root, OWNER, f.ref)
		if !testing.expect_value(t, err, store.Error.None) {return}
		defer store.snapshot_release(&s)
		sized := Sized{backing = context.allocator, left = 1}
		a := mem.Allocator{sized_proc, &sized}
		body, unfit := transcript(&s, f.ref, a)
		testing.expect_value(t, unfit, "")
		testing.expect_value(t, body, HEADER + "\nUser: why\n")
		delete(body, a)
		none, why := transcript(&s, f.ref, a)
		testing.expect(t, why == "research archive failed" && none == "")
		testing.expect_value(t, sized.live, 0)
		testing.expect_value(t, sized.odd, 0)
	}
	answer := strings.repeat("a", 4000, context.temp_allocator)
	q := store.Request{id = ASK_REQUEST, owner = OWNER, op = .Ask, input = "ask"}
	testing.expect_value(t, store.request_begin(root, q), store.Error.None)
	testing.expect_value(t, store.commit_ask(root, q,
		{ref = f.ref, topic = "topic:ops", question = "why", answer = answer, drones = []string{DRONE_ID}, now_ms = 2},
		{json = "{}", body = "x"}), store.Error.None)
	want := strings.concatenate({HEADER, "\nUser: why\n\nDroneRef: ", DRONE_ID, "\n\nBot: ", answer,
		"\n\nArtifact: ", DRONE_ID, "\n"}, context.temp_allocator)

	// The transcript and then its redacted copy fail in turn: no claim, no note.
	for limit in 0 ..< 2 {
		sized := Sized{backing = context.allocator, left = limit}
		note, problem := ensure_archive(&f.binding, f.ref, mem.Allocator{sized_proc, &sized})
		testing.expect_value(t, problem, "research archive failed")
		testing.expect_value(t, note, u64(0))
		testing.expect_value(t, sized.live, 0)
		testing.expect_value(t, sized.odd, 0)
		_, claimed, ierr := store.archive_intent(root, OWNER, f.ref)
		testing.expect(t, ierr == .None && !claimed)
		testing.expect_value(t, note_count(t, &f), 0)
	}
	sized := Sized{backing = context.allocator, left = 2}
	note, problem := ensure_archive(&f.binding, f.ref, mem.Allocator{sized_proc, &sized})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, note, u64(1))
	testing.expect_value(t, sized.live, 0)
	testing.expect_value(t, sized.odd, 0)
	storage, why := kstore.open(f.binding.dirs[.Knowledge].fd)
	if !testing.expect_value(t, why, kn.Reason.None) {return}
	defer kstore.close(storage)
	state, swhy := kstore.snapshot(storage)
	if !testing.expect_value(t, swhy, kn.Reason.None) {return}
	defer kn.state_release(&state)
	if testing.expect_value(t, len(state.notes), 1) {
		testing.expect(t, state.notes[0].markdown == want, "the note differs from the thread")
	}
	free_all(context.temp_allocator)
}

// Fails exactly the growth numbered fail_at; every later one succeeds.
@(private)
Nth :: struct {
	backing:    mem.Allocator,
	n, fail_at: int,
}

@(private)
nth_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Nth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > old_size {
			f.n += 1
			if f.n == f.fail_at {return nil, .Out_Of_Memory}
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
a_reply_that_did_not_fit_commits_nothing :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	root := f.binding.dirs[.Store].path
	q := store.Request{id = ASK_REQUEST, owner = OWNER, op = .Ask, input = "ask"}
	testing.expect_value(t, store.request_begin(root, q), store.Error.None)
	tail := strings.repeat("x", 300, context.temp_allocator)
	answer := strings.concatenate({"a\"b\\c\nd\te\rf\x01g ", tail}, context.temp_allocator)
	commit := store.Ask_Commit{ref = f.ref, topic = "topic:ops", question = "why", answer = answer,
		cited = []string{KEY_A, KEY_B}, drones = []string{DRONE_ID}, now_ms = 2}
	failures := 0
	published := false
	for at in 1 ..< 64 {
		failing := Nth{backing = context.allocator, fail_at = at}
		problem := publish_answer(root, q, commit, mem.Allocator{nth_proc, &failing})
		if problem == "" {
			testing.expect(t, failing.n < at, "a failed growth was ignored")
			published = true
			break
		}
		failures += 1
		testing.expect_value(t, problem, "research answer did not fit in memory")
		s, err := store.load(root, OWNER, f.ref)
		testing.expect_value(t, err, store.Error.None)
		testing.expect_value(t, s.thread.revision, u64(0))
		testing.expect_value(t, len(s.turns), 1)
		store.snapshot_release(&s)
		receipt, rerr := store.receipt(root, q.id)
		testing.expect(t, rerr == .None && receipt.status == .Pending)
		store.receipt_release(&receipt)
	}
	testing.expect(t, published && failures >= 3)

	// The literal encoding, written out by hand.
	want := strings.concatenate({
		`{"thread_ref":"`, THREAD, `","answer_markdown":"a\"b\\c\nd\te\rf\u0001g `, tail,
		`","citations":["`, KEY_A, `","`, KEY_B, `"],"drone_refs":["`, DRONE_ID, `"]}`,
	}, context.temp_allocator)
	receipt, rerr := store.receipt(root, q.id)
	testing.expect(t, rerr == .None && receipt.status == .Done)
	defer store.receipt_release(&receipt)
	testing.expect_value(t, receipt.json, want)
	testing.expect_value(t, receipt.body, answer)
	value, jerr := json.parse(transmute([]u8)receipt.json, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if !testing.expect(t, jerr == .None) {return}
	object, is_object := value.(json.Object)
	if !testing.expect(t, is_object) {return}
	testing.expect_value(t, len(object), 4)
	decoded_ref, _ := object["thread_ref"].(json.String)
	decoded_answer, _ := object["answer_markdown"].(json.String)
	testing.expect_value(t, string(decoded_ref), THREAD)
	testing.expect_value(t, string(decoded_answer), answer)
	cites, _ := object["citations"].(json.Array)
	if testing.expect_value(t, len(cites), 2) {
		first, _ := cites[0].(json.String)
		second, _ := cites[1].(json.String)
		testing.expect_value(t, string(first), KEY_A)
		testing.expect_value(t, string(second), KEY_B)
	}
	drones, _ := object["drone_refs"].(json.Array)
	if testing.expect_value(t, len(drones), 1) {
		drone, _ := drones[0].(json.String)
		testing.expect_value(t, string(drone), DRONE_ID)
	}

	// Rendering the thread reports a cut output the same way.
	s, err := store.load(root, OWNER, f.ref)
	if !testing.expect_value(t, err, store.Error.None) {return}
	defer store.snapshot_release(&s)
	for format in ([]string{"text", "json"}) {
		whole := out_make(context.allocator)
		defer out_release(&whole)
		render_thread(&whole, &s, f.ref, format)
		testing.expect(t, !whole.failed)
		cut_outputs := 0
		for at in 1 ..< 64 {
			failing := Nth{backing = context.allocator, fail_at = at}
			out := out_make(mem.Allocator{nth_proc, &failing})
			render_thread(&out, &s, f.ref, format)
			done := !out.failed
			if done {
				testing.expect(t, failing.n < at, "a failed growth was ignored")
				testing.expect_value(t, out_string(&out), out_string(&whole))
			} else {
				cut_outputs += 1
			}
			out_release(&out)
			if done {break}
		}
		testing.expect(t, cut_outputs > 0)
	}
	free_all(context.temp_allocator)
}

@(test)
the_transcript_bound_is_exact_through_close_and_promotion :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	if !anchor_topic(t, &f) {return}
	root := f.binding.dirs[.Store].path
	// The fixture holds 90 bytes: a 79 byte header and "User: why" in 11. Each
	// exchange adds 131072: 65528 and 65529 byte texts with 8 and 7 of framing.
	question := strings.repeat("q", 65536)
	defer delete(question)
	answer := strings.repeat("a", 65535)
	defer delete(answer)
	q := store.Request{id = ASK_REQUEST, owner = OWNER, op = .Ask, input = "ask"}
	for i in 0 ..< 127 {
		id := fmt.tprintf("0190a1b2-c3d4-4e5f-8a9b-%012d", i)
		filler := store.Request{id = id, owner = OWNER, op = .Ask, input = "ask"}
		testing.expect_value(t, store.request_begin(root, filler), store.Error.None)
		err := store.commit_ask(root, filler, {ref = f.ref, topic = "topic:ops", revision = u64(i),
			question = question[:65528], answer = answer[:65529], now_ms = 1}, {json = "{}", body = "x"})
		if !testing.expect_value(t, err, store.Error.None) {return}
	}
	// 130982 bytes remain: a 65536 byte question (65544), one drone (96) and a
	// 65335 byte answer (65342).
	testing.expect_value(t, store.request_begin(root, q), store.Error.None)
	commit := store.Ask_Commit{ref = f.ref, topic = "topic:ops", revision = 127, question = question,
		answer = answer[:65336], drones = []string{DRONE_ID}, now_ms = 2}
	testing.expect_value(t, publish_answer(root, q, commit, context.allocator), "research thread is full")
	{
		s, err := store.load(root, OWNER, f.ref)
		testing.expect_value(t, err, store.Error.None)
		testing.expect_value(t, s.thread.revision, u64(127))
		testing.expect_value(t, len(s.turns), 255)
		store.snapshot_release(&s)
		receipt, rerr := store.receipt(root, q.id)
		testing.expect(t, rerr == .None && receipt.status == .Pending)
		store.receipt_release(&receipt)
	}
	commit.answer = answer[:65335]
	testing.expect_value(t, publish_answer(root, q, commit, context.allocator), "")

	task := promote_steps(t, &f, CLOSE_A)
	testing.expect(t, task != 0)
	testing.expect_value(t, close_thread(&f.binding, f.ref), 0)
	storage, why := kstore.open(f.binding.dirs[.Knowledge].fd)
	if !testing.expect_value(t, why, kn.Reason.None) {return}
	defer kstore.close(storage)
	state, swhy := kstore.snapshot(storage)
	if !testing.expect_value(t, swhy, kn.Reason.None) {return}
	defer kn.state_release(&state)
	if testing.expect_value(t, len(state.notes), 1) {
		testing.expect_value(t, len(state.notes[0].markdown), 16 * 1024 * 1024)
	}
	free_all(context.temp_allocator)
}

// History written before appends were bounded, as a snapshot built in memory:
// 257 full turns, far over the knowledge limit. No store holds it; the CLI check
// in tests/research/check.py seeds a database one byte over the limit.
@(test)
an_oversized_legacy_history_allocates_no_transcript :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	body := strings.repeat("b", 65536)
	defer delete(body)
	turns := make([]store.Turn, 257)
	defer delete(turns)
	for &turn, i in turns {
		turn = {seq = u64(i), role = i % 2 == 0 ? .User : .Bot, text = body}
	}
	s := store.Snapshot{thread = {topic = "topic:ops"}, turns = turns}
	sized := Sized{backing = context.allocator, left = 8}
	none, why := transcript(&s, f.ref, mem.Allocator{sized_proc, &sized})
	testing.expect_value(t, why, "research thread is full")
	testing.expect_value(t, none, "")
	// Nothing was asked for: all eight allocations are still allowed.
	testing.expect_value(t, sized.left, 8)
	testing.expect_value(t, sized.live, 0)
}
