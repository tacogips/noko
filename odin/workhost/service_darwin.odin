#+build darwin
package workhost

// The local foreground workflow runner of `noko task run`
// (docs/migration/noko-task-command-parity.md). It walks the registered graph of
// offline plugin nodes, and every committed step is guarded by the live lease.

import "core:fmt"
import "core:crypto/ed25519"
import "core:mem"
import "core:strings"
import "core:time"
import ta "../taskattempt"
import tc "../taskcommand"
import tr "../taskreconcile"
import trl "../taskreconcile/local"

TASK_RUN_BUSY_BACKOFF :: 10 * time.Millisecond
TASK_RUN_BUSY_BACKOFF_MAX :: 200 * time.Millisecond
// How long admission and the closing writes wait for another local writer.
TASK_RUN_BUSY_WINDOW :: 10 * time.Second

// The preflighted definitions of a workflow and all of its callees.
Task_Run_Plan :: map[string]Task_Run_Flow

Task_Run_Flow :: struct {
	workflow: tc.Workflow,
	pin: trl.Run_Workflow_Pin,
	height: int,
	has_select: bool,
	scoped: bool,
}

Task_Run :: struct {
	database, task_id: string,
	owner:    trl.Run_Owner,
	plan:     Task_Run_Plan,
	policy:   tc.Lease_Policy,
	arena:    mem.Allocator,
	renewed:  time.Tick, // taken before the last confirmed lease write
	visits, entry: int,
	suffix: []tc.Json,
	foreground, late_result, signed_suspension: bool,
	interrupted: proc() -> bool,
	signing: ^ed25519.Private_Key,
	observer: Task_Run_Observer,
	clock: Task_Run_Clock,
	guard: Task_Run_Guard,
	stop:     tc.Run_Refusal, // why this owner may no longer write
	selector_stopped: bool, // includes renewal failures without a specific refusal
	// The strings borrow arena until synchronous settlement and its retries end.
	final_record: trl.Run_Record,
	has_final_record: bool,
}

Task_Run_End :: enum u8 {
	Completed,
	Suspended,
	Not_Converging,
	Guard_Interrupted,
	Broken, // an execution error, an interruption, a cancellation or a lost lease
}

task_run_now :: proc() -> tr.Instant {
	return tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
}

// True when a write refused for a busy store should be tried again. It never
// sleeps past window, and a signal ends the wait of an interruptible write.
task_run_retry :: proc(message: string, since: time.Tick, window: time.Duration, delay: ^time.Duration, interrupted: proc() -> bool) -> bool {
	if message != trl.OWNER_BUSY {return false}
	if interrupted != nil && interrupted() {return false}
	if time.tick_since(since) + delay^ >= window {return false}
	time.sleep(delay^)
	delay^ = min(2 * delay^, TASK_RUN_BUSY_BACKOFF_MAX)
	return true
}

// Loads the whole graph before admission. Each cache entry carries the height
// and source validity of its entire subtree, including unused branches.
task_run_preflight :: proc(database, name: string, scope: tc.Scope, plan: ^Task_Run_Plan, path: ^[dynamic]string, arena: mem.Allocator, local_placement: bool) -> string {
	not_runnable := tc.run_refusal_message(.Not_Runnable)
	for ancestor in path^ {
		if ancestor == name {return not_runnable}
	}
	remaining := tc.MAX_WORKFLOW_DEPTH - len(path^)
	if remaining <= 0 {return not_runnable}
	if cached, found := plan^[name]; found {
		return "" if cached.height <= remaining else not_runnable
	}
	pin, found, failed := trl.run_workflow_pin(database, name, scope, arena)
	if failed != "" {return failed}
	if !found {return not_runnable}
	workflow, valid := tc.workflow_parse(name, pin.definition, pin.payloads, arena)
	if !valid {return not_runnable}
	root := len(path^) == 0
	if n, err := append(path, name); n != 1 || err != nil {return not_runnable}
	defer _ = pop(path)
	flow := Task_Run_Flow{
		workflow = workflow, pin = pin, height = 1, has_select = workflow.has_select,
		scoped = trl.run_workflow_is_local(pin),
	}
	for step in workflow.steps {
		callee := step.call.workflow
		if callee == "" {continue}
		if refused := task_run_preflight(database, callee, scope, plan, path, arena, local_placement); refused != "" {return refused}
		child, loaded := plan^[callee]
		if !loaded || tc.step_index(child.workflow, step.call.entry) == tc.NO_STEP {return not_runnable}
		flow.height = max(flow.height, child.height + 1)
		flow.has_select = flow.has_select || child.has_select
		flow.scoped = flow.scoped && child.scoped
	}
	if root && flow.has_select {
		if !flow.scoped {return not_runnable}
		// Refuse before admission opens the writer and creates its owner lock.
		// Admission still checks the current stored placement under the guard.
		if !local_placement {return tc.run_refusal_message(.Placement_Unsupported)}
	}
	if _, err := map_insert(plan, name, flow); err != nil {return not_runnable}
	return ""
}

task_run_local_placement :: proc(task: tc.Json) -> bool {
	placement, _ := tc.json_get(task, "placement")
	kind, _ := tc.json_string(placement, "kind")
	return placement.kind == .Null || kind == "local"
}

// False once a write was refused. No later step may run.
task_run_held :: proc(run: ^Task_Run, failure: string) -> bool {
	if failure == "" {return true}
	for reason in ([]tc.Run_Refusal{.Lease_Lost, .Cancellation_Pending}) {
		if failure == tc.run_refusal_message(reason) {run.stop = reason}
	}
	if failure == trl.OWNER_BUSY && run.interrupted != nil && run.interrupted() {run.stop = .Interrupted}
	return false
}

// A busy lease write is retried only while the lease is still known to be held.
task_run_lease_window :: proc(run: ^Task_Run) -> time.Duration {
	return time.Duration(run.policy.ttl_nanos)
}

task_run_check_signal :: proc(run: ^Task_Run) -> bool {
	if run.interrupted == nil || !run.interrupted() {return true}
	run.stop = .Interrupted
	return false
}

// Renews before every step, which is never later than the heartbeat.
task_run_renew :: proc(run: ^Task_Run) -> bool {
	if !task_run_check_signal(run) {return false}
	delay := TASK_RUN_BUSY_BACKOFF
	for {
		started := time.tick_now()
		failure := trl.run_renew(run.database, run.owner, run.policy.ttl_nanos, task_run_wall(run), run.arena)
		if task_run_retry(failure, run.renewed, task_run_lease_window(run), &delay, run.interrupted) {
			if !task_run_checkpoint(run) {return false}
			continue
		}
		if !task_run_held(run, failure) {return false}
		run.renewed = started
		return true
	}
}

@(private = "file")
task_run_record :: proc(run: ^Task_Run, record: trl.Run_Record, selector := false) -> bool {
	if !task_run_checkpoint(run, selector) {return false}
	if record.session == run.owner.session && (record.status == .Completed || record.status == .Failed) {
		if run.has_final_record {return false}
		run.final_record = record
		run.has_final_record = true
		return true
	}
	delay := TASK_RUN_BUSY_BACKOFF
	for {
		started := time.Tick{}
		progress_at: tr.Instant
		progress: ^tr.Instant
		if run.guard.policy.active && record.payload != "" {
			started = task_run_tick(run)
			progress = &progress_at
		}
		failure, rolled_back := trl.run_record_checked(run.database, run.owner, record, task_run_wall(run), run.arena, progress_at = progress)
		if rolled_back && task_run_retry(failure, run.renewed, task_run_lease_window(run), &delay, run.interrupted) {
			if !task_run_checkpoint(run, selector) {return false}
			continue
		}
		held := task_run_held(run, failure)
		if !held && run.stop != .Cancellation_Pending &&
		   (!rolled_back || (record.payload != "" && run.stop == .Lease_Lost)) {run.late_result = true}
		if held {
			if progress != nil {task_run_guard_progress(run, started, progress_at)}
			if record.session == run.owner.session && record.status == .Running {run.guard.root_running = true}
		}
		return held
	}
}

@(private = "file")
task_run_child :: proc(run: ^Task_Run, child, parent, workflow: string) -> bool {
	delay := TASK_RUN_BUSY_BACKOFF
	for {
		if !task_run_checkpoint(run) {return false}
		failure := trl.run_child(run.database, run.owner, child, parent, workflow, task_run_wall(run), run.arena)
		if task_run_retry(failure, run.renewed, task_run_lease_window(run), &delay, run.interrupted) {continue}
		return task_run_held(run, failure)
	}
}

// The canonical stored form of one finished step, members in sorted order.
@(private = "file")
task_run_execution :: proc(run: ^Task_Run, execution, step: string, status: tc.Session_Status, text, failure: string) -> (result: string, ok: bool) {
	digest := ta.sha256(transmute([]u8)text)
	hex := "0123456789abcdef"
	encoded: [2 * size_of(digest)]u8
	for b, i in digest {
		encoded[2 * i] = hex[b >> 4]
		encoded[2 * i + 1] = hex[b & 15]
	}
	now := task_run_wall(run)
	stamp: [tr.TIMESTAMP_BYTES]u8
	out, err := strings.builder_make(run.arena)
	if err != nil {return}
	tc.json_write_part(&out, `{"acceptedOutput":`) or_return
	tc.json_write_part(&out, text) or_return
	tc.json_write_part(&out, `,"backend":"local","completedAt":`) or_return
	tc.json_write_string(&out, tr.format_rfc3339(now, .Millis, &stamp)) or_return
	tc.json_write_part(&out, `,"executionId":`) or_return
	tc.json_write_string(&out, execution) or_return
	tc.json_write_part(&out, `,"failureKind":`) or_return
	if failure == "" {
		tc.json_write_part(&out, "null") or_return
	} else {
		tc.json_write_string(&out, failure) or_return
	}
	tc.json_write_part(&out, `,"outputDigest":`) or_return
	tc.json_write_string(&out, string(encoded[:])) or_return
	tc.json_write_part(&out, `,"status":`) or_return
	tc.json_write_string(&out, tc.SESSION_STATUS_NAMES[status]) or_return
	tc.json_write_part(&out, `,"stepId":`) or_return
	tc.json_write_string(&out, step) or_return
	// These in-process operations cannot reach a provider.
	if run.guard.policy.max_tokens.enabled {tc.json_write_part(&out, `,"tokens":0`) or_return}
	tc.json_write_part(&out, "}") or_return
	return strings.to_string(out), true
}

@(private = "file")
task_run_copy :: proc(variables: ^tc.Variables, arena: mem.Allocator) -> (tc.Variables, bool) {
	count := len(variables.keys)
	keys, keys_err := make([dynamic]string, count, arena)
	if keys_err != nil {return {}, false}
	items, items_err := make([dynamic]tc.Json, count, arena)
	if items_err != nil {return {}, false}
	if copy(keys[:], variables.keys[:]) != count || copy(items[:], variables.items[:]) != count {return {}, false}
	return {keys = keys, items = items}, true
}

// Names the nth use of a step. The first keeps the plain name.
@(private = "file")
task_run_name :: proc(run: ^Task_Run, session, separator, step: string, use: int) -> (string, bool) {
	suffix: string
	buffer: [24]u8
	if use != 1 {suffix = fmt.bprintf(buffer[:], ".%d", use)}
	name, err := strings.concatenate({session, separator, step, suffix}, run.arena)
	return name, err == nil
}

// Runs one session from the entry step to its end. handover is the record of a
// suspension.
task_run_session :: proc(run: ^Task_Run, session, workflow: string, entry: int, variables: ^tc.Variables) -> (end: Task_Run_End, handover: string) {
	end, handover = task_run_walk(run, session, workflow, entry, variables)
	if run.guard.interrupted {return .Guard_Interrupted, ""}
	return
}

@(private = "file")
task_run_walk :: proc(run: ^Task_Run, session, workflow: string, entry: int, variables: ^tc.Variables) -> (Task_Run_End, string) {
	if !task_run_record(run, {session = session, status = .Running}) {return .Broken, ""}
	flow := run.plan[workflow].workflow
	uses, uses_err := make([]int, len(flow.steps), run.arena)
	repeats, repeats_err := make([]int, len(flow.steps), run.arena)
	if uses_err != nil || repeats_err != nil {return .Broken, ""}
	ordinal := 0
	for at := entry; at != tc.NO_STEP; {
		if run.owner.successor != nil && (at < 0 || at >= len(flow.steps) || ordinal >= len(run.suffix) ||
		   !tc.successor_entry_allowed(run.suffix[ordinal].text, flow.steps[at].id, flow.steps[at].node.kind == .Compose)) {return .Broken, ""}
		step := flow.steps[at]
		run.visits += 1
		if run.visits > tc.MAX_STEP_VISITS || !task_run_checkpoint(run) ||
		   !task_run_renew(run) || !task_run_checkpoint(run) {return .Broken, ""}
		uses[at] += 1
		execution, named := task_run_name(run, session, ":", step.id, uses[at])
		if !named {return .Broken, ""}
		if run.observer.entry != nil {
			run.observer.entry(run.observer.data, {
				task = run.task_id, attempt = run.owner.attempt, session = session, execution = execution,
				step = step.id, fence = run.owner.fence, ticket = run.owner.ticket, ordinal = ordinal,
			})
		}
		// An entry observer may have held the worker across a deadline.
		if !task_run_checkpoint(run) {return .Broken, ""}
		output_text: string
		staged: tc.Variables
		data: tc.Data_Result
		view := variables
		selector := step.node.kind == .Select
		switch step.node.kind {
		case .Handover:
			asked := tc.json_text(step.node.payload, true, run.arena)
			if asked == "" {return .Broken, ""}
			payload, encoded := task_run_execution(run, execution, step.id, .Suspended, "null", "")
			if !encoded {return .Broken, ""}
			record := trl.Run_Record{session = session, payload = payload, handover = asked, status = .Suspended}
			if session == run.owner.session && run.owner.generation == 1 {
				continuation, _, _ := tc.local_continuation_path(flow, at, run.arena)
				if continuation == .Invalid {return .Broken, ""}
				if continuation == .Supported {
					if !task_run_suspend(run, record, variables) {return .Broken, ""}
					return .Suspended, asked
				}
			}
			if !task_run_record(run, record) {return .Broken, ""}
			return .Suspended, asked
		case .Compose:
			if run.owner.successor != nil {trl.task_run_durability_boundary("work-successor-entry")}
			task_run_notify(run, "compose-entered")
			composed, ok := tc.compose(step.node.payload, variables, run.arena)
			if !task_run_checkpoint(run) || !ok || composed.kind != .Object {return .Broken, ""}
			if run.owner.successor != nil {trl.task_run_durability_boundary("work-successor-result")}
			output_text = tc.json_text(composed, true, run.arena)
			if output_text == "" {return .Broken, ""}
			if !tc.run_merge_variables(variables, composed) {return .Broken, ""}
		case .Select:
			evaluated: bool
			data, evaluated = task_run_evaluate_data(run, step.node, variables)
			if !evaluated {return .Broken, ""}
			prepared: bool
			staged, prepared = tc.stage_data(variables, data, run.arena)
			if !prepared {return .Broken, ""}
			view = &staged
			output_text = data.canonical
		}

		again := false
		converged := true
		if step.loop.limit > 0 {
			converged = tc.selection_converged(step.loop, view) if selector else tc.converged(step.loop, view, run.arena)
		}
		if !converged {
			repeats[at] += 1
			if repeats[at] >= step.loop.limit {
				payload, encoded := task_run_execution(run, execution, step.id, .Failed, output_text, tc.LOOP_NOT_CONVERGING)
				if !encoded || !task_run_record(run, {session = session, payload = payload, failure = tc.LOOP_NOT_CONVERGING, status = .Failed}, selector) {return .Broken, ""}
				return .Not_Converging, ""
			}
			again = true
		}
		record := trl.Run_Record{session = session, status = .Running}
		payload, encoded := task_run_execution(run, execution, step.id, .Completed, output_text, "")
		if !encoded {return .Broken, ""}
		record.payload = payload
		if run.owner.successor != nil {
			ordinal += 1
			if step.next == tc.NO_STEP {
				if ordinal != len(run.suffix) {return .Broken, ""}
				record.status = .Completed
				if !task_run_record(run, record) {return .Broken, ""}
				return .Completed, ""
			}
		}
		calls := step.call.workflow != "" && !again
		child := ""
		if calls {
			child_named: bool
			child, child_named = task_run_name(run, session, ".", step.id, uses[at])
			if !child_named {return .Broken, ""}
			record.nested_key = child
		}
		when #config(NOKO_CATALOG_DURABILITY_PROBE, false) {
			if run.foreground && run.visits == 2 {trl.task_run_durability_boundary("work-second-result")}
		}

		task_run_notify(run, "result-ready")
		recorded := task_run_record(run, record, selector)
		if selector {
			if !tc.publish_data(variables, &staged, data, true, run.stop, recorded) {return .Broken, ""}
		} else if !recorded {
			return .Broken, ""
		}
		if again {
			at = step.loop.to
			continue
		}
		if calls {
			inner, copied := task_run_copy(variables, run.arena)
			if !copied || (selector && task_run_selector_stop(run)) ||
			   !task_run_child(run, child, session, step.call.workflow) {return .Broken, ""}
			first := tc.step_index(run.plan[step.call.workflow].workflow, step.call.entry)
			child_end, asked := task_run_session(run, child, step.call.workflow, first, &inner)
			switch child_end {
			case .Completed:
				if !task_run_checkpoint(run) {return .Broken, ""}
				if !tc.run_merge_variables(variables, tc.variables_object(&inner)) {return .Broken, ""}
			case .Suspended:
				if !task_run_record(run, {session = session, handover = asked, status = .Suspended}) {return .Broken, ""}
				return .Suspended, asked
			case .Not_Converging:
				if !task_run_record(run, {session = session, failure = tc.LOOP_NOT_CONVERGING, status = .Failed}) {return .Broken, ""}
				return .Not_Converging, ""
			case .Guard_Interrupted, .Broken:
				return child_end, ""
			}
		}
		at = tc.forward_step(flow, at)
	}
	if !task_run_record(run, {session = session, status = .Completed}) {return .Broken, ""}
	return .Completed, ""
}

@(private = "file")
task_run_suspend :: proc(run: ^Task_Run, record: trl.Run_Record, variables: ^tc.Variables) -> bool {
	variables_text := tc.json_text(tc.variables_object(variables), true, run.arena)
	if variables_text == "" {return false}
	delay := TASK_RUN_BUSY_BACKOFF
	for {
		if !task_run_check_signal(run) || !task_run_guard_check(run) {return false}
		failure := trl.run_suspend_signed(run.database, run.owner, record, variables_text, run.signing, task_run_wall(run), run.arena)
		if task_run_retry(failure, run.renewed, task_run_lease_window(run), &delay, run.interrupted) {continue}
		if !task_run_held(run, failure) {
			run.late_result = run.stop != .Cancellation_Pending
			return false
		}
		run.signed_suspension = true
		return true
	}
}

@(private)
task_run_notify :: proc(run: ^Task_Run, boundary: string) {
	if run.observer.notify != nil {run.observer.notify(run.observer.data, run.task_id, boundary)}
}
