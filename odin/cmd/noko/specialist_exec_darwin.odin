package main

// Host of `noko specialist execute` and `noko specialist serve`: catalog
// re-admission, explicit launch grants, supervised flowrun execution and the
// bounded `serve --once` pass. The continuous form is in
// specialist_service_darwin.odin and the Matrix side in
// specialist_matrix_darwin.odin. See
// docs/migration/noko-legacy-specialist-compatibility.md,
// docs/migration/noko-specialist-serve.md and docs/migration/noko-matrix.md.

import flowrun "../../flowrun"
import sc "../../specialistcatalog"
import cli "../../specialistcli"
import host "../../specialisthost"
import matrix_lanes "../../specialistmatrix"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

@(private)
LEASE_NAME :: "noko-specialist"
@(private = "file")
LEASE_TTL_SECONDS :: 5
@(private = "file")
LEASE_RENEW_MS :: 1000
@(private = "file")
SERVE_LIMIT_MAX :: 200
@(private = "file")
DEFAULT_MOCK_NAME :: "mock"
@(private)
SERVE_MODE :: "durable_supervised_lanes"
@(private)
REQUIRES_WORKFLOW :: "specialist request requires workflow"
@(private = "file")
CANCELLED_REASON :: "task cancelled"
@(private = "file")
INCOMPLETE_REASON :: "specialist workflow did not complete"
@(private = "file")
MATRIX_FIELDS_REASON :: "Matrix transport requires accountId, localUserId, and roomId"
// The longest answer that is posted to the room.
@(private = "file")
ANSWER_BYTES :: 8192
@(private = "file")
MESSAGE_REFUSED :: "the message is blank, or longer than 4096 bytes"
@(private)
OUT_OF_MEMORY :: "out of memory"
@(private)
ROOTS_UNKNOWN :: "cannot check the state root against the workflow catalog"
@(private)
GRANT_UNKNOWN :: "cannot check the launch grant path"

@(private)
Spec_Context :: struct {
	command:       ^cli.Command,
	cwd, job_root: string,
	// lifetime: nil in every command. A test owns the pointee and keeps it alive
	// while a call that was given this context runs.
	specialist_test_hooks: ^Spec_Faults,
	// lifetime: nil in the continuous service. A one shot pass owns the value
	// and keeps it alive while a call that was given this context runs.
	selections: ^Job_Selections,
}

// Whether a signal, or the test that stands for one, asked the pass to stop.
@(private)
spec_stopping :: proc(hooks: ^Spec_Faults) -> bool {
	return hooks != nil && hooks.stop != nil && hooks.stop^ || flowrun.darwin_cancelled(nil)
}

// Test seams of a preflight and a run. A nil member keeps the production step.
// lifetime: the owner of the hooks owns the data of the allocators and whatever a hook
// reads. No step keeps a hook or an argument of one after the call returns.
@(private)
Spec_Faults :: struct {
	plans:              mem.Allocator, // compiles the plans of a preflight
	message:            mem.Allocator, // decodes and fills the message of a job
	workflow:           mem.Allocator, // decodes the workflow name of a payload
	failed_reason:      mem.Allocator, // formats the diagnostic after failed settlement
	before_final_renew: proc(), // observes the Matrix pass's forced renewal
	before_claim: proc(dispatch_id: string),
	cancel_read:  host.Cancel_Read, // the reads of the settlement only
	settle:       proc(store: ^host.Store, limit: i64) -> (i64, host.Status), // after the jobs of a pass
	// The second preparation of a queued job reads through it.
	preview:      proc(store: ^host.Store, dispatch_id: string) -> (host.Dispatch_Start, host.Status),
	no_scratch:   bool, // the scratch of a queued drive is refused
	stop:         ^bool, // stands for a signal
}

// A compiled, admitted workflow and the grant that may run it.
@(private)
Spec_Prepared :: struct {
	plan:      ^flowrun.Plan,
	grant:     flowrun.Grant,
	// What was admitted, for a later preparation of the same job to equal.
	pin:       [32]u8,
	has_grant: bool,
}

@(private)
Spec_Lease :: struct {
	store:      ^host.Store,
	holder:     string,
	generation: i64,
	renewed_ms: u64,
}

@(private)
spec_lease_renew :: proc(lease: ^Spec_Lease, always := false) -> bool {
	now := flowrun.darwin_now_ms(nil)
	// always: ask the store even shortly after a good renewal.
	if !always && now >= lease.renewed_ms && now - lease.renewed_ms < LEASE_RENEW_MS {return true}
	// A failed renewal is never remembered as a good one.
	if host.renew_lease(lease.store, LEASE_NAME, lease.holder, lease.generation, LEASE_TTL_SECONDS) != .Ok {return false}
	lease.renewed_ms = now
	return true
}

// Coordinator state of one run. Workers touch only their own record.
@(private = "file")
Spec_Runner :: struct {
	store:      ^host.Store,
	lease:      ^Spec_Lease,
	task_id:    string,
	grant:      ^flowrun.Grant,
	allocator:  mem.Allocator,
	records:    [flowrun.MAX_CONCURRENCY]flowrun.Agent_Rec,
	polled_ms:  u64,
	stopped:    bool,
	store_lost: bool,
	// lifetime: what one poll reads, emptied after it; spec_run destroys it. A
	// run polls for up to a day, so it cannot use the temporary allocator of the
	// caller.
	poll:       virtual.Arena,
}

@(private = "file")
spec_start :: proc(ctx: rawptr, job: ^flowrun.Job) -> bool {
	runner := (^Spec_Runner)(ctx)
	for &record in runner.records {
		if record.handle != nil {continue}
		record = flowrun.Agent_Rec{job = job, effect = job.eff, grant = runner.grant, a = runner.allocator}
		return flowrun.start_agent_worker(&record)
	}
	return false
}

@(private = "file")
spec_join :: proc(ctx: rawptr, job: ^flowrun.Job) {
	runner := (^Spec_Runner)(ctx)
	for &record in runner.records {
		if record.job == job {flowrun.join_agent_worker(&record)}
	}
}

// Every store call stays on the coordinator thread.
@(private = "file")
spec_cancelled :: proc(ctx: rawptr) -> bool {
	runner := (^Spec_Runner)(ctx)
	if runner.stopped {return true}
	if flowrun.darwin_cancelled(nil) {
		runner.stopped = true
		return true
	}
	now := flowrun.darwin_now_ms(nil)
	if runner.polled_ms != 0 && now - runner.polled_ms < flowrun.POLL_MS {return false}
	runner.polled_ms = now
	// Only a boolean leaves this procedure.
	context.temp_allocator = virtual.arena_allocator(&runner.poll)
	defer virtual.arena_free_all(&runner.poll)
	requested, status := host.is_cancel_requested(runner.store, runner.task_id)
	if status != .Ok {runner.store_lost = true}
	if runner.lease != nil && !spec_lease_renew(runner.lease) {runner.store_lost = true}
	runner.stopped = requested || runner.store_lost
	return runner.stopped
}

@(private = "file")
spec_directory :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && posix.S_ISDIR(st.st_mode)
}

// What a path check proved. The zero value proves nothing and is no refusal
// of the path either.
@(private = "file")
Spec_Path :: enum u8 {
	Uncertain,
	Real,
	Invalid,
	Out_Of_Memory,
}

// Whether a failed path call says that the path is bad. Any other failure says
// nothing about it.
@(private = "file")
spec_path_failure :: proc(code: posix.Errno) -> Spec_Path {
	if job_missing(code) || code == .ELOOP || code == .ENAMETOOLONG {return .Invalid}
	return .Out_Of_Memory if code == .ENOMEM else .Uncertain
}

// The real path, from the scratch allocator of the probe. Empty unless Real.
@(private = "file")
spec_real_path :: proc(path: string, probe: Job_Probe) -> (string, Spec_Path) {
	name, unnamed := strings.clone_to_cstring(path, probe.scratch)
	if unnamed != nil {return "", .Out_Of_Memory}
	resolved: [posix.PATH_MAX]u8
	if code := probe.resolve(name, &resolved); code != .NONE {return "", spec_path_failure(code)}
	real, failed := strings.clone(string(cstring(raw_data(resolved[:]))), probe.scratch)
	if failed != nil {return "", .Out_Of_Memory}
	return real, .Real
}

@(private)
spec_joined :: proc(base, path: string) -> string {
	if len(path) > 0 && path[0] == '/' {return path}
	return strings.concatenate({base, "/", path}, context.temp_allocator)
}

// Grant paths are real, caller owned, private and apart from every work tree.
// fatal means that this could not be decided. Reasons are static.
@(private = "file")
spec_private_path :: proc(path: string, directory: bool, apart: []string) -> (reason: string, fatal: bool) {
	UNSAFE :: "unsafe launch grant path"
	probe := job_probe()
	real, found := spec_real_path(path, probe)
	st: posix.stat_t
	if found == .Real {
		if real != path {return UNSAFE, false}
		name, unnamed := strings.clone_to_cstring(path, probe.scratch)
		if unnamed != nil {return OUT_OF_MEMORY, true}
		if code := probe.stat(name, &st); code != .NONE {found = spec_path_failure(code)}
	}
	switch found {
	case .Real:
	case .Invalid: return UNSAFE, false
	case .Uncertain: return GRANT_UNKNOWN, true
	case .Out_Of_Memory: return OUT_OF_MEMORY, true
	}
	if st.st_uid != posix.geteuid() {return UNSAFE, false}
	mode := transmute(u16)st.st_mode
	if directory {
		if !posix.S_ISDIR(st.st_mode) || mode & 0o777 != 0o700 {return UNSAFE, false}
	} else if !posix.S_ISREG(st.st_mode) || mode & 0o022 != 0 {
		return UNSAFE, false
	}
	for tree in apart {
		switch job_roots_apart(path, tree) {
		case .Apart:
		case .Overlaps: return UNSAFE, false
		case .Unknown: return ROOTS_UNKNOWN, true
		case .Out_Of_Memory: return OUT_OF_MEMORY, true
		}
	}
	return "", false
}

// The grant comes from the command line alone.
@(private = "file")
spec_grant :: proc(ctx: ^Spec_Context) -> (grant: flowrun.Grant, ok: bool) {
	values := ctx.command.values
	grant.working_dir = ctx.cwd
	switch ctx.command.route {
	case .None:
		return {}, false
	case .Claude:
		grant.executable, grant.home, grant.model = values[.Claude], values[.Home], values[.Model]
		return grant, true
	case .Codex:
		grant.route, grant.executable, grant.home = .Codex, values[.Codex], values[.Home]
		grant.model, grant.effort_medium = values[.Model], true
	case .Antigravity:
		grant.route, grant.executable, grant.home = .Antigravity, values[.Antigravity], values[.Scratch_Root]
		grant.model = values[.Model]
		if !strings.has_suffix(grant.executable, "/agy") {return {}, false}
	case .Protocol:
		route, known := flowrun.parse_grant_profile(values[.Protocol])
		if !known || values[.Grant_Launcher] != values[.Protocol] || values[.Model] != values[.Grant_Model] {return {}, false}
		grant.route, grant.executable, grant.home = route, values[.Executable], values[.Scratch_Root]
		grant.standalone.model = values[.Model]
	}
	grant.child_per_dispatch = true
	grant.standalone.active, grant.standalone.node_id = true, values[.Node]
	return grant, true
}

// An absent or empty payload takes the fallback workflow. fatal means that a
// present name could not be decoded for lack of memory, which says nothing about
// the job. memory, when set, holds the decoded name instead of the temporary
// allocator.
@(private)
spec_payload_workflow :: proc(payload, fallback: string, memory := mem.Allocator{}) -> (workflow: string, reason: string, fatal: bool) {
	if payload == "null" || payload == "{}" {
		return fallback, "" if fallback != "" else REQUIRES_WORKFLOW, false
	}
	if variables, found := cli.json_member(payload, "variables"); found && !strings.has_prefix(variables, "{") {
		return "", "variables must be an object", false
	}
	value, found := cli.json_member(payload, "workflow")
	if !found || !strings.has_prefix(value, `"`) {return "", REQUIRES_WORKFLOW, false}
	context.temp_allocator = memory if memory.procedure != nil else context.temp_allocator
	// A stored string decodes unless memory ran out.
	text, decoded := cli.json_text(value)
	if !decoded {return "", OUT_OF_MEMORY, true}
	if text == "" {return "", REQUIRES_WORKFLOW, false}
	return text, "", false
}

// Everything a launch needs is checked here, before the first write. The
// caller releases the plan. fatal means that memory ran out or a path could not
// be checked, which says nothing about the job. The reason is then static.
@(private)
spec_prepare :: proc(ctx: ^Spec_Context, start: ^host.Dispatch_Start, fallback: string) -> (out: Spec_Prepared, reason: string, fatal: bool) {
	config_root, store_root, workflow: string
	if start.has_binding {
		config_root, store_root, workflow = start.binding.config_root, start.binding.store_root, start.binding.workflow
		// The binding wins over the payload, but variables must still be an object.
		if variables, found := cli.json_member(start.payload, "variables"); found && !strings.has_prefix(variables, "{") {
			return {}, "variables must be an object", false
		}
	} else {
		memory: mem.Allocator
		if ctx.specialist_test_hooks != nil {memory = ctx.specialist_test_hooks.workflow}
		workflow, reason, fatal = spec_payload_workflow(start.payload, fallback, memory)
		if reason != "" {return {}, reason, fatal}
		catalog_value := ctx.command.values[.Catalog_Root] if .Catalog_Root in ctx.command.present else "state"
		scratch := job_probe().scratch
		store_found, config_found: sc.Path_Result
		store_root, store_found = sc.resolve_path_checked(ctx.cwd, catalog_value, scratch)
		config_root, config_found = sc.resolve_path_checked(ctx.cwd, ".noko/config", scratch)
		if store_found == .Out_Of_Memory || config_found == .Out_Of_Memory {return {}, OUT_OF_MEMORY, true}
		if store_found != .Ok || config_found != .Ok {return {}, "unsafe catalog path", false}
	}
	if why, broken := job_roots_reason(ctx.job_root, {store_root, config_root}); why != "" {return {}, why, broken}
	// An unbound job may carry the message of a transport. A literal node that is
	// exactly {{message}} receives it.
	message: Job_Message
	wanted: ^Job_Message
	if !start.has_binding {
		if value, found := cli.json_member(start.payload, "body"); found && strings.has_prefix(value, `"`) {
			if ctx.specialist_test_hooks != nil {message.memory = ctx.specialist_test_hooks.message}
			context.temp_allocator = message.memory if message.memory.procedure != nil else context.temp_allocator
			// A stored string decodes unless memory ran out. Running without the
			// message would be a different job.
			text, decoded := cli.json_text(value)
			if !decoded {return {}, OUT_OF_MEMORY, true}
			message.text = text
			wanted = &message
		}
	}
	plans := context.allocator
	if ctx.specialist_test_hooks != nil && ctx.specialist_test_hooks.plans.procedure != nil {plans = ctx.specialist_test_hooks.plans}
	admitted, admission := job_admit_workflow(config_root, store_root, workflow, &out.plan, wanted, plans, ctx.selections)
	if admission == .Out_Of_Memory {return {}, OUT_OF_MEMORY, true}
	if admission != .Admitted {return {}, MESSAGE_REFUSED if message.refused else "workflow selection failed", false}
	bound := start.binding
	if start.has_binding && (admitted.authority != bound.authority || admitted.revision != bound.revision || admitted.instance != bound.instance) {
		flowrun.plan_release(&out.plan)
		return {}, "workflow selection failed", false
	}
	reason, fatal = spec_authorize(ctx, &out, config_root, store_root)
	if reason != "" {
		flowrun.plan_release(&out.plan)
		return {}, reason, fatal
	}
	out.pin = spec_pin(start, admitted)
	return out, "", false
}

// Everything a claim rests on: the stored task, payload and binding, and the
// selection that was admitted for them. Each field carries its length.
@(private)
spec_pin :: proc(start: ^host.Dispatch_Start, admitted: host.Binding) -> (pin: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	put :: proc(ctx: ^sha2.Context_256, text: string) {
		size := u64le(len(text))
		sha2.update(ctx, mem.ptr_to_bytes(&size))
		sha2.update(ctx, transmute([]u8)text)
	}
	put(&ctx, start.task_id)
	put(&ctx, start.payload)
	put(&ctx, "bound" if start.has_binding else "free")
	for binding in ([2]host.Binding{start.binding, admitted}) {
		put(&ctx, binding.config_root)
		put(&ctx, binding.store_root)
		put(&ctx, binding.authority)
		put(&ctx, binding.workflow)
		put(&ctx, binding.revision)
		put(&ctx, binding.instance)
		sequence := i64le(binding.sequence)
		sha2.update(&ctx, mem.ptr_to_bytes(&sequence))
	}
	sha2.final(&ctx, pin[:])
	return
}

@(private = "file")
spec_authorize :: proc(ctx: ^Spec_Context, out: ^Spec_Prepared, config_root, store_root: string) -> (reason: string, fatal: bool) {
	if ctx.command.route == .None {
		return "" if out.plan.agents == 0 else "specialist workflow requires --authorize-launch", false
	}
	grant, built := spec_grant(ctx)
	if !built {return "launch grant refused", false}
	apart := [4]string{ctx.cwd, config_root, store_root, ctx.job_root}
	if reason, fatal = spec_private_path(grant.executable, false, apart[:]); reason != "" {return}
	if reason, fatal = spec_private_path(grant.home, true, apart[:]); reason != "" {return}
	if !flowrun.grant_valid(&grant) {return "launch grant refused", false}
	if grant.standalone.active && out.plan.agents > 0 {
		nodes := make([dynamic]string, context.temp_allocator)
		for step in 0 ..< out.plan.n_steps {
			if flowrun.plan_node_kind(out.plan, u32(step)) != .Agent {continue}
			// A shortened list would admit a node that was never checked.
			if _, failed := append(&nodes, flowrun.plan_node_id(out.plan, u32(step))); failed != nil {return OUT_OF_MEMORY, true}
		}
		if !flowrun.standalone_admit(&grant, nodes[:]) {return "launch grant refused", false}
	}
	out.grant, out.has_grant = grant, true
	return "", false
}

// What is posted of a result: nothing for blank or binary text, else at most
// ANSWER_BYTES, cut at a character. Temporary allocator or borrowed.
@(private = "file")
spec_answer :: proc(result: []u8) -> string {
	text := string(result)
	if strings.trim_space(text) == "" || !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 {return ""}
	if len(text) <= ANSWER_BYTES {return text}
	end := ANSWER_BYTES
	for end > 0 && text[end] & 0xc0 == 0x80 {end -= 1}
	return strings.concatenate({text[:end], "..."}, context.temp_allocator)
}

// How one dispatch ended. The zero value is the worst case.
@(private)
Spec_End :: enum {
	Broken, // fatal store, lease or memory failure
	Refused, // nothing was started
	Failed,
	Cancelled,
	Completed,
	Stopped, // a stop request came before the claim; nothing was written
}

// Starts, supervises and settles one preflighted dispatch. Signal handlers are
// armed by the caller. An empty reason belongs to .Completed and .Stopped only.
// With guard_stop a stop request holds the claim back.
@(private)
spec_run :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, dispatch_id: string, prepared: ^Spec_Prepared, guard_stop := false) -> (task_id: string, end: Spec_End, reason: string) {
	lock, held := host.hold_run(ctx.job_root, dispatch_id)
	switch held {
	case .Unusable:
		return "", .Refused, "unsafe run lock"
	case .Live:
		return "", .Refused, "dispatch is already running"
	case .Held:
	}
	defer host.release_run(&lock)
	claim: host.Lease_Claim
	if lease != nil {claim = {LEASE_NAME, lease.holder, lease.generation}}
	if ctx.specialist_test_hooks != nil && ctx.specialist_test_hooks.before_claim != nil {ctx.specialist_test_hooks.before_claim(dispatch_id)}
	// The last look before the claim, which is what a stop must not follow.
	if guard_stop && spec_stopping(ctx.specialist_test_hooks) {return "", .Stopped, ""}
	started, status := host.start_dispatch(store, dispatch_id, claim)
	if status != .Ok {
		lost := status == .Store_Failed || status == .Lease_Held
		return "", .Broken if lost else .Refused, job_status_text(status)
	}
	task_id = started.task_id

	runner := Spec_Runner {
		store     = store,
		lease     = lease,
		task_id   = task_id,
		allocator = context.allocator,
	}
	defer virtual.arena_destroy(&runner.poll)
	if prepared.has_grant {runner.grant = &prepared.grant}
	deadline_ms := u64(flowrun.DEFAULT_DEADLINE_MS)
	if .Deadline_Ms in ctx.command.present {
		parsed, _ := cli.parse_i64(ctx.command.values[.Deadline_Ms])
		deadline_ms = u64(parsed)
	}
	config := flowrun.Run_Config {
		run_id      = u64(time.to_unix_nanoseconds(time.now())),
		max_steps   = flowrun.MAX_BUDGET,
		deadline_ms = deadline_ms,
		grant       = runner.grant,
	}
	callbacks := flowrun.Host {
		ctx       = &runner,
		start     = spec_start,
		join      = spec_join,
		wait      = flowrun.darwin_wait,
		now_ms    = flowrun.darwin_now_ms,
		cancelled = spec_cancelled,
	}
	// run joins every worker, so each child is reaped before the store settles.
	result := flowrun.run(prepared.plan, config, callbacks, context.allocator)
	defer flowrun.run_result_release(&result)

	succeeded := result.code == .None && !runner.store_lost
	settled := host.Run_Result {
		dispatch_id     = dispatch_id,
		task_id         = task_id,
		running_version = started.running_version,
		succeeded       = succeeded,
		store_lost      = runner.store_lost,
		answer          = spec_answer(flowrun.result_bytes(&result)) if succeeded else "",
	}
	read: host.Cancel_Read = host.is_cancel_requested
	if ctx.specialist_test_hooks != nil && ctx.specialist_test_hooks.cancel_read != nil {read = ctx.specialist_test_hooks.cancel_read}
	ended, recorded := host.settle_run(store, settled, read)
	if recorded != .Ok {reason = job_status_text(recorded)}
	switch ended {
	case .Broken:
		return task_id, .Broken, reason if reason != "" else job_status_text(.Store_Failed)
	case .Cancelled:
		return task_id, .Cancelled, CANCELLED_REASON
	case .Failed:
		if reason == "" {
			allocator := context.temp_allocator
			if hooks := ctx.specialist_test_hooks; hooks != nil && hooks.failed_reason.procedure != nil {
				allocator = hooks.failed_reason
			}
			text, error := strings.concatenate({INCOMPLETE_REASON, ": ", flowrun.code_text(result.code)}, allocator)
			if error != nil || text == "" {return task_id, .Broken, INCOMPLETE_REASON}
			reason = text
		}
		return task_id, .Failed, reason
	case .Completed:
	}
	return task_id, .Completed, ""
}

specialist_execute :: proc(command: ^cli.Command, cwd, job_root: string) -> int {
	ctx := Spec_Context{command = command, cwd = cwd, job_root = job_root}
	if !spec_directory(cwd) {return job_error("working directory does not exist")}
	prepared: Spec_Prepared
	defer flowrun.plan_release(&prepared.plan)
	{
		// Refusals are decided over a read only store, so they write nothing.
		reader, status := host.open_store(job_root, .Read, catalog_directory)
		if status != .Ok {return job_error(job_status_text(status))}
		defer host.close_store(&reader)
		preview, read := host.dispatch_preview(&reader, command.id)
		if read != .Ok {return job_error(job_status_text(read))}
		reason: string
		prepared, reason, _ = spec_prepare(&ctx, &preview, "")
		if reason != "" {return job_error(reason)}
	}
	store, status := host.open_store(job_root, .Write, catalog_directory)
	if status != .Ok {return job_error(job_status_text(status))}
	defer host.close_store(&store)
	if !flowrun.darwin_arm(nil) {return job_error("cannot install signal handlers")}
	defer flowrun.darwin_disarm(nil)
	execution := Spec_Execution{&ctx, &store, &prepared}
	return spec_execute_once(command.id, cwd, &execution, spec_execution_run, context.temp_allocator)
}

// lifetime: every pointer is owned by specialist_execute for the one run.
@(private = "file")
Spec_Execution :: struct {
	ctx:      ^Spec_Context,
	store:    ^host.Store,
	prepared: ^Spec_Prepared,
}

@(private = "file")
spec_execution_run :: proc(ctx: rawptr) -> (task_id: string, end: Spec_End, reason: string) {
	execution := (^Spec_Execution)(ctx)
	task_id, end, reason = spec_run(execution.ctx, execution.store, nil, execution.ctx.command.id, execution.prepared)
	return
}

// http only, a numeric loopback address and an explicit port.
@(private = "file")
spec_loopback_url :: proc(url: string) -> bool {
	if !strings.has_prefix(url, "http://") || strings.contains_any(url, "?#@ \t\r\n") {return false}
	authority := url[len("http://"):]
	if slash := strings.index_byte(authority, '/'); slash >= 0 {authority = authority[:slash]}
	port: string
	for prefix in ([2]string{"127.0.0.1:", "[::1]:"}) {
		if strings.has_prefix(authority, prefix) {port = authority[len(prefix):]}
	}
	if len(port) == 0 || len(port) > 5 {return false}
	value := 0
	for i in 0 ..< len(port) {
		if port[i] < '0' || port[i] > '9' {return false}
		value = value * 10 + int(port[i] - '0')
	}
	return value >= 1 && value <= 65535
}

@(private = "file")
spec_member_text :: proc(object, key: string) -> (string, bool) {
	value, found := cli.json_member(object, key)
	if !found {return "", false}
	return cli.json_text(value)
}

@(private = "file")
spec_document :: proc(path: string) -> (string, bool) {
	text, read := job_read_config(path)
	if !read {return "", false}
	b := strings.builder_make(context.temp_allocator)
	if !cli.canonical(text, &b) {return "", false}
	document := strings.to_string(b)
	return document, strings.has_prefix(document, "{")
}

// No reason ever quotes a value, so the fixture token cannot leak.
@(private = "file")
spec_transport_reason :: proc(path: string) -> string {
	document, ok := spec_document(path)
	if !ok {return "cannot read transport config"}
	if wrike, found := cli.json_member(document, "wrike"); found && wrike != "null" {
		return "Wrike transport is not supported"
	}
	matrix_section, found := cli.json_member(document, "matrix")
	if !found || !strings.has_prefix(matrix_section, "{") {return MATRIX_FIELDS_REASON}
	homeserver, has_homeserver := spec_member_text(matrix_section, "homeserver")
	if !has_homeserver || !spec_loopback_url(homeserver) {
		return "Matrix transport requires a numeric loopback http homeserver"
	}
	for key in ([3]string{"accountId", "localUserId", "roomId"}) {
		value, has_value := spec_member_text(matrix_section, key)
		if !has_value || strings.trim_space(value) == "" {return MATRIX_FIELDS_REASON}
	}
	if environment, present := cli.json_member(matrix_section, "accessTokenEnvironment"); present && environment != "null" {
		return "Matrix accessTokenEnvironment is refused"
	}
	token, has_token := spec_member_text(matrix_section, "fixtureAccessToken")
	if !has_token || token == "" {return "Matrix transport requires fixtureAccessToken"}
	return ""
}

@(private)
Spec_Event :: struct {
	id, task_id, principal, payload, cursor: string,
}

@(private)
Spec_Scenario :: struct {
	events:     [dynamic]Spec_Event,
	cursor_key: string,
	cursor:     string,
	has_cursor: bool,
	stored:     bool, // the cursor came from the store
	first:      int,
	count:      int,
	limit:      int,
	// Remembers a lost decode allocation. It stays here because the event list
	// keeps the latched allocator.
	latch:      Typed_Latch,
}

@(private = "file")
spec_optional_text :: proc(object, key, fallback: string) -> (string, bool) {
	value, found := cli.json_member(object, key)
	if !found {return fallback, true}
	return cli.json_text(value)
}

@(private = "file")
spec_scenario_events :: proc(document: string, out: ^Spec_Scenario) -> bool {
	list := cli.json_member(document, "events") or_return
	items := cli.json_elements(list) or_return
	out.events = make([dynamic]Spec_Event, context.temp_allocator)
	for item in items {
		event: Spec_Event
		event.id = spec_member_text(item, "id") or_return
		event.task_id = spec_member_text(item, "taskId") or_return
		event.cursor = spec_member_text(item, "cursor") or_return
		event.principal = spec_optional_text(item, "principal", DEFAULT_MOCK_NAME) or_return
		payload, has_payload := cli.json_member(item, "payload")
		event.payload = payload if has_payload else "null"
		if event.id == "" || event.task_id == "" || event.cursor == "" {return false}
		added, error := append(&out.events, event)
		if added != 1 || error != nil {return false}
	}
	return true
}

// Decodes the whole scenario and its cursor key. A lost allocation anywhere in
// it refuses the scenario: an event left out would be skipped by a later cursor.
// lifetime: everything out holds lives in the temporary allocator of the caller.
@(private)
spec_scenario_decode :: proc(text, path: string, out: ^Spec_Scenario) -> string {
	context.temp_allocator = typed_latch(&out.latch, context.temp_allocator, strict = true)
	b := strings.builder_make(context.temp_allocator)
	readable := cli.canonical(text, &b) && strings.has_prefix(strings.to_string(b), "{")
	understood := readable
	provider := DEFAULT_MOCK_NAME
	if understood {provider, understood = spec_optional_text(strings.to_string(b), "provider", DEFAULT_MOCK_NAME)}
	if understood {understood = spec_scenario_events(strings.to_string(b), out)}
	if understood {out.cursor_key = host.deterministic_id({provider, path})}
	if out.latch.failed {return "out of memory"}
	if !readable {return "cannot read mock scenario"}
	return "" if understood else "invalid mock scenario"
}

// Reads the scenario, picks the slice after the cursor and preflights all of
// it. Nothing is written.
@(private = "file")
spec_scenario :: proc(ctx: ^Spec_Context, out: ^Spec_Scenario) -> string {
	command := ctx.command
	out.limit = max(int)
	if .Limit in command.present {
		limit, numeric := cli.parse_i64(command.values[.Limit])
		if !numeric || limit < 1 || limit > SERVE_LIMIT_MAX {return "invalid --limit"}
		out.limit = int(limit)
	}
	path, found := spec_real_path(spec_joined(ctx.cwd, command.values[.Mock_Scenario]), job_probe())
	if found != .Real {return "cannot read mock scenario"}
	text, read_text := job_read_config(path)
	if !read_text {return "cannot read mock scenario"}
	if refused := spec_scenario_decode(text, path, out); refused != "" {return refused}
	if out.cursor_key == "" {return "cannot read mock scenario"}
	if .Cursor in command.present {
		out.cursor, out.has_cursor = command.values[.Cursor], true
	} else {
		reader, status := host.open_store(ctx.job_root, .Read, catalog_directory)
		if status != .Absent {
			if status != .Ok {return job_status_text(status)}
			defer host.close_store(&reader)
			read: host.Status
			out.cursor, out.has_cursor, read = host.get_cursor(&reader, out.cursor_key)
			if read != .Ok {return job_status_text(read)}
			out.stored = out.has_cursor
		}
	}
	if out.has_cursor {
		found := false
		for event, index in out.events {
			if event.cursor == out.cursor {
				out.first, found = index + 1, true
				break
			}
		}
		if !found {return "cursor not found in mock scenario"}
	}
	out.count = min(out.limit, len(out.events) - out.first)
	for event in out.events[out.first:][:out.count] {
		start := host.Dispatch_Start{task_id = event.task_id, payload = event.payload}
		prepared, reason, _ := spec_prepare(ctx, &start, command.values[.Mock_Workflow])
		if reason != "" {return reason}
		flowrun.plan_release(&prepared.plan)
	}
	return ""
}

// Sends what waits in the outbox once.
@(private)
Spec_Deliver :: proc(data: rawptr) -> string

// The jobs of a Matrix pass, after intake. New jobs arrived only now, so they
// are preflighted here; a message of a room member must not stop the jobs of the
// others. Delivery runs also after a failed job, so that the room hears of it;
// the first reason is reported. A fatal preflight starts nothing. A broken run,
// a fatal preparation or lack of memory among the jobs, or a failed settlement
// ends the pass with no further write or send. The caller
// releases the plans in work.
// lifetime: the caller owns every pointer and data for the whole call. data is
// passed to deliver only, and nothing here keeps it or the other arguments.
@(private)
spec_matrix_jobs :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, work: ^[dynamic]Spec_Work, report: ^Spec_Report, data: rawptr, deliver: Spec_Deliver) -> string {
	refused, fatal := spec_queued_work(ctx, work, true)
	if fatal {return refused}
	reason, broken := spec_queued_pass(ctx, store, lease, work[:], report, true)
	if broken {return reason}
	if reason == "" {reason = refused}
	settle: proc(store: ^host.Store, limit: i64) -> (i64, host.Status) = host.settle_cancelled
	if ctx.specialist_test_hooks != nil && ctx.specialist_test_hooks.settle != nil {settle = ctx.specialist_test_hooks.settle}
	if _, settled := settle(store, -1); settled != .Ok {return reason if reason != "" else job_status_text(settled)}
	// Nothing is sent for a lost lease.
	if hooks := ctx.specialist_test_hooks; hooks != nil && hooks.before_final_renew != nil {hooks.before_final_renew()}
	if !spec_lease_renew(lease, true) {return reason if reason != "" else job_status_text(.Lease_Held)}
	sent := deliver(data)
	return reason if reason != "" else sent
}

// lifetime: spec_matrix_pass owns the value and its pointees outlive that call.
// spec_matrix_jobs calls spec_matrix_deliver before it returns.
@(private = "file")
Spec_Delivery :: struct {
	m:      ^Spec_Matrix,
	lease:  ^Spec_Lease,
	report: ^Spec_Report,
}

@(private = "file")
spec_matrix_deliver :: proc(data: rawptr) -> string {
	delivery := (^Spec_Delivery)(data)
	sent := spec_matrix_run_lane(delivery.m, delivery.lease, .Delivery)
	intake, posted := &delivery.m.lanes.lanes[.Intake], &delivery.m.lanes.lanes[.Delivery]
	listed := spec_lane_report(intake.first[:], intake.second[:], posted.first[:], delivery.report)
	if sent != "" {return sent}
	return "" if listed else OUT_OF_MEMORY
}

// One intake, the jobs and one delivery.
@(private = "file")
spec_matrix_pass :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, m: ^Spec_Matrix, work: ^[dynamic]Spec_Work, report: ^Spec_Report) -> string {
	if _, settled := host.settle_cancelled(store); settled != .Ok {return job_status_text(settled)}
	if opened := spec_matrix_open(ctx, m); opened != "" {return opened}
	if intake := spec_matrix_run_lane(m, lease, .Intake); intake != "" {return intake}
	delivery := Spec_Delivery{m, lease, report}
	return spec_matrix_jobs(ctx, store, lease, work, report, &delivery, spec_matrix_deliver)
}

// The continuous form with both lanes.
@(private = "file")
spec_matrix_service :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, m: ^Spec_Matrix) -> string {
	if opened := spec_matrix_open(ctx, m); opened != "" {return opened}
	for kind in matrix_lanes.Lane_Kind {
		// spec_matrix_close cancels and joins a lane that did start.
		if !matrix_lanes.start(&m.lanes, kind, false) {return "out of memory"}
	}
	return spec_service(ctx, store, lease, m)
}

// The strict order of serve: a one shot queued or mock pass preflights
// everything first, and any reason ends the command before the store is opened
// for writing. Every plan in work is released here, once, on every path.
// ctx is borrowed for the call.
@(private)
spec_serve_decide :: proc(
	strict: bool,
	work: ^[dynamic]Spec_Work,
	ctx: rawptr,
	preflight: proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> (reason: string),
	hosted: proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> int,
) -> int {
	defer for &item in work {
		flowrun.plan_release(&item.prepared.plan)
	}
	if strict {
		if reason := preflight(ctx, work); reason != "" {return job_error(reason)}
	}
	return hosted(ctx, work)
}

// lifetime: specialist_serve owns everything here for the whole call.
@(private = "file")
Spec_Serve :: struct {
	ctx:                    Spec_Context,
	matrix_state:           ^Spec_Matrix,
	scenario:               Spec_Scenario,
	job_root:               string,
	mock, once, use_matrix: bool,
}

@(private = "file")
spec_serve_preflight :: proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> (reason: string) {
	serve := (^Spec_Serve)(ctx)
	if serve.mock {return spec_scenario(&serve.ctx, &serve.scenario)}
	// Without skip every incomplete preflight carries its reason, also a fatal one.
	reason, _ = spec_queued_work(&serve.ctx, work)
	return
}

@(private = "file")
spec_serve_hosted :: proc(data: rawptr, work: ^[dynamic]Spec_Work) -> int {
	serve := (^Spec_Serve)(data)
	ctx := &serve.ctx
	matrix_state := serve.matrix_state
	once, mock, use_matrix := serve.once, serve.mock, serve.use_matrix
	store, status := host.open_store(serve.job_root, .Create, catalog_directory)
	if status != .Ok {return job_error(job_status_text(status))}
	defer host.close_store(&store)
	holder := fmt.tprintf("%d-%d", posix.getpid(), time.to_unix_nanoseconds(time.now()))
	acquired, leased := host.acquire_lease(&store, LEASE_NAME, holder, LEASE_TTL_SECONDS)
	if leased != .Ok {return job_error(job_status_text(leased))}
	lease := Spec_Lease{&store, holder, acquired.generation, flowrun.darwin_now_ms(nil)}

	report := Spec_Report {
		accepted      = make([dynamic]string, context.temp_allocator),
		continuations = make([dynamic]string, context.temp_allocator),
		executed      = make([dynamic]string, context.temp_allocator),
		delivered     = make([dynamic]string, context.temp_allocator),
	}
	reason := ""
	if _, recovered := host.recover_orphans(&store, serve.job_root); recovered != .Ok {
		reason = job_status_text(recovered)
	} else if !flowrun.darwin_arm(nil) {
		reason = "cannot install signal handlers"
	} else {
		switch {
		case !once && use_matrix:
			reason = spec_matrix_service(ctx, &store, &lease, matrix_state)
		case !once:
			reason = spec_service(ctx, &store, &lease, matrix_state)
		case use_matrix:
			reason = spec_matrix_pass(ctx, &store, &lease, matrix_state, work, &report)
		case mock:
			reason = spec_mock_pass(ctx, &store, &lease, &serve.scenario, &report)
		case:
			if _, settled := host.settle_cancelled(&store); settled != .Ok {
				reason = job_status_text(settled)
			} else {
				reason, _ = spec_queued_pass(ctx, &store, &lease, work[:], &report)
			}
		}
		// A signal is the normal end of the continuous form only.
		if once && reason == "" && flowrun.darwin_cancelled(nil) {reason = "serve interrupted"}
		// Joins the lanes while the lease is still held.
		spec_matrix_close(matrix_state)
		flowrun.darwin_disarm(nil)
	}
	released := host.release_lease(&store, LEASE_NAME, holder, lease.generation)
	if reason != "" {return job_error(reason)}
	if released != .Ok {return job_error(job_status_text(released))}
	if !once {return spec_service_reply()}
	return spec_once_reply(&report, context.temp_allocator)
}

specialist_serve :: proc(command: ^cli.Command, cwd, job_root: string) -> int {
	ctx := Spec_Context{command = command, cwd = cwd, job_root = job_root}
	mock := .Mock_Scenario in command.present
	once := .Once in command.present
	if mock && !once {return job_error("mock transport requires --once")}
	if !spec_directory(cwd) {return job_error("working directory does not exist")}
	// The mock transport replaces a validated loopback Matrix section.
	if mock && .Transport_Config in command.present {
		reason := spec_transport_reason(spec_joined(cwd, command.values[.Transport_Config]))
		if reason != "" {return job_error(reason)}
	}
	if .Variables in command.present {
		variables := strings.builder_make(context.temp_allocator)
		if !cli.canonical(command.values[.Variables], &variables) || !strings.has_prefix(strings.to_string(variables), "{") {
			return job_error("invalid variables JSON")
		}
	}
	if .Specialist_Config in command.present {
		if _, read := job_read_config(spec_joined(cwd, command.values[.Specialist_Config])); !read {
			return job_error("cannot read specialist config")
		}
	}
	use_matrix := !mock && .Transport_Config in command.present
	// Frees the configuration on an early return. The lanes are joined below,
	// before the lease is released.
	matrix_state: Spec_Matrix
	defer spec_matrix_close(&matrix_state)
	if use_matrix {
		// Before the store exists, so that a refusal writes nothing.
		if reason := spec_matrix_config(&ctx, &matrix_state); reason != "" {return job_error(reason)}
	}

	serve := Spec_Serve {
		ctx          = ctx,
		matrix_state = &matrix_state,
		job_root     = job_root,
		mock         = mock,
		once         = once,
		use_matrix   = use_matrix,
	}
	work, unmade := make([dynamic]Spec_Work, context.temp_allocator)
	if unmade != nil {return job_error(OUT_OF_MEMORY)}
	// A one shot pass enumerates the catalog once for each workflow.
	selections: Job_Selections
	if once {
		selections.facts = make(map[string]Job_Fact, 16, context.temp_allocator)
		serve.ctx.selections = &selections
	}
	// The continuous form preflights each job when its turn comes, so that one
	// bad job cannot stop the service.
	// With Matrix the jobs arrive later, and spec_matrix_pass preflights them.
	return spec_serve_decide(once && !use_matrix, &work, &serve, spec_serve_preflight, spec_serve_hosted)
}
