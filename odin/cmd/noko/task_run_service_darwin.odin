#+build darwin
package main

// The local foreground workflow runner of `noko task run`
// (docs/migration/noko-task-command-parity.md). It walks the registered graph of
// offline plugin nodes, and every committed step is guarded by the live lease.

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import ta "../../taskattempt"
import tc "../../taskcommand"
import tr "../../taskreconcile"
import trl "../../taskreconcile/local"

TASK_RUN_BUSY_BACKOFF :: 10 * time.Millisecond
TASK_RUN_BUSY_BACKOFF_MAX :: 200 * time.Millisecond
// How long admission and the closing writes wait for another local writer.
TASK_RUN_BUSY_WINDOW :: 10 * time.Second

// The preflighted definitions of a workflow and all of its callees.
Task_Run_Plan :: map[string]tc.Workflow

Task_Run :: struct {
	database: string,
	owner:    trl.Run_Owner,
	plan:     Task_Run_Plan,
	policy:   tc.Lease_Policy,
	arena:    mem.Allocator,
	renewed:  time.Tick, // taken before the last confirmed lease write
	visits:   int,
	stop:     tc.Run_Refusal, // why this owner may no longer write
	// The strings borrow arena until synchronous settlement and its retries end.
	final_record: trl.Run_Record,
	has_final_record: bool,
}

Task_Run_End :: enum u8 {
	Completed,
	Suspended,
	Not_Converging,
	Broken, // an execution error, an interruption, a cancellation or a lost lease
}

@(private = "file")
task_run_interrupted: bool

@(private = "file")
task_run_on_signal :: proc "c" (_: posix.Signal) {
	intrinsics.atomic_store(&task_run_interrupted, true)
}

Task_Run_Signals :: struct {
	interrupt, terminate: proc "c" (_: posix.Signal),
}

// The caller restores the returned handlers.
task_run_watch_signals :: proc() -> (prior: Task_Run_Signals) {
	intrinsics.atomic_store(&task_run_interrupted, false)
	prior.interrupt = posix.signal(.SIGINT, task_run_on_signal)
	prior.terminate = posix.signal(.SIGTERM, task_run_on_signal)
	return
}

task_run_restore_signals :: proc(prior: Task_Run_Signals) {
	_ = posix.signal(.SIGINT, prior.interrupt)
	_ = posix.signal(.SIGTERM, prior.terminate)
}

task_run_now :: proc() -> tr.Instant {
	return tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
}

// True when a write refused for a busy store should be tried again. It never
// sleeps past window, and a signal ends the wait of an interruptible write.
task_run_retry :: proc(message: string, since: time.Tick, window: time.Duration, delay: ^time.Duration, interruptible: bool) -> bool {
	if message != trl.OWNER_BUSY {return false}
	if interruptible && intrinsics.atomic_load(&task_run_interrupted) {return false}
	if time.tick_since(since) + delay^ >= window {return false}
	time.sleep(delay^)
	delay^ = min(2 * delay^, TASK_RUN_BUSY_BACKOFF_MAX)
	return true
}

// Loads and checks a workflow and every callee before anything is written. A
// repeated name on the current path is a cycle.
task_run_preflight :: proc(database, name: string, scope: tc.Scope, plan: ^Task_Run_Plan, path: ^[dynamic]string, arena: mem.Allocator) -> string {
	not_runnable := tc.run_refusal_message(.Not_Runnable)
	for ancestor in path^ {
		if ancestor == name {return not_runnable}
	}
	if len(path^) >= tc.MAX_WORKFLOW_DEPTH {return not_runnable}
	if name in plan^ {return ""}
	definition, payloads, found, failed := trl.run_workflow(database, name, scope, arena)
	if failed != "" {return failed}
	if !found {return not_runnable}
	workflow, valid := tc.workflow_parse(name, definition, payloads, arena)
	if !valid {return not_runnable}
	append(path, name)
	defer _ = pop(path)
	for step in workflow.steps {
		callee := step.call.workflow
		if callee == "" {continue}
		if refused := task_run_preflight(database, callee, scope, plan, path, arena); refused != "" {return refused}
		if tc.step_index(plan^[callee], step.call.entry) == tc.NO_STEP {return not_runnable}
	}
	plan^[name] = workflow
	return ""
}

// False once a write was refused. No later step may run.
task_run_held :: proc(run: ^Task_Run, failure: string) -> bool {
	if failure == "" {return true}
	for reason in ([]tc.Run_Refusal{.Lease_Lost, .Cancellation_Pending}) {
		if failure == tc.run_refusal_message(reason) {run.stop = reason}
	}
	if failure == trl.OWNER_BUSY && intrinsics.atomic_load(&task_run_interrupted) {run.stop = .Interrupted}
	return false
}

// A busy lease write is retried only while the lease is still known to be held.
task_run_lease_window :: proc(run: ^Task_Run) -> time.Duration {
	return time.Duration(run.policy.ttl_nanos)
}

task_run_check_signal :: proc(run: ^Task_Run) -> bool {
	if !intrinsics.atomic_load(&task_run_interrupted) {return true}
	run.stop = .Interrupted
	return false
}

// Renews before every step, which is never later than the heartbeat.
@(private = "file")
task_run_renew :: proc(run: ^Task_Run) -> bool {
	if !task_run_check_signal(run) {return false}
	delay := TASK_RUN_BUSY_BACKOFF
	for {
		started := time.tick_now()
		failure := trl.run_renew(run.database, run.owner, run.policy.ttl_nanos, task_run_now(), run.arena)
		if task_run_retry(failure, run.renewed, task_run_lease_window(run), &delay, true) {continue}
		if !task_run_held(run, failure) {return false}
		run.renewed = started
		return true
	}
}

@(private = "file")
task_run_record :: proc(run: ^Task_Run, record: trl.Run_Record) -> bool {
	if record.session == run.owner.session && (record.status == .Completed || record.status == .Failed) {
		if run.has_final_record {return false}
		run.final_record = record
		run.has_final_record = true
		return true
	}
	delay := TASK_RUN_BUSY_BACKOFF
	for {
		failure := trl.run_record(run.database, run.owner, record, task_run_now(), run.arena)
		if task_run_retry(failure, run.renewed, task_run_lease_window(run), &delay, true) {continue}
		return task_run_held(run, failure)
	}
}

@(private = "file")
task_run_child :: proc(run: ^Task_Run, child, parent, workflow: string) -> bool {
	delay := TASK_RUN_BUSY_BACKOFF
	for {
		failure := trl.run_child(run.database, run.owner, child, parent, workflow, task_run_now(), run.arena)
		if task_run_retry(failure, run.renewed, task_run_lease_window(run), &delay, true) {continue}
		return task_run_held(run, failure)
	}
}

// The canonical stored form of one finished step, members in sorted order.
@(private = "file")
task_run_execution :: proc(run: ^Task_Run, execution, step: string, status: tc.Session_Status, output: tc.Json, failure: string) -> string {
	text := tc.json_text(output, true, run.arena)
	digest := ta.sha256(transmute([]u8)text)
	hex := "0123456789abcdef"
	encoded := make([]u8, 2 * len(digest), run.arena)
	for b, i in digest {
		encoded[2 * i] = hex[b >> 4]
		encoded[2 * i + 1] = hex[b & 15]
	}
	now := task_run_now()
	stamp: [tr.TIMESTAMP_BYTES]u8
	out := strings.builder_make(run.arena)
	strings.write_string(&out, `{"acceptedOutput":`)
	strings.write_string(&out, text)
	strings.write_string(&out, `,"backend":"local","completedAt":`)
	tc.json_write_string(&out, tr.format_rfc3339(now, .Millis, &stamp))
	strings.write_string(&out, `,"executionId":`)
	tc.json_write_string(&out, execution)
	strings.write_string(&out, `,"failureKind":`)
	if failure == "" {
		strings.write_string(&out, "null")
	} else {
		tc.json_write_string(&out, failure)
	}
	strings.write_string(&out, `,"outputDigest":`)
	tc.json_write_string(&out, string(encoded))
	strings.write_string(&out, `,"status":`)
	tc.json_write_string(&out, tc.SESSION_STATUS_NAMES[status])
	strings.write_string(&out, `,"stepId":`)
	tc.json_write_string(&out, step)
	strings.write_byte(&out, '}')
	return strings.to_string(out)
}

@(private = "file")
task_run_merge :: proc(variables: ^tc.Variables, output: tc.Json) {
	for key, i in output.keys {tc.variables_set(variables, key, output.items[i])}
}

@(private = "file")
task_run_copy :: proc(variables: ^tc.Variables, arena: mem.Allocator) -> tc.Variables {
	out := tc.Variables{keys = make([dynamic]string, arena), items = make([dynamic]tc.Json, arena)}
	task_run_merge(&out, tc.variables_object(variables))
	return out
}

// Names the nth use of a step. The first keeps the plain name.
@(private = "file")
task_run_name :: proc(run: ^Task_Run, session, separator, step: string, use: int) -> string {
	if use == 1 {return strings.concatenate({session, separator, step}, run.arena)}
	return fmt.aprintf("%s%s%s.%d", session, separator, step, use, allocator = run.arena)
}

// Runs one session from the entry step to its end. handover is the record of a
// suspension.
task_run_session :: proc(run: ^Task_Run, session, workflow: string, entry: int, variables: ^tc.Variables) -> (end: Task_Run_End, handover: string) {
	if !task_run_record(run, {session = session, status = .Running}) {return .Broken, ""}
	flow := run.plan[workflow]
	uses := make([]int, len(flow.steps), run.arena)
	repeats := make([]int, len(flow.steps), run.arena)
	for at := entry; at != tc.NO_STEP; {
		step := flow.steps[at]
		run.visits += 1
		if run.visits > tc.MAX_STEP_VISITS || !task_run_renew(run) {return .Broken, ""}
		uses[at] += 1
		execution := task_run_name(run, session, ":", step.id, uses[at])

		output: tc.Json
		switch step.node.kind {
		case .Handover:
			asked := tc.json_text(step.node.payload, true, run.arena)
			payload := task_run_execution(run, execution, step.id, .Suspended, {}, "")
			if !task_run_record(run, {session = session, payload = payload, handover = asked, status = .Suspended}) {return .Broken, ""}
			return .Suspended, asked
		case .Compose:
			composed, ok := tc.compose(step.node.payload, variables, run.arena)
			if !ok || composed.kind != .Object {return .Broken, ""}
			output = composed
			task_run_merge(variables, output)
		}

		again := false
		if step.loop.limit > 0 && !tc.converged(step.loop, variables, run.arena) {
			repeats[at] += 1
			if repeats[at] >= step.loop.limit {
				payload := task_run_execution(run, execution, step.id, .Failed, output, tc.LOOP_NOT_CONVERGING)
				if !task_run_record(run, {session = session, payload = payload, failure = tc.LOOP_NOT_CONVERGING, status = .Failed}) {return .Broken, ""}
				return .Not_Converging, ""
			}
			again = true
		}
		record := trl.Run_Record{session = session, status = .Running}
		record.payload = task_run_execution(run, execution, step.id, .Completed, output, "")
		calls := step.call.workflow != "" && !again
		child := ""
		if calls {
			child = task_run_name(run, session, ".", step.id, uses[at])
			record.nested_key = child
		}
		if !task_run_record(run, record) {return .Broken, ""}
		if again {
			at = step.loop.to
			continue
		}
		if calls {
			if !task_run_child(run, child, session, step.call.workflow) {return .Broken, ""}
			inner := task_run_copy(variables, run.arena)
			first := tc.step_index(run.plan[step.call.workflow], step.call.entry)
			child_end, asked := task_run_session(run, child, step.call.workflow, first, &inner)
			switch child_end {
			case .Completed:
				task_run_merge(variables, tc.variables_object(&inner))
			case .Suspended:
				if !task_run_record(run, {session = session, handover = asked, status = .Suspended}) {return .Broken, ""}
				return .Suspended, asked
			case .Not_Converging:
				if !task_run_record(run, {session = session, failure = tc.LOOP_NOT_CONVERGING, status = .Failed}) {return .Broken, ""}
				return .Not_Converging, ""
			case .Broken:
				return .Broken, ""
			}
		}
		at = tc.forward_step(flow, at)
	}
	if !task_run_record(run, {session = session, status = .Completed}) {return .Broken, ""}
	return .Completed, ""
}
