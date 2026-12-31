#+build darwin
package main

// Local dispatch of `noko events`. A workflow without agent steps runs in this
// process. A workflow with agent steps is only prepared here: the request for
// its child is returned and events_agents_darwin.odin starts it after the
// receipt is durable.

import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import catalog "../../catalog"
import ev "../../eventvalidation"
import evs "../../eventsserve"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import "../../agentaccess"
import hookintake "../../hookintake"
import ph "../../planhost"

Ees_Dispatch :: struct {
	launch:  bool, // an agent run is prepared, nothing has started
	stopped: bool, // a stop arrived before anything ran: no receipt
	outcome: evs.Outcome, // when launch is false
	detail:  string,
	access:  evs.Agent_Access, // the requested level when launch is true, else None
	request: evs.Agent_Request, // store and run_id are still empty
	held:    Ees_Done, // not Ok: nothing ran and there is no receipt
	ran:     bool, // a workflow ran in this process
}

ees_identity :: proc(fd: i32) -> (device, inode: u64, ok: bool) {
	st: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &st) != .OK {
		return 0, 0, false
	}
	return u64(st.st_dev), u64(st.st_ino), true
}

// The requested scope against the catalog authority, as events validate does.
ees_scope_admitted :: proc(scope: evs.Scope, root: catalog.Verified_Root, directory: string) -> bool {
	wanted := ev.Scope.Auto
	switch scope {
	case .Auto:
		return ev.scope_admitted(.Auto, false, false)
	case .Project:
		wanted = .Project
	case .User:
		wanted = .User
	}
	is_personal, is_project := false, false
	personal, found := ees_open_directory(directory)
	if found == .Ok {
		device, inode, ok := ees_identity(personal)
		is_personal = ok && device == root.config_device && inode == root.config_inode
		_ = posix.close(posix.FD(personal))
	}
	local_dir := i32(posix.open(".noko", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if local_dir >= 0 {
		device, inode, ok := ees_identity(local_dir)
		is_project = ok && device == root.config_device && inode == root.config_inode
		_ = posix.close(posix.FD(local_dir))
	}
	// A host project variable that names another directory is ambiguous.
	if named := ees_env("NOKO_CATALOG_PROJECT"); is_project && named != "" {
		here := i32(posix.open(".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		other, other_found := ees_open_directory(named)
		d1, i1, ok1 := ees_identity(here)
		d2, i2, ok2 := ees_identity(other)
		is_project = other_found == .Ok && ok1 && ok2 && d1 == d2 && i1 == i2
		if here >= 0 {
			_ = posix.close(posix.FD(here))
		}
		if other >= 0 {
			_ = posix.close(posix.FD(other))
		}
	}
	return ev.scope_admitted(wanted, is_project, is_personal)
}

@(private = "file")
ees_cancelled :: proc(_: rawptr) -> bool {
	return hookintake.stop_requested()
}

// The live source of one workflow, compiled with the event's values.
Ees_Workflow :: struct {
	plan:     fp.Plan,
	bytes:    []u8, // context.allocator, wiped on release
	token:    string, // allocator of the load
	sequence: i64,
}

Ees_Load :: enum u8 {
	Ok,
	Missing,
	Inactive,
	Changed, // the head is no longer the sequence the caller approved
	Refused,
}

// Compiles with the offered values that the workflow declares. The others are
// removed from offered, so the child gets exactly the bound ones. flowplan
// stays the only reader of workflow source: it names each undeclared value in
// turn. The list shrinks each time, which bounds the compiles.
ees_open_offered :: proc(bytes: []u8, offered: ^[dynamic]evs.Pair, caps: fp.Capabilities) -> (fp.Plan, fp.Diagnostic) {
	for {
		if len(offered) > ph.MAX_INPUT_BINDINGS {
			return nil, ph.input_diagnostic(.Binding_Count)
		}
		bindings: [ph.MAX_INPUT_BINDINGS]fp.Binding
		for pair, i in offered {
			bindings[i] = {pair.name, pair.value}
		}
		plan, d := ph.open_inputs(bytes, {bindings = bindings[:len(offered)]}, caps, context.allocator)
		if d.code != .Unknown_Binding || d.at.root != .Bindings || d.at.count == 0 {
			return plan, d
		}
		index := int(d.at.segments[0].index)
		if index >= len(offered) {
			return plan, d
		}
		ordered_remove(offered, index)
	}
}

// The registry read verifies the source hash. Stored binding values are not
// compared: the run binds and seals the values of this event. With offered,
// inputs is ignored and only the declared values are bound. A nonzero expected
// refuses any other head sequence.
ees_workflow_load :: proc(
	owner: ^catalog.Owner,
	id: string,
	inputs: ph.Inputs,
	out: ^Ees_Workflow,
	allocator: mem.Allocator,
	offered: ^[dynamic]evs.Pair = nil,
	expected: i64 = 0,
) -> Ees_Load {
	caller := catalog.Caller{principal = "local", read = true, source = true}
	detail, failure := catalog.registry_detail(owner, caller, id, true, context.allocator, require_complete_file = true)
	if failure == .Missing {
		return .Missing
	}
	if failure != .None {
		return .Refused
	}
	defer delete(detail.head.id)
	bytes := detail.bytes
	kept := false
	defer if !kept {
		mem.zero_explicit(raw_data(bytes), len(bytes))
		delete(bytes)
	}
	if !detail.head.active {
		return .Inactive
	}
	if expected != 0 && detail.head.sequence != expected {
		return .Changed
	}
	if detail.content_kind == .Inbound_Worker {
		return .Refused
	}
	plan: fp.Plan
	diagnostic: fp.Diagnostic
	if offered != nil {
		plan, diagnostic = ees_open_offered(bytes, offered, ph.runtime_caps(true, {}))
	} else {
		plan, diagnostic = ph.open_inputs(bytes, inputs, ph.runtime_caps(true, inputs), context.allocator)
	}
	if diagnostic.code != .None {
		return .Refused
	}
	buf: [192]u8
	token, named := snapshot_token(buf[:], {authority = owner.root.authority, id = id, sequence = detail.head.sequence})
	cloned, err := strings.clone(token, allocator)
	if !named || err != nil {
		fp.release(&plan)
		return .Refused
	}
	kept = true
	out^ = {plan = plan, bytes = bytes, token = cloned, sequence = detail.head.sequence}
	return .Ok
}

// Safe on a zero value and safe to call twice.
ees_workflow_release :: proc(w: ^Ees_Workflow) {
	if w.plan != nil {
		fp.release(&w.plan)
	}
	if len(w.bytes) > 0 {
		mem.zero_explicit(raw_data(w.bytes), len(w.bytes))
		delete(w.bytes)
	}
	w^ = {}
}

// catalog.open, waiting at most DEFAULT_CATALOG_WAIT while another command
// holds it.
ees_catalog_open :: proc(access: Catalog_Access) -> (catalog.Owner, catalog.Error) {
	start := time.tick_now()
	for {
		owner, failure := catalog.open(access.root, .Existing, context.allocator)
		if (failure != .Busy && failure != .In_Use) || time.tick_since(start) >= DEFAULT_CATALOG_WAIT ||
		   hookintake.stop_requested() {
			return owner, failure
		}
		fr.darwin_wait(nil, 20)
	}
}

@(private = "file")
ees_level :: proc "contextless" (l: agentaccess.Level) -> evs.Agent_Access {
	switch l {
	case .Locked:
		return .Unstated
	case .Read_Only:
		return .Read_Only
	case .Workspace_Write:
		return .Workspace_Write
	case .Danger_Full_Access:
		return .Danger_Full_Access
	}
	return .Unstated
}

// The highest level of any agent node, taken branches or not. A node whose
// level cannot be expressed makes the whole plan Unstated.
ees_plan_access :: proc(plan: ^fp.Plan) -> (agents: bool, level: evs.Agent_Access, ok: bool) {
	summary := fp.summary(plan) or_return
	locked := false
	for i in 0 ..< summary.nodes {
		node := fp.node(plan, fp.Node_Index(i)) or_return
		if node.kind != .Agent {
			continue
		}
		agents = true
		stated := ees_level(node.access.level)
		if stated == .Unstated {
			locked = true
		}
		if stated > level {
			level = stated
		}
	}
	if locked {
		level = .Unstated
	}
	return agents, level, true
}

@(private = "file")
ees_refused :: proc(reason: string) -> Ees_Dispatch {
	return {outcome = .Failed, detail = reason, access = .None}
}

// Names the session of a run in this process, which lives nowhere else.
ees_local_session :: proc(receipt_id: string, allocator: mem.Allocator) -> string {
	if len(receipt_id) != evs.RECEIPT_ID_BYTES {
		return ""
	}
	return ees_join({"local-", receipt_id[len(evs.RECEIPT_PREFIX):]}, allocator)
}

// Asks the log for the record of a successful run, which is the longest one an
// in process workflow can leave.
@(private = "file")
ees_local_room :: proc(log: ^Ees_Log, guard: ^Ees_Guard, receipt: evs.Receipt, session: string) -> Ees_Done {
	if session == "" || guard.failures != 0 {
		return .Memory
	}
	planned := receipt
	planned.outcome, planned.detail, planned.agent_access = .Dispatched, session, .None
	return ees_log_room(log, guard, planned)
}

// The scripted rule of the tests, behind the same checks as a real one.
@(private = "file")
ees_dispatch_scripted :: proc(
	f: ^Ees_Faults,
	log: ^Ees_Log,
	receipt: evs.Receipt,
	guard: ^Ees_Guard,
) -> Ees_Dispatch {
	if f.launch {
		return {launch = true, access = .Read_Only}
	}
	session := ees_local_session(receipt.receipt_id, ees_guard_allocator(guard))
	if room := ees_local_room(log, guard, receipt, session); room != .Ok {
		return {held = room}
	}
	f.executed += 1
	return {outcome = .Dispatched, detail = session, access = .None, ran = true}
}

// Stable caller-owned plan and its borrowed command-arena inputs. Release the
// workflow exactly once after either issue or refusal.
Ees_Prepared :: struct {
	workflow: Ees_Workflow,
	inputs:   ph.Inputs,
	pairs:    []evs.Pair,
	root_ids: [4]u64,
}

ees_routine_inputs :: proc(events: ^evs.Doc, payload: int, allocator: mem.Allocator) -> ([dynamic]evs.Pair, bool) {
	pairs := make([dynamic]evs.Pair, allocator)
	for i := events.nodes[payload].first; i != 0; i = events.nodes[i].sibling {
		if events.nodes[i].kind != .String {continue}
		if _, err := append(&pairs, evs.Pair{events.nodes[i].key, events.nodes[i].text}); err != nil {
			return nil, false
		}
	}
	return pairs, true
}

ees_dispatch_prepare :: proc(
	run: ^Ees_Run,
	rule: Ees_Rule,
	events: ^evs.Doc,
	envelope: evs.Envelope,
	guard: ^Ees_Guard,
	prepared: ^Ees_Prepared,
	retained := false,
) -> Ees_Dispatch {
	allocator := ees_guard_allocator(guard)
	pairs: [dynamic]evs.Pair
	inputs: ph.Inputs
	if rule.routine {
		ok: bool
		pairs, ok = ees_routine_inputs(events, envelope.payload, allocator)
		if !ok {return ees_refused("workflow admission failed")}
	} else {
		rendered: bool
		limits := evs.Template_Limits{bindings = ph.MAX_INPUT_BINDINGS, bytes = ph.MAX_INPUT_BYTES}
		pairs, rendered = evs.render_template(&run.config.doc, rule.template, events, envelope, limits, allocator)
		if !rendered {
			return ees_refused("invalid input template")
		}
		if retained {
			// The binding survives changes in JSON member order. Pass the
			// same ordered values to both compilation and the child.
			slice.sort_by(pairs[:], proc(a, b: evs.Pair) -> bool {
				return a.name < b.name
			})
		}
		set := new(ph.Input_Set, allocator)
		if set == nil {
			return ees_refused("workflow admission failed")
		}
		for pair in pairs {
			if ph.input_add_binding(set, pair.name, pair.value) != .None {
				return ees_refused("invalid input template")
			}
		}
		inputs = ph.input_view(set)
	}
	if guard.failures != 0 {
		return {held = .Memory}
	}
	if run.fault != nil && run.fault.dispatch {
		return {}
	}

	access, found := catalog_cli_root(.Read, "noko: events: ")
	if found != .Ready {
		return ees_refused("workflow admission failed")
	}
	defer catalog_close_root(access.root)
	scope := run.opts.scope
	when REDISPATCH_HOST_MUTANT == "skip_scope" {
		if retained do scope = .Auto
	}
	if !ees_scope_admitted(scope, access.root, run.config.directory) {
		return ees_refused("scope not admitted")
	}
	owner, open_error := ees_catalog_open(access)
	if open_error != .None {
		// The wait gives up on a stop, which says nothing about the workflow.
		if hookintake.stop_requested() {
			return {stopped = true}
		}
		return ees_refused("workflow admission failed")
	}
	workflow := &prepared.workflow
	load := Ees_Load.Changed
	if !rule.routine {
		load = ees_workflow_load(&owner, rule.workflow, inputs, workflow, allocator)
	} else if owner.root.authority == rule.authority {
		load = ees_workflow_load(&owner, rule.workflow, {}, workflow, allocator, &pairs, rule.sequence)
	}
	prepared.root_ids = {owner.root.device, owner.root.inode, owner.root.config_device, owner.root.config_inode}
	// Closed before anything runs.
	closed := catalog.close(&owner) == .None
	// Nothing has run, so a stop leaves no receipt whatever was found.
	if hookintake.stop_requested() {
		return {stopped = true}
	}
	if !closed {
		return ees_refused("workflow admission failed")
	}
	switch load {
	case .Ok:
	case .Missing:
		return ees_refused("workflow not found")
	case .Inactive:
		return ees_refused("workflow deactivated")
	case .Changed:
		return ees_refused("routine workflow changed")
	case .Refused:
		return ees_refused("workflow admission failed")
	}

	if attempt := run.job_attempt; attempt != nil &&
	   !topic_job_dispatch_matches(attempt, workflow, pairs[:], allocator) {
		return ees_refused("topic job preparation changed")
	}
	prepared.inputs, prepared.pairs = inputs, pairs[:]
	if retained && !ees_retained_plan(&workflow.plan) {
		return ees_refused("workflow route is unavailable for redispatch")
	}
	agents, level, known := ees_plan_access(&workflow.plan)
	if !known {
		return ees_refused("workflow admission failed")
	}
	granted := run.agents.granted
	route_ok := false
	if granted {
		grant := run.agents.grant
		route_ok = !local.access_refusal(&workflow.plan, &grant).refused
	}
	verdict := evs.agent_verdict({
		agents = agents,
		mock = run.mock,
		granted = granted,
		route_ok = route_ok,
		level = level,
		limit = run.agents.limit,
	})
	#partial switch verdict {
	case .In_Process:
		if run.job_attempt != nil {return ees_refused("topic job needs an agent launch")}
		if retained && granted {
			return ees_refused("local redispatch does not accept a launch grant")
		}
	case .Launch:
		if guard.failures != 0 {
			return {held = .Memory}
		}
		grant := run.agents.grant
		return {
			launch = true,
			access = level,
			request = {
				snapshot = workflow.token,
				claude = grant.executable,
				workdir = grant.working_dir,
				home = grant.home,
				model = grant.model,
				deadline_ms = run.agents.deadline_ms,
				max_steps = run.agents.max_steps,
				inputs = pairs[:],
			},
		}
	case:
		return ees_refused(evs.agent_verdict_reason(verdict))
	}

	return {}
}

@(private = "file")
ees_retained_plan :: proc(plan: ^fp.Plan) -> bool {
	summary := fp.summary(plan) or_return
	for i in 0 ..< summary.nodes {
		node := fp.node(plan, fp.Node_Index(i)) or_return
		#partial switch node.kind {
		case .Literal, .Pass, .Fail, .Sleep, .Agent:
		case:
			return false
		}
	}
	return true
}

ees_dispatch_local :: proc(prepared: ^Ees_Prepared, session: string) -> Ees_Dispatch {
	runtime_profile := ph.runtime_caps(false, prepared.inputs)
	config := fr.Run_Config{run_id = 1, max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	// This plan has no agent step, so the driver needs no worker callbacks.
	driver := local.Driver{wait = fr.darwin_wait, now_ms = fr.darwin_now_ms, cancelled = ees_cancelled}
	observations: local.Observations
	result, diagnostic := local.execute(&prepared.workflow.plan, runtime_profile, config, driver, &observations, context.allocator)
	defer fr.run_result_release(&result)
	if diagnostic.code != .None {
		return ees_refused("workflow admission failed")
	}
	if result.code != .None {
		failed := ees_refused("workflow cancelled" if result.code == .Cancelled else "workflow execution failed")
		failed.ran = true
		return failed
	}
	// The run lives only in this process. The identifier names it in the receipt.
	return {
		outcome = .Dispatched,
		detail = session,
		access = .None,
		ran = true,
	}
}


// Ordinary dispatch preserves the existing admission and publication behavior.
ees_dispatch :: proc(
	run: ^Ees_Run,
	rule: Ees_Rule,
	events: ^evs.Doc,
	envelope: evs.Envelope,
	log: ^Ees_Log,
	receipt: evs.Receipt,
	guard: ^Ees_Guard,
) -> Ees_Dispatch {
	prepared: Ees_Prepared
	defer ees_workflow_release(&prepared.workflow)
	d := ees_dispatch_prepare(run, rule, events, envelope, guard, &prepared)
	if d.detail != "" || d.held != .Ok || d.stopped || d.launch {
		return d
	}
	if run.fault != nil && run.fault.dispatch {
		return ees_dispatch_scripted(run.fault, log, receipt, guard)
	}
	session := ees_local_session(receipt.receipt_id, ees_guard_allocator(guard))
	if room := ees_local_room(log, guard, receipt, session); room != .Ok {
		return {held = room}
	}
	if !ees_source_effect(run, log) do return {stopped = true}
	if !ees_source_mark(run, receipt.receipt_id, true, ees_guard_allocator(guard)) do return {held = .Uncertain}
	if !ees_source_effect(run, log) {
		if !ees_source_mark(run, receipt.receipt_id, false, ees_guard_allocator(guard)) do return {held = .Uncertain}
		return {stopped = true}
	}
	result := ees_dispatch_local(&prepared, session)
	if !result.ran && !ees_source_mark(run, receipt.receipt_id, false, ees_guard_allocator(guard)) {
		return {held = .Uncertain}
	}
	return result
}
