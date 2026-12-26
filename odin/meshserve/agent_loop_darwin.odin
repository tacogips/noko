#+build darwin
package meshserve

// The server with an agent (docs/migration/noko-research-mesh.md, section 6):
// drive the drones, reconcile claimed tasks with them, claim pending ones, and
// the routes that exist only then. Two databases cannot commit together, so a
// claim is stored before the drone row and the row before the launch.

import store "../meshstore"
import "../specialistcli"
import "core:crypto"
import "core:encoding/uuid"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"

@(private)
LOOK_EVERY :: time.Second
@(private)
FAILURE_LIMIT :: 3

// What one pass saw. open counts the tasks that are not terminal; it is valid
// only for a due pass without err.
@(private)
Pass :: struct {
	live: int,
	due:  bool,
	open: i64,
	err:  store.Error,
}

@(private)
now_seconds :: proc() -> i64 {
	return time.to_unix_seconds(time.now())
}

@(private)
now_millis :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private)
new_drone_id :: proc(buffer: ^[36]u8) -> string {
	context.random_generator = crypto.random_generator()
	return uuid.to_string(uuid.generate_v7(), buffer[:])
}

when ODIN_TEST {
	// A test refuses one allocation of the lookup itself, apart from the request
	// and the paths. No product build has these.
	@(private, thread_local)
	target_rows, target_copy: mem.Allocator
	// The target lookups of this thread.
	@(private, thread_local)
	target_calls: int
}

// The enrolled main peer, or "" when there is none, in temporary storage. The
// listing is read with the ordinary allocator, which gives each peer back as it
// is released; only the chosen id reaches the caller's arena.
@(private)
result_target :: proc(root: string) -> (string, store.Error) {
	rows: mem.Allocator = context.allocator
	arena: mem.Allocator = context.temp_allocator
	when ODIN_TEST {
		target_calls += 1
		if target_rows.procedure != nil {rows = target_rows}
		if target_copy.procedure != nil {arena = target_copy}
	}
	// lifetime: owned is released here, after its copy.
	owned, err := store.read_target(root, rows)
	if err != .None {return "", err}
	defer delete(owned, rows)
	copied, cerr := strings.clone(owned, arena)
	if cerr != nil {return "", .Out_Of_Memory}
	return copied, .None
}

// Undo a claim for which nothing was started.
@(private = "file")
give_back :: proc(s: ^Server, task_id: string) -> store.Error {
	target := result_target(s.root) or_return
	return not_launched(s.root, task_id, target, now_seconds())
}

// Hand a claimed task to the runner. When no drone row exists the task is ended
// at once, so a retry never follows a refusal. A recorded row, started or not,
// is left to reconciliation and never launched again. After a stop signal the
// claim is given back instead: nothing was started for it.
@(private)
launch_claimed :: proc(s: ^Server, task: Sub_Task, drone_id: string) -> (launch: Launch_Result, err: store.Error) {
	if !may_start(stopped(), s.live, s.runner.max_drones) {
		return .Not_Recorded, give_back(s, task.task_id)
	}
	reason := "invalid_topic"
	if s.runner.topic_ok(s.runner.ctx, task.topic) {
		// The signal may have arrived inside the check. This is the last look
		// before the task is handed to the runner.
		if !may_start(stopped(), s.live, s.runner.max_drones) {
			return .Not_Recorded, give_back(s, task.task_id)
		}
		switch s.runner.start(s.runner.ctx, {task.task_id, drone_id, task.topic, task.payload}) {
		case .Started:
			s.live += 1
			s.work_due = true
			return .Started, .None
		case .Recorded_Failure:
			s.work_due = true
			return .Recorded_Failure, .None
		case .Not_Recorded:
		}
		reason = "drone_store_unavailable"
	}
	target := result_target(s.root) or_return
	refused := Run_Result{state = "FailedError", reason = reason}
	return .Not_Recorded, settle_task(s.root, task.task_id, target, drone_id, refused, now_seconds())
}

// Whether every task is running under a drone that the runner proves live, so
// that looking at them has no effect (meshrun.qnt, reconcile with mine and a
// live drone). It asks only the witness, which settles nothing.
@(private = "file")
all_live :: proc(s: ^Server, tasks: []Unsettled) -> bool {
	if s.runner.witness == nil || len(tasks) == 0 {return false}
	for task in tasks {
		if task.cancelling || task.drone_id == "" || !s.runner.witness(s.runner.ctx, task.drone_id) {return false}
	}
	return true
}

// Ask the drone of every claimed task what happened and record what is proven.
// One failing task does not stop the others. quiet is true, with no target
// lookup and no drone inspected, when look is given, the claimed tasks are all
// of the open ones and each is proven live: nothing is then left to claim.
@(private)
reconcile :: proc(s: ^Server, look: bool, open: i64) -> (quiet: bool, err: store.Error) {
	// The read is over before any callback.
	tasks := unsettled(s.root) or_return
	if len(tasks) == 0 {return false, .None}
	if look && i64(len(tasks)) == open && all_live(s, tasks) {return true, .None}
	// Read again for every look that may have an effect, never kept.
	target := result_target(s.root) or_return
	first := store.Error.None
	for task in tasks {
		failed := store.Error.None
		if task.drone_id == "" {
			failed = .Corrupt
		} else {
			result: Run_Result
			switch s.runner.inspect(s.runner.ctx, task.drone_id, &result) {
			case .Absent:
				failed = not_launched(s.root, task.task_id, target, now_seconds())
			case .Live:
				if task.cancelling {s.runner.cancel(s.runner.ctx, task.drone_id)}
			case .Settled:
				failed = settle_task(s.root, task.task_id, target, task.drone_id, result, now_seconds())
			case .Unknown:
				failed = .IO
			}
			run_result_release(&result)
		}
		if first == .None {first = failed}
	}
	return false, first
}

// Claim pending tasks, oldest first, while a drone is free. The stop signal is
// looked at again before every claim.
@(private)
claim_pending :: proc(s: ^Server) -> store.Error {
	for may_start(stopped(), s.live, s.runner.max_drones) {
		buffer: [36]u8
		drone_id := new_drone_id(&buffer)
		task, found := claim_oldest(s.root, drone_id, now_seconds()) or_return
		if !found {break}
		_ = launch_claimed(s, task, drone_id) or_return
	}
	return .None
}

// One pass. Work is due after a start, when a drone ended, after a request that
// admitted or cancelled a task, a second after the last look, or when forced.
@(private)
agent_pass :: proc(s: ^Server, stop: bool, force := false) -> (pass: Pass) {
	live, finished := s.runner.tick(s.runner.ctx, stop)
	s.live = live
	pass.live = live
	if !force && !finished && !s.work_due && time.tick_since(s.looked) < LOOK_EVERY {return}
	s.work_due = false
	s.looked = time.tick_now()
	pass.due = true
	// Usually nothing is open: one read proves it and no writer is asked. The
	// read ends before any callback or write.
	pass.open, pass.err = open_count(s.root)
	if pass.err != .None || pass.open == 0 {return}
	// A stop and a forced pass recover in full.
	quiet: bool
	quiet, pass.err = reconcile(s, !stop && !force, pass.open)
	if quiet {return}
	if !stop && pass.err == .None {
		pass.err = claim_pending(s)
	}
	pass.live = s.live
	if pass.err == .None {
		pass.open, pass.err = open_count(s.root)
	}
	return
}

// --- Routes ---

@(private)
unknown_task :: proc() -> Reply {
	return error_reply(404, "unknown sub task")
}

// The shared admission of /sub/task and /sub/launch.
@(private)
admit_with_agent :: proc(s: ^Server, body: []u8) -> (task: Sub_Task, refusal: Reply, admitted: bool) {
	parsed, ok := parse_sub_task(body)
	if !ok || !s.runner.topic_ok(s.runner.ctx, parsed.topic) {
		return {}, error_reply(400, "invalid sub task"), false
	}
	target, terr := result_target(s.root)
	if terr != .None {return {}, store_reply(terr), false}
	outcome, err := admit_task(s.root, parsed, target, now_seconds(), s.runner.max_drones)
	if err != .None {return {}, store_reply(err), false}
	switch outcome {
	case .Duplicate: return {}, error_reply(409, "sub task already exists"), false
	case .Full: return {}, error_reply(503, "sub node is overloaded"), false
	case .Created:
	}
	s.work_due = true
	return parsed, {}, true
}

@(private)
launch_route :: proc(s: ^Server, body: []u8) -> Reply {
	task, refusal, admitted := admit_with_agent(s, body)
	if !admitted {return refusal}
	// The admitted task stays pending for the next server.
	if stopped() {return error_reply(503, "sub node is stopping")}
	buffer: [36]u8
	drone_id := new_drone_id(&buffer)
	claimed, cerr := claim_task(s.root, task.task_id, drone_id, now_seconds())
	if cerr != .None {return store_reply(cerr)}
	failed := error_reply(502, "local drone launch failed")
	if !claimed {return failed}
	launch, err := launch_claimed(s, task, drone_id)
	if err != .None {return store_reply(err)}
	switch launch {
	case .Started:
	case .Not_Recorded:
		return failed
	case .Recorded_Failure:
		// Settle from the row now when it can be read; else reconciliation does.
		result: Run_Result
		defer run_result_release(&result)
		if s.runner.inspect(s.runner.ctx, drone_id, &result) == .Settled {
			target, terr := result_target(s.root)
			if terr != .None {return store_reply(terr)}
			if serr := settle_task(s.root, task.task_id, target, drone_id, result, now_seconds()); serr != .None {
				return store_reply(serr)
			}
		}
		return failed
	}
	return {200, fmt.tprintf("{{\"task_id\":\"%s\",\"status\":\"launched\"}}", task.task_id)}
}

@(private)
write_optional :: proc(b: ^strings.Builder, text: string, present: bool) {
	if present {
		specialistcli.write_string(b, text)
	} else {
		strings.write_string(b, "null")
	}
}

@(private)
task_route :: proc(s: ^Server, id: string) -> Reply {
	if !task_id_valid(id) {return unknown_task()}
	row, found, err := task_get(s.root, id)
	if err != .None {return store_reply(err)}
	if !found {return unknown_task()}
	result: Run_Result
	defer run_result_release(&result)
	answered := row.terminal_status == "Completed" || row.terminal_status == "Truncated"
	if answered && s.runner.inspect(s.runner.ctx, row.drone_id, &result) != .Settled {
		return error_reply(500, "sub task output is unavailable")
	}
	b, reserved := json_builder(row.task_id, row.topic, phase_name(row.phase), row.drone_id, row.terminal_status, row.reason, result.answer)
	if !reserved {return error_reply(500, "out of memory")}
	strings.write_string(&b, `{"task_id":`)
	specialistcli.write_string(&b, row.task_id)
	strings.write_string(&b, `,"topic":`)
	specialistcli.write_string(&b, row.topic)
	strings.write_string(&b, `,"status":`)
	specialistcli.write_string(&b, phase_name(row.phase))
	fmt.sbprintf(&b, `,"attempt_id":%d,"drone_id":`, row.attempt_id)
	write_optional(&b, row.drone_id, row.drone_id != "")
	strings.write_string(&b, `,"terminal_status":`)
	write_optional(&b, row.terminal_status, row.terminal_status != "")
	strings.write_string(&b, `,"reason":`)
	specialistcli.write_string(&b, row.reason)
	strings.write_string(&b, `,"output":`)
	write_optional(&b, result.answer, answered)
	fmt.sbprintf(&b, `,"output_bytes":%d,"truncated":%t}}`, row.output_bytes, row.output_total > row.output_bytes)
	return {200, strings.to_string(b)}
}

@(private)
cancel_route :: proc(s: ^Server, body: []u8) -> Reply {
	id, ok := parse_cancel(body)
	if !ok {return error_reply(400, "invalid sub task")}
	stopped_at := now_millis()
	outcome, drone_id, err := cancel_task(s.root, id, stopped_at / 1000)
	if err != .None {return store_reply(err)}
	switch outcome {
	case .Not_Found:
		return unknown_task()
	case .Ack:
		s.work_due = true
		return {200, fmt.tprintf("{{\"task_id\":\"%s\",\"result\":\"cancel_ack\",\"stopped_at_ms\":%d}}", id, stopped_at)}
	case .Pending:
		s.work_due = true
		if drone_id != "" {s.runner.cancel(s.runner.ctx, drone_id)}
		return {200, fmt.tprintf("{{\"task_id\":\"%s\",\"result\":\"cancel_pending\"}}", id)}
	case .Already_Terminal:
		return {200, fmt.tprintf("{{\"task_id\":\"%s\",\"result\":\"already_terminal\"}}", id)}
	}
	return unknown_task()
}

// The routes of a server with an agent. handled is false for the routes that
// stay as they are without one.
@(private)
respond_agent :: proc(s: ^Server, method, path: string, body: []u8) -> (reply: Reply, handled: bool) {
	switch {
	case method == "GET" && path == "/status":
		peers, perr := store.read_peers(s.root)
		if perr != .None {return store_reply(perr), true}
		defer store.peers_destroy(&peers)
		tasks, queued, err := queue_counts(s.root)
		if err != .None {return store_reply(err), true}
		return {200, fmt.tprintf("{{\"env_id\":\"%s\",\"role\":\"%s\",\"peer_count\":%d,\"sub_task_count\":%d,\"outbox_count\":%d,\"active_drones\":%d,\"max_drones\":%d}}", s.config.env_id, rules_role(s.config), len(peers.rows), tasks, queued, s.live, s.runner.max_drones)}, true
	case method == "POST" && path == "/sub/task":
		task, refusal, admitted := admit_with_agent(s, body)
		if !admitted {return refusal, true}
		return {201, fmt.tprintf("{{\"task_id\":\"%s\",\"status\":\"pending\"}}", task.task_id)}, true
	case method == "POST" && path == "/sub/launch":
		return launch_route(s, body), true
	case method == "GET" && strings.has_prefix(path, "/sub/task/"):
		return task_route(s, path[len("/sub/task/"):]), true
	case method == "POST" && path == "/sub/cancel":
		return cancel_route(s, body), true
	}
	return {}, false
}

// Entries for the tests of a runner adapter, which cannot reach the private
// steps of the server. No product build has them.
when ODIN_TEST {
	// A new sub node store in root with the task t-1 claimed for drone_id.
	claim_for_test :: proc(root, drone_id: string) -> store.Error {
		refusal, err := store.initialize(root, {env_id = "sub-1", role = .Sub, has_listen = true, listen = "100.64.0.1:4000", socket = "/tmp/ts.sock"}, false)
		if refusal != .None {return .Unsafe}
		if err != .None {return err}
		prepare_sub_tasks(root) or_return
		outcome := admit_task(root, {task_id = "t-1", topic = "topic:a", payload = "go"}, "", 1) or_return
		if outcome != .Created {return .Corrupt}
		claimed := claim_task(root, "t-1", drone_id, 1) or_return
		return .None if claimed else .Corrupt
	}

	// The reconciliation of one full look of a server with runner over root.
	reconcile_for_test :: proc(root: string, runner: Runner) -> store.Error {
		s := Server{root = root, has_runner = true, runner = runner}
		_, err := reconcile(&s, false, 0)
		return err
	}

	// The phase of t-1 and its queued result, "" without one. The text is
	// temporary.
	result_for_test :: proc(root: string) -> (phase: Phase, record: string, err: store.Error) {
		row, found := task_get(root, "t-1") or_return
		if !found {return .Pending, "", .Corrupt}
		db := open_read(root) or_return
		defer close_db(db)
		stmt := prepare(db, "SELECT CAST(payload AS TEXT) FROM outbox WHERE message_key = 'sub-result:t-1'", nil) or_return
		defer sqlite3_finalize(stmt)
		switch rc := sqlite3_step(stmt); rc {
		case 100:
			text, copied := column(stmt, 0)
			if !copied {return .Pending, "", .Out_Of_Memory}
			record = text
		case 101:
		case:
			return .Pending, "", rc_error(rc)
		}
		return row.phase, record, .None
	}
}
