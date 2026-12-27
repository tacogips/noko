#+test
#+build darwin
package specialisthost

// Rows are synthetic. TMPDIR must have no ancestor that others can write, as
// open_store refuses such a root; the gate supplies a private one.

import sp "../specialist"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
service_open_create :: i32(0x4)

@(private = "file")
service_close :: proc(t: ^testing.T, store: ^Store) {
	if store.db == nil {return}
	if testing.expect_value(t, sqlite3_close(store.db), i32(SQLITE_OK)) {
		store.db = nil
	}
}

// Read through DONE so an attached database or a second main row fails.
@(private = "file")
service_expect_backing :: proc(t: ^testing.T, db: rawptr, expected: string) -> bool {
	stmt, prepared := prepare(db, "PRAGMA database_list", nil)
	if !testing.expect(t, prepared, "prepare database_list") {return false}
	matched := false
	if sqlite3_step(stmt) == SQLITE_ROW &&
	   sqlite3_column_type(stmt, 0) != SQLITE_NULL &&
	   sqlite3_column_int64(stmt, 0) == 0 &&
	   sqlite3_column_type(stmt, 1) != SQLITE_NULL &&
	   sqlite3_column_type(stmt, 2) != SQLITE_NULL {
		name, named := column_copy(stmt, 1)
		file, copied := column_copy(stmt, 2)
		matched = named && name == "main" && copied && len(file) == len(expected) && file == expected &&
			sqlite3_step(stmt) == SQLITE_DONE
	}
	closed := testing.expect_value(t, finalize(stmt), i32(SQLITE_OK))
	return testing.expect(t, matched, "database_list must contain exactly main with the expected filename") && closed
}

@(private = "file")
service_memory_open :: proc(t: ^testing.T) -> (Store, bool) {
	local: Store
	defer service_close(t, &local)
	rc := sqlite3_open_v2(":memory:", &local.db, OPEN_READWRITE | service_open_create | OPEN_NOFOLLOW, nil)
	if !testing.expect(t, rc == SQLITE_OK && local.db != nil, "open in-memory SQLite") {return {}, false}
	_, ready := execute(local.db, "PRAGMA busy_timeout=2000")
	if !testing.expect(t, ready, "set busy_timeout") {return {}, false}
	if !testing.expect_value(t, admit_schema(local.db, .Create), Status.Ok) {return {}, false}
	if !service_expect_backing(t, local.db, "") {return {}, false}
	store := Store{local.db}
	local.db = nil
	return store, true
}

@(private = "file")
service_expect_disk :: proc(t: ^testing.T, f: ^Fixture) {
	full, unjoined := strings.concatenate({f.root, "/", DATABASE_NAME}, context.temp_allocator)
	if !testing.expect(t, unjoined == nil && f.root != "", "construct disk witness path") {return}
	path, uncloned := strings.clone_to_cstring(full, context.temp_allocator)
	if !testing.expect(t, uncloned == nil, "terminate disk witness path") {return}
	service_expect_backing(t, f.store.db, full)
	leaf: posix.stat_t
	if !testing.expect(t, posix.lstat(path, &leaf) == .OK, "stat disk witness") {return}
	testing.expect(t, posix.S_ISREG(leaf.st_mode) && leaf.st_uid == posix.geteuid() &&
		leaf.st_nlink == 1 && transmute(u16)leaf.st_mode & 0o077 == 0, "disk witness must be a private regular file")
}

@(private = "file")
service_expect_pragma :: proc(t: ^testing.T, db: rawptr, sql: cstring, want: i64) {
	stmt, prepared := prepare(db, sql, nil)
	if !testing.expectf(t, prepared, "prepare %s", sql) {return}
	defer testing.expect_value(t, finalize(stmt), i32(SQLITE_OK))
	if !testing.expectf(t, sqlite3_step(stmt) == SQLITE_ROW, "read %s", sql) {return}
	testing.expect(t, sqlite3_column_type(stmt, 0) != SQLITE_NULL)
	testing.expect_value(t, sqlite3_column_int64(stmt, 0), want)
	testing.expect_value(t, sqlite3_step(stmt), i32(SQLITE_DONE))
}

@(private = "file")
service_expect_same_schema :: proc(t: ^testing.T, disk_db, memory_db: rawptr) {
	sql :: "SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type,name,tbl_name"
	disk, disk_ready := prepare(disk_db, sql, nil)
	if !testing.expect(t, disk_ready, "prepare disk schema query") {return}
	defer testing.expect_value(t, finalize(disk), i32(SQLITE_OK))
	memory, memory_ready := prepare(memory_db, sql, nil)
	if !testing.expect(t, memory_ready, "prepare memory schema query") {return}
	defer testing.expect_value(t, finalize(memory), i32(SQLITE_OK))
	rows := 0
	for {
		disk_rc, memory_rc := sqlite3_step(disk), sqlite3_step(memory)
		if disk_rc == SQLITE_DONE && memory_rc == SQLITE_DONE {
			testing.expect(t, rows > 0, "the admitted schema must be nonempty")
			return
		}
		if !testing.expect(t, disk_rc == SQLITE_ROW && memory_rc == SQLITE_ROW,
			"both schema streams must have the same complete rows") {return}
		for col in i32(0) ..< 4 {
			disk_null := sqlite3_column_type(disk, col) == SQLITE_NULL
			memory_null := sqlite3_column_type(memory, col) == SQLITE_NULL
			if !testing.expect(t, disk_null == memory_null && (col == 3 || !disk_null),
				"only the schema SQL field may be NULL, and both arms must agree") {return}
			if disk_null {continue}
			disk_text, disk_copied := column_copy(disk, col)
			memory_text, memory_copied := column_copy(memory, col)
			if !testing.expect(t, disk_copied && memory_copied, "copy schema fields") {return}
			testing.expect_value(t, memory_text, disk_text)
		}
		rows += 1
	}
}

@(private = "file")
service_parity_id :: "service-parity"

@(private = "file")
service_Fact :: struct {
	seq, generation: i64,
	task, destination, state, operation, payload: string,
}

// All text is copied into the test's temporary allocator, which outlives both
// reads of the outbox and the comparison between connections.
@(private = "file")
service_expect_facts :: proc(t: ^testing.T, store: ^Store) -> [3]service_Fact {
	stmt, prepared := prepare(store.db,
		"SELECT seq,generation,task_id,destination,state,operation,payload FROM specialist_outbox ORDER BY seq", nil)
	if !testing.expect(t, prepared, "prepare outbox query") {return {}}
	defer testing.expect_value(t, finalize(stmt), i32(SQLITE_OK))
	states := [3]sp.Task_State{.Queued, .Cancel_Requested, .Cancelled}
	payloads := [3]string{
		`{"state":"queued","version":0,"owner":null}`,
		`{"state":"cancel_requested","version":1,"owner":null}`,
		`{"state":"cancelled","version":2,"owner":null}`,
	}
	facts: [3]service_Fact
	for state, i in states {
		if !testing.expect_value(t, sqlite3_step(stmt), i32(SQLITE_ROW)) {return {}}
		if !testing.expect(t, sqlite3_column_type(stmt, 0) != SQLITE_NULL &&
			sqlite3_column_type(stmt, 1) != SQLITE_NULL, "read outbox integers") {return {}}
		fact := &facts[i]
		fact.seq = sqlite3_column_int64(stmt, 0)
		fact.generation = sqlite3_column_int64(stmt, 1)
		for field, col in ([5]^string{&fact.task, &fact.destination, &fact.state, &fact.operation, &fact.payload}) {
			if !testing.expect(t, sqlite3_column_type(stmt, i32(col + 2)) != SQLITE_NULL, "read outbox text") {return {}}
			value, copied := column_copy(stmt, i32(col + 2))
			if !testing.expect(t, copied, "copy outbox text") {return {}}
			field^ = value
		}
		testing.expect_value(t, fact^, service_Fact{i64(i + 1), 0, service_parity_id, "cli", "pending",
			sp.state_name(state), payloads[i]})
	}
	testing.expect_value(t, sqlite3_step(stmt), i32(SQLITE_DONE))
	return facts
}

@(private = "file")
service_Lifecycle :: struct {
	queued, requested, cancelled: Task,
	settled, repeated: i64,
	facts: [3]service_Fact,
}

@(private = "file")
service_lifecycle_witness :: proc(t: ^testing.T, store: ^Store) -> service_Lifecycle {
	id :: service_parity_id
	binding := Binding{"/synthetic/config", "/synthetic/store", "00", "flow", 1, "01", "02"}
	created, submitted := submit(store, id, "cli", `{"workflow":"flow"}`, binding)
	testing.expect_value(t, submitted, Status.Ok)
	testing.expect(t, created)
	queued, queued_read := task_read(store, id)
	testing.expect_value(t, queued_read, Status.Ok)
	testing.expect_value(t, queued, Task{state = sp.state_name(.Queued)})

	requested, status := cancel(store, id)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, requested, Task{state = sp.state_name(.Cancel_Requested), version = 1})
	stored_request, request_read := task_read(store, id)
	testing.expect_value(t, request_read, Status.Ok)
	testing.expect_value(t, stored_request, requested)

	first, settled := settle_cancelled(store)
	testing.expect_value(t, settled, Status.Ok)
	testing.expect_value(t, first, i64(1))
	task, read := task_read(store, id)
	testing.expect_value(t, read, Status.Ok)
	testing.expect_value(t, task, Task{state = sp.state_name(.Cancelled), version = 2})
	facts := service_expect_facts(t, store)

	again, repeated := settle_cancelled(store)
	testing.expect_value(t, repeated, Status.Ok)
	testing.expect_value(t, again, i64(0))
	after, reread := task_read(store, id)
	testing.expect_value(t, reread, Status.Ok)
	testing.expect_value(t, after, task)
	testing.expect_value(t, service_expect_facts(t, store), facts)
	return {queued, requested, task, first, again, facts}
}

@(private = "file")
service_expect_backing_parity :: proc(t: ^testing.T) {
	disk, disk_ready := fixture_open(t)
	if !disk_ready {return}
	defer {
		service_close(t, &disk.store)
		if disk.store.db == nil {fixture_close(&disk)}
	}
	memory, memory_ready := service_memory_open(t)
	if !memory_ready {return}
	defer service_close(t, &memory)

	service_expect_disk(t, &disk)
	for db in ([2]rawptr{disk.store.db, memory.db}) {
		service_expect_pragma(t, db, "PRAGMA application_id", i64(APPLICATION_ID))
		service_expect_pragma(t, db, "PRAGMA busy_timeout", 2000)
	}
	service_expect_same_schema(t, disk.store.db, memory.db)
	disk_result := service_lifecycle_witness(t, &disk.store)
	memory_result := service_lifecycle_witness(t, &memory)
	testing.expect_value(t, memory_result, disk_result)
}

@(private = "file")
add :: proc(t: ^testing.T, store: ^Store, id: string) {
	binding := Binding {
		config_root = "/synthetic/config",
		store_root  = "/synthetic/store",
		authority   = "00",
		workflow    = "flow",
		sequence    = 1,
		revision    = "01",
		instance    = "02",
	}
	_, status := submit(store, id, "cli", `{"workflow":"flow"}`, binding)
	testing.expect_value(t, status, Status.Ok)
}

@(private = "file")
change :: proc(t: ^testing.T, store: ^Store, statement: cstring, args: ..Value) {
	_, ok := execute(store.db, statement, ..args)
	testing.expect(t, ok)
}

@(private = "file")
expect_task :: proc(t: ^testing.T, store: ^Store, id: string, state: sp.Task_State, version: i64, owned: bool) {
	task, status := task_read(store, id)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, task.state, sp.state_name(state))
	testing.expect_value(t, task.version, version)
	testing.expect_value(t, task.has_owner, owned)
}

@(private = "file")
dispatch_is :: proc(t: ^testing.T, store: ^Store, id: string, state: sp.Dispatch_State) {
	row, ok := query(store.db, "SELECT state FROM specialist_dispatches WHERE dispatch_id=?1", 1, id)
	testing.expect(t, ok && row.found)
	testing.expect_value(t, row.texts[0], sp.dispatch_state_name(state))
}

@(private = "file")
outbox_count :: proc(t: ^testing.T, store: ^Store) -> i64 {
	row, ok := query(store.db, "SELECT count(*) FROM specialist_outbox", 1)
	testing.expect(t, ok && row.found)
	return row.integers[0]
}

// An equal request reuses its rows and another one conflicts. The payload was
// picked, and its digest computed, with Python's hashlib: the first byte has a
// leading zero and the digest has letters from A to F.
@(private = "file")
equal_requests_reuse_their_rows :: proc(t: ^testing.T) {
	PAYLOAD :: `{"n":1,"workflow":"flow"}`
	HEX :: "0387FC2435C6DF69FE92A09837CF62915F4C43423E6D61584C8550AFF970278D"

	// The comparison needs no memory.
	digest := request_hash("cli", PAYLOAD)
	lower :: "0387fc2435c6df69fe92a09837cf62915f4c43423e6d61584c8550aff970278d"
	matched: [5]bool
	{
		context.allocator = mem.panic_allocator()
		context.temp_allocator = mem.panic_allocator()
		matched = {
			same_request(HEX, digest),
			same_request(lower, digest),
			same_request(HEX[:len(HEX) - 1], digest),
			same_request("0387FC2435C6DF69FE92A09837CF62915F4C43423E6D61584C8550AFF9702780", digest),
			same_request("", digest),
		}
	}
	testing.expect_value(t, matched, [5]bool{true, false, false, false, false})

	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	binding := Binding{"/synthetic/config", "/synthetic/store", "00", "flow", 1, "01", "02"}
	counted :: proc(t: ^testing.T, store: ^Store) -> [3]i64 {
		out: [3]i64
		for statement, i in ([3]cstring {
			"SELECT count(*) FROM specialist_tasks",
			"SELECT count(*) FROM specialist_continuations",
			"SELECT count(*) FROM specialist_task_catalog_bindings",
		}) {
			row, read := query(store.db, statement, 1)
			testing.expect(t, read && row.found)
			out[i] = row.integers[0]
		}
		return out
	}
	created, status := submit(store, "s", "cli", PAYLOAD, binding)
	testing.expect(t, created)
	testing.expect_value(t, status, Status.Ok)
	row, read := query(store.db, "SELECT hex(request_hash) FROM specialist_tasks WHERE task_id='s'", 1)
	testing.expect(t, read && row.found)
	testing.expect_value(t, row.texts[0], HEX)
	_, cancelled := cancel(store, "s")
	testing.expect_value(t, cancelled, Status.Ok)
	before, _ := task_read(store, "s")
	again, repeated := submit(store, "s", "cli", PAYLOAD, binding)
	testing.expect(t, !again)
	testing.expect_value(t, repeated, Status.Ok)
	after, _ := task_read(store, "s")
	testing.expect_value(t, after.version, before.version)
	testing.expect_value(t, after.state, before.state)
	testing.expect_value(t, counted(t, store), [3]i64{1, 1, 1})
	_, changed := submit(store, "s", "cli", `{"workflow":"other"}`, binding)
	testing.expect_value(t, changed, Status.Conflict)
	testing.expect_value(t, counted(t, store), [3]i64{1, 1, 1})

	fresh, first := ingest_mock_event(store, "m", "cli", "e1", PAYLOAD, "key", "c1")
	testing.expect(t, fresh)
	testing.expect_value(t, first, Status.Ok)
	fresh, first = ingest_mock_event(store, "m", "cli", "e1", PAYLOAD, "key", "c1")
	testing.expect(t, !fresh)
	testing.expect_value(t, first, Status.Ok)
	testing.expect_value(t, counted(t, store), [3]i64{2, 2, 1})
	_, conflicted := ingest_mock_event(store, "m", "cli", "e2", `{"workflow":"other"}`, "key", "c2")
	testing.expect_value(t, conflicted, Status.Conflict)
	testing.expect_value(t, counted(t, store), [3]i64{2, 2, 1})
	cursor, found, got := get_cursor(store, "key")
	testing.expect(t, found && got == .Ok)
	testing.expect_value(t, cursor, "c1")
}

@(test)
unstarted_cancels_settle_once :: proc(t: ^testing.T) {
	equal_requests_reuse_their_rows(t)
	service_expect_backing_parity(t)
	memory, ok := service_memory_open(t)
	if !ok {return}
	defer service_close(t, &memory)
	store := &memory
	for id in ([4]string{"a", "b", "c", "p"}) {add(t, store, id)}
	_, started := start_dispatch(store, "b")
	testing.expect_value(t, started, Status.Ok)
	for id in ([3]string{"a", "b", "p"}) {
		_, status := cancel(store, id)
		testing.expect_value(t, status, Status.Ok)
	}
	change(t, store, "INSERT INTO specialist_dispatches VALUES('p','p','child-p','prepared',0)")

	settled, status := settle_cancelled(store)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, settled, i64(2))
	expect_task(t, store, "a", .Cancelled, 2, false)
	expect_task(t, store, "p", .Cancelled, 2, false)
	dispatch_is(t, store, "p", .Completed)
	expect_task(t, store, "b", .Cancel_Requested, 3, true)
	dispatch_is(t, store, "b", .Running)
	expect_task(t, store, "c", .Queued, 0, false)

	// Insert, cancel and settlement.
	rows, counted := query(store.db, "SELECT count(*) FROM specialist_outbox WHERE task_id='a'", 1)
	last, read := query(store.db, "SELECT operation FROM specialist_outbox WHERE task_id='a' ORDER BY seq DESC LIMIT 1", 1)
	testing.expect(t, counted && read)
	testing.expect_value(t, rows.integers[0], i64(3))
	testing.expect_value(t, last.texts[0], sp.state_name(.Cancelled))

	before := outbox_count(t, store)
	again, repeated := settle_cancelled(store)
	testing.expect_value(t, repeated, Status.Ok)
	testing.expect_value(t, again, i64(0))
	testing.expect_value(t, outbox_count(t, store), before)

	_, relaunch := start_dispatch(store, "a")
	testing.expect_value(t, relaunch, Status.Invalid_Transition)

	testing.expect_value(t, fence_cancelled_dispatch(store, "b", "b"), Status.Ok)
	fenced, after := settle_cancelled(store)
	testing.expect_value(t, after, Status.Ok)
	testing.expect_value(t, fenced, i64(0))
}

@(test)
settlement_never_wraps_the_version :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	add(t, store, "a")
	change(t, store, "UPDATE specialist_tasks SET state=?1,version=?2 WHERE task_id='a'",
		sp.state_name(.Cancel_Requested), max(i64))
	settled, status := settle_cancelled(store)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, settled, i64(0))
	expect_task(t, store, "a", .Cancel_Requested, max(i64), false)
	// No transaction was left open.
	add(t, store, "b")
	// The task without a successor version takes no place in the limit.
	_, cancelled := cancel(store, "b")
	testing.expect_value(t, cancelled, Status.Ok)
	behind, next := settle_cancelled(store, 1)
	testing.expect_value(t, next, Status.Ok)
	testing.expect_value(t, behind, i64(1))
	expect_task(t, store, "b", .Cancelled, 2, false)
	expect_task(t, store, "a", .Cancel_Requested, max(i64), false)
}

@(test)
settlement_is_bounded_by_the_limit :: proc(t: ^testing.T) {
	memory, ok := service_memory_open(t)
	if !ok {return}
	defer service_close(t, &memory)
	store := &memory
	for id in ([3]string{"a", "b", "c"}) {
		add(t, store, id)
		_, status := cancel(store, id)
		testing.expect_value(t, status, Status.Ok)
	}

	first, one := settle_cancelled(store, 2)
	testing.expect_value(t, one, Status.Ok)
	testing.expect_value(t, first, i64(2))
	expect_task(t, store, "a", .Cancelled, 2, false)
	expect_task(t, store, "b", .Cancelled, 2, false)
	expect_task(t, store, "c", .Cancel_Requested, 1, false)

	second, two := settle_cancelled(store, 2)
	testing.expect_value(t, two, Status.Ok)
	testing.expect_value(t, second, i64(1))
	expect_task(t, store, "c", .Cancelled, 2, false)

	third, three := settle_cancelled(store, 2)
	testing.expect_value(t, three, Status.Ok)
	testing.expect_value(t, third, i64(0))
}

@(private = "file")
expect_next :: proc(t: ^testing.T, store: ^Store, after, task, dispatch: string) {
	job, found, status := next_dispatchable(store, after)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, found, task != "")
	testing.expect_value(t, job.task_id, task)
	testing.expect_value(t, job.dispatch_id, dispatch)
}

@(test)
next_job_follows_id_order :: proc(t: ^testing.T) {
	memory, ok := service_memory_open(t)
	if !ok {return}
	defer service_close(t, &memory)
	store := &memory
	for id in ([5]string{"c", "a", "b", "d", "e"}) {add(t, store, id)}
	_, status := cancel(store, "b")
	testing.expect_value(t, status, Status.Ok)
	change(t, store, "UPDATE specialist_tasks SET owner='someone' WHERE task_id='d'")
	change(t, store, "UPDATE specialist_continuations SET payload='{}' WHERE task_id='e'")

	expect_next(t, store, "", "a", "a")
	expect_next(t, store, "a", "c", "c")
	expect_next(t, store, "c", "", "")

	change(t, store, "INSERT INTO specialist_dispatches VALUES('d-a','a','child-a','prepared',0)")
	expect_next(t, store, "", "a", "d-a")
}

@(private = "file")
mark_of :: proc(t: ^testing.T, store: ^Store) -> i64 {
	mark, status := change_mark(store)
	testing.expect_value(t, status, Status.Ok)
	return mark
}

@(test)
change_mark_sees_other_connections :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	other, opened := open_store(f.root, .Write, open_directory_fixture)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	defer close_store(&other)

	start := mark_of(t, &f.store)
	_, read := task_read(&f.store, "a")
	testing.expect_value(t, read, Status.Not_Found)
	add(t, &f.store, "a")
	testing.expect_value(t, mark_of(t, &f.store), start)

	add(t, &other, "b")
	changed := mark_of(t, &f.store)
	testing.expect(t, changed != start)
	testing.expect_value(t, mark_of(t, &f.store), changed)
}

@(test)
new_job_is_visible_without_reopening :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	other, opened := open_store(f.root, .Write, open_directory_fixture)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	defer close_store(&other)

	expect_next(t, &f.store, "", "", "")
	add(t, &other, "a")
	expect_next(t, &f.store, "", "a", "a")
}

// Fails one allocation of the wrapped allocator, counted from one. Zero fails
// none, so that a dry run gives the number of positions.
@(private)
Failing_Allocator :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
}

@(private)
failing_allocator :: proc(f: ^Failing_Allocator) -> mem.Allocator {
	return {failing_proc, f}
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
a_short_list_is_never_returned :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	empty, read := query_texts(store.db, "SELECT ''")
	testing.expect(t, read && len(empty) == 1 && empty[0] == "")
	null, converted := query_texts(store.db, "SELECT NULL")
	testing.expect(t, !converted && len(null) == 0)
	none, found := query_texts(store.db, "SELECT task_id FROM specialist_tasks")
	testing.expect(t, found && len(none) == 0)
}

@(test)
a_failed_row_copy_settles_nothing :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	// More than one growth of the list, and a copy for every id.
	CANCELS :: 64
	for i in 0 ..< CANCELS {
		id := fmt.tprintf("job-%02d", i)
		add(t, store, id)
		_, status := cancel(store, id)
		testing.expect_value(t, status, Status.Ok)
	}
	saved := context.temp_allocator
	dry := Failing_Allocator{backing = saved}
	context.temp_allocator = failing_allocator(&dry)
	ids, listed := query_texts(store.db, "SELECT task_id FROM specialist_tasks ORDER BY task_id")
	context.temp_allocator = saved
	testing.expect(t, listed && len(ids) == CANCELS)
	testing.expect(t, dry.calls > CANCELS)

	before := outbox_count(t, store)
	for position in 1 ..= dry.calls {
		failing := Failing_Allocator{backing = saved, fail_at = position}
		context.temp_allocator = failing_allocator(&failing)
		settled, status := settle_cancelled(store, CANCELS)
		context.temp_allocator = saved
		testing.expect_value(t, status, Status.Store_Failed)
		testing.expect_value(t, settled, i64(0))
	}
	testing.expect_value(t, outbox_count(t, store), before)
	settled, status := settle_cancelled(store, CANCELS)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, settled, i64(CANCELS))
}

@(test)
a_superseded_service_claims_nothing :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	other, opened := open_store(f.root, .Write, open_directory_fixture)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	defer close_store(&other)
	add(t, store, "a")
	old, first := acquire_lease(store, "service", "old", 5)
	testing.expect_value(t, first, Status.Ok)
	testing.expect_value(t, renew_lease(store, "service", "old", old.generation, 5), Status.Ok)
	// The old coordinator is paused here. Its lease runs out and another takes it.
	change(t, &other, "UPDATE specialist_service_leases SET stale_after='2000-01-01T00:00:00Z'")
	new_lease, second := acquire_lease(&other, "service", "new", 5)
	testing.expect_value(t, second, Status.Ok)

	before := outbox_count(t, store)
	for claim in ([2]Lease_Claim{{"service", "old", old.generation}, {"service", "new", old.generation}}) {
		_, status := start_dispatch(store, "a", claim)
		testing.expect_value(t, status, Status.Lease_Held)
	}
	expect_task(t, store, "a", .Queued, 0, false)
	testing.expect_value(t, outbox_count(t, store), before)
	rows, counted := query(store.db, "SELECT count(*) FROM specialist_dispatches", 1)
	testing.expect(t, counted && rows.integers[0] == 0)

	_, claimed := start_dispatch(&other, "a", Lease_Claim{"service", "new", new_lease.generation})
	testing.expect_value(t, claimed, Status.Ok)
	_, again := start_dispatch(&other, "a", Lease_Claim{"service", "new", new_lease.generation})
	testing.expect_value(t, again, Status.Invalid_Transition)
	// An explicit execute needs no lease.
	add(t, store, "b")
	_, explicit := start_dispatch(store, "b")
	testing.expect_value(t, explicit, Status.Ok)
}

@(private = "file", thread_local)
cancel_reads: int

// The cancel state cannot be read from the given read on.
@(private = "file")
unreadable :: proc(store: ^Store, task_id: string) -> (bool, Status) {
	return false, .Store_Failed
}

@(private = "file")
unreadable_after_one :: proc(store: ^Store, task_id: string) -> (bool, Status) {
	cancel_reads += 1
	if cancel_reads > 1 {return false, .Store_Failed}
	return is_cancel_requested(store, task_id)
}

@(private = "file")
started_run :: proc(t: ^testing.T, store: ^Store, id: string) -> Run_Result {
	add(t, store, id)
	start, status := start_dispatch(store, id)
	testing.expect_value(t, status, Status.Ok)
	return {dispatch_id = id, task_id = id, running_version = start.running_version, succeeded = true}
}

@(test)
an_unreadable_state_records_no_failure :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	run := started_run(t, store, "a")
	before := outbox_count(t, store)

	end, status := settle_run(store, run, unreadable)
	testing.expect_value(t, end, Run_End.Broken)
	testing.expect_value(t, status, Status.Store_Failed)

	// The finish is refused and the recheck cannot be read.
	cancel_reads = 0
	stale := run
	stale.running_version -= 1
	end, status = settle_run(store, stale, unreadable_after_one)
	testing.expect_value(t, end, Run_End.Broken)
	testing.expect_value(t, status, Status.Store_Failed)

	lost := run
	lost.store_lost = true
	end, _ = settle_run(store, lost)
	testing.expect_value(t, end, Run_End.Broken)

	expect_task(t, store, "a", .Running, run.running_version, true)
	dispatch_is(t, store, "a", .Running)
	testing.expect_value(t, outbox_count(t, store), before)
	// The effect is not claimed a second time.
	_, again := start_dispatch(store, "a")
	testing.expect_value(t, again, Status.Invalid_Transition)
}

@(test)
a_cancel_wins_over_the_finish :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	run := started_run(t, store, "a")
	_, cancelled := cancel(store, "a")
	testing.expect_value(t, cancelled, Status.Ok)
	end, status := settle_run(store, run)
	testing.expect_value(t, end, Run_End.Cancelled)
	testing.expect_value(t, status, Status.Ok)
	expect_task(t, store, "a", .Cancel_Requested, run.running_version + 1, true)
	dispatch_is(t, store, "a", .Recovery_Required)

	plain := started_run(t, store, "b")
	end, status = settle_run(store, plain)
	testing.expect_value(t, end, Run_End.Completed)
	failed := started_run(t, store, "c")
	failed.succeeded = false
	end, status = settle_run(store, failed)
	testing.expect_value(t, end, Run_End.Failed)
	testing.expect_value(t, status, Status.Ok)
	expect_task(t, store, "c", .Failed, failed.running_version + 1, true)
}

@(private = "file")
lock_file :: proc(f: ^Fixture, id: string) -> cstring {
	path, ok := run_lock_path(f.root, id)
	assert(ok)
	return path
}

@(test)
a_fifo_run_lock_is_refused :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	run := started_run(t, store, "a")
	path := lock_file(&f, "a")
	defer _ = posix.unlink(path)
	if !testing.expect(t, posix.mkfifo(path, {.IRUSR, .IWUSR}) == .OK) {return}

	// No reader: a blocking open would never return.
	_, held := hold_run(f.root, "a")
	testing.expect_value(t, held, Run_Hold.Unusable)
	recovered, status := recover_orphans(store, f.root)
	testing.expect_value(t, status, Status.Unsafe_Path)
	testing.expect_value(t, recovered, i64(0))
	dispatch_is(t, store, "a", .Running)
	expect_task(t, store, "a", .Running, run.running_version, true)
	left: posix.stat_t
	testing.expect(t, posix.lstat(path, &left) == .OK && posix.S_ISFIFO(left.st_mode))
}

@(test)
a_run_lock_proves_a_live_owner :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	started_run(t, store, "a")
	lock, first := hold_run(f.root, "a")
	testing.expect_value(t, first, Run_Hold.Held)
	_, second := hold_run(f.root, "a")
	testing.expect_value(t, second, Run_Hold.Live)
	recovered, status := recover_orphans(store, f.root)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, recovered, i64(0))
	dispatch_is(t, store, "a", .Running)

	// Abandoned: the file stays and nobody holds it.
	_ = posix.close(lock.fd)
	recovered, status = recover_orphans(store, f.root)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, recovered, i64(1))
	dispatch_is(t, store, "a", .Recovery_Required)
	left: posix.stat_t
	testing.expect(t, posix.lstat(lock.path, &left) != .OK)

	// A release leaves a leaf that another file replaced.
	mine, held := hold_run(f.root, "b")
	testing.expect_value(t, held, Run_Hold.Held)
	path := lock_file(&f, "b")
	testing.expect(t, posix.unlink(path) == .OK)
	other := posix.open(path, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	testing.expect(t, other >= 0)
	_ = posix.close(other)
	release_run(&mine)
	testing.expect(t, posix.lstat(path, &left) == .OK)
	testing.expect(t, posix.unlink(path) == .OK)
}

// Where the seam keeps the file that hold_run locked, under another name.
@(private = "file", thread_local)
locked_aside: cstring

// Removes the leaf between the lock and the identity check.
@(private = "file")
remove_leaf :: proc(path: cstring) {
	assert(posix.link(path, locked_aside) == .OK)
	assert(posix.unlink(path) == .OK)
}

// The same, and another file takes the name.
@(private = "file")
replace_leaf :: proc(path: cstring) {
	remove_leaf(path)
	other := posix.open(path, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	assert(other >= 0)
	_ = posix.close(other)
}

@(test)
a_lock_on_a_lost_leaf_is_unusable :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	run := started_run(t, store, "a")
	path := lock_file(&f, "a")
	aside, unjoined := strings.concatenate({f.root, "/aside"}, context.temp_allocator)
	if !testing.expect(t, unjoined == nil) {return}
	uncloned: runtime.Allocator_Error
	locked_aside, uncloned = strings.clone_to_cstring(aside, context.temp_allocator)
	if !testing.expect(t, uncloned == nil) {return}
	defer _ = posix.unlink(path)
	defer _ = posix.unlink(locked_aside)
	for seam, index in ([2]Lock_Seam{replace_leaf, remove_leaf}) {
		_ = posix.unlink(path)
		_ = posix.unlink(locked_aside)
		_, held := hold_run(f.root, "a", seam)
		testing.expect_value(t, held, Run_Hold.Unusable)
		// The descriptor was closed: its lock is free on the file that it named.
		again := posix.open(locked_aside, {.WRONLY, .CLOEXEC}, {})
		if testing.expect(t, again >= 0) {
			testing.expect_value(t, run_flock(i32(again), LOCK_EX | LOCK_NB), i32(0))
			_ = posix.close(again)
		}
		left: posix.stat_t
		// The replacement stays; a missing leaf was created by no one else.
		testing.expect_value(t, posix.lstat(path, &left) == .OK, index == 0)

		_ = posix.unlink(path)
		_ = posix.unlink(locked_aside)
		recovered, status := recover_orphans(store, f.root, seam)
		testing.expect_value(t, status, Status.Unsafe_Path)
		testing.expect_value(t, recovered, i64(0))
		testing.expect_value(t, posix.lstat(path, &left) == .OK, index == 0)
		dispatch_is(t, store, "a", .Running)
		expect_task(t, store, "a", .Running, run.running_version, true)
	}
}

@(private = "file")
count_of :: proc(t: ^testing.T, store: ^Store, statement: cstring, args: ..Value) -> i64 {
	row, ok := query(store.db, statement, 1, ..args)
	testing.expect(t, ok && row.found)
	return row.integers[0]
}

// "job", computed with Python's hashlib over the length prefixed id.
@(private = "file")
JOB_CHILD :: "specialist-0eeb93ed7c752c974389e72f04c823bd30a2963c54b65fa000a925e7712793ee"

// Every allocation of a preview and of a locked start is refused in turn. A
// refused one shows no start and changes nothing, so no empty child is bound.
@(test)
an_incomplete_child_id_claims_nothing :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	add(t, store, "job")
	before := outbox_count(t, store)
	saved := context.temp_allocator
	for locked in ([2]bool{false, true}) {
		refused := 0
		for position in 1 ..= 200 {
			failing := Failing_Allocator{backing = saved, fail_at = position}
			context.temp_allocator = failing_allocator(&failing)
			start: Dispatch_Start
			status: Status
			if locked {
				start, status = start_dispatch(store, "job")
			} else {
				start, status = dispatch_preview(store, "job")
			}
			context.temp_allocator = saved
			if status == .Ok {
				// Success only when no refusal fired: none is swallowed.
				testing.expect(t, failing.calls < position)
				testing.expect_value(t, start.child_session, JOB_CHILD)
				break
			}
			refused += 1
			testing.expect_value(t, status, Status.Store_Failed)
			testing.expect_value(t, start.child_session, "")
			expect_task(t, store, "job", .Queued, 0, false)
			testing.expect_value(t, outbox_count(t, store), before)
			testing.expect_value(t, count_of(t, store, "SELECT count(*) FROM specialist_dispatches"), i64(0))
		}
		testing.expect(t, refused > 0)
	}
	// One claim, with the exact child.
	expect_task(t, store, "job", .Running, 2, true)
	testing.expect_value(t, count_of(t, store, "SELECT count(*) FROM specialist_dispatches WHERE child_session_id=?1", JOB_CHILD), i64(1))
	_, again := start_dispatch(store, "job")
	testing.expect_value(t, again, Status.Invalid_Transition)
}

// Ended jobs, each with its continuation and dispatch. Their ids sort before
// every live one.
@(private = "file")
seed_history :: proc(t: ^testing.T, store: ^Store, rows: i64) {
	change(t, store, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<?1) INSERT INTO specialist_tasks(task_id,principal,request_hash,state,created_at,event_at) SELECT printf('h%06d',i),'cli',x'00','completed','2000-01-01T00:00:00Z','2000-01-01T00:00:00Z' FROM n", rows)
	change(t, store, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<?1) INSERT INTO specialist_continuations(id,task_id,payload) SELECT printf('h%06d',i),printf('h%06d',i),'{\"workflow\":\"w\"}' FROM n", rows)
	change(t, store, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<?1) INSERT INTO specialist_dispatches(dispatch_id,task_id,child_session_id,state,launch_phase) SELECT printf('h%06d',i),printf('h%06d',i),printf('c%06d',i),'completed',0 FROM n", rows)
}

// The prefix includes SQLite's exact search form for this alias.
@(private = "file")
searches_index :: proc(detail, prefix, index, predicate: string) -> bool {
	if !strings.has_prefix(detail, prefix) {return false}
	rest := detail[len(prefix):]
	if !strings.has_prefix(rest, index) {return false}
	rest = rest[len(index):]
	if !strings.has_prefix(rest, " (") {return false}
	return predicate == "" || strings.has_prefix(rest[2:], predicate)
}

// Whether the plan of a statement searches the table of that alias through that
// index. Every row of the plan must be read; a partial plan proves nothing.
@(private = "file")
expect_search :: proc(t: ^testing.T, store: ^Store, explain: cstring, alias, index: string, want: bool, search_form := " USING ", predicate := "", loc := #caller_location) {
	stmt, ok := prepare(store.db, explain, {})
	if !testing.expect(t, ok, loc = loc) {return}
	prefix, prefixed := strings.concatenate({"SEARCH ", alias, search_form}, context.temp_allocator)
	complete := prefixed == nil
	found, rows := false, 0
	rc := sqlite3_step(stmt)
	for rc == SQLITE_ROW {
		detail, copied := column_copy(stmt, 3)
		if !copied {
			complete = false
			break
		}
		rows += 1
		if strings.has_prefix(detail, prefix) {
			index_kind := "INDEX "
			if search_form == " USING " && strings.has_prefix(detail[len(prefix):], "COVERING ") {
				index_kind = "COVERING INDEX "
			}
			search_prefix, err := strings.concatenate({prefix, index_kind}, context.temp_allocator)
			if err != nil {complete = false}
			if err == nil && searches_index(detail, search_prefix, index, predicate) {found = true}
		}
		rc = sqlite3_step(stmt)
	}
	complete = complete && rc == SQLITE_DONE
	complete = finalize(stmt) == SQLITE_OK && complete
	testing.expect(t, complete && rows > 0, "the plan was not read whole", loc = loc)
	testing.expectf(t, found == want, "%s through %s: %v", alias, index, found, loc = loc)
}

// With the same live jobs, twice the history costs an empty look, a late match,
// its first payload and a settlement the same steps.
@(test)
job_looks_visit_no_ended_history :: proc(t: ^testing.T) {
	prefix :: "SEARCH c EXISTS USING INDEX "
	index :: "specialist_continuations_task"
	for wrong in ([]string{
		"SCAN c EXISTS USING INDEX specialist_continuations_task (task_id=?)",
		"SEARCH d EXISTS USING INDEX specialist_continuations_task (task_id=?)",
		"SEARCH c EXISTS USING INDEX wrong_index (task_id=?)",
		"SEARCH c EXISTS USING INDEX specialist_continuations_task (id=?)",
		"SEARCH c USING INDEX specialist_continuations_task (task_id=?)",
	}) {
		testing.expect(t, !searches_index(wrong, prefix, index, "task_id=?)"))
	}
	steps: [2][4]int
	unindexed: [2]int
	for rows, round in ([]i64{200, 400}) {
		memory, ok := service_memory_open(t)
		if !ok {return}
		defer service_close(t, &memory)
		store := &memory
		change(t, store, "PRAGMA automatic_index=OFF")
		seed_history(t, store, rows)

		vm_steps = 0
		_, found, looked := next_dispatchable(store, "")
		steps[round][0] = vm_steps
		testing.expect(t, looked == .Ok && !found)

		add(t, store, "z-late")
		vm_steps = 0
		expect_next(t, store, "", "z-late", "z-late")
		steps[round][1] = vm_steps

		vm_steps = 0
		start, previewed := dispatch_preview(store, "z-late")
		steps[round][2] = vm_steps
		testing.expect_value(t, previewed, Status.Ok)
		testing.expect_value(t, start.payload, `{"workflow":"flow"}`)

		// The negative control: without its index the first payload is found by
		// walking the history.
		change(t, store, "DROP INDEX specialist_continuations_task")
		vm_steps = 0
		_, previewed = dispatch_preview(store, "z-late")
		unindexed[round] = vm_steps
		testing.expect_value(t, previewed, Status.Ok)
		change(t, store, "CREATE INDEX specialist_continuations_task ON specialist_continuations(task_id,id)")

		_, cancelled := cancel(store, "z-late")
		testing.expect_value(t, cancelled, Status.Ok)
		vm_steps = 0
		settled, status := settle_cancelled(store, 10)
		steps[round][3] = vm_steps
		testing.expect(t, status == .Ok && settled == 1)

		// Every child lookup of the listings and the first payload is a search of
		// its index. Without the dispatch index neither listing finds one by task.
		expect_search(t, store, "EXPLAIN QUERY PLAN " + NEXT_JOB, "t", "specialist_tasks_state", true)
		expect_search(t, store, "EXPLAIN QUERY PLAN " + NEXT_JOB, "d", "specialist_dispatches_task", true)
		expect_search(t, store, "EXPLAIN QUERY PLAN " + NEXT_JOB, "c", "specialist_continuations_task", true, " EXISTS USING ", "task_id=?)")
		expect_search(t, store, "EXPLAIN QUERY PLAN " + SETTLE_CANDIDATES, "t", "specialist_tasks_state", true)
		expect_search(t, store, "EXPLAIN QUERY PLAN " + SETTLE_CANDIDATES, "d", "specialist_dispatches_task", true)
		expect_search(t, store, "EXPLAIN QUERY PLAN " + FIRST_PAYLOAD, "specialist_continuations", "specialist_continuations_task", true)
		change(t, store, "DROP INDEX specialist_dispatches_task")
		expect_search(t, store, "EXPLAIN QUERY PLAN " + NEXT_JOB, "d", "specialist_dispatches_task", false)
		expect_search(t, store, "EXPLAIN QUERY PLAN " + SETTLE_CANDIDATES, "d", "specialist_dispatches_task", false)
		change(t, store, "CREATE INDEX specialist_dispatches_task ON specialist_dispatches(task_id,state)")

		// Without the index the two listings do not run at all.
		change(t, store, "DROP INDEX specialist_tasks_state")
		_, _, unlooked := next_dispatchable(store, "")
		testing.expect_value(t, unlooked, Status.Store_Failed)
		_, unsettled := settle_cancelled(store, 10)
		testing.expect_value(t, unsettled, Status.Store_Failed)
	}
	for count in steps[0] {testing.expect(t, count > 0)}
	testing.expect_value(t, steps[1], steps[0])
	testing.expectf(t, unindexed[1] > unindexed[0] + 100, "%v", unindexed)
}

@(private = "file")
OWNED_OBJECTS :: "SELECT count(*) FROM sqlite_master WHERE name IN ('specialist_provider_cursors','specialist_service_leases','specialist_intake_metadata','specialist_matrix_sends','specialist_outbox_recipient','specialist_outbox_matrix_room','specialist_outbox_matrix_task','specialist_tasks_state','specialist_continuations_task','specialist_dispatches_task')"

@(private = "file")
NEW_INDEXES :: "SELECT count(*) FROM sqlite_master WHERE type='index' AND name IN ('specialist_tasks_state','specialist_continuations_task','specialist_dispatches_task')"

// lifetime: the test sets these, owns what they name and clears them before its
// fixture closes.
@(private = "file", thread_local)
rival_root: string
@(private = "file", thread_local)
rival_db: rawptr
@(private = "file", thread_local)
rival_statement: cstring
// What the rival did and, for an upgrade, what another connection then saw.
@(private = "file", thread_local)
rival_runs: int
@(private = "file", thread_local)
rival_done: bool
@(private = "file", thread_local)
rival_objects: i64

// Another writer upgrades between the look and the writer of the first. The hook
// is cleared first, so the rival's own open does not run it.
@(private = "file")
upgrade_first :: proc() {
	before_upgrade = nil
	rival_runs += 1
	other, status := open_store(rival_root, .Write, open_directory_fixture)
	if status != .Ok {return}
	close_store(&other)
	rival_done = true
	seen, read := open_store(rival_root, .Read, open_directory_fixture)
	if read != .Ok {return}
	if row, ok := query(seen.db, OWNED_OBJECTS, 1); ok && row.found {rival_objects = row.integers[0]}
	close_store(&seen)
}

// Another writer commits one statement between the look and the writer.
@(private = "file")
change_first :: proc() {
	before_upgrade = nil
	rival_runs += 1
	_, rival_done = execute(rival_db, rival_statement)
}

// An older store, core only or with the seven earlier extensions, gains every
// index or nothing. A current one is not written.
@(test)
the_job_indexes_are_added_whole_or_not_at_all :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	add(t, &f.store, "kept")

	indexes := []cstring{"DROP INDEX specialist_tasks_state", "DROP INDEX specialist_continuations_task", "DROP INDEX specialist_dispatches_task"}
	earlier := []cstring{
		"DROP TRIGGER specialist_outbox_recipient", "DROP INDEX specialist_outbox_matrix_room",
		"DROP INDEX specialist_outbox_matrix_task", "DROP TABLE specialist_intake_metadata",
		"DROP TABLE specialist_matrix_sends", "DROP TABLE specialist_provider_cursors",
		"DROP TABLE specialist_service_leases",
	}
	for core in ([2]bool{false, true}) {
		for statement in indexes {change(t, &f.store, statement)}
		if core {
			for statement in earlier {change(t, &f.store, statement)}
		}
		left := i64(0 if core else 7)
		testing.expect_value(t, count_of(t, &f.store, OWNED_OBJECTS), left)
		close_store(&f.store)

		reader, read := open_store(f.root, .Read, open_directory_fixture)
		if !testing.expect_value(t, read, Status.Ok) {return}
		_, previewed := dispatch_preview(&reader, "kept")
		testing.expect_value(t, previewed, Status.Ok)
		testing.expect_value(t, count_of(t, &reader, OWNED_OBJECTS), left)
		close_store(&reader)

		// A failure after the first new object rolls it back.
		fail_upgrade_after = 1
		_, failed := open_store(f.root, .Write, open_directory_fixture)
		fail_upgrade_after = 0
		testing.expect_value(t, failed, Status.Store_Failed)
		reader, read = open_store(f.root, .Read, open_directory_fixture)
		if !testing.expect_value(t, read, Status.Ok) {return}
		testing.expect_value(t, count_of(t, &reader, OWNED_OBJECTS), left)
		close_store(&reader)

		writer, written := open_store(f.root, .Write, open_directory_fixture)
		if !testing.expect_value(t, written, Status.Ok) {return}
		f.store = writer
		testing.expect_value(t, count_of(t, &f.store, OWNED_OBJECTS), i64(10))
		expect_task(t, &f.store, "kept", .Queued, 0, false)
	}

	// An unrelated object stays, and a current store is opened while another
	// connection holds the writer.
	change(t, &f.store, "CREATE TABLE unrelated (x INTEGER)")
	testing.expect(t, begin(f.store.db))
	current, opened := open_store(f.root, .Write, open_directory_fixture)
	testing.expect_value(t, opened, Status.Ok)
	close_store(&current)
	testing.expect_value(t, finish(f.store.db, .Ok), Status.Ok)

	// Another object under an owned name refuses the store and nothing is added.
	change(t, &f.store, "DROP INDEX specialist_dispatches_task")
	Collision :: struct {
		make, remove: cstring,
	}
	for collision in ([2]Collision{
		{"CREATE INDEX specialist_tasks_state ON specialist_tasks(state)", "DROP INDEX specialist_tasks_state"},
		{"CREATE TABLE specialist_tasks_state (x INTEGER)", "DROP TABLE specialist_tasks_state"},
	}) {
		change(t, &f.store, "DROP INDEX IF EXISTS specialist_tasks_state")
		change(t, &f.store, collision.make)
		_, refused := open_store(f.root, .Write, open_directory_fixture)
		testing.expect_value(t, refused, Status.Foreign_Store)
		testing.expect_value(t, count_of(t, &f.store, OWNED_OBJECTS), i64(9))
		change(t, &f.store, collision.remove)
	}

	// A trigger may share the name of a genuine index. The store is refused
	// whether it is current or old, in any letter case, and also when the trigger
	// is committed after the look that found nothing wrong.
	current, opened = open_store(f.root, .Write, open_directory_fixture)
	testing.expect_value(t, opened, Status.Ok)
	close_store(&current)
	testing.expect_value(t, count_of(t, &f.store, OWNED_OBJECTS), i64(10))
	change(t, &f.store, "INSERT INTO specialist_provider_cursors VALUES('kept','7')")
	change(t, &f.store, "INSERT INTO unrelated VALUES(7)")
	Shadow :: struct {
		make, remove: cstring,
		name:         string,
		old, late:    bool, // seven extensions; committed after the look
	}
	ROOM :: "CREATE TRIGGER specialist_outbox_matrix_room AFTER INSERT ON specialist_outbox BEGIN SELECT 1; END"
	for shadow in ([4]Shadow{
		{"CREATE TRIGGER specialist_tasks_state AFTER INSERT ON specialist_tasks BEGIN SELECT 1; END", "DROP TRIGGER specialist_tasks_state", "specialist_tasks_state", false, false},
		{ROOM, "DROP TRIGGER specialist_outbox_matrix_room", "specialist_outbox_matrix_room", true, false},
		{"CREATE TRIGGER SPECIALIST_OUTBOX_MATRIX_ROOM AFTER INSERT ON specialist_outbox BEGIN SELECT 1; END", "DROP TRIGGER specialist_outbox_matrix_room", "specialist_outbox_matrix_room", true, false},
		{ROOM, "DROP TRIGGER specialist_outbox_matrix_room", "specialist_outbox_matrix_room", true, true},
	}) {
		if shadow.old {for statement in indexes {change(t, &f.store, statement)}}
		rival_runs, rival_done = 0, false
		if shadow.late {
			rival_db, rival_statement, before_upgrade = f.store.db, shadow.make, change_first
		} else {
			change(t, &f.store, shadow.make)
		}
		refused_store, refused := open_store(f.root, .Write, open_directory_fixture)
		before_upgrade, rival_db = nil, nil
		testing.expect_value(t, refused, Status.Foreign_Store)
		testing.expect(t, refused_store.db == nil)
		close_store(&refused_store)
		if shadow.late {testing.expect(t, rival_runs == 1 && rival_done, "the rival did not commit")}
		for kind in ([2]string{"index", "trigger"}) {
			testing.expect_value(t, count_of(t, &f.store, "SELECT count(*) FROM sqlite_master WHERE type=?1 AND name=?2 COLLATE NOCASE", kind, shadow.name), i64(1))
		}
		testing.expect_value(t, count_of(t, &f.store, NEW_INDEXES), i64(0 if shadow.old else 3))
		expect_task(t, &f.store, "kept", .Queued, 0, false)
		testing.expect_value(t, count_of(t, &f.store, "SELECT count(*) FROM specialist_provider_cursors WHERE provider='kept' AND cursor='7'"), i64(1))
		testing.expect_value(t, count_of(t, &f.store, "SELECT count(*) FROM unrelated WHERE x=7"), i64(1))

		change(t, &f.store, shadow.remove)
		retried, again := open_store(f.root, .Write, open_directory_fixture)
		testing.expect_value(t, again, Status.Ok)
		close_store(&retried)
		testing.expect_value(t, count_of(t, &f.store, OWNED_OBJECTS), i64(10))
	}

	// A rival upgrade between the look and the writer is accepted, and it has
	// committed before the first writer goes on.
	for statement in indexes {change(t, &f.store, statement)}
	rival_root, rival_runs, rival_done, rival_objects = f.root, 0, false, 0
	before_upgrade = upgrade_first
	second, after := open_store(f.root, .Write, open_directory_fixture)
	before_upgrade, rival_root = nil, ""
	testing.expect_value(t, after, Status.Ok)
	testing.expect_value(t, rival_runs, 1)
	testing.expect(t, rival_done, "the rival did not upgrade")
	testing.expect_value(t, rival_objects, i64(10))
	close_store(&second)
	testing.expect_value(t, count_of(t, &f.store, OWNED_OBJECTS), i64(10))
	testing.expect_value(t, count_of(t, &f.store, "SELECT count(*) FROM sqlite_master WHERE name='unrelated'"), i64(1))
}
