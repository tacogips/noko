#+test
package researchstore

import rs ".."
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Public UUID constants of this test only.
@(private = "file")
DRONE_A :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b"
@(private = "file")
DRONE_B :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5c"
@(private = "file")
DRONE_C :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5d"
@(private = "file")
OWNER :: u64(7)

// A private mode 0700 folder, as open_conn requires.
@(private = "file")
folder :: proc(t: ^testing.T) -> string {
	made, err := os.make_directory_temp("", "research-store-*", context.allocator)
	testing.expect(t, err == nil)
	name := strings.clone_to_cstring(made, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	return made
}

@(private = "file")
discard :: proc(root: string) {
	_ = os.remove_all(root)
	delete(root)
}

@(private = "file")
ref_of :: proc(t: ^testing.T, text: string) -> rs.Thread_Ref {
	ref, ok := rs.thread_ref_parse(text)
	testing.expect(t, ok)
	return ref
}

@(private = "file")
ask_request :: proc(id: string) -> Request {
	return {id = id, owner = OWNER, op = .Ask, input = "ask"}
}

@(test)
drone_turns_commit_between_question_and_answer :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	ids := []string{DRONE_A, DRONE_B}

	// A new thread.
	ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a01")
	q := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a11")
	testing.expect_value(t, request_begin(root, q), Error.None)
	committed := commit_ask(root, q, {
		ref = ref, topic = "topic:ops", create = true, question = "why", answer = "because",
		drones = ids, now_ms = 1,
	}, {json = "{}", body = "because"})
	testing.expect_value(t, committed, Error.None)
	s, err := load(root, OWNER, ref)
	testing.expect_value(t, err, Error.None)
	defer snapshot_release(&s)
	testing.expect_value(t, len(s.turns), 4)
	if len(s.turns) == 4 {
		roles := [4]rs.Role{.User, .DroneRef, .DroneRef, .Bot}
		texts := [4]string{"why", DRONE_A, DRONE_B, "because"}
		drones := [4]string{"", DRONE_A, DRONE_B, ""}
		for turn, i in s.turns {
			testing.expect_value(t, turn.seq, u64(i))
			testing.expect_value(t, turn.role, roles[i])
			testing.expect_value(t, turn.text, texts[i])
			testing.expect_value(t, turn.drone, drones[i])
		}
	}

	// A pending question is not stored twice.
	pending := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a02")
	testing.expect_value(t, create_handoff(root, OWNER, pending, "topic:ops", "why", 1), Error.None)
	p := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a12")
	testing.expect_value(t, request_begin(root, p), Error.None)
	follow := commit_ask(root, p, {
		ref = pending, topic = "topic:ops", question = "why", answer = "because",
		drones = ids[:1], now_ms = 2,
	}, {json = "{}", body = "because"})
	testing.expect_value(t, follow, Error.None)
	after, aerr := load(root, OWNER, pending)
	testing.expect_value(t, aerr, Error.None)
	defer snapshot_release(&after)
	testing.expect_value(t, len(after.turns), 3)
	if len(after.turns) == 3 {
		testing.expect_value(t, after.turns[0].role, rs.Role.User)
		testing.expect_value(t, after.turns[1].role, rs.Role.DroneRef)
		testing.expect_value(t, after.turns[2].role, rs.Role.Bot)
	}

	// Two valid IDs for one drone turn give no snapshot, in either column.
	intents :: "SELECT (SELECT count(*) FROM archive_intents)+(SELECT count(*) FROM promote_intents)"
	for column in ([2]cstring{"UPDATE turns SET drone=?1 WHERE owner=?2 AND thread=?3 AND seq=1", "UPDATE turns SET body=?1 WHERE owner=?2 AND thread=?3 AND seq=1"}) {
		set_column(t, root, column, DRONE_B, ref)
		tracking: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracking, context.allocator)
		defer mem.tracking_allocator_destroy(&tracking)
		refused, failed := load(root, OWNER, ref, mem.tracking_allocator(&tracking))
		testing.expect_value(t, failed, Error.Corrupt)
		testing.expect_value(t, len(refused.turns), 0)
		testing.expect_value(t, refused.thread.topic, "")
		testing.expect_value(t, len(tracking.allocation_map), 0)
		testing.expect_value(t, count_rows(t, root, intents), i64(0))
		set_column(t, root, column, DRONE_A, ref)
	}
	restored, rerr := load(root, OWNER, ref)
	testing.expect_value(t, rerr, Error.None)
	defer snapshot_release(&restored)
	if testing.expect_value(t, len(restored.turns), 4) {
		for text, i in ([4]string{"why", DRONE_A, DRONE_B, "because"}) {
			testing.expect_value(t, restored.turns[i].text, text)
		}
		testing.expect_value(t, restored.turns[1].drone, DRONE_A)
	}
	free_all(context.temp_allocator)
}

@(private = "file")
set_column :: proc(t: ^testing.T, root: string, sql: cstring, value: string, ref: rs.Thread_Ref) {
	r := ref
	c, err := open_conn(root, true, false)
	testing.expect_value(t, err, Error.None)
	defer close_conn(&c)
	testing.expect_value(t, exec(c.db, sql, value, owner_key(OWNER), ref_text(&r)), Error.None)
	testing.expect_value(t, commit(&c), Error.None)
}

@(test)
bad_drone_ids_write_nothing :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a03")
	q := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a13")
	testing.expect_value(t, request_begin(root, q), Error.None)
	for drones in ([][]string{{DRONE_A, DRONE_B, DRONE_C}, {"not-a-drone"}}) {
		committed := commit_ask(root, q, {
			ref = ref, topic = "topic:ops", create = true, question = "why", answer = "because",
			drones = drones, now_ms = 1,
		}, {json = "{}", body = "because"})
		testing.expect_value(t, committed, Error.Invalid)
		_, err := load(root, OWNER, ref)
		testing.expect_value(t, err, Error.Not_Found)
	}
	free_all(context.temp_allocator)
}

// Fails after left allocations and records every live block with its size, which
// the default heap would ignore.
@(private = "file")
Failing :: struct {
	backing:    mem.Allocator,
	left, live: int,
	mismatched: int,
	blocks:     [128]struct {
		at:   rawptr,
		size: int,
	},
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size > 0 {
			if f.left == 0 {return nil, .Out_Of_Memory}
			f.left -= 1
			out, err := f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
			if err == nil {
				for &block in f.blocks {
					if block.at == nil {
						block = {raw_data(out), size}
						f.live += 1
						break
					}
				}
			}
			return out, err
		}
	case .Free:
		if old != nil {
			found := false
			for &block in f.blocks {
				if block.at == old {
					found = block.size == old_size
					block = {}
					f.live -= 1
					break
				}
			}
			if !found {f.mismatched += 1}
		}
	case .Resize, .Resize_Non_Zeroed:
		return nil, .Mode_Not_Implemented
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
KEY_A :: "note:00000000000000000001"
@(private = "file")
KEY_B :: "item:00000000000000000002"
@(private = "file")
KEY_C :: "note:00000000000000000003"

// One committed exchange on a thread, with its own request.
@(private = "file")
exchange :: proc(t: ^testing.T, root: string, ref: rs.Thread_Ref, request: string, revision: u64, question, answer: string, cited: []string) {
	q := ask_request(request)
	testing.expect_value(t, request_begin(root, q), Error.None)
	err := commit_ask(root, q, {
		ref = ref, topic = "topic:ops", create = revision == 0, revision = revision,
		question = question, answer = answer, cited = cited, now_ms = 1,
	}, {json = "{}", body = answer})
	testing.expect_value(t, err, Error.None)
}

@(test)
every_failed_load_returns_nothing_and_releases_exact_sizes :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a20")
	exchange(t, root, ref, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a21", 0, "q1", "a1", {KEY_A, KEY_B})
	exchange(t, root, ref, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a22", 1, "q2", "a2", {KEY_C})
	exchange(t, root, ref, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a23", 2, "q3", "a3", {KEY_B, KEY_A})
	texts := [6]string{"q1", "a1", "q2", "a2", "q3", "a3"}
	keys := [6][]string{nil, {KEY_A, KEY_B}, nil, {KEY_C}, nil, {KEY_B, KEY_A}}
	done := false
	for limit in 0 ..< 64 {
		f := Failing{backing = context.allocator, left = limit}
		s, err := load(root, OWNER, ref, mem.Allocator{failing_proc, &f})
		if err == .None {
			done = true
			testing.expect_value(t, len(s.turns), 6)
			testing.expect_value(t, s.thread.topic, "topic:ops")
			for turn, i in s.turns {
				testing.expect_value(t, turn.seq, u64(i))
				testing.expect_value(t, turn.role, i % 2 == 0 ? rs.Role.User : rs.Role.Bot)
				testing.expect_value(t, turn.text, texts[i])
				testing.expect_value(t, len(turn.cited), len(keys[i]))
				for key, k in turn.cited {
					if k < len(keys[i]) {testing.expect_value(t, key, keys[i][k])}
				}
			}
		} else {
			testing.expect_value(t, err, Error.Resource)
			testing.expect_value(t, len(s.turns), 0)
			testing.expect_value(t, s.thread.topic, "")
		}
		if err == .None {snapshot_release(&s)}
		testing.expect_value(t, f.live, 0)
		testing.expect_value(t, f.mismatched, 0)
		if done {break}
	}
	testing.expect(t, done)
	free_all(context.temp_allocator)
}

@(private = "file")
TITLE :: "a title"

// A closed-over thread with one recorded link, the input of the copy cases.
@(private = "file")
linked_thread :: proc(t: ^testing.T, root: string) -> (ref: rs.Thread_Ref, request: string) {
	ref = ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a30")
	request = "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a31"
	exchange(t, root, ref, request, 0, "q", "a", {KEY_A})
	archived := Archive_Intent{note_id = 5, dir_dev = 1, dir_ino = 2}
	testing.expect_value(t, put_archive_intent(root, OWNER, ref, 1, nil, archived), Error.None)
	testing.expect_value(t, record_archive(root, OWNER, ref, archived), Error.None)
	planned := Promote_Intent{note_id = 5, task_id = 9, board_version = 1}
	testing.expect_value(t, put_promote_intent(root, OWNER, ref, TITLE, nil, planned), Error.None)
	q := Request{id = "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a32", owner = OWNER, op = .Promote, input = "promote"}
	testing.expect_value(t, request_begin(root, q), Error.None)
	link := Link{owner = OWNER, thread = ref, title = TITLE, note_id = 5, task_id = 9, handback_key = "key", handback_text = "text", handback_topic = "topic:ops"}
	testing.expect_value(t, commit_promotion(root, q, link, planned, {json = "{}", body = "9"}), Error.None)
	return
}

@(test)
a_failed_receipt_or_link_copy_returns_nothing :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	ref, request := linked_thread(t, root)
	// input, thread, json and body are the four copies of the receipt.
	for limit in 0 ..= 4 {
		f := Failing{backing = context.allocator, left = limit}
		a := mem.Allocator{failing_proc, &f}
		r, err := receipt(root, request, a)
		if limit < 4 {
			testing.expect_value(t, err, Error.Resource)
			testing.expect(t, r == {})
		} else {
			testing.expect_value(t, err, Error.None)
			testing.expect_value(t, r.input, "ask")
			testing.expect_value(t, r.body, "a")
		}
		receipt_release(&r, a)
		testing.expect_value(t, f.live, 0)
		testing.expect_value(t, f.mismatched, 0)
	}
	// title, key, text and topic.
	for limit in 0 ..= 4 {
		f := Failing{backing = context.allocator, left = limit}
		a := mem.Allocator{failing_proc, &f}
		l, found, err := link_get(root, OWNER, ref, TITLE, a)
		if limit < 4 {
			testing.expect_value(t, err, Error.Resource)
			testing.expect(t, !found && l == {})
		} else {
			testing.expect_value(t, err, Error.None)
			testing.expect(t, found)
			testing.expect_value(t, l.title, TITLE)
			testing.expect_value(t, l.thread, ref)
			testing.expect_value(t, l.owner, OWNER)
			testing.expect_value(t, l.note_id, u64(5))
			testing.expect_value(t, l.task_id, u64(9))
			testing.expect_value(t, l.handback_key, "key")
			testing.expect_value(t, l.handback_text, "text")
			testing.expect_value(t, l.handback_topic, "topic:ops")
		}
		link_release(&l, a)
		testing.expect_value(t, f.live, 0)
		testing.expect_value(t, f.mismatched, 0)
	}
	{
		f := Failing{backing = context.allocator, left = 0}
		a := mem.Allocator{failing_proc, &f}
		l, found, err := link_get(root, OWNER, ref, "no such title", a)
		testing.expect(t, err == .None && !found && l == {})
		link_release(&l, a)
		testing.expect_value(t, f.live, 0)
		testing.expect_value(t, f.mismatched, 0)
	}
	free_all(context.temp_allocator)
}

@(private = "file")
count_rows :: proc(t: ^testing.T, root: string, sql: cstring) -> i64 {
	c, err := open_conn(root, false, false)
	testing.expect_value(t, err, Error.None)
	defer close_conn(&c)
	n, serr := scalar(c.db, sql)
	testing.expect_value(t, serr, Error.None)
	return n
}

@(test)
a_stale_writer_changes_no_intent_and_completes_nothing :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a40")
	exchange(t, root, ref, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a41", 0, "q", "a", nil)
	first := Archive_Intent{note_id = 3, dir_dev = 1, dir_ino = 2}
	second := Archive_Intent{note_id = 4, dir_dev = 1, dir_ino = 2}
	testing.expect_value(t, put_archive_intent(root, OWNER, ref, 1, nil, first), Error.None)
	// A writer that read no intent, or another one, changes nothing.
	testing.expect_value(t, put_archive_intent(root, OWNER, ref, 1, nil, second), Error.Conflict)
	testing.expect_value(t, put_archive_intent(root, OWNER, ref, 1, second, second), Error.Conflict)
	kept, found, ierr := archive_intent(root, OWNER, ref)
	testing.expect(t, ierr == .None && found && kept == first)
	testing.expect_value(t, record_archive(root, OWNER, ref, second), Error.Conflict)
	// The first recording needs the open intent in every field, not only its note.
	other_text, other_dir := first, first
	other_text.digest[31] = 1
	other_dir.dir_ino = 3
	testing.expect_value(t, record_archive(root, OWNER, ref, other_text), Error.Conflict)
	testing.expect_value(t, record_archive(root, OWNER, ref, other_dir), Error.Conflict)
	kept, found, ierr = archive_intent(root, OWNER, ref)
	testing.expect(t, ierr == .None && found && kept == first)
	testing.expect_value(t, count_rows(t, root, "SELECT note_id FROM threads"), 0)
	testing.expect_value(t, record_archive(root, OWNER, ref, first), Error.None)
	testing.expect_value(t, record_archive(root, OWNER, ref, first), Error.None)
	testing.expect_value(t, record_archive(root, OWNER, ref, second), Error.Conflict)
	testing.expect_value(t, put_archive_intent(root, OWNER, ref, 2, nil, second), Error.Conflict)

	// Two closes of one note: one hook. A close naming another note is refused.
	for request, i in ([]string{"0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a42", "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a43"}) {
		q := Request{id = request, owner = OWNER, op = .Close, input = "close"}
		testing.expect_value(t, request_begin(root, q), Error.None)
		testing.expect_value(t, commit_close(root, q, ref, 4, 10, {json = "{}", body = "4"}), Error.Conflict)
		testing.expect_value(t, commit_close(root, q, ref, 3, i64(10 + i), {json = "{}", body = "3"}), Error.None)
	}
	testing.expect_value(t, count_rows(t, root, "SELECT count(*) FROM close_hooks"), 1)
	testing.expect_value(t, count_rows(t, root, "SELECT closed_ms FROM threads"), 10)

	planned := Promote_Intent{note_id = 3, task_id = 8, board_version = 1}
	rival := Promote_Intent{note_id = 3, task_id = 9, board_version = 2}
	testing.expect_value(t, put_promote_intent(root, OWNER, ref, TITLE, nil, {note_id = 4, task_id = 8}), Error.Conflict)
	testing.expect_value(t, put_promote_intent(root, OWNER, ref, TITLE, nil, planned), Error.None)
	testing.expect_value(t, put_promote_intent(root, OWNER, ref, TITLE, nil, rival), Error.Conflict)
	link := Link{owner = OWNER, thread = ref, title = TITLE, note_id = 3, task_id = 9, handback_key = "key-9", handback_text = "text", handback_topic = "topic:ops"}
	q := Request{id = "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a44", owner = OWNER, op = .Promote, input = "promote"}
	testing.expect_value(t, request_begin(root, q), Error.None)
	// Another task, under the open intent or one never claimed.
	testing.expect_value(t, commit_promotion(root, q, link, planned, {json = "{}", body = "9"}), Error.Conflict)
	testing.expect_value(t, commit_promotion(root, q, link, rival, {json = "{}", body = "9"}), Error.Conflict)
	// A replacement may keep the task number. The writer of the old intent is stale.
	link.task_id, link.handback_key = 8, "key-8"
	moved := planned
	moved.board_version = 2
	testing.expect_value(t, put_promote_intent(root, OWNER, ref, TITLE, planned, moved), Error.None)
	testing.expect_value(t, commit_promotion(root, q, link, planned, {json = "{}", body = "8"}), Error.Conflict)
	testing.expect_value(t, commit_promotion(root, q, link, nil, {json = "{}", body = "8"}), Error.Conflict)
	// Claiming again from the replaced intent of the same task changes nothing.
	testing.expect_value(t, put_promote_intent(root, OWNER, ref, TITLE, planned, planned), Error.Conflict)
	open_intent, open_found, open_err := promote_intent(root, OWNER, ref, TITLE)
	testing.expect(t, open_err == .None && open_found && open_intent == moved)
	testing.expect_value(t, count_rows(t, root, "SELECT count(*) FROM links"), 0)
	pending, perr := receipt(root, q.id)
	testing.expect(t, perr == .None && pending.status == .Pending)
	receipt_release(&pending)
	testing.expect_value(t, commit_promotion(root, q, link, moved, {json = "{}", body = "8"}), Error.None)
	// The recorded link completes a repeat and refuses another card and claim.
	again := Request{id = "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a45", owner = OWNER, op = .Promote, input = "promote"}
	testing.expect_value(t, request_begin(root, again), Error.None)
	testing.expect_value(t, commit_promotion(root, again, link, nil, {json = "{}", body = "8"}), Error.None)
	other := Request{id = "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a46", owner = OWNER, op = .Promote, input = "promote"}
	testing.expect_value(t, request_begin(root, other), Error.None)
	link.task_id, link.handback_key = 9, "key-9"
	testing.expect_value(t, commit_promotion(root, other, link, rival, {json = "{}", body = "9"}), Error.Conflict)
	testing.expect_value(t, put_promote_intent(root, OWNER, ref, TITLE, nil, rival), Error.Conflict)
	testing.expect_value(t, count_rows(t, root, "SELECT count(*) FROM links"), 1)
	testing.expect_value(t, count_rows(t, root, "SELECT count(*) FROM promote_intents"), 0)
	free_all(context.temp_allocator)
}

// Fails nothing; counts what a request and its thread look like after reopen.
@(private = "file")
expect_untouched :: proc(t: ^testing.T, root: string, ref: rs.Thread_Ref, request: string) {
	s, err := load(root, OWNER, ref)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, s.thread.revision, u64(0))
	testing.expect_value(t, s.thread.status, rs.Status.Open)
	testing.expect_value(t, len(s.turns), 1)
	snapshot_release(&s)
	r, rerr := receipt(root, request)
	testing.expect(t, rerr == .None && r.status == .Pending)
	receipt_release(&r)
}

@(test)
only_the_exact_request_settles_its_receipt :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a50")
	testing.expect_value(t, create_handoff(root, OWNER, ref, "topic:ops", "why", 1), Error.None)
	q := Request{id = "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a51", owner = OWNER, op = .Ask, input = "ask\x00topic"}
	testing.expect_value(t, request_begin(root, q), Error.None)
	commit := Ask_Commit{ref = ref, topic = "topic:ops", question = "why", answer = "because", now_ms = 2}
	result := Result{json = "{}", body = "because"}

	other_op, other_input := q, q
	other_op.op = .Close
	// Equal up to the NUL.
	other_input.input = "ask\x00other"
	for bad in ([]Request{other_op, other_input}) {
		testing.expect_value(t, request_fail(root, bad), Error.Conflict)
		testing.expect_value(t, commit_ask(root, bad, commit, result), Error.Conflict)
		expect_untouched(t, root, ref, q.id)
	}
	// An unchanged Close request is not an Ask.
	closing := Request{id = "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a52", owner = OWNER, op = .Close, input = "close"}
	testing.expect_value(t, request_begin(root, closing), Error.None)
	testing.expect_value(t, commit_ask(root, closing, commit, result), Error.Conflict)
	expect_untouched(t, root, ref, closing.id)

	testing.expect_value(t, commit_ask(root, q, commit, result), Error.None)
	testing.expect_value(t, request_fail(root, q), Error.Conflict)
	done, err := receipt(root, q.id)
	testing.expect(t, err == .None && done.status == .Done)
	testing.expect_value(t, done.input, "ask\x00topic")
	receipt_release(&done)
	free_all(context.temp_allocator)
}

@(private = "file")
swap_here, swap_other, swap_aside: cstring

// false: the other directory takes the path. true: the first one is back.
@(private = "file")
swap_directories :: proc(opened: bool) {
	if !opened {
		_ = posix.rename(swap_here, swap_aside)
		_ = posix.rename(swap_other, swap_here)
	} else {
		_ = posix.rename(swap_here, swap_other)
		_ = posix.rename(swap_aside, swap_here)
	}
}

// The path holds the other database only while SQLite opens it. Every path check
// before and after sees the first directory, so only the opened file can tell.
@(test)
a_swap_around_the_sqlite_open_is_refused :: proc(t: ^testing.T) {
	first := folder(t)
	defer discard(first)
	second := folder(t)
	defer discard(second)
	ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a53")
	testing.expect_value(t, create_handoff(first, OWNER, ref, "topic:ops", "mine", 1), Error.None)
	testing.expect_value(t, create_handoff(second, OWNER, ref, "topic:ops", "theirs", 1), Error.None)
	swap_here = strings.clone_to_cstring(first, context.temp_allocator)
	swap_other = strings.clone_to_cstring(second, context.temp_allocator)
	swap_aside = strings.clone_to_cstring(strings.concatenate({first, ".aside"}, context.temp_allocator), context.temp_allocator)

	around_open = swap_directories
	s, err := load(first, OWNER, ref)
	around_open = nil
	testing.expect_value(t, err, Error.Invalid)
	testing.expect_value(t, len(s.turns), 0)
	if err == .None {snapshot_release(&s)}
	around_open = swap_directories
	werr := mark_failed(first, OWNER, ref)
	around_open = nil
	testing.expect_value(t, werr, Error.Invalid)

	for root, i in ([]string{first, second}) {
		kept, kerr := load(root, OWNER, ref)
		testing.expect_value(t, kerr, Error.None)
		testing.expect(t, !kept.thread.failed)
		if testing.expect_value(t, len(kept.turns), 1) {testing.expect_value(t, kept.turns[0].text, i == 0 ? "mine" : "theirs")}
		snapshot_release(&kept)
	}
	free_all(context.temp_allocator)
}

// 127 exchanges of 131072 transcript bytes each, inserted in one transaction.
@(private = "file")
fill_thread :: proc(t: ^testing.T, root: string, ref: rs.Thread_Ref, question, answer: string) {
	r := ref
	c, err := open_conn(root, true, false)
	if !testing.expect_value(t, err, Error.None) {return}
	defer close_conn(&c)
	for i in 0 ..< 127 {
		testing.expect_value(t, insert_turn(&c, OWNER, ref_text(&r), i64(1 + 2 * i), .User, question[:65528], "", ""), Error.None)
		testing.expect_value(t, insert_turn(&c, OWNER, ref_text(&r), i64(2 + 2 * i), .Bot, answer[:65529], "", ""), Error.None)
	}
	testing.expect_value(t, commit(&c), Error.None)
}

@(private = "file")
add_turn :: proc(t: ^testing.T, root: string, ref: rs.Thread_Ref, seq: i64, role: rs.Role, text: string) {
	r := ref
	c, err := open_conn(root, true, false)
	if !testing.expect_value(t, err, Error.None) {return}
	defer close_conn(&c)
	testing.expect_value(t, insert_turn(&c, OWNER, ref_text(&r), seq, role, text, "", ""), Error.None)
	testing.expect_value(t, commit(&c), Error.None)
}

// The batch at one byte over changes nothing; at the exact size it commits.
@(private = "file")
exact_fit :: proc(t: ^testing.T, root: string, q: Request, batch: Ask_Commit, fit: string, turns: int) {
	testing.expect_value(t, request_begin(root, q), Error.None)
	over := batch
	over.answer = fit
	batch_fit := batch
	batch_fit.answer = fit[:len(fit) - 1]
	testing.expect_value(t, commit_ask(root, q, over, {json = "{}", body = "x"}), Error.Full)
	s, err := load(root, OWNER, batch.ref)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, s.thread.revision, batch.revision)
	testing.expect_value(t, len(s.turns), turns)
	snapshot_release(&s)
	r, rerr := receipt(root, q.id)
	testing.expect(t, rerr == .None && r.status == .Pending)
	receipt_release(&r)
	testing.expect_value(t, commit_ask(root, q, batch_fit, {json = "{}", body = "x"}), Error.None)
}

@(test)
an_append_stops_at_the_exact_transcript_bound :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	question := strings.repeat("q", 65536)
	defer delete(question)
	answer := strings.repeat("a", 65536)
	defer delete(answer)

	// The handoff holds 90 bytes: a 79 byte header and "User: why" in 11. With
	// the filler the thread holds 16646234 and 130982 remain.
	drone := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a54")
	testing.expect_value(t, create_handoff(root, OWNER, drone, "topic:ops", "why", 1), Error.None)
	fill_thread(t, root, drone, question, answer)
	// Question 65544, one drone 96, answer 65335 + 7.
	exact_fit(t, root, ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a55"),
		{ref = drone, topic = "topic:ops", question = question, answer = "", drones = []string{DRONE_A}, now_ms = 2},
		answer[:65336], 255)

	// A pending question is already counted. 90 + filler + one 65536 byte Bot
	// turn + "User: again?" in 14 leaves 65432: an answer of 65425 + 7.
	reused := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a56")
	testing.expect_value(t, create_handoff(root, OWNER, reused, "topic:ops", "why", 1), Error.None)
	fill_thread(t, root, reused, question, answer)
	add_turn(t, root, reused, 255, .Bot, answer[:65529])
	add_turn(t, root, reused, 256, .User, "again?")
	exact_fit(t, root, ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a57"),
		{ref = reused, topic = "topic:ops", question = "again?", answer = "", now_ms = 2},
		answer[:65426], 257)

	// An oversized history stays readable and takes nothing more.
	add_turn(t, root, reused, 258, .User, question[:65528])
	s, err := load(root, OWNER, reused)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(s.turns), 259)
	snapshot_release(&s)
	q := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a58")
	testing.expect_value(t, request_begin(root, q), Error.None)
	testing.expect_value(t, commit_ask(root, q,
		{ref = reused, topic = "topic:ops", revision = 1, question = "more", answer = "y", now_ms = 3}, {json = "{}", body = "y"}), Error.Full)
	free_all(context.temp_allocator)
}

// A second process asks for the writer and gives up at once. True when it got
// it. process_exec waits for the child and reaps it.
@(private = "file")
other_process_can_write :: proc(t: ^testing.T, database: string) -> bool {
	state, out, complaint, err := os.process_exec(
		{command = {"/usr/bin/sqlite3", "-batch", "-bail", "-init", "/dev/null", database, "BEGIN IMMEDIATE;", "ROLLBACK;"}},
		context.allocator,
	)
	defer delete(out)
	defer delete(complaint)
	testing.expect(t, err == nil)
	if !state.success {testing.expect(t, strings.contains(string(complaint), "locked"), string(complaint))}
	return state.success
}

@(test)
a_second_preflight_keeps_the_writers_lock :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a60")
	testing.expect_value(t, create_handoff(root, OWNER, ref, "topic:ops", "why", 1), Error.None)
	database := strings.concatenate({root, "/research.db"}, context.temp_allocator)
	testing.expect(t, other_process_can_write(t, database), "the oracle cannot write a free database")

	holder, err := open_conn(root, true, false)
	if !testing.expect_value(t, err, Error.None) {return}
	defer close_conn(&holder)
	testing.expect(t, !other_process_can_write(t, database))
	// Another call of this process opens and closes the same database.
	s, lerr := load(root, OWNER, ref)
	testing.expect_value(t, lerr, Error.None)
	snapshot_release(&s)
	testing.expect(t, !other_process_can_write(t, database), "a second preflight dropped the writer's lock")
	close_conn(&holder)
	testing.expect(t, other_process_can_write(t, database))
	free_all(context.temp_allocator)
}

@(test)
an_uncontended_append_sums_no_turn_under_the_writer :: proc(t: ^testing.T) {
	for turns in ([]int{16, 32}) {
		root := folder(t)
		defer discard(root)
		ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a61")
		testing.expect_value(t, create_handoff(root, OWNER, ref, "topic:ops", "why", 1), Error.None)
		for seq in 1 ..< turns {add_turn(t, root, ref, i64(seq), .User, "x")}
		q := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a62")
		testing.expect_value(t, request_begin(root, q), Error.None)
		summed_reading, summed_writing = 0, 0
		testing.expect_value(t, commit_ask(root, q, {ref = ref, topic = "topic:ops", question = "next", answer = "y", now_ms = 2}, {json = "{}", body = "y"}), Error.None)
		testing.expect_value(t, summed_reading, i64(turns))
		testing.expect_value(t, summed_writing, i64(0))
	}
	free_all(context.temp_allocator)
}

// What the interposed rival of an append works on. The strings are borrowed
// from the test that installs the hook and clears it before they end.
@(private = "file", thread_local)
rival_root: string
@(private = "file", thread_local)
rival_ref: rs.Thread_Ref
@(private = "file", thread_local)
rival_test: ^testing.T

@(private = "file")
rival_answers :: proc() {
	before_writer = nil
	q := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a63")
	testing.expect_value(rival_test, request_begin(rival_root, q), Error.None)
	testing.expect_value(rival_test, commit_ask(rival_root, q, {ref = rival_ref, topic = "topic:ops", question = "rival", answer = "r", now_ms = 2}, {json = "{}", body = "r"}), Error.None)
}

// 14 transcript bytes that move no revision.
@(private = "file")
rival_fills :: proc() {
	before_writer = nil
	add_turn(rival_test, rival_root, rival_ref, 255, .User, "again?")
}

@(private = "file", thread_local)
rival_runs: int

// What the raw helpers did on this thread.
@(private = "file", thread_local)
raw_opens, raw_closes, raw_execs, raw_steps: int

@(private = "file")
raw_close :: proc(db: rawptr) -> i32 {
	raw_closes += 1
	return sqlite3_close(db)
}

// A failed open leaves nothing to run SQL on: a partial handle is closed here.
@(private = "file")
raw_try_open :: proc(root: string, flags: i32) -> (rawptr, bool) {
	full, ferr := strings.concatenate({root, "/research.db"}, context.temp_allocator)
	if ferr != nil {return nil, false}
	path, perr := strings.clone_to_cstring(full, context.temp_allocator)
	if perr != nil {return nil, false}
	db: rawptr
	rc := sqlite3_open_v2(path, &db, flags, nil)
	if db != nil {raw_opens += 1}
	if rc != 0 {
		if db != nil {_ = raw_close(db)}
		return nil, false
	}
	return db, db != nil
}

@(private = "file")
raw_open :: proc(t: ^testing.T, root: string, flags: i32) -> (rawptr, bool) {
	db, ok := raw_try_open(root, flags)
	testing.expect(t, ok, "the fixture database did not open")
	return db, ok
}

// Changes only the format version, stopping at the first failure.
@(private = "file")
raw_upgrade :: proc(root: string) -> bool {
	db := raw_try_open(root, 0x2) or_return
	ok := true
	for sql in ([]cstring{"BEGIN IMMEDIATE", "PRAGMA user_version=2", "COMMIT"}) {
		raw_execs += 1
		if exec(db, sql) != .None {
			ok = false
			break
		}
	}
	return raw_close(db) == 0 && ok
}

// Changes only the format version, which every query of an append survives.
@(private = "file")
rival_upgrades :: proc() {
	before_writer = nil
	rival_runs += 1
	testing.expect(rival_test, raw_upgrade(rival_root))
}

// The first column of the only row of sql. A statement that did not prepare is
// not stepped.
@(private = "file")
raw_try_int :: proc(db: rawptr, sql: cstring, args: ..Arg) -> (i64, bool) {
	stmt, err := prepare(db, sql, ..args)
	if err != .None {return 0, false}
	defer finish(stmt)
	raw_steps += 1
	found, serr := step(stmt)
	if !found || serr != .None {return 0, false}
	value, verr := col_int(stmt, 0)
	return value, verr == .None
}

@(private = "file")
raw_int :: proc(t: ^testing.T, db: rawptr, sql: cstring, args: ..Arg) -> i64 {
	value, ok := raw_try_int(db, sql, ..args)
	testing.expect(t, ok)
	return ok ? value : -1
}

// A failed open or prepare reaches no SQL and leaks no handle. These failures
// are expected, so they run on a fixture of their own.
@(private = "file")
raw_helpers_stop_at_a_failure :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	raw_opens, raw_closes, raw_execs, raw_steps = 0, 0, 0, 0
	testing.expect(t, !raw_upgrade(root))
	testing.expect_value(t, raw_execs, 0)
	_, absent := raw_try_open(root, 0x2)
	testing.expect(t, !absent)
	testing.expect_value(t, raw_closes, raw_opens)
	file := strings.clone_to_cstring(strings.concatenate({root, "/research.db"}, context.temp_allocator), context.temp_allocator)
	st: posix.stat_t
	testing.expect(t, posix.stat(file, &st) != .OK, "a noncreating open made the file")

	db, opened := raw_open(t, root, 0x2 | 0x4)
	if !opened {return}
	defer testing.expect_value(t, raw_close(db), i32(0))
	_, ran := raw_try_int(db, "SELECT nothing FROM nowhere")
	testing.expect(t, !ran)
	testing.expect_value(t, raw_steps, 0)
}

@(test)
an_append_after_a_competing_commit_recomputes_under_the_writer :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	question := strings.repeat("q", 65536)
	defer delete(question)
	answer := strings.repeat("a", 65536)
	defer delete(answer)
	rival_root, rival_test = root, t
	defer {before_writer, rival_root, rival_test = nil, "", nil}

	// A rival exchange moves the revision: the stale append is refused whole.
	rival_ref = ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a64")
	testing.expect_value(t, create_handoff(root, OWNER, rival_ref, "topic:ops", "why", 1), Error.None)
	stale := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a65")
	testing.expect_value(t, request_begin(root, stale), Error.None)
	summed_writing = 0
	before_writer = rival_answers
	testing.expect_value(t, commit_ask(root, stale, {ref = rival_ref, topic = "topic:ops", question = "mine", answer = "m", now_ms = 3}, {json = "{}", body = "m"}), Error.Conflict)
	// The handoff turn and the two of the rival.
	testing.expect_value(t, summed_writing, i64(3))
	s, err := load(root, OWNER, rival_ref)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(s.turns), 3)
	snapshot_release(&s)
	r, rerr := receipt(root, stale.id)
	testing.expect(t, rerr == .None && r.status == .Pending)
	receipt_release(&r)

	// The batch fits the thread as summed: 16646234 + 65544 + 65431 + 7 is
	// rs.TRANSCRIPT_MAX. The rival's 14 bytes must still be counted.
	rival_ref = ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a66")
	testing.expect_value(t, create_handoff(root, OWNER, rival_ref, "topic:ops", "why", 1), Error.None)
	fill_thread(t, root, rival_ref, question, answer)
	late := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a67")
	testing.expect_value(t, request_begin(root, late), Error.None)
	before_writer = rival_fills
	testing.expect_value(t, commit_ask(root, late, {ref = rival_ref, topic = "topic:ops", question = question, answer = answer[:65431], now_ms = 3}, {json = "{}", body = "x"}), Error.Full)
	after, aerr := load(root, OWNER, rival_ref)
	testing.expect_value(t, aerr, Error.None)
	testing.expect_value(t, len(after.turns), 256)
	snapshot_release(&after)
	pending, perr := receipt(root, late.id)
	testing.expect(t, perr == .None && pending.status == .Pending)
	receipt_release(&pending)

	// A rival changes only the format. The append validates the snapshot it
	// would write to and refuses it.
	other := folder(t)
	defer discard(other)
	rival_root = other
	rival_ref = ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a68")
	testing.expect_value(t, create_handoff(other, OWNER, rival_ref, "topic:ops", "why", 1), Error.None)
	newer := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a69")
	testing.expect_value(t, request_begin(other, newer), Error.None)
	rival_runs, summed_reading, summed_writing = 0, 0, 0
	before_writer = rival_upgrades
	testing.expect_value(t, commit_ask(other, newer, {ref = rival_ref, topic = "topic:ops", question = "next", answer = "y", now_ms = 3}, {json = "{}", body = "y"}), Error.Corrupt)
	testing.expect_value(t, rival_runs, 1)
	testing.expect_value(t, summed_writing, i64(0))

	// The store refuses the new version, so the rows are read without it.
	db, opened := raw_open(t, other, 0x1)
	if !opened {return}
	defer testing.expect_value(t, raw_close(db), i32(0))
	id := ref_text(&rival_ref)
	testing.expect_value(t, raw_int(t, db, "PRAGMA user_version"), i64(2))
	testing.expect_value(t, raw_int(t, db, "SELECT count(*) FROM turns"), i64(1))
	testing.expect_value(t, raw_int(t, db, "SELECT count(*) FROM turns WHERE owner=?1 AND thread=?2 AND seq=0 AND role=0 AND body=?3 AND cited=?4 AND drone=?4",
		owner_key(OWNER), id, "why", ""), i64(1))
	testing.expect_value(t, raw_int(t, db, "SELECT revision FROM threads WHERE owner=?1 AND id=?2", owner_key(OWNER), id), i64(0))
	testing.expect_value(t, raw_int(t, db, "SELECT count(*) FROM requests"), i64(1))
	testing.expect_value(t, raw_int(t, db, "SELECT count(*) FROM requests WHERE id=?1 AND owner=?2 AND op=?3 AND input=?4 AND state=1 AND thread=?5 AND json=?5 AND body=?5",
		newer.id, owner_key(newer.owner), i64(newer.op), newer.input, ""), i64(1))
	raw_helpers_stop_at_a_failure(t)
	free_all(context.temp_allocator)
}
