#+build darwin
package workhost

import "core:crypto"
import "core:crypto/ed25519"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import tc "../taskcommand"
import tr "../taskreconcile"
import trl "../taskreconcile/local"

RUN_HOST_CLOSED :: "task run host is closed"
RUN_HOST_FULL :: "task run host is full"

Task_Run_Job :: struct {
	storage: virtual.Arena,
	request: trl.Run_Request,
	admission: Admission,
	run: Task_Run,
	variables: tc.Variables,
	credential, launch_token: [32]u8,
	signing: ed25519.Private_Key,
	proposal: trl.Run_Successor_Proposal,
	commitment, grant: [32]u8,
	approval_started: time.Tick,
	approval_window: time.Duration,
	// The outcome and done flag are published under the host mutex.
	result: Task_Run_Result,
	done: bool,
}

@(private)
Task_Run_Slot :: struct {
	job: ^Task_Run_Job,
	renewing: bool,
	approval: Task_Run_Successor_Approval,
	renewal_anchor: time.Tick,
	renewal_interval: time.Duration,
}

// Observers can wait at an actual boundary. Their return value cannot
// authorize admission, replace an execution or change its result.
Task_Run_Observer :: struct {
	data: rawptr,
	notify: proc(rawptr, string, string),
	entry: proc(rawptr, Task_Run_Entry),
}

Task_Run_Entry :: struct {
	task, attempt, session, execution, step: string,
	fence: i64,
	ticket: u64,
	ordinal: int,
}

// Clocks are optional and must remain safe to call from the admission,
// execution and heartbeat threads until the host joins.
Task_Run_Clock :: struct {
	wall: proc() -> tr.Instant,
	monotonic: proc() -> time.Tick,
}

Task_Run_Host :: struct {
	state: sync.Mutex,
	changed: sync.Cond,
	admission: sync.Mutex,
	custody: tc.Run_Custody,
	slots: [tc.RUN_CAPACITY]Task_Run_Slot,
	mode: tc.Run_Host_Mode,
	interrupted: proc() -> bool,
	observer: Task_Run_Observer,
	clock: Task_Run_Clock,
	decider: Task_Run_Successor_Decider,
	rendezvous: Task_Run_Successor_Rendezvous,
	instance: [32]u8,
	closing, worker_done, heartbeat_done: bool,
	worker, heartbeat: ^thread.Thread,
	heartbeat_storage: virtual.Arena,
}

task_run_host_start :: proc(host: ^Task_Run_Host, mode: tc.Run_Host_Mode, observer: Task_Run_Observer = {}, decider: Task_Run_Successor_Decider = {}, interrupted: proc() -> bool = nil, rendezvous: Task_Run_Successor_Rendezvous = nil, clock: Task_Run_Clock = {}) -> bool {
	decides := decider.decide != nil || rendezvous != nil
	if mode == .Unknown || (decides && (mode != .Composed || decider.issuer == "")) ||
	   (decider.decide != nil && rendezvous != nil) {return false}
	if decides {
		instance: [16]u8
		crypto.rand_bytes(instance[:])
		if crypto.is_zero_constant_time(instance[:]) == 1 {return false}
		hex := "0123456789abcdef"
		for b, i in instance {
			host.instance[2*i], host.instance[2*i+1] = hex[b >> 4], hex[b & 15]
		}
	}
	if virtual.arena_init_growing(&host.heartbeat_storage) != nil {return false}
	host.mode, host.observer, host.decider = mode, observer, decider
	host.interrupted, host.rendezvous = interrupted, rendezvous
	host.clock = clock
	// lifetime: the host supervisor joins both threads before releasing host.
	host.worker = thread.create_and_start_with_poly_data(host, task_run_host_worker)
	if host.worker == nil {
		virtual.arena_destroy(&host.heartbeat_storage)
		return false
	}
	// lifetime: the host supervisor joins heartbeat before freeing its arena.
	host.heartbeat = thread.create_and_start_with_poly_data(host, task_run_host_heartbeat)
	if host.heartbeat == nil {
		task_run_host_close(host)
		task_run_host_join(host)
		return false
	}
	return true
}

task_run_host_close :: proc(host: ^Task_Run_Host) {
	sync.mutex_lock(&host.state)
	host.closing = true
	for &slot in host.slots {task_run_successor_wipe(&slot.approval)}
	sync.cond_broadcast(&host.changed)
	sync.mutex_unlock(&host.state)

	// An admission already through the gate owns it until classification.
	sync.mutex_lock(&host.admission)
	sync.mutex_lock(&host.state)
	tc.custody_close(&host.custody)
	sync.cond_broadcast(&host.changed)
	sync.mutex_unlock(&host.state)
	sync.mutex_unlock(&host.admission)
}

task_run_host_closing :: proc(host: ^Task_Run_Host) -> bool {
	sync.mutex_lock(&host.state)
	defer sync.mutex_unlock(&host.state)
	return host.closing
}

// Called by the supervisor. An incomplete join leaves handles and storage live.
task_run_host_try_join :: proc(host: ^Task_Run_Host) -> bool {
	sync.mutex_lock(&host.state)
	done := host.worker_done && (host.heartbeat == nil || host.heartbeat_done)
	sync.mutex_unlock(&host.state)
	if done {task_run_host_join(host)}
	return done
}

task_run_host_join :: proc(host: ^Task_Run_Host) {
	if host.worker == nil {return}
	task_run_host_close(host)
	thread.destroy(host.worker)
	host.worker = nil
	if host.heartbeat != nil {
		thread.destroy(host.heartbeat)
		host.heartbeat = nil
	}
	virtual.arena_destroy(&host.heartbeat_storage)
}

task_run_host_prepare :: proc(host: ^Task_Run_Host, database, id: string, supplied: tc.Json, ticket: tc.Custody_Ticket, job: ^Task_Run_Job, arena: mem.Allocator, successor := false) -> string {
	refused := tc.run_refusal_message(.Not_Runnable)
	task, copied := task_run_clone_json(supplied, arena)
	if !copied {return refused}
	work, failure := task_run_definition(database, task, arena)
	if failure != "" {return failure}
	pins, pin_error := make(map[string]trl.Run_Workflow_Pin, len(work.plan), arena)
	if pin_error != nil {return refused}
	for key, flow in work.plan {
		if _, err := map_insert(&pins, key, flow.pin); err != nil {return refused}
	}

	db_path, db_error := strings.clone(database, arena)
	task_id, task_error := strings.clone(id, arena)
	if db_error != nil || task_error != nil {return refused}
	variables, initialized := tc.run_initial_variables(task, work.workflow, task_id, arena)
	if !initialized {return refused}
	session, a := task_run_fresh_id("session-", arena)
	attempt, b := task_run_fresh_id("attempt-", arena)
	decision, c := task_run_fresh_id("decision-", arena)
	claim, d := task_run_fresh_id("", arena)
	if !a || !b || !c || !d {return refused}
	crypto.rand_bytes(job.credential[:])
	if !successor {
		crypto.rand_bytes(job.launch_token[:])
		if !ed25519.private_key_generate(&job.signing) {return refused}
	}
	job.request = {
		task = task_id, workflow = work.name, session = session, attempt = attempt, decision = decision,
		claim = claim, credential = string(job.credential[:]), launch_token = "" if successor else string(job.launch_token[:]),
		expected_version = work.version, ttl_nanos = work.policy.ttl_nanos, heartbeat_nanos = work.policy.heartbeat_nanos,
		prepared_task = task, workflows = pins,
		ticket = ticket.id, slot = ticket.slot, mode = host.mode, clock = task_run_now if successor || host.clock.wall == nil else host.clock.wall,
	}
	if !successor {ed25519.private_key_public_bytes(&job.signing, job.request.report_key[:])}
	job.variables = variables
	job.run = {task_id = task_id, database = db_path, plan = work.plan, policy = work.policy, arena = arena, foreground = host.mode == .Foreground, signing = &job.signing, observer = host.observer, interrupted = host.interrupted}
	if !successor {
		job.run.clock = host.clock
		job.run.guard.task = task
	}
	task_run_notify(&job.run, "prepared")
	return ""
}

@(private)
Task_Run_Definition :: struct {
	name: string,
	workflow: tc.Json,
	version: i64,
	policy: tc.Lease_Policy,
	plan: Task_Run_Plan,
}

@(private)
task_run_definition :: proc(database: string, task: tc.Json, arena: mem.Allocator) -> (Task_Run_Definition, string) {
	refused := tc.run_refusal_message(.Not_Runnable)
	plan_value, _ := tc.json_get(task, "plan")
	workflow, _ := tc.json_get(plan_value, "workflow")
	name, _ := tc.json_string(workflow, "name")
	if name == "" {return {}, refused}
	version_value, _ := tc.json_get(task, "version")
	version, numbered := tc.counter_of(version_value)
	if !numbered {return {}, refused}
	policy, leasable := tc.lease_policy(task)
	if !leasable {return {}, BAD_LEASE_POLICY}
	scope, scoped := tc.scope_of(workflow)
	if !scoped {return {}, "invalid workflow scope"}
	plan, plan_error := make(Task_Run_Plan, 8, arena)
	path, path_error := make([dynamic]string, arena)
	if plan_error != nil || path_error != nil {return {}, refused}
	if failure := task_run_preflight(database, name, scope, &plan, &path, arena, task_run_local_placement(task)); failure != "" {
		return {}, failure
	}
	state, _ := tc.json_string(task, "state")
	if state == "ready" && !tc.local_start_handover_edges_valid(plan[name].workflow) {return {}, refused}
	return {name, workflow, version, policy, plan}, ""
}

// Preflight the current selection without issuing any host ticket or secrets.
start_ready :: proc(database: string, store: trl.Work_Store_Identity, row: trl.Work_Panel_Row, a: mem.Allocator) -> bool {
	task, valid := trl.work_panel_start(database, store, row, a)
	if !valid {return false}
	work, failure := task_run_definition(database, task, a)
	if failure != "" {return false}
	_, initialized := tc.run_initial_variables(task, work.workflow, row.task, a)
	return initialized
}

@(private)
task_run_fresh_id :: proc(prefix: string, arena: mem.Allocator) -> (string, bool) {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	hex := "0123456789abcdef"
	out, allocation := make([]u8, len(prefix) + 2 * len(raw), arena)
	if allocation != nil {return "", false}
	copy(out, prefix)
	tail := out[len(prefix):]
	for b, i in raw {
		tail[2 * i] = hex[b >> 4]
		tail[2 * i + 1] = hex[b & 15]
	}
	return string(out), true
}

@(private = "file")
task_run_clone_json :: proc(value: tc.Json, arena: mem.Allocator) -> (out: tc.Json, ok: bool) {
	text, text_error := strings.clone(value.text, arena)
	keys, key_error := make([]string, len(value.keys), arena)
	items, item_error := make([]tc.Json, len(value.items), arena)
	if text_error != nil || key_error != nil || item_error != nil {return}
	for key, i in value.keys {
		cloned, allocation := strings.clone(key, arena)
		if allocation != nil {return}
		keys[i] = cloned
	}
	for item, i in value.items {items[i] = task_run_clone_json(item, arena) or_return}
	return {kind = value.kind, boolean = value.boolean, text = text, keys = keys, items = items}, true
}

task_run_job_destroy :: proc(job: ^Task_Run_Job, allocator: mem.Allocator) {
	ed25519.private_key_clear(&job.signing)
	mem.zero_explicit(&job.credential, len(job.credential))
	mem.zero_explicit(&job.launch_token, len(job.launch_token))
	virtual.arena_destroy(&job.storage)
	free(job, allocator)
}

// An optional native selection pin. The live callback borrows its owner for
// the entire synchronous invocation and is called outside host state locks.
Admission :: struct {
	store: trl.Work_Store_Identity,
	version, fence: i64,
	gate: trl.Run_Commit_Gate,
}

@(private)
task_run_admission_live :: proc(job: ^Task_Run_Job) -> bool {
	gate := job.admission.gate
	return gate.enter == nil || gate.enter(gate.data)
}

@(private)
Task_Run_Commit :: struct {
	host: ^Task_Run_Host,
	ticket: tc.Custody_Ticket,
	job: ^Task_Run_Job,
	held: bool,
}

@(private = "file")
task_run_enter_commit :: proc(data: rawptr) -> bool {
	gate := cast(^Task_Run_Commit)data
	host := gate.host
	sync.mutex_lock(&host.admission)
	if !task_run_admission_live(gate.job) {
		sync.mutex_unlock(&host.admission)
		return false
	}
	sync.mutex_lock(&host.state)
	allowed := !host.closing && tc.custody_can_commit(&host.custody, gate.ticket)
	sync.mutex_unlock(&host.state)
	if !allowed {sync.mutex_unlock(&host.admission)}
	gate.held = allowed
	return allowed
}

@(private = "file")
task_run_publish_admission :: proc(host: ^Task_Run_Host, ticket: tc.Custody_Ticket, job: ^Task_Run_Job, disposition: tc.Admission_Disposition) {
	sync.mutex_lock(&host.state)
	task_run_successor_wipe(&host.slots[ticket.slot].approval)
	transitioned := tc.custody_finish_admission(&host.custody, ticket, disposition)
	assert(transitioned)
	if disposition == .Committed {
		delay := time.Duration(job.run.policy.heartbeat_nanos)
		host.slots[ticket.slot] = {job = job, renewal_anchor = job.run.renewed, renewal_interval = delay}
	}
	sync.cond_broadcast(&host.changed)
	sync.mutex_unlock(&host.state)
}

task_run_host_submit :: proc(host: ^Task_Run_Host, database, id: string, supplied: tc.Json, allocator := context.allocator) -> (^Task_Run_Job, string) {
	return task_run_host_dispatch(host, Task_Run_Start_Request{database, id, supplied}, allocator)
}

task_run_host_dispatch :: proc(host: ^Task_Run_Host, request: Task_Run_Local_Request, allocator := context.allocator, admission := Admission{}) -> (^Task_Run_Job, string) {
	if request == nil {return nil, TASK_SUCCESSOR_DENIED}
	sync.mutex_lock(&host.state)
	if host.closing {
		sync.mutex_unlock(&host.state)
		return nil, RUN_HOST_CLOSED
	}
	ticket, reserved := tc.custody_reserve(&host.custody)
	sync.mutex_unlock(&host.state)
	if !reserved {return nil, RUN_HOST_FULL}

	job, allocation := new(Task_Run_Job, allocator)
	if allocation != nil {
		task_run_publish_admission(host, ticket, nil, .Rolled_Back)
		return nil, "cannot allocate task run"
	}
	if virtual.arena_init_growing(&job.storage) != nil {
		free(job, allocator)
		task_run_publish_admission(host, ticket, nil, .Rolled_Back)
		return nil, "cannot allocate task run"
	}

	job.admission = admission
	disposition := tc.Admission_Disposition.Rolled_Back
	message: string
	arena := virtual.arena_allocator(&job.storage)
	switch input in request {
	case Task_Run_Start_Request:
		message = task_run_host_prepare(host, input.database, input.task, input.supplied, ticket, job, arena)
	case Task_Run_Successor_Request:
		message = task_run_prepare_successor(host, input, ticket, job, arena)
	}
	if admission.store != {} {
		if job.request.expected_version != admission.version {message = tc.run_refusal_message(.Not_Runnable)}
		job.request.store, job.request.expected_fence = admission.store, admission.fence
	}
	gate := Task_Run_Commit{host = host, ticket = ticket, job = job}
	if message == "" {
		since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
		for {
			job.run.renewed = time.tick_now()
			if job.proposal.ticket != 0 {
				job.run.owner, message, disposition = trl.run_admit_successor(job.run.database, job.request,
					&job.proposal, job.grant, {data = &gate, enter = task_run_enter_successor_commit, live = task_run_successor_commit_live}, job.run.arena)
			} else {
				anchor := task_run_tick(&job.run)
				job.run.owner, message, disposition = trl.run_admit_registered(job.run.database, job.request,
					task_run_wall(&job.run), {data = &gate, enter = task_run_enter_commit}, job.run.arena)
				if disposition == .Committed {task_run_guard_start(&job.run, anchor)}
			}
			if message != trl.OWNER_BUSY || disposition != .Rolled_Back || gate.held {break}
			task_run_notify(&job.run, "writer-busy")
			when #config(NOKO_CATALOG_DURABILITY_PROBE, false) {
				if host.mode == .Foreground {trl.task_run_durability_boundary("work-writer-busy")}
				if job.proposal.ticket != 0 {trl.task_run_durability_boundary("work-successor-writer-busy")}
			}
			sync.mutex_lock(&host.state)
			if !host.closing && time.tick_since(since) + delay < TASK_RUN_BUSY_WINDOW {
				_ = sync.cond_wait_with_timeout(&host.changed, &host.state, delay)
			}
			closing := host.closing
			sync.mutex_unlock(&host.state)
			if closing {message = RUN_HOST_CLOSED; break}
			if host.interrupted != nil && host.interrupted() {break}
			if time.tick_since(since) + delay >= TASK_RUN_BUSY_WINDOW {break}
			delay = min(2 * delay, TASK_RUN_BUSY_BACKOFF_MAX)
		}
	}
	if disposition != .Committed {
		job.result = task_run_failure(message)
		job.done = true
	}
	task_run_publish_admission(host, ticket, job, disposition)
	if disposition != .Committed {
		mem.zero_explicit(&job.credential, len(job.credential))
		mem.zero_explicit(&job.launch_token, len(job.launch_token))
		ed25519.private_key_clear(&job.signing)
	}
	if gate.held {sync.mutex_unlock(&host.admission)}
	return job, ""
}

task_run_job_wait :: proc(host: ^Task_Run_Host, job: ^Task_Run_Job) -> Task_Run_Result {
	sync.mutex_lock(&host.state)
	defer sync.mutex_unlock(&host.state)
	for !job.done {sync.cond_wait(&host.changed, &host.state)}
	return job.result
}

@(private = "file")
task_run_host_worker :: proc(host: ^Task_Run_Host) {
	sync.mutex_lock(&host.state)
	for !tc.custody_drained(&host.custody) {
		ticket := tc.custody_next(&host.custody)
		if ticket.id == 0 || host.slots[ticket.slot].renewing {
			sync.cond_wait(&host.changed, &host.state)
			continue
		}
		job := host.slots[ticket.slot].job
		delivered := tc.custody_deliver(&host.custody, ticket)
		assert(delivered)
		sync.mutex_unlock(&host.state)

		result := task_run_host_deliver(job)
		if job.proposal.ticket != 0 {
			mem.zero_explicit(&job.credential, len(job.credential))
		}

		sync.mutex_lock(&host.state)
		finished := tc.custody_finish_execution(&host.custody, ticket, result.confirmed)
		assert(finished)
		host.slots[ticket.slot] = {}
		job.result, job.done = result, true
		sync.cond_broadcast(&host.changed)
	}
	host.worker_done = true
	sync.cond_broadcast(&host.changed)
	sync.mutex_unlock(&host.state)
}

@(private = "file")
task_run_host_deliver :: proc(job: ^Task_Run_Job) -> Task_Run_Result {
	run := &job.run
	since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
	scratch: virtual.Arena
	if run.guard.policy.active {
		if virtual.arena_init_growing(&scratch) != nil {
			return task_run_failure("cannot allocate task guard scratch")
		}
		// lifetime: only this synchronous delivery uses scratch. Its
		// pointer is cleared before the delivery frame ends.
		run.guard.scratch = &scratch
	}
	defer if run.guard.scratch != nil {
		run.guard.scratch = nil
		virtual.arena_destroy(&scratch)
	}
	// Measure the queue interval before taking custody. The writer still
	// checks the credentials, lease and cancellation before any publication.
	task_run_guard_dequeued(run)
	for {
		// Renewal and delivery cannot overlap for this ticket.
		run.renewed = time.tick_now()
		when #config(NOKO_CATALOG_DURABILITY_PROBE, false) {
			if run.foreground {trl.task_run_durability_boundary("work-delivery-before")}
		}
		failure: string
		if run.owner.successor != nil {
			failure = trl.run_deliver_successor(run.database, run.owner, run.arena)
		} else {
			failure = trl.run_deliver(run.database, run.owner, job.request.credential,
				job.request.launch_token, task_run_wall(run), run.arena)
		}
		if task_run_retry(failure, since, TASK_RUN_BUSY_WINDOW, &delay, run.interrupted) {continue}
		if failure == tc.run_refusal_message(.Cancellation_Pending) {return task_run_cancelled(run)}
		if failure != "" {return task_run_failure(failure)}
		when #config(NOKO_CATALOG_DURABILITY_PROBE, false) {
			if run.foreground {trl.task_run_durability_boundary("work-delivery-after")}
		}
		return task_run_execute(job)
	}
}

@(private = "file")
task_run_host_heartbeat :: proc(host: ^Task_Run_Host) {
	allocator := virtual.arena_allocator(&host.heartbeat_storage)
	sync.mutex_lock(&host.state)
	for !host.worker_done {
		wait := time.Second
		for slot, i in host.custody.slots {
			if slot.phase == .Preparing {
				approval := &host.slots[i].approval
				if approval.job != nil {
					if task_run_successor_expired(approval.job) {
						task_run_successor_wipe(approval)
					} else {
						wait = min(wait, approval.job.approval_window - time.tick_since(approval.job.approval_started))
					}
				}
			}
			if slot.phase != .Queued {continue}
			queued := &host.slots[i]
			elapsed := time.tick_since(queued.renewal_anchor)
			if elapsed >= 0 && elapsed < queued.renewal_interval {
				wait = min(wait, queued.renewal_interval - elapsed)
				continue
			}
			queued.renewing = true
			job := queued.job
			sync.mutex_unlock(&host.state)

			now := time.tick_now()
			failure := trl.run_renew(job.run.database, job.run.owner, job.run.policy.ttl_nanos,
				task_run_wall(&job.run), allocator, queued = true)
			if failure == "" {task_run_notify(&job.run, "queued-renewed")}
			virtual.arena_free_all(&host.heartbeat_storage)

			sync.mutex_lock(&host.state)
			delay := time.Duration(job.run.policy.heartbeat_nanos)
			if failure == trl.OWNER_BUSY {delay = min(delay, TASK_RUN_BUSY_BACKOFF)}
			queued.renewal_anchor, queued.renewal_interval = now, delay
			queued.renewing = false
			sync.cond_broadcast(&host.changed)
			wait = min(wait, delay)
		}
		if !host.worker_done {_ = sync.cond_wait_with_timeout(&host.changed, &host.state, wait)}
	}
	host.heartbeat_done = true
	sync.cond_broadcast(&host.changed)
	sync.mutex_unlock(&host.state)
}
