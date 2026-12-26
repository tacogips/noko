#+test
#+build darwin
package meshserve

import store "../meshstore"
import "../specialistcli"
import "../sqlitefile"
import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private)
TASK_ONE :: `{"task_id":"t-1","topic":"topic:a","payload":"go"}`
@(private)
TASK_TWO :: `{"task_id":"t-2","topic":"topic:a","payload":"go"}`

@(private)
post :: proc(s: ^Server, path, body: string) -> Reply {
	text := body
	return respond(s, "POST", path, transmute([]u8)text)
}

@(test)
run_steps_follow_the_table :: proc(t: ^testing.T) {
	Cell :: struct {
		from, to: Phase,
		ok:       bool,
	}
	// Rows Pending, Running, Cancelling, Terminal; columns Claim, Cancel, Not_Launched, Settle.
	table := [4][4]Cell{
		{{.Pending, .Running, true}, {.Pending, .Terminal, true}, {.Pending, .Pending, false}, {.Pending, .Pending, false}},
		{{.Running, .Running, false}, {.Running, .Cancelling, true}, {.Running, .Pending, true}, {.Running, .Terminal, true}},
		{{.Cancelling, .Cancelling, false}, {.Cancelling, .Cancelling, true}, {.Cancelling, .Terminal, true}, {.Cancelling, .Terminal, true}},
		{{.Terminal, .Terminal, false}, {.Terminal, .Terminal, false}, {.Terminal, .Terminal, false}, {.Terminal, .Terminal, false}},
	}
	events := [4]Run_Event{.Claim, .Cancel, .Not_Launched, .Settle}
	for row, i in table {
		for cell, j in row {
			next, ok := run_step(cell.from, events[j])
			testing.expectf(t, next == cell.to && ok == cell.ok, "row %d event %d gave %v %v", i, j, next, ok)
		}
	}
	for p in Phase {
		parsed, ok := phase_parse(phase_name(p))
		testing.expect(t, ok && parsed == p)
	}
	_, ok := phase_parse("queued")
	testing.expect(t, !ok)
}

@(test)
bearer_is_required_once_and_exact :: proc(t: ^testing.T) {
	token := "0123456789abcdef0123456789abcdef"
	head_of :: proc(header: string) -> (Head, Head_State) {
		text := strings.concatenate({"GET /status HTTP/1.1\r\n", header, "\r\n"}, context.temp_allocator)
		return parse_head(transmute([]u8)text)
	}
	Row :: struct {
		header: string,
		ok:     bool,
	}
	rows := []Row{
		{"", false},
		{"Authorization: Basic 0123456789abcdef0123456789abcdef\r\n", false},
		{"Authorization: Bearer 0123456789abcdef0123456789abcde\r\n", false},
		{"Authorization: Bearer 0123456789abcdef0123456789abcdef0\r\n", false},
		{"Authorization: bearer 0123456789abcdef0123456789abcdef\r\n", false},
		{"Authorization: Bearer 0123456789abcdef0123456789abcdef\r\n", true},
	}
	for row in rows {
		head, state := head_of(row.header)
		testing.expect_value(t, state, Head_State.Ready)
		testing.expectf(t, bearer_ok(head.authorization, token) == row.ok, "header %q", row.header)
	}
	_, repeated := head_of("Authorization: Bearer 0123456789abcdef0123456789abcdef\r\nAuthorization: Bearer x\r\n")
	testing.expect_value(t, repeated, Head_State.Bad)
	testing.expect(t, !bearer_ok("Bearer ", ""))

	// The lengths 31, 32, 256 and 257.
	filler := strings.repeat("k", 257, context.temp_allocator)
	testing.expect(t, !token_valid(filler[:31]))
	testing.expect(t, token_valid(filler[:32]))
	testing.expect(t, token_valid(filler[:256]))
	testing.expect(t, !token_valid(filler[:257]))
	testing.expect(t, !token_valid("0123456789abcdef 123456789abcdef"))

	// The open route and the closed ones.
	s := Server{has_runner = true, token = token}
	testing.expect(t, authorized(&s, "GET", "/health", ""))
	testing.expect(t, !authorized(&s, "GET", "/status", ""))
	testing.expect(t, !authorized(&s, "POST", "/health", ""))
	testing.expect(t, authorized(&s, "GET", "/status", "Bearer 0123456789abcdef0123456789abcdef"))
	offline := Server{}
	testing.expect(t, authorized(&offline, "GET", "/status", ""))
	free_all(context.temp_allocator)
}

@(test)
tasks_run_once_and_settle_with_one_result :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 1)
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	testing.expect_value(t, fake.starts, 1)
	testing.expect(t, fake.seen)
	// A live drone is left alone.
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	testing.expect_value(t, fake.starts, 1)
	running, _ := phase_of(t, f.root, "t-1")
	testing.expect_value(t, running, Phase.Running)

	fake.view, fake.state, fake.answer, fake.live, fake.finished = .Settled, "Completed", "done", 0, true
	done := agent_pass(&s, false)
	testing.expect(t, done.due)
	testing.expect_value(t, done.err, store.Error.None)
	testing.expect_value(t, done.open, 0)
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	testing.expect_value(t, fake.starts, 1)
	phase, _ := phase_of(t, f.root, "t-1")
	testing.expect_value(t, phase, Phase.Terminal)

	want := `{"task_id":"t-1","attempt_id":1,"receipt":{"status":"Completed","exit_code":null,"steps_completed":1,"artifact_count":0},"output":{"purpose":"output","task_id":"t-1","attempt_id":1,"sha256":"a4c3ed04a95a3da14a9d235c83d868bed7c0f45cf7f3faa751ee8f50598d2211","byte_len":4,"media_type":"text/plain"},"patch":null,"epoch":0}`
	testing.expect_value(t, outbox_row(t, f.root, "sub-result:t-1"), want)
	reply := respond(&s, "GET", "/sub/task/t-1", nil)
	testing.expect_value(t, reply.status, 200)
	testing.expect(t, strings.contains(reply.body, `"status":"terminal"`))
	testing.expect(t, strings.contains(reply.body, `"terminal_status":"Completed","reason":"","output":"done","output_bytes":4,"truncated":false}`))
	free_all(context.temp_allocator)
}

@(test)
a_crash_between_the_stores_never_launches_twice :: proc(t: ^testing.T) {
	views := [4]Drone_View{.Absent, .Unknown, .Live, .Settled}
	starts := [4]int{1, 0, 0, 0}
	for view, i in views {
		f: Mesh_Fixture
		if !mesh_fixture(t, &f) {return}
		fake := Fake{accept = true, view = view, state = "Unknown", answer = ""}
		s := fake_server(&f, &fake, 1)
		// A server that stopped after its claim leaves the task running.
		testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
		_, found, err := claim_oldest(f.root, "drone-of-a-killed-server", 1)
		testing.expect(t, found && err == .None)
		_ = agent_pass(&s, false, true)
		testing.expectf(t, fake.starts == starts[i], "view %v started %d", view, fake.starts)
		fake_release(&fake)
		mesh_done(&f)
	}
	free_all(context.temp_allocator)
}

@(test)
a_stop_signal_starts_nothing_more_until_a_restart :: proc(t: ^testing.T) {
	defer intrinsics.atomic_store(&stop_flag, false)
	// The signal arrives while reconciling, or inside the first start.
	for during_look in ([]bool{true, false}) {
		intrinsics.atomic_store(&stop_flag, false)
		f: Mesh_Fixture
		if !mesh_fixture(t, &f) {return}
		fake := Fake{accept = true, view = .Live}
		s := fake_server(&f, &fake, 4)
		testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
		testing.expect_value(t, post(&s, "/sub/task", TASK_TWO).status, 201)
		if during_look {
			_, found, err := claim_oldest(f.root, "drone-one", 1)
			testing.expect(t, found && err == .None)
			fake.stop_on_inspect = true
		} else {
			fake.stop_on_start = true
		}
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		testing.expect(t, stopped())
		testing.expect_value(t, fake.starts, during_look ? 0 : 1)
		second, _ := phase_of(t, f.root, "t-2")
		testing.expect_value(t, second, Phase.Pending)

		// A direct launch admits the task and starts nothing.
		starts := fake.starts
		direct := post(&s, "/sub/launch", `{"task_id":"t-3","topic":"topic:a","payload":"go"}`)
		testing.expect_value(t, direct.status, 503)
		testing.expect_value(t, fake.starts, starts)
		third, _ := phase_of(t, f.root, "t-3")
		testing.expect_value(t, third, Phase.Pending)

		// A claim whose start the signal overtook goes back to pending.
		buffer: [36]u8
		drone_id := new_drone_id(&buffer)
		claimed, cerr := claim_task(f.root, "t-3", drone_id, 1)
		testing.expect(t, claimed && cerr == .None)
		launch, lerr := launch_claimed(&s, {task_id = "t-3", topic = "topic:a", payload = "go"}, drone_id)
		testing.expect(t, launch == .Not_Recorded && lerr == .None)
		testing.expect_value(t, fake.starts, starts)
		given_back, _ := phase_of(t, f.root, "t-3")
		testing.expect_value(t, given_back, Phase.Pending)
		fake_release(&fake)

		// The next server starts the pending work.
		intrinsics.atomic_store(&stop_flag, false)
		next := Fake{accept = true, view = .Live}
		restarted := fake_server(&f, &next, 2)
		restarted.live = 1
		next.live = 1
		testing.expect_value(t, agent_pass(&restarted, false, true).err, store.Error.None)
		testing.expect_value(t, next.starts, 1)
		started, _ := phase_of(t, f.root, "t-2")
		testing.expect_value(t, started, Phase.Running)
		fake_release(&next)
		mesh_done(&f)
	}
	stopped_inside_the_topic_check(t, false)
	stopped_inside_the_topic_check(t, true)
	free_all(context.temp_allocator)
}

// A signal inside the topic check of a launch, after the task was admitted and
// claimed, starts nothing. The claim goes back and the next server runs it.
@(private = "file")
stopped_inside_the_topic_check :: proc(t: ^testing.T, direct: bool) {
	intrinsics.atomic_store(&stop_flag, false)
	defer intrinsics.atomic_store(&stop_flag, false)
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 4)
	if direct {
		// The first check admits the task, the second precedes the start.
		fake.stop_on_topic = 2
		testing.expect_value(t, post(&s, "/sub/launch", TASK_ONE).status, 502)
	} else {
		testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
		fake.stop_on_topic = 1
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	}
	testing.expect(t, stopped())
	testing.expect_value(t, fake.stop_on_topic, 0)
	testing.expect_value(t, fake.starts, 0)
	phase, found := phase_of(t, f.root, "t-1")
	testing.expect(t, found)
	testing.expect_value(t, phase, Phase.Pending)
	expect_no_row(t, f.root, "sub-result:t-1")

	intrinsics.atomic_store(&stop_flag, false)
	next := Fake{accept = true, view = .Live}
	defer fake_release(&next)
	restarted := fake_server(&f, &next, 4)
	testing.expect_value(t, agent_pass(&restarted, false, true).err, store.Error.None)
	testing.expect_value(t, next.starts, 1)
}

@(test)
a_drone_that_cannot_be_checked_ends_the_drain_with_a_failure :: proc(t: ^testing.T) {
	intrinsics.atomic_store(&stop_flag, false)
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Unknown}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 4)
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	testing.expect_value(t, post(&s, "/sub/task", TASK_TWO).status, 201)
	_, found, err := claim_oldest(f.root, "drone-one", 1)
	testing.expect(t, found && err == .None)

	null := posix.open("/dev/null", {.WRONLY})
	if !testing.expect(t, null >= 0) {return}
	defer posix.close(null)
	testing.expect(t, drain(&s, i32(null)) != 0)
	testing.expect_value(t, fake.starts, 0)
	first, _ := phase_of(t, f.root, "t-1")
	testing.expect_value(t, first, Phase.Running)
	expect_no_row(t, f.root, "sub-result:t-1")
	second, _ := phase_of(t, f.root, "t-2")
	testing.expect_value(t, second, Phase.Pending)
	free_all(context.temp_allocator)
}

@(test)
cancel_follows_the_phase :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 4)
	// A pending task ends at once and leaves no result.
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	pending := post(&s, "/sub/cancel", `{"task_id":"t-1"}`)
	testing.expect_value(t, pending.status, 200)
	testing.expect(t, strings.has_prefix(pending.body, `{"task_id":"t-1","result":"cancel_ack","stopped_at_ms":`))
	expect_no_row(t, f.root, "sub-result:t-1")
	phase, _ := phase_of(t, f.root, "t-1")
	testing.expect_value(t, phase, Phase.Terminal)
	testing.expect_value(t, post(&s, "/sub/cancel", `{"task_id":"t-1"}`).body, `{"task_id":"t-1","result":"already_terminal"}`)

	// A running one is asked to stop and ends with a result.
	testing.expect_value(t, post(&s, "/sub/task", TASK_TWO).status, 201)
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	testing.expect_value(t, fake.starts, 1)
	running := post(&s, "/sub/cancel", `{"task_id":"t-2"}`)
	testing.expect_value(t, running.body, `{"task_id":"t-2","result":"cancel_pending"}`)
	testing.expect(t, fake.drone_id != "" && fake.cancelled == fake.drone_id)
	fake.view, fake.state, fake.live, fake.finished = .Settled, "Cancelled", 0, true
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	row := outbox_row(t, f.root, "sub-result:t-2")
	testing.expect(t, strings.contains(row, `"status":"Cancelled","exit_code":null,"steps_completed":0`))

	missing := post(&s, "/sub/cancel", `{"task_id":"t-9"}`)
	testing.expect_value(t, missing.status, 404)
	testing.expect_value(t, missing.body, `{"error":"unknown sub task"}`)
	testing.expect_value(t, post(&s, "/sub/cancel", `{"task_id":"t-9","x":"y"}`).status, 400)
	free_all(context.temp_allocator)
}

@(test)
capacity_refuses_without_a_row :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 1)
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	full := post(&s, "/sub/task", TASK_TWO)
	testing.expect_value(t, full.status, 503)
	testing.expect_value(t, full.body, `{"error":"sub node is overloaded"}`)
	_, found := phase_of(t, f.root, "t-2")
	testing.expect(t, !found)
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 409)

	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	fake.view, fake.state, fake.live, fake.finished = .Settled, "Completed", 0, true
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	testing.expect_value(t, post(&s, "/sub/task", TASK_TWO).status, 201)

	// A state nothing knows is not ended, so it still takes the only slot, and
	// a repeated id is reported before a full node.
	db, err := open_db(f.root)
	if !testing.expect_value(t, err, store.Error.None) {return}
	testing.expect_value(t, run(db, "UPDATE sub_tasks SET status = 'mystery' WHERE task_id = 't-2'"), store.Error.None)
	testing.expect_value(t, run(db, "COMMIT"), store.Error.None)
	close_db(db)
	testing.expect_value(t, post(&s, "/sub/task", `{"task_id":"t-3","topic":"topic:a","payload":"go"}`).status, 503)
	testing.expect_value(t, post(&s, "/sub/task", TASK_TWO).status, 409)
	free_all(context.temp_allocator)
}

// The rows of one query as text joined by ",", with the VM steps it took. A
// query that did not end, or whose text could not be kept, gives no rows, no
// measure and not ok.
@(private = "file")
visit :: proc(db: rawptr, sql: cstring, column_index: i32, allocator := context.temp_allocator) -> (rows: string, steps: int, ok: bool) {
	stmt, err := prepare(db, sql, nil)
	if err != .None {return}
	defer sqlite3_finalize(stmt)
	parts, made := make([dynamic]string, 0, 1, allocator)
	if made != nil {return}
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {break}
		if rc != 100 {return}
		text, copied := column(stmt, column_index, allocator)
		if !copied {return}
		if _, grown := append(&parts, text); grown != nil {return}
	}
	joined, failed := strings.join(parts[:], ",", allocator)
	if failed != nil {return}
	// SQLITE_STMTSTATUS_VM_STEP
	return joined, int(sqlite3_stmt_status(stmt, 4, 0)), true
}

// Whether the plan of the query names the live index. A probe that failed is not
// ok and says nothing, neither that the index is used nor that it is not.
@(private = "file")
uses_live_index :: proc(db: rawptr, sql: cstring, allocator := context.temp_allocator) -> (uses, ok: bool) {
	text, joined := strings.concatenate({"EXPLAIN QUERY PLAN ", string(sql)}, allocator)
	if joined != nil {return}
	explain, cloned := strings.clone_to_cstring(text, allocator)
	if cloned != nil {return}
	details, _, read := visit(db, explain, 3, allocator)
	if !read {return}
	return strings.contains(details, store.SUB_TASKS_LIVE_INDEX), true
}

// Refuses one allocation or growth, counted from one, of a probe.
// lifetime: the test owns it while the allocator it backs is in use.
@(private = "file")
Probe_Memory :: struct {
	calls, fail_at: int,
}

@(private = "file")
probe_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Probe_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		m.calls += 1
		if m.calls == m.fail_at {return nil, .Out_Of_Memory}
	}
	inner := context.temp_allocator
	return inner.procedure(inner.data, mode, size, alignment, old_memory, old_size, loc)
}

// Every refused allocation, a failed growth and join included, and a step that
// fails after a row that names the index give a failed probe, never an absence.
@(test)
a_failed_probe_proves_nothing :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	db, err := open_db(f.root)
	if !testing.expect_value(t, err, store.Error.None) {return}
	defer close_db(db)

	memory: Probe_Memory
	allocator := mem.Allocator{probe_proc, &memory}
	TWO_ROWS :: "SELECT 'first' UNION ALL SELECT 'second'"
	refused := 0
	for fail_at in 1 ..= 16 {
		memory = {fail_at = fail_at}
		rows, steps, ok := visit(db, TWO_ROWS, 0, allocator)
		if memory.calls < fail_at {
			testing.expect(t, ok)
			testing.expect_value(t, rows, "first,second")
			testing.expect(t, steps > 0)
			break
		}
		refused += 1
		testing.expect(t, !ok)
		testing.expect_value(t, rows, "")
		testing.expect_value(t, steps, 0)
	}
	// The list, two copies, its growth and the join.
	testing.expect_value(t, refused, 5)

	refused = 0
	for fail_at in 1 ..= 16 {
		memory = {fail_at = fail_at}
		uses, ok := uses_live_index(db, LIVE_COUNT, allocator)
		if memory.calls < fail_at {
			testing.expect(t, ok && uses)
			break
		}
		refused += 1
		testing.expect(t, !ok && !uses)
	}
	// The text, the C string and at least the list, one copy and the join.
	testing.expectf(t, refused >= 5, "%d refusals", refused)

	// abs of the least integer fails on the second step only.
	LATE :: "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<2) " +
		"SELECT CASE i WHEN 1 THEN 'USING INDEX sub_tasks_live' ELSE abs(-9223372036854775806-i) END FROM n"
	rows, steps, ok := visit(db, LATE, 0)
	testing.expect(t, !ok)
	testing.expect_value(t, rows, "")
	testing.expect_value(t, steps, 0)
	free_all(context.temp_allocator)
}

@(private = "file")
live_index_rows :: proc(t: ^testing.T, db: rawptr, table: string) -> i64 {
	n, err := number(db, "SELECT count(*) FROM sqlite_master WHERE type = 'index' AND name = 'sub_tasks_live' AND tbl_name = ?1", table)
	testing.expect_value(t, err, store.Error.None)
	return n
}

@(private = "file")
change_rows :: proc(t: ^testing.T, root: string, statements: ..cstring) -> bool {
	db, err := open_db(root)
	if !testing.expect_value(t, err, store.Error.None) {return false}
	defer close_db(db)
	for sql in statements {
		if !testing.expect_value(t, run(db, sql), store.Error.None) {return false}
	}
	return testing.expect_value(t, run(db, "COMMIT"), store.Error.None)
}

// With the same live tasks, twice the ended history costs the same. The counts
// keep every state that is not terminal and the claim keeps (created_at, rowid).
@(test)
live_work_queries_visit_no_history :: proc(t: ^testing.T) {
	steps: [2][3]int
	for history, i in ([]int{64, 128}) {
		f: Mesh_Fixture
		if !mesh_fixture(t, &f) {return}
		defer mesh_done(&f)
		seeding, err := open_db(f.root)
		if !testing.expect_value(t, err, store.Error.None) {return}
		for n in 0 ..< history {
			testing.expect_value(t, run(seeding, "INSERT INTO sub_tasks(task_id, topic, payload, status, created_at) VALUES(?1, 'topic:a', 'go', 'terminal', 1)", fmt.tprintf("old-%d", n)), store.Error.None)
		}
		testing.expect_value(t, run(seeding, "COMMIT"), store.Error.None)
		close_db(seeding)
		// "b" is inserted before "a" at one time: insertion order breaks the tie.
		if !change_rows(t, f.root,
			"INSERT INTO sub_tasks VALUES('late','topic:a','go','pending',9)",
			"INSERT INTO sub_tasks VALUES('b','topic:a','go','pending',5)",
			"INSERT INTO sub_tasks VALUES('a','topic:a','go','pending',5)",
			"INSERT INTO sub_tasks VALUES('run','topic:a','go','running',3)",
			"INSERT INTO sub_tasks VALUES('stop','topic:a','go','cancelling',2)",
			"INSERT INTO sub_tasks VALUES('odd','topic:a','go','mystery',1)",
		) {return}

		db, oerr := open_db(f.root)
		if !testing.expect_value(t, oerr, store.Error.None) {return}
		defer close_db(db)
		for sql in ([3]cstring{LIVE_COUNT, CLAIM_OLDEST, UNSETTLED}) {
			uses, probed := uses_live_index(db, sql)
			testing.expectf(t, probed && uses, "%s reads the table", sql)
		}

		count_rows, claim_rows, open_rows: string
		vm_steps = 0
		live, cerr := number(db, LIVE_COUNT)
		steps[i][0] = vm_steps
		testing.expect_value(t, cerr, store.Error.None)
		testing.expect_value(t, live, 6)
		read: bool
		claim_rows, steps[i][1], read = visit(db, CLAIM_OLDEST, 0)
		testing.expect(t, read)
		testing.expect_value(t, claim_rows, "b")
		open_rows, steps[i][2], read = visit(db, UNSETTLED, 0)
		testing.expect(t, read)
		testing.expect_value(t, open_rows, "stop,run")
		count_rows, _, read = visit(db, "SELECT task_id FROM sub_tasks WHERE status <> 'terminal' AND status = 'pending' ORDER BY created_at, rowid", 0)
		testing.expect(t, read)
		testing.expect_value(t, count_rows, "b,a,late")

		// Without the index the same count walks the history, which the step
		// measure sees. close_db rolls the drop back.
		testing.expect_value(t, run(db, "DROP INDEX sub_tasks_live"), store.Error.None)
		uses, probed := uses_live_index(db, LIVE_COUNT)
		testing.expect(t, probed && !uses)
		vm_steps = 0
		_, serr := number(db, LIVE_COUNT)
		testing.expect_value(t, serr, store.Error.None)
		testing.expectf(t, vm_steps > history, "%d rows took %d steps with no index", history, vm_steps)
	}
	testing.expect_value(t, steps[1], steps[0])
	free_all(context.temp_allocator)
}

// A store made before the index gains it with every row kept. An object of its
// name that is not ours is refused and left alone, and each reset moves the old
// tasks aside so the index always belongs to the current table.
@(test)
the_live_index_is_upgraded_owned_and_retired_with_its_table :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	if !change_rows(t, f.root, "DROP INDEX sub_tasks_live", "INSERT INTO sub_tasks VALUES('kept','topic:a','go','pending',1)") {return}

	foreign_objects := [?]cstring{
		"CREATE TABLE sub_tasks_live (x TEXT)",
		"CREATE INDEX sub_tasks_live ON sub_tasks(task_id)",
	}
	removals := [?]cstring{"DROP TABLE sub_tasks_live", "DROP INDEX sub_tasks_live"}
	for object, i in foreign_objects {
		if !change_rows(t, f.root, object) {return}
		testing.expect_value(t, prepare_sub_tasks(f.root), store.Error.Unsupported)
		db, err := open_db(f.root)
		if !testing.expect_value(t, err, store.Error.None) {return}
		kept, kerr := number(db, "SELECT count(*) FROM sqlite_master WHERE sql = ?1", string(object))
		testing.expect_value(t, kerr, store.Error.None)
		testing.expect_value(t, kept, 1)
		close_db(db)
		if !change_rows(t, f.root, removals[i]) {return}
	}
	testing.expect_value(t, prepare_sub_tasks(f.root), store.Error.None)
	testing.expect_value(t, prepare_sub_tasks(f.root), store.Error.None)

	environments := [?]string{"sub-2", "sub-3"}
	for env, round in environments {
		db, err := open_db(f.root)
		if !testing.expect_value(t, err, store.Error.None) {return}
		testing.expect_value(t, live_index_rows(t, db, "sub_tasks"), 1)
		close_db(db)
		refusal, ierr := store.initialize(f.root, {env_id = env, role = .Sub, has_listen = true, listen = "100.64.0.1:4000", socket = "/tmp/ts.sock"}, true)
		if !testing.expect(t, refusal == .None && ierr == .None) {return}
		testing.expect_value(t, prepare_sub_tasks(f.root), store.Error.None)

		after, aerr := open_db(f.root)
		if !testing.expect_value(t, aerr, store.Error.None) {return}
		defer close_db(after)
		testing.expect_value(t, live_index_rows(t, after, "sub_tasks"), 1)
		testing.expect_value(t, live_index_rows(t, after, fmt.tprintf("sub_tasks_reset_%d", round + 1)), 0)
		old, oerr := number(after, "SELECT count(*) FROM sub_tasks_reset_1 WHERE task_id = 'kept' AND status = 'pending'")
		testing.expect_value(t, oerr, store.Error.None)
		testing.expect_value(t, old, 1)
	}
	free_all(context.temp_allocator)
}

@(test)
a_reset_leaves_no_task_of_the_old_environment :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 4)
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	testing.expect_value(t, post(&s, "/sub/task", TASK_TWO).status, 201)
	testing.expect_value(t, post(&s, "/sub/cancel", `{"task_id":"t-2"}`).status, 200)

	refusal, err := store.initialize(f.root, {env_id = "sub-2", role = .Sub, has_listen = true, listen = "100.64.0.1:4000", socket = "/tmp/ts.sock"}, true)
	testing.expect(t, refusal == .None && err == .None)
	testing.expect_value(t, prepare_sub_tasks(f.root), store.Error.None)
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	testing.expect_value(t, fake.starts, 0)

	// The old ids are free, the queued records included.
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	testing.expect_value(t, post(&s, "/sub/task", TASK_TWO).status, 201)
	first, found := phase_of(t, f.root, "t-1")
	testing.expect(t, found && first == .Pending)
	free_all(context.temp_allocator)
}

@(test)
an_idle_pass_reads_once_and_asks_for_no_writer :: proc(t: ^testing.T) {
	steps: [2]int
	for rows, round in ([]int{64, 128}) {
		f: Mesh_Fixture
		if !mesh_fixture(t, &f) {return}
		defer mesh_done(&f)
		fake := Fake{accept = true, view = .Live}
		defer fake_release(&fake)
		s := fake_server(&f, &fake, 1)

		seeding, err := open_db(f.root)
		if !testing.expect_value(t, err, store.Error.None) {return}
		for i in 0 ..< rows {
			testing.expect_value(t, run(seeding, "INSERT INTO sub_tasks(task_id, topic, payload, status, created_at) VALUES(?1, 'topic:a', 'go', 'terminal', 1)", fmt.tprintf("old-%d", i)), store.Error.None)
		}
		testing.expect_value(t, run(seeding, "COMMIT"), store.Error.None)
		close_db(seeding)

		// Another writer holds the reserved lock throughout the idle pass.
		holder, herr := open_db(f.root)
		if !testing.expect_value(t, herr, store.Error.None) {return}
		// A reader runs under the same connection policy as a writer.
		reader, rerr := open_read(f.root)
		if !testing.expect_value(t, rerr, store.Error.None) {
			close_db(holder)
			return
		}
		trusted, terr := number(reader, "PRAGMA trusted_schema")
		close_db(reader)
		testing.expect_value(t, terr, store.Error.None)
		testing.expect_value(t, trusted, 0)
		db_opens, writer_begins, vm_steps = 0, 0, 0
		idle := agent_pass(&s, false, true)
		testing.expect(t, idle.due)
		testing.expect_value(t, idle.err, store.Error.None)
		testing.expect_value(t, idle.open, 0)
		testing.expect_value(t, db_opens, 1)
		testing.expect_value(t, writer_begins, 0)
		// No row of the ended history is visited.
		steps[round] = vm_steps
		testing.expectf(t, vm_steps < rows, "%d ended rows took %d steps", rows, vm_steps)
		close_db(holder)

		// Work admitted after an empty decision is launched once by a later pass.
		testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		testing.expect_value(t, fake.starts, 1)
	}
	testing.expect_value(t, steps[1], steps[0])

	// A read that fails is not an empty store, however long it keeps failing.
	intrinsics.atomic_store(&stop_flag, false)
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 1)
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	newer, nerr := open_db(f.root)
	if !testing.expect_value(t, nerr, store.Error.None) {return}
	testing.expect(t, store.SCHEMA_VERSION != 99)
	testing.expect_value(t, run(newer, "PRAGMA user_version=99"), store.Error.None)
	testing.expect_value(t, run(newer, "COMMIT"), store.Error.None)
	close_db(newer)
	writer_begins = 0
	failed := agent_pass(&s, false, true)
	testing.expect(t, failed.due)
	testing.expect_value(t, failed.err, store.Error.Unsupported)
	null := posix.open("/dev/null", {.WRONLY})
	if !testing.expect(t, null >= 0) {return}
	defer posix.close(null)
	testing.expect_value(t, s.live, 0)
	testing.expect(t, drain(&s, i32(null)) != 0)
	testing.expect_value(t, fake.starts, 0)
	testing.expect_value(t, writer_begins, 0)
	free_all(context.temp_allocator)
}

@(test)
a_recorded_launch_failure_is_final_and_never_relaunched :: proc(t: ^testing.T) {
	for direct in ([]bool{true, false}) {
		f: Mesh_Fixture
		if !mesh_fixture(t, &f) {return}
		defer mesh_done(&f)
		fake := Fake{recorded = true, view = .Unknown}
		defer fake_release(&fake)
		s := fake_server(&f, &fake, 1)
		if direct {
			testing.expect_value(t, post(&s, "/sub/launch", TASK_ONE).status, 502)
		} else {
			testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
			testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		}
		testing.expect_value(t, s.live, 0)
		testing.expect_value(t, fake.starts, 1)
		// The row cannot be read: the task stays claimed and nothing is relaunched.
		blind := agent_pass(&s, false, true)
		testing.expect_value(t, blind.err, store.Error.IO)
		testing.expect_value(t, blind.live, 0)
		running, _ := phase_of(t, f.root, "t-1")
		testing.expect_value(t, running, Phase.Running)
		expect_no_row(t, f.root, "sub-result:t-1")
		// The lost owner is settled once.
		fake.view, fake.state = .Settled, "Unknown"
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		ended, _ := phase_of(t, f.root, "t-1")
		testing.expect_value(t, ended, Phase.Terminal)
		record := strings.clone(outbox_row(t, f.root, "sub-result:t-1"), context.temp_allocator)
		testing.expect(t, strings.contains(record, `"status":"Unknown"`))
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		testing.expect_value(t, outbox_row(t, f.root, "sub-result:t-1"), record)
		testing.expect_value(t, fake.starts, 1)
	}

	// A readable row is settled by the launch request itself.
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{recorded = true, view = .Settled, state = "FailedError"}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 1)
	testing.expect_value(t, post(&s, "/sub/launch", TASK_ONE).status, 502)
	phase, _ := phase_of(t, f.root, "t-1")
	testing.expect_value(t, phase, Phase.Terminal)
	testing.expect(t, strings.contains(outbox_row(t, f.root, "sub-result:t-1"), `"status":"FailedError"`))
	free_all(context.temp_allocator)
}

// Fails exactly one allocation, after left others, and serves every later one.
@(private)
Fail_Once :: struct {
	backing: mem.Allocator,
	left:    int,
	failed:  bool,
}

@(private)
fail_once :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Fail_Once)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 && !f.failed {
			if f.left == 0 {
				f.failed = true
				return nil, .Out_Of_Memory
			}
			f.left -= 1
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
claimed_task :: proc(t: ^testing.T, root: string) {
	outcome, err := admit_task(root, {task_id = "t-1", topic = "topic:a", payload = "go"}, "main-1", 1)
	testing.expect(t, outcome == .Created && err == .None)
	_, found, cerr := claim_oldest(root, "drone-one", 1)
	testing.expect(t, found && cerr == .None)
}

@(test)
a_result_that_does_not_fit_in_memory_is_not_recorded :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	claimed_task(t, f.root)
	result := Run_Result{state = "Completed", answer = "done", total = 4}
	failures := 0
	for point in 0 ..< 32 {
		failing := Fail_Once{backing = context.temp_allocator, left = point}
		digests_taken = 0
		err: store.Error
		{
			context.temp_allocator = {fail_once, &failing}
			err = settle_task(f.root, "t-1", "main-1", "drone-one", result, 7)
		}
		if !failing.failed {
			testing.expect_value(t, err, store.Error.None)
			break
		}
		failures += 1
		testing.expect_value(t, err, store.Error.Out_Of_Memory)
		phase, _ := phase_of(t, f.root, "t-1")
		testing.expect_value(t, phase, Phase.Running)
		expect_no_row(t, f.root, "sub-result:t-1")
	}
	testing.expect(t, failures >= 3, "too few allocations were failed")
	testing.expect_value(t, digests_taken, 1)
	// The SHA-256 of "done".
	want := `{"task_id":"t-1","attempt_id":1,"receipt":{"status":"Completed","exit_code":null,"steps_completed":1,"artifact_count":0},"output":{"purpose":"output","task_id":"t-1","attempt_id":1,"sha256":"a4c3ed04a95a3da14a9d235c83d868bed7c0f45cf7f3faa751ee8f50598d2211","byte_len":4,"media_type":"text/plain"},"patch":null,"epoch":0}`
	testing.expect_value(t, outbox_row(t, f.root, "sub-result:t-1"), want)
	free_all(context.temp_allocator)
}

@(test)
a_task_reply_that_does_not_fit_is_not_a_success :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	claimed_task(t, f.root)
	answer := "a \"q\"\n\x01"
	testing.expect_value(t, settle_task(f.root, "t-1", "main-1", "drone-one", {state = "Completed", answer = answer, total = i64(len(answer))}, 7), store.Error.None)
	fake := Fake{view = .Settled, state = "Completed", answer = answer}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 1)
	want := `{"task_id":"t-1","topic":"topic:a","status":"terminal","attempt_id":1,"drone_id":"drone-one","terminal_status":"Completed","reason":"","output":"a \"q\"\n\u0001","output_bytes":7,"truncated":false}`
	failures := 0
	for point in 0 ..< 32 {
		failing := Fail_Once{backing = context.temp_allocator, left = point}
		reply: Reply
		{
			context.temp_allocator = {fail_once, &failing}
			reply = respond(&s, "GET", "/sub/task/t-1", nil)
		}
		if reply.status == 200 {
			testing.expect_value(t, reply.body, want)
		}
		if !failing.failed {
			testing.expect_value(t, reply.status, 200)
			break
		}
		failures += 1
		testing.expect(t, reply.status != 200, "a reply was built past a failed allocation")
	}
	testing.expect(t, failures >= 3, "too few allocations were failed")

	// The reserved size is the size written, for every byte.
	for c in 0 ..< 256 {
		one := [1]u8{u8(c)}
		b := strings.builder_make(context.temp_allocator)
		specialistcli.write_string(&b, string(one[:]))
		testing.expectf(t, len(b.buf) == specialistcli.quoted_len(string(one[:])), "byte %d", c)
	}
	free_all(context.temp_allocator)
}

// The paths of one interposed swap: the other database stands at the pinned
// name only while SQLite opens it.
@(private = "file", thread_local)
swap_own, swap_other, swap_aside: cstring
@(private = "file", thread_local)
swaps, swap_failures: int

@(private = "file")
swap_in :: proc() {
	swaps += 1
	if posix.rename(swap_own, swap_aside) != 0 {swap_failures += 1}
	if posix.rename(swap_other, swap_own) != 0 {swap_failures += 1}
}

@(private = "file")
swap_back :: proc() {
	if posix.rename(swap_own, swap_other) != 0 {swap_failures += 1}
	if posix.rename(swap_aside, swap_own) != 0 {swap_failures += 1}
}

@(test)
a_swapped_database_is_refused_before_any_task_write :: proc(t: ^testing.T) {
	own, other: Mesh_Fixture
	if !mesh_fixture(t, &own) {return}
	defer mesh_done(&own)
	if !mesh_fixture(t, &other) {return}
	defer mesh_done(&other)
	task := Sub_Task{task_id = "t-1", topic = "topic:a", payload = "go"}
	for root in ([]string{own.root, other.root}) {
		outcome, err := admit_task(root, task, "", 1)
		testing.expect(t, outcome == .Created && err == .None)
	}

	swap_own = strings.clone_to_cstring(fmt.tprintf("%s/mesh/mesh.sqlite", own.root), context.temp_allocator)
	swap_other = strings.clone_to_cstring(fmt.tprintf("%s/mesh/mesh.sqlite", other.root), context.temp_allocator)
	swap_aside = strings.clone_to_cstring(fmt.tprintf("%s/mesh/second", own.root), context.temp_allocator)
	swaps, swap_failures = 0, 0
	before_open, after_open = swap_in, swap_back
	defer before_open, after_open = nil, nil

	_, admitted := admit_task(own.root, {task_id = "t-2", topic = "topic:a", payload = "go"}, "", 1)
	testing.expect_value(t, admitted, store.Error.Unsafe)
	_, _, claimed := claim_oldest(own.root, "drone-one", 1)
	testing.expect_value(t, claimed, store.Error.Unsafe)
	_, counted := open_count(own.root)
	testing.expect_value(t, counted, store.Error.Unsafe)
	testing.expect_value(t, swaps, 3)
	testing.expect_value(t, swap_failures, 0)

	before_open, after_open = nil, nil
	for root in ([]string{own.root, other.root}) {
		left, err := open_count(root)
		testing.expect_value(t, err, store.Error.None)
		testing.expect_value(t, left, 1)
		phase, found := phase_of(t, root, "t-1")
		testing.expect(t, found && phase == .Pending)
	}
	_, found, err := claim_oldest(own.root, "drone-one", 1)
	testing.expect(t, found && err == .None)
	free_all(context.temp_allocator)
}

// NULL and a text that SQLite could not give are not the empty text: the probe
// fails, and the pending task whose payload is lost is not claimed. The retry
// launches it once.
@(test)
a_missing_column_is_not_an_empty_one :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	db, err := open_db(f.root)
	if !testing.expect_value(t, err, store.Error.None) || !testing.expect(t, db != nil) {return}
	rows, steps, ok := visit(db, "SELECT NULL", 0)
	testing.expect(t, !ok && rows == "" && steps == 0, "NULL was read as text")
	rows, steps, ok = visit(db, "SELECT ''", 0)
	testing.expect(t, ok && rows == "" && steps > 0, "the empty text was refused")
	close_db(db)

	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 1)
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	queued := outbox_row(t, f.root, "sub-task:t-1")
	testing.expect_value(t, queued, "go")
	defer column_lost = ""
	column_lost = "go"
	{
		// A failed open would look like the failed probe that is wanted, and
		// close_db takes no nil. The reader closes before the pass.
		probe, perr := open_db(f.root)
		if !testing.expect_value(t, perr, store.Error.None) || !testing.expect(t, probe != nil) {return}
		defer close_db(probe)
		rows, steps, ok = visit(probe, "SELECT payload FROM sub_tasks", 0)
		testing.expect(t, !ok && rows == "" && steps == 0, "a lost text was measured")
	}
	// A row whose text is lost, or whose step fails, is not an absent row.
	_, present, lost := read_value(f.root, OUTBOX_PAYLOAD, "sub-task:t-1")
	testing.expect(t, present, "a refused copy read as absence")
	testing.expect_value(t, lost, store.Error.Out_Of_Memory)
	_, _, stepped := read_value(f.root, "SELECT abs(-9223372036854775808) WHERE ?1 <> ''", "sub-task:t-1")
	testing.expect(t, stepped != .None, "a failed step read as absence")
	text, there, read := read_value(f.root, "SELECT '' WHERE ?1 <> ''", "sub-task:t-1")
	testing.expect(t, there && text == "" && read == .None, "an empty value was not found")
	_, there, read = read_value(f.root, OUTBOX_PAYLOAD, "sub-task:none")
	testing.expect(t, !there && read == .None, "a missing row was found")
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.Out_Of_Memory)
	column_lost = ""
	testing.expect_value(t, fake.starts, 0)
	phase, _ := phase_of(t, f.root, "t-1")
	testing.expect_value(t, phase, Phase.Pending)
	testing.expect_value(t, outbox_row(t, f.root, "sub-task:t-1"), "go")
	expect_no_row(t, f.root, "sub-result:t-1")

	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	testing.expect_value(t, fake.starts, 1)
	testing.expect(t, fake.seen)
}

// Admission, cancel, claim and settlement under each way a commit can fail.
// What is read back is the old state or the committed one, a commit that ended
// the transaction is indeterminate, nothing starts on an uncertain claim, and
// one launch and one result remain.
@(test)
an_uncertain_commit_is_never_a_success :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the roots
	defer commit_fault = .None
	UNCERTAIN :: `{"error":"the change may be committed, inspect the mesh state before another change"}`
	PLAIN :: `{"error":"mesh store io failed"}`
	for fault in ([3]Commit_Fault{.Refused, .Rolled_Back, .Committed}) {
		f: Mesh_Fixture
		if !mesh_fixture(t, &f) {return}
		defer mesh_done(&f)
		fake := Fake{accept = true, view = .Live}
		defer fake_release(&fake)
		s := fake_server(&f, &fake, 4)
		stored := fault == .Committed
		failed := store.Error.IO if fault == .Refused else store.Error.Indeterminate
		body := PLAIN if fault == .Refused else UNCERTAIN

		commit_fault = fault
		admitted := post(&s, "/sub/task", TASK_ONE)
		testing.expect_value(t, admitted.status, 500)
		testing.expect_value(t, admitted.body, body)
		_, found := phase_of(t, f.root, "t-1")
		testing.expect_value(t, found, stored)
		_, present_sub_task_1 := outbox_row(t, f.root, "sub-task:t-1")
		testing.expect_value(t, present_sub_task_1, stored)
		testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, stored ? 409 : 201)

		// A pending task that is cancelled: the second one, so that the first
		// goes on.
		testing.expect_value(t, post(&s, "/sub/task", TASK_TWO).status, 201)
		commit_fault = fault
		cancelled := post(&s, "/sub/cancel", `{"task_id":"t-2"}`)
		testing.expect_value(t, cancelled.status, 500)
		testing.expect_value(t, cancelled.body, body)
		second, _ := phase_of(t, f.root, "t-2")
		testing.expect_value(t, second, stored ? Phase.Terminal : Phase.Pending)
		again := post(&s, "/sub/cancel", `{"task_id":"t-2"}`)
		testing.expect_value(t, again.status, 200)
		testing.expect(t, strings.contains(again.body, stored ? "already_terminal" : "cancel_ack"), again.body)

		// The claim: nothing starts, and the next passes recover and start once.
		commit_fault = fault
		testing.expect_value(t, agent_pass(&s, false, true).err, failed)
		testing.expect_value(t, fake.starts, 0)
		claimed, _ := phase_of(t, f.root, "t-1")
		testing.expect_value(t, claimed, stored ? Phase.Running : Phase.Pending)
		fake.view = .Absent
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		fake.view = .Live
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		testing.expect_value(t, fake.starts, 1)

		// The named claim alone. The other three commits are below.
		{
			g: Mesh_Fixture
			if !mesh_fixture(t, &g) {return}
			defer mesh_done(&g)
			other := Fake{accept = true, view = .Live}
			defer fake_release(&other)
			gs := fake_server(&g, &other, 4)
			if !testing.expect_value(t, post(&gs, "/sub/task", TASK_ONE).status, 201) {return}
			commit_fault = fault
			taken, terr := claim_task(g.root, "t-1", "drone-1", 1)
			testing.expect_value(t, commit_fault, Commit_Fault.None)
			testing.expect(t, !taken, "an uncertain claim was taken")
			testing.expect_value(t, terr, failed)
			testing.expect_value(t, other.starts, 0)
			expect_no_row(t, g.root, "sub-result:t-1")
			kept, listed := phase_of(t, g.root, "t-1")
			testing.expect(t, listed)
			testing.expect_value(t, kept, stored ? Phase.Running : Phase.Pending)
			{
				reader, rerr := open_db(g.root)
				if !testing.expect_value(t, rerr, store.Error.None) {return}
				defer close_db(reader)
				runs, aerr := number(reader, "SELECT count(*) FROM sub_runs WHERE task_id = 't-1'")
				intended, berr := number(reader, "SELECT count(*) FROM sub_runs WHERE task_id = 't-1' AND drone_id = 'drone-1' AND attempt_id = 1")
				testing.expect(t, aerr == .None && berr == .None)
				testing.expect_value(t, runs, i64(stored ? 1 : 0))
				testing.expect_value(t, intended, runs)
			}
			// A stored claim names a drone that was never launched.
			other.view = .Absent
			testing.expect_value(t, agent_pass(&gs, false, true).err, store.Error.None)
			other.view = .Live
			testing.expect_value(t, agent_pass(&gs, false, true).err, store.Error.None)
			testing.expect_value(t, agent_pass(&gs, false, true).err, store.Error.None)
			testing.expect_value(t, other.starts, 1)
			kept, _ = phase_of(t, g.root, "t-1")
			testing.expect_value(t, kept, Phase.Running)
		}

		// The settlement: the whole task and its result, or neither.
		fake.view, fake.state, fake.answer, fake.live, fake.finished = .Settled, "Completed", "done", 0, true
		commit_fault = fault
		testing.expect_value(t, agent_pass(&s, false, true).err, failed)
		settled, _ := phase_of(t, f.root, "t-1")
		testing.expect_value(t, settled, stored ? Phase.Terminal : Phase.Running)
		_, present_sub_result_1 := outbox_row(t, f.root, "sub-result:t-1")
		testing.expect_value(t, present_sub_result_1, stored)
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		record, recorded := outbox_row(t, f.root, "sub-result:t-1")
		testing.expect(t, recorded)
		testing.expect(t, strings.contains(record, `"status":"Completed"`), record)
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		repeated, still_recorded := outbox_row(t, f.root, "sub-result:t-1")
		testing.expect(t, still_recorded)
		testing.expect_value(t, repeated, record)
		testing.expect_value(t, fake.starts, 1)

		// The other three commits: the setup of the tables, the cancel of a
		// claimed task and the end of one that was never launched.
		commit_fault = fault
		testing.expect_value(t, prepare_sub_tasks(f.root), failed)
		testing.expect_value(t, prepare_sub_tasks(f.root), store.Error.None)
		testing.expect_value(t, post(&s, "/sub/task", `{"task_id":"t-3","topic":"topic:a","payload":"go"}`).status, 201)
		taken, terr := claim_task(f.root, "t-3", "drone-3", 1)
		testing.expect_value(t, terr, store.Error.None)
		testing.expect(t, taken)
		commit_fault = fault
		_, _, cerr := cancel_task(f.root, "t-3", 1)
		testing.expect_value(t, cerr, failed)
		third, _ := phase_of(t, f.root, "t-3")
		testing.expect_value(t, third, stored ? Phase.Cancelling : Phase.Running)
		commit_fault = fault
		testing.expect_value(t, not_launched(f.root, "t-3", "", 1), failed)
		third, _ = phase_of(t, f.root, "t-3")
		testing.expect_value(t, third, stored ? Phase.Terminal : Phase.Running)
		_, present_sub_result_3 := outbox_row(t, f.root, "sub-result:t-3")
		testing.expect_value(t, present_sub_result_3, stored)
	}
}

// Task readers and writers refuse what the store refuses beside the database,
// before SQLite opens it, and set what the store sets. The largest legal payload
// passes and a longer row is never delivered.
@(test)
task_connections_check_sidecars_and_settings :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the roots
	defer store.fail_sidecar_for_test("")
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 4)

	Sidecar :: struct {
		name: string,
		want: store.Error,
	}
	for c in ([3]Sidecar{{"mesh.sqlite-journal", .Unsafe}, {"mesh.sqlite-wal", .Unsupported}, {"mesh.sqlite-shm", .Unsupported}}) {
		full, unjoined := strings.concatenate({f.root, "/mesh/", c.name}, context.temp_allocator)
		if !testing.expect(t, unjoined == nil) {return}
		path, unnamed := strings.clone_to_cstring(full, context.temp_allocator)
		if !testing.expect(t, unnamed == nil) {return}
		target, untargeted := strings.clone_to_cstring(f.root, context.temp_allocator)
		if !testing.expect(t, untargeted == nil) {return}
		if !testing.expect_value(t, posix.symlink(target, path), posix.result.OK) {return}
		db_opens = 0
		_, reader := open_count(f.root)
		testing.expect_value(t, reader, c.want)
		_, writer := admit_task(f.root, {task_id = "t-1", topic = "topic:a", payload = "go"}, "", 1)
		testing.expect_value(t, writer, c.want)
		testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 500)
		testing.expect_value(t, db_opens, 0)
		testing.expect_value(t, posix.unlink(path), posix.result.OK)

		store.fail_sidecar_for_test(c.name)
		_, uncertain := open_count(f.root)
		testing.expect_value(t, uncertain, store.Error.IO)
		testing.expect_value(t, db_opens, 0)
		store.fail_sidecar_for_test("")
		_, retried := open_count(f.root)
		testing.expect_value(t, retried, store.Error.None)
		testing.expect_value(t, db_opens, 1)
	}

	{
		db, err := open_read(f.root)
		if !testing.expect_value(t, err, store.Error.None) {return}
		defer close_db(db)
		Setting :: struct {
			sql:  cstring,
			want: i64,
		}
		for c in ([5]Setting{{"PRAGMA foreign_keys", 1}, {"PRAGMA trusted_schema", 0}, {"PRAGMA synchronous", 2}, {"PRAGMA fullfsync", 1}, {"PRAGMA busy_timeout", 5000}}) {
			value, verr := number(db, c.sql)
			testing.expect_value(t, verr, store.Error.None)
			testing.expectf(t, value == c.want, "%s is %d", c.sql, value)
		}
		testing.expect_value(t, store.length_limit_for_test(db), 1 << 20)
	}

	longest, unrepeated := strings.repeat("x", MAX_PAYLOAD, context.temp_allocator)
	if !testing.expect(t, unrepeated == nil && len(longest) == MAX_PAYLOAD) {return}
	admitted, aerr := admit_task(f.root, {task_id = "t-1", topic = "topic:a", payload = longest}, "", 4)
	testing.expect_value(t, aerr, store.Error.None)
	testing.expect_value(t, admitted, Admit_Outcome.Created)
	task, found, cerr := claim_oldest(f.root, "drone-1", 1)
	testing.expect_value(t, cerr, store.Error.None)
	testing.expect(t, found)
	testing.expect_value(t, len(task.payload), MAX_PAYLOAD)

	// Only a writer without the cap can make a longer row.
	full, unjoined := strings.concatenate({f.root, "/mesh/mesh.sqlite"}, context.temp_allocator)
	if !testing.expect(t, unjoined == nil) {return}
	file, unnamed := strings.clone_to_cstring(full, context.temp_allocator)
	if !testing.expect(t, unnamed == nil) {return}
	{
		raw: rawptr
		opened := sqlite3_open_v2(file, &raw, OPEN_FLAGS, sqlitefile.VFS)
		// A failed open may still give a handle, which is closed here once.
		defer if raw != nil {sqlite3_close(raw)}
		if !testing.expect_value(t, opened, 0) || !testing.expect(t, raw != nil) {return}
		if !testing.expect_value(t, run(raw, "INSERT INTO sub_tasks(task_id, topic, payload, status, created_at) VALUES('big', 'topic:a', printf('%.*c', 2097152, 'x'), 'pending', 2)"), store.Error.None) {return}
		length, lerr := number(raw, "SELECT length(payload) FROM sub_tasks WHERE task_id = 'big'")
		if !testing.expect(t, lerr == .None && length == 2097152, "the long row was not stored") {return}
	}
	_, oversized, oerr := claim_oldest(f.root, "drone-2", 3)
	testing.expect_value(t, oerr, store.Error.IO)
	testing.expect(t, !oversized)
	kept, _ := phase_of(t, f.root, "big")
	testing.expect_value(t, kept, Phase.Pending)
}
