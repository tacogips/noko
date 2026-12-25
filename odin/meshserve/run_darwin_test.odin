#+test
#+build darwin
package meshserve

import store "../meshstore"
import "base:intrinsics"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
TASK_ONE :: `{"task_id":"t-1","topic":"topic:a","payload":"go"}`
@(private = "file")
TASK_TWO :: `{"task_id":"t-2","topic":"topic:a","payload":"go"}`

@(private = "file")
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
	mesh_fixture(t, &f)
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
		mesh_fixture(t, &f)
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
		mesh_fixture(t, &f)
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
		ok, lerr := launch_claimed(&s, {task_id = "t-3", topic = "topic:a", payload = "go"}, drone_id)
		testing.expect(t, !ok && lerr == .None)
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
	mesh_fixture(t, &f)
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
	testing.expect_value(t, outbox_row(t, f.root, "sub-result:t-1"), "")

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
	mesh_fixture(t, &f)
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
	testing.expect_value(t, outbox_row(t, f.root, "sub-result:t-1"), "")
	second, _ := phase_of(t, f.root, "t-2")
	testing.expect_value(t, second, Phase.Pending)
	free_all(context.temp_allocator)
}

@(test)
cancel_follows_the_phase :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	mesh_fixture(t, &f)
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 4)
	// A pending task ends at once and leaves no result.
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	pending := post(&s, "/sub/cancel", `{"task_id":"t-1"}`)
	testing.expect_value(t, pending.status, 200)
	testing.expect(t, strings.has_prefix(pending.body, `{"task_id":"t-1","result":"cancel_ack","stopped_at_ms":`))
	testing.expect_value(t, outbox_row(t, f.root, "sub-result:t-1"), "")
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
	mesh_fixture(t, &f)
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
	free_all(context.temp_allocator)
}
