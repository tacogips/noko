#+test
#+build darwin
package specialisthost

// Rows are synthetic. TMPDIR must have no ancestor that others can write, as
// open_store refuses such a root; the gate supplies a private one. Expected
// texts come from docs/migration/noko-matrix.md.

import sp "../specialist"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
ROOM :: "!r:x"
@(private = "file")
SCOPE :: Matrix_Scope{"acc", ROOM}
@(private = "file")
ANN :: "@ann:x"
@(private = "file")
NOTHING :: "No visible task was cancelled. Use /cancel <taskId>."

@(private = "file")
directory_fixture :: proc(path: string) -> i32 {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
}

@(private = "file")
Matrix_Fixture :: struct {
	root:  string, // temporary allocator
	store: Store,
}

@(private = "file")
matrix_open :: proc(t: ^testing.T) -> (f: Matrix_Fixture, ok: bool) {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	resolved: [posix.PATH_MAX]u8
	if posix.realpath(strings.clone_to_cstring(base, context.temp_allocator), raw_data(resolved[:])) == nil {
		testing.fail_now(t, "cannot resolve TMPDIR")
	}
	template := strings.concatenate({string(cstring(raw_data(resolved[:]))), "/specialist-matrix.XXXXXX", "\x00"}, context.temp_allocator)
	made := posix.mkdtemp(raw_data(template))
	if !testing.expect(t, made != nil) {return {}, false}
	f.root = string(made)
	store, status := open_store(f.root, .Create, directory_fixture)
	if !testing.expect_value(t, status, Status.Ok) {
		matrix_remove(f.root)
		return {}, false
	}
	f.store = store
	return f, true
}

@(private = "file")
matrix_remove :: proc(root: string) {
	for leaf in ([2]string{"/" + DATABASE_NAME, "/" + DATABASE_NAME + "-journal"}) {
		_ = posix.unlink(strings.clone_to_cstring(strings.concatenate({root, leaf}, context.temp_allocator), context.temp_allocator))
	}
	_ = posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
}

@(private = "file")
matrix_close :: proc(f: ^Matrix_Fixture) {
	close_store(&f.store)
	matrix_remove(f.root)
}

@(private = "file")
number :: proc(t: ^testing.T, store: ^Store, statement: cstring, args: ..Value) -> i64 {
	row, ok := query(store.db, statement, 1, ..args)
	testing.expect(t, ok && row.found)
	return row.integers[0]
}

@(private = "file")
text_of :: proc(t: ^testing.T, store: ^Store, statement: cstring, args: ..Value) -> string {
	row, ok := query(store.db, statement, 1, ..args)
	testing.expect(t, ok && row.found)
	return row.texts[0]
}

@(private = "file")
modify :: proc(t: ^testing.T, store: ^Store, statement: cstring, args: ..Value) {
	_, ok := execute(store.db, statement, ..args)
	testing.expect(t, ok)
}

@(private = "file")
message_event :: proc(id, body: string, actor := ANN, thread := "") -> Matrix_Event {
	return {
		id = id,
		task_id = matrix_task_id(id),
		actor = actor,
		thread = thread,
		body = body,
		route = sp.matrix_route(body),
	}
}

// Accepts events under the next position of key.
@(private = "file")
accept :: proc(t: ^testing.T, store: ^Store, scope: Matrix_Scope, key: string, events: []Matrix_Event, loc := #caller_location) -> []string {
	old, has_old, read := get_cursor(store, key)
	testing.expect_value(t, read, Status.Ok, loc = loc)
	next := strings.concatenate({old, "n"}, context.temp_allocator)
	accepted := make([dynamic]string, context.temp_allocator)
	status := matrix_accept(store, scope, Matrix_Page{key, old, has_old, next, events}, &accepted)
	testing.expect_value(t, status, Status.Ok, loc = loc)
	return accepted[:]
}

// The answer text of a control request.
@(private = "file")
answer_of :: proc(t: ^testing.T, store: ^Store, event: string) -> string {
	return text_of(t, store, "SELECT json_extract(payload,'$.message') FROM specialist_outbox WHERE task_id=?1 ORDER BY seq DESC LIMIT 1",
		matrix_task_id(event))
}

@(private = "file")
state_of :: proc(t: ^testing.T, store: ^Store, task: string) -> string {
	found, status := task_read(store, task)
	testing.expect_value(t, status, Status.Ok)
	return found.state
}

@(private = "file")
facts :: proc(t: ^testing.T, store: ^Store) -> [5]i64 {
	return {
		number(t, store, "SELECT count(*) FROM specialist_tasks"),
		number(t, store, "SELECT count(*) FROM specialist_continuations"),
		number(t, store, "SELECT count(*) FROM specialist_intake_metadata"),
		number(t, store, "SELECT count(*) FROM specialist_outbox"),
		number(t, store, "SELECT sum(version) FROM specialist_tasks"),
	}
}

@(test)
page_and_position_commit_together :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store
	// Computed with Python's hashlib.
	testing.expect_value(t, matrix_task_id("$one"), "matrix-c4d49a215ddc1f918ab02580802df054593a0ae905e76c54")
	testing.expect_value(t, matrix_position_key("https://matrix.example.test", "@bot:x", ROOM), "matrix:a9ac2db25a53e70c1969947a5e9e36cf1888a261ecf5ff4ce8883f139905ae13")
	testing.expect_value(t, deterministic_id({"acc", "@u:x", ROOM, ""}), "9ebdf85a9461276fcd53cd6944d9984e822b54845c07eb59b46de34df833574b")

	accepted := accept(t, store, SCOPE, "key", {message_event("$one", "first"), message_event("$two", "second", thread = "$one")})
	testing.expect_value(t, len(accepted), 2)
	testing.expect_value(t, facts(t, store), [5]i64{2, 2, 2, 2, 0})
	testing.expect_value(t, text_of(t, store, "SELECT cursor FROM specialist_provider_cursors WHERE provider='key'"), "n")
	testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_outbox WHERE account_id='acc' AND room_id=?1 AND actor_id=?2", ROOM, ANN), i64(2))
	testing.expect_value(t, text_of(t, store, "SELECT thread_id FROM specialist_outbox WHERE task_id=?1", matrix_task_id("$two")), "$one")

	before := facts(t, store)
	for stale in ([2]Matrix_Page{{"key", "other", true, "m", {message_event("$three", "third")}}, {"key", "", false, "m", {message_event("$three", "third")}}}) {
		out := make([dynamic]string, context.temp_allocator)
		testing.expect_value(t, matrix_accept(store, SCOPE, stale, &out), Status.Conflict)
		testing.expect_value(t, len(out), 0)
		testing.expect_value(t, facts(t, store), before)
		testing.expect_value(t, text_of(t, store, "SELECT cursor FROM specialist_provider_cursors WHERE provider='key'"), "n")
	}
}

@(test)
known_events_are_skipped :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store
	events := []Matrix_Event{message_event("$one", "first"), message_event("$two", "/status")}
	testing.expect_value(t, len(accept(t, store, SCOPE, "key", events)), 2)
	_, cancelled := cancel(store, matrix_task_id("$one"))
	testing.expect_value(t, cancelled, Status.Ok)
	before := facts(t, store)
	testing.expect_value(t, len(accept(t, store, SCOPE, "key", events)), 0)
	testing.expect_value(t, facts(t, store), before)
	testing.expect_value(t, state_of(t, store, matrix_task_id("$one")), sp.state_name(.Cancel_Requested))
	// The position moved all the same.
	testing.expect_value(t, text_of(t, store, "SELECT cursor FROM specialist_provider_cursors WHERE provider='key'"), "nn")
}

@(test)
control_is_scoped :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store
	job := matrix_task_id("$job")
	accept(t, store, SCOPE, "key", {message_event("$job", "do it")})
	cancel_job := strings.concatenate({"/cancel ", job}, context.temp_allocator)

	// Another sender, another thread.
	accept(t, store, SCOPE, "key", {
		message_event("$s1", "/status", actor = "@cee:x"),
		message_event("$c1", cancel_job, actor = "@cee:x"),
		message_event("$s2", "/status", thread = "$job"),
		message_event("$c2", cancel_job, thread = "$job"),
	})
	// Another room.
	accept(t, store, Matrix_Scope{"acc", "!other:x"}, "other", {message_event("$s3", "/status"), message_event("$c3", cancel_job)})
	for event in ([3]string{"$s1", "$s2", "$s3"}) {
		testing.expect_value(t, answer_of(t, store, event), "No visible tasks.")
	}
	for event in ([3]string{"$c1", "$c2", "$c3"}) {
		testing.expect_value(t, answer_of(t, store, event), NOTHING)
	}
	testing.expect_value(t, state_of(t, store, job), sp.state_name(.Queued))

	accept(t, store, SCOPE, "key", {message_event("$s4", "/STATUS")})
	testing.expect_value(t, answer_of(t, store, "$s4"), strings.concatenate({job, ": queued"}, context.temp_allocator))
	// A control request is not a visible task.
	own := strings.concatenate({"/cancel ", matrix_task_id("$s4")}, context.temp_allocator)
	accept(t, store, SCOPE, "key", {message_event("$c4", own), message_event("$c5", "/cancel"), message_event("$c6", cancel_job)})
	testing.expect_value(t, answer_of(t, store, "$c4"), NOTHING)
	testing.expect_value(t, answer_of(t, store, "$c5"), NOTHING)
	testing.expect_value(t, answer_of(t, store, "$c6"), strings.concatenate({"Cancellation requested for ", job, "."}, context.temp_allocator))
	testing.expect_value(t, state_of(t, store, job), sp.state_name(.Cancel_Requested))
	for event in ([4]string{"$s1", "$c1", "$s4", "$c6"}) {
		task := matrix_task_id(event)
		testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_outbox WHERE task_id=?1", task), i64(1))
		testing.expect_value(t, text_of(t, store, "SELECT operation FROM specialist_outbox WHERE task_id=?1", task), "control")
		testing.expect_value(t, state_of(t, store, task), sp.state_name(.Cancelled))
	}
}

@(test)
older_store_keeps_its_position :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	_, ingested := ingest_mock_event(&f.store, "task", "mock", "e1", `"x"`, "mock-key", "c1")
	testing.expect_value(t, ingested, Status.Ok)
	for statement in ([5]cstring {
		"DROP TRIGGER specialist_outbox_recipient",
		"DROP INDEX specialist_outbox_matrix_room",
		"DROP INDEX specialist_outbox_matrix_task",
		"DROP TABLE specialist_intake_metadata",
		"DROP TABLE specialist_matrix_sends",
	}) {
		modify(t, &f.store, statement)
	}
	count: cstring = "SELECT count(*) FROM sqlite_master WHERE name IN ('specialist_provider_cursors','specialist_service_leases','specialist_intake_metadata','specialist_matrix_sends','specialist_outbox_recipient','specialist_outbox_matrix_room','specialist_outbox_matrix_task')"
	close_store(&f.store)

	reader, opened := open_store(f.root, .Read, directory_fixture)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	cursor, found, read := get_cursor(&reader, "mock-key")
	testing.expect_value(t, read, Status.Ok)
	testing.expect(t, found)
	testing.expect_value(t, cursor, "c1")
	testing.expect_value(t, number(t, &reader, count), i64(2))
	close_store(&reader)

	writer, written := open_store(f.root, .Write, directory_fixture)
	if !testing.expect_value(t, written, Status.Ok) {return}
	f.store = writer
	testing.expect_value(t, number(t, &f.store, count), i64(7))
}

@(test)
routing_keeps_the_body :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store
	body := "say \"hi\"\nthen ünïcode \\ done"
	accept(t, store, SCOPE, "key", {message_event("$b", body), message_event("$a", "plain"), message_event("$s", "/status")})
	routing := `{"body":"","specialistConfig":"c","variables":{"n":1.50},"workflow":"w"}`
	other, elsewhere := matrix_route_waiting(store, Matrix_Scope{"acc", "!other:x"}, routing)
	testing.expect_value(t, elsewhere, Status.Ok)
	testing.expect_value(t, len(other), 0)
	routed, status := matrix_route_waiting(store, SCOPE, routing)
	testing.expect_value(t, status, Status.Ok)
	if !testing.expect_value(t, len(routed), 2) {return}
	testing.expect_value(t, routed[0], "$a")
	testing.expect_value(t, routed[1], "$b")
	payload := text_of(t, store, "SELECT payload FROM specialist_continuations WHERE id='$b'")
	testing.expect(t, strings.contains(payload, `"n":1.50`))
	testing.expect_value(t, text_of(t, store, "SELECT json_extract(payload,'$.body') FROM specialist_continuations WHERE id='$b'"), body)
	testing.expect_value(t, text_of(t, store, "SELECT json_extract(payload,'$.workflow') FROM specialist_continuations WHERE id='$b'"), "w")
	testing.expect_value(t, text_of(t, store, "SELECT json_extract(payload,'$.route') FROM specialist_continuations WHERE id='$s'"), "status")
	again, repeated := matrix_route_waiting(store, SCOPE, routing)
	testing.expect_value(t, repeated, Status.Ok)
	testing.expect_value(t, len(again), 0)
}

@(private = "file")
claim :: proc(t: ^testing.T, store: ^Store, scope: Matrix_Scope, loc := #caller_location) -> Matrix_Send {
	send, found, expired, status := matrix_send_begin(store, scope)
	testing.expect_value(t, status, Status.Ok, loc = loc)
	testing.expect(t, found, loc = loc)
	testing.expect_value(t, expired, 0, loc = loc)
	return send
}

@(private = "file")
expect_idle :: proc(t: ^testing.T, store: ^Store, scope: Matrix_Scope, want_expired := 0, loc := #caller_location) {
	_, found, expired, status := matrix_send_begin(store, scope)
	testing.expect_value(t, status, Status.Ok, loc = loc)
	testing.expect(t, !found, loc = loc)
	testing.expect_value(t, expired, want_expired, loc = loc)
}

@(private = "file")
settle :: proc(t: ^testing.T, store: ^Store, send: Matrix_Send, outcome: sp.Send_Outcome, want: sp.Send_Next, loc := #caller_location) {
	next, status := matrix_send_settle(store, send.seq, send.generation, outcome, "$receipt", 0)
	testing.expect_value(t, status, Status.Ok, loc = loc)
	testing.expect_value(t, next, want, loc = loc)
}

@(private = "file")
row_state :: proc(t: ^testing.T, store: ^Store, seq: i64) -> string {
	return text_of(t, store, "SELECT state FROM specialist_outbox WHERE seq=?1", seq)
}

@(test)
heads_keep_order :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store
	a, b := matrix_task_id("$a"), matrix_task_id("$b")
	accept(t, store, SCOPE, "key", {message_event("$a", "first"), message_event("$b", "second")})
	_, cancelled := cancel(store, a)
	testing.expect_value(t, cancelled, Status.Ok)
	// A job without a room is never sent.
	_, submitted := submit(store, "cli", "cli", `{"workflow":"w"}`, Binding{"/c", "/s", "00", "w", 1, "01", "02"})
	testing.expect_value(t, submitted, Status.Ok)

	head := claim(t, store, SCOPE)
	testing.expect_value(t, head.text, strings.concatenate({"task ", a, " is queued"}, context.temp_allocator))
	settle(t, store, head, .Sent, .Delivered)
	testing.expect_value(t, text_of(t, store, "SELECT remote_receipt_id FROM specialist_outbox WHERE seq=?1", head.seq), "$receipt")
	// The row of b is now older than the second row of a.
	second := claim(t, store, SCOPE)
	testing.expect_value(t, second.text, strings.concatenate({"task ", b, " is queued"}, context.temp_allocator))
	settle(t, store, second, .Sent, .Delivered)

	modify(t, store, "UPDATE specialist_outbox SET state='uncertain' WHERE task_id=?1 AND state='pending'", a)
	accept(t, store, SCOPE, "key", {message_event("$d", "third")})
	_, stopped := cancel(store, matrix_task_id("$d"))
	testing.expect_value(t, stopped, Status.Ok)
	// The uncertain row of a blocks a only.
	third := claim(t, store, SCOPE)
	testing.expect_value(t, third.text, strings.concatenate({"task ", matrix_task_id("$d"), " is queued"}, context.temp_allocator))
	// An unfinished send blocks the row behind it.
	expect_idle(t, store, SCOPE)
	waiting, read := matrix_send_waiting(store, SCOPE)
	testing.expect_value(t, read, Status.Ok)
	testing.expect(t, !waiting)

	other := Matrix_Scope{"acc", "!other:x"}
	accept(t, store, other, "other", {message_event("$o", "elsewhere")})
	expect_idle(t, store, SCOPE)
	expect_idle(t, store, Matrix_Scope{"someone", "!other:x"})
	foreign_head := claim(t, store, other)
	testing.expect_value(t, foreign_head.text, strings.concatenate({"task ", matrix_task_id("$o"), " is queued"}, context.temp_allocator))
	testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_outbox WHERE task_id='cli' AND state<>'pending'"), i64(0))
}

@(test)
old_generation_cannot_settle :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store
	accept(t, store, SCOPE, "key", {message_event("$a", "first")})
	first := claim(t, store, SCOPE)
	modify(t, store, "UPDATE specialist_outbox SET stale_after='2000-01-01T00:00:00Z'")
	second := claim(t, store, SCOPE)
	testing.expect_value(t, second.seq, first.seq)
	testing.expect_value(t, second.generation, first.generation + 1)
	testing.expect_value(t, second.txn, first.txn)
	_, fenced := matrix_send_settle(store, first.seq, first.generation, .Sent, "$late", 0)
	testing.expect_value(t, fenced, Status.Delivery_Fence)
	testing.expect_value(t, row_state(t, store, first.seq), "delivering")
	testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_matrix_sends"), i64(1))
	settle(t, store, second, .Sent, .Delivered)
	testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_matrix_sends"), i64(0))
}

@(private = "file")
age_first :: proc(t: ^testing.T, store: ^Store, seq: i64, offset: string) -> string {
	modify(t, store, "UPDATE specialist_matrix_sends SET first_sent_at=strftime('%Y-%m-%dT%H:%M:%SZ','now',?2) WHERE seq=?1", seq, offset)
	return text_of(t, store, "SELECT first_sent_at FROM specialist_matrix_sends WHERE seq=?1", seq)
}

@(private = "file")
first_time :: proc(t: ^testing.T, store: ^Store, seq: i64) -> string {
	return text_of(t, store, "SELECT first_sent_at FROM specialist_matrix_sends WHERE seq=?1", seq)
}

// One queued send in a room of its own.
@(private = "file")
lone_send :: proc(t: ^testing.T, store: ^Store, name: string) -> Matrix_Scope {
	room := strings.concatenate({"!", name, ":x"}, context.temp_allocator)
	scope := Matrix_Scope{"acc", room}
	event := strings.concatenate({"$", name}, context.temp_allocator)
	accept(t, store, scope, name, {message_event(event, "go")})
	return scope
}

@(test)
unknown_sends_expire :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store

	// Repeated with the same id, then uncertain.
	{
		scope := lone_send(t, store, "a")
		send := claim(t, store, scope)
		settle(t, store, send, .Unknown, .Retry)
		again := claim(t, store, scope)
		testing.expect_value(t, again.txn, send.txn)
		settle(t, store, again, .Unknown, .Retry)
		age_first(t, store, send.seq, "-21 minutes")
		expect_idle(t, store, scope, 1)
		testing.expect_value(t, row_state(t, store, send.seq), "uncertain")
		testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_matrix_sends WHERE seq=?1", send.seq), i64(0))
	}
	// A known failure does not restart the window.
	{
		scope := lone_send(t, store, "b")
		send := claim(t, store, scope)
		settle(t, store, send, .Unknown, .Retry)
		first := age_first(t, store, send.seq, "-1 minutes")
		again := claim(t, store, scope)
		settle(t, store, again, .Retry, .Retry)
		testing.expect_value(t, row_state(t, store, send.seq), "retryable_failure")
		testing.expect_value(t, first_time(t, store, send.seq), first)
		age_first(t, store, send.seq, "-21 minutes")
		expect_idle(t, store, scope, 1)
		testing.expect_value(t, row_state(t, store, send.seq), "uncertain")
	}
	// The window ends while a later attempt is in flight.
	for outcome, i in ([2]sp.Send_Outcome{.Retry, .Halt}) {
		scope := lone_send(t, store, "c" if i == 0 else "d")
		send := claim(t, store, scope)
		settle(t, store, send, .Unknown, .Retry)
		again := claim(t, store, scope)
		age_first(t, store, send.seq, "-21 minutes")
		settle(t, store, again, outcome, .Uncertain)
		testing.expect_value(t, row_state(t, store, send.seq), "uncertain")
	}
	// An attempt that never settled counts as unknown.
	{
		scope := lone_send(t, store, "e")
		send := claim(t, store, scope)
		first := age_first(t, store, send.seq, "-1 minutes")
		modify(t, store, "UPDATE specialist_outbox SET stale_after='2000-01-01T00:00:00Z' WHERE seq=?1", send.seq)
		again := claim(t, store, scope)
		settle(t, store, again, .Retry, .Retry)
		testing.expect_value(t, first_time(t, store, send.seq), first)
		testing.expect_value(t, number(t, store, "SELECT latched FROM specialist_matrix_sends WHERE seq=?1", send.seq), i64(1))
	}
	// Known failures alone never make a send uncertain.
	{
		scope := lone_send(t, store, "g")
		send := claim(t, store, scope)
		settle(t, store, send, .Retry, .Retry)
		testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_matrix_sends WHERE seq=?1", send.seq), i64(0))
		modify(t, store, "UPDATE specialist_outbox SET created_at=strftime('%Y-%m-%dT%H:%M:%SZ','now','-21 minutes') WHERE seq=?1", send.seq)
		claim(t, store, scope)
		testing.expect_value(t, number(t, store, "SELECT latched FROM specialist_matrix_sends WHERE seq=?1", send.seq), i64(0))
	}
}

@(test)
answer_is_posted_once :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store
	job := matrix_task_id("$a")
	accept(t, store, SCOPE, "key", {message_event("$a", "capital of France?")})
	_, submitted := submit(store, "cli", "cli", `{"workflow":"w"}`, Binding{"/c", "/s", "00", "w", 1, "01", "02"})
	testing.expect_value(t, submitted, Status.Ok)
	for task in ([2]string{job, "cli"}) {
		start, started := start_dispatch(store, task)
		testing.expect_value(t, started, Status.Ok)
		testing.expect_value(t, finish_dispatch(store, task, task, start.running_version, true, "Paris"), Status.Ok)
	}
	testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_outbox WHERE task_id='cli' AND json_type(payload,'$.message') IS NOT NULL"), i64(0))
	testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_outbox WHERE task_id=?1 AND json_type(payload,'$.message') IS NOT NULL", job), i64(1))
	want := [4]string {
		strings.concatenate({"task ", job, " is queued"}, context.temp_allocator),
		strings.concatenate({"task ", job, " is owned by specialist-runner and queued"}, context.temp_allocator),
		strings.concatenate({"task ", job, " is running"}, context.temp_allocator),
		strings.concatenate({"task ", job, " is completed\n\nParis"}, context.temp_allocator),
	}
	for text in want {
		send := claim(t, store, SCOPE)
		testing.expect_value(t, send.text, text)
		settle(t, store, send, .Sent, .Delivered)
	}
	expect_idle(t, store, SCOPE)
}

@(test)
report_room_is_reserved_before_the_commit :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store
	events := []Matrix_Event{message_event("$one", "first"), message_event("$two", "second")}
	page := Matrix_Page{"key", "", false, "n", events}
	routing := `{"body":"","workflow":"w"}`
	// The list is empty, or holds one earlier id and has no room for more.
	for prior in 0 ..= 1 {
		failing := Failing_Allocator{backing = context.temp_allocator}
		accepted := make([dynamic]string, 0, prior, failing_allocator(&failing))
		if prior == 1 {append(&accepted, "$earlier")}
		failing.fail_at = failing.calls + 1
		testing.expect_value(t, matrix_accept(store, SCOPE, page, &accepted), Status.Store_Failed)
		testing.expect_value(t, len(accepted), prior)
		if prior == 1 {testing.expect_value(t, accepted[0], "$earlier")}
		testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_tasks"), i64(0))
		testing.expect_value(t, number(t, store, "SELECT count(*) FROM specialist_provider_cursors"), i64(0))
		delete(accepted)
	}
	accepted := make([dynamic]string, context.temp_allocator)
	testing.expect_value(t, matrix_accept(store, SCOPE, page, &accepted), Status.Ok)
	testing.expect_value(t, len(accepted), 2)
	routed, status := matrix_route_waiting(store, SCOPE, routing)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, len(routed), 2)
	// An empty page after it: nothing is accepted or routed a second time.
	testing.expect_value(t, matrix_accept(store, SCOPE, {"key", "n", true, "nn", nil}, &accepted), Status.Ok)
	testing.expect_value(t, len(accepted), 2)
	again, repeated := matrix_route_waiting(store, SCOPE, routing)
	testing.expect_value(t, repeated, Status.Ok)
	testing.expect_value(t, len(again), 0)
}

@(test)
a_failed_row_copy_routes_nothing :: proc(t: ^testing.T) {
	f, ok := matrix_open(t)
	if !ok {return}
	defer matrix_close(&f)
	store := &f.store
	events: [MATRIX_ROUTE_BATCH]Matrix_Event
	for &event, i in events {
		event = message_event(fmt.tprintf("$e%03d", i), "work")
	}
	testing.expect_value(t, len(accept(t, store, SCOPE, "key", events[:])), MATRIX_ROUTE_BATCH)
	routing := `{"body":"","workflow":"w"}`
	routed_count := cstring("SELECT count(*) FROM specialist_continuations WHERE json_extract(payload,'$.workflow')='w'")

	saved := context.temp_allocator
	dry := Failing_Allocator{backing = saved}
	context.temp_allocator = failing_allocator(&dry)
	ids, listed := query_texts(store.db, "SELECT id FROM specialist_continuations ORDER BY id")
	context.temp_allocator = saved
	testing.expect(t, listed && len(ids) == MATRIX_ROUTE_BATCH)
	testing.expect(t, dry.calls > MATRIX_ROUTE_BATCH)

	for position in 1 ..= dry.calls {
		failing := Failing_Allocator{backing = saved, fail_at = position}
		context.temp_allocator = failing_allocator(&failing)
		none, status := matrix_route_waiting(store, SCOPE, routing)
		context.temp_allocator = saved
		testing.expect_value(t, status, Status.Store_Failed)
		testing.expect_value(t, len(none), 0)
	}
	testing.expect_value(t, number(t, store, routed_count), i64(0))
	routed, status := matrix_route_waiting(store, SCOPE, routing)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, len(routed), MATRIX_ROUTE_BATCH)
}
