#+build darwin
package main

// consoleInstances, consoleInstance and opsOverview of `noko serve
// --graphql-public --graphql-console`. Instances come from the launch instance
// store, workflows from the granted sources and runs from the granted journals.
// Decisions are those of odin/publicconsole and the projection is that of
// odin/consolegraphql. See docs/migration/noko-legacy-graphql-public-console.md.

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import cgql "../../consolegraphql"
import cv "../../consoleview"
import fp "../../flowplan"
import ins "../../instances"
import idec "../../instances/decision"
import pc "../../publicconsole"
import "../../webdispatch"
import "../../webhost"
import wr "../../webreads"
import gql "../../../vendor/odin-graphql/graphql"

WEB_CONSOLE_DOMAIN :: "publicConsole"
// A whole instance partition fits one reply. The other budgets are those of the
// instance roots.
WEB_CONSOLE_NODES :: 1 << 19
WEB_CONSOLE_RESPONSE_BYTES :: 4 * 1024 * 1024

@(private = "file")
web_console_node_names := #sparse[fp.Node_Kind]string{.Literal = "literal", .Pass = "pass", .Fail = "fail", .Agent = "agent", .Command = "command", .Sleep = "sleep", .Data = "data", .Records = "records", .Plugin = "plugin", .Container = "container", .Workflow = "workflow", .Git = "git", .Native = "native", .Media = "media"}
@(private = "file")
web_console_role_names := [fp.Role]string{.Compute = "compute", .Assistant = "assistant", .Reviewer = "reviewer"}
@(private = "file")
web_console_step_names := [fp.Step_Role]string{.Ordinary = "", .Worker = "worker", .Join = "join"}
@(private = "file")
web_console_run_names := [wr.Status]string{.Pending = "pending", .Succeeded = "succeeded", .Failed = "failed"}

// Keep at a stable address while mounted. open is true while the arena and the
// run root are owned.
Web_Console :: struct {
	open:      bool,
	state:     pc.Grant_State,
	config:    webhost.Console_Config, // borrows the launch strings
	store:     webhost.Store,
	profile:   string,
	instance:  Instance_Execute_Proc,
	arena:     virtual.Arena, // owns the workflows
	workflows: []cv.Workflow, // in workflow key order
	grant:     wr.Grant, // validated sources and runs
	runs_root: i32, // -1 without a run grant
	schema:    cgql.Schema,
	queries:   [cgql.QUERY_COUNT]webdispatch.Root,
}

// Copy the public graph of one compiled plan. The plan owns its strings until
// release, so every string moves into arena.
@(private = "file")
web_console_graph :: proc(plan: ^fp.Plan, scope: string, arena: mem.Allocator) -> (w: cv.Workflow, ok: bool) {
	summary := fp.summary(plan) or_return
	nodes, nodes_err := make([]cv.Node, int(summary.nodes), arena)
	steps, steps_err := make([]cv.Step, int(summary.steps), arena)
	edges, edges_err := make([]cv.Transition, int(summary.edges), arena)
	id, id_err := strings.clone(summary.id, arena)
	if nodes_err != nil || steps_err != nil || edges_err != nil || id_err != nil {return}
	for &out, i in nodes {
		view := fp.node(plan, fp.Node_Index(i)) or_return
		name, err := strings.clone(view.id, arena)
		if err != nil {return}
		out = {id = name, kind = web_console_node_names[view.kind], role = web_console_role_names[view.role]}
	}
	for &out, i in steps {
		view := fp.step(plan, fp.Step_Index(i)) or_return
		if int(view.node) >= len(nodes) {return}
		name, err := strings.clone(view.id, arena)
		if err != nil {return}
		out = {id = name, node_id = nodes[int(view.node)].id, role = web_console_step_names[view.role]}
	}
	for &out, i in edges {
		view := fp.edge(plan, fp.Edge_Index(i)) or_return
		if int(view.source) >= len(steps) || int(view.destination) >= len(steps) {return}
		out = {from = steps[int(view.source)].id, to = steps[int(view.destination)].id}
		if view.wave {
			if int(view.join) >= len(steps) {return}
			out.join = steps[int(view.join)].id
		}
	}
	if int(summary.entry) >= len(steps) {return}
	w = {
		source_id = id, name = id, workflow_id = id, scope = scope, source_kind = cv.source_kind_name(.Directory),
		entry = steps[int(summary.entry)].id, steps = steps, transitions = edges, nodes = nodes,
	}
	return w, cv.workflow_valid(w)
}

@(private = "file")
web_console_compile :: proc(path, scope: string, arena: mem.Allocator) -> (w: cv.Workflow, ok: bool) {
	text := webhost.console_source_bytes(path, context.allocator) or_return
	defer delete(text)
	plan, diagnostic := fp.compile(text, nil, context.allocator)
	defer fp.release(&plan)
	if plan == nil || diagnostic.code != .None {return}
	if fp.admit(&plan, {roles = {.Compute}}).code != .None {return}
	return web_console_graph(&plan, scope, arena)
}

// Every granted source, ordered by workflow key. A repeated key refuses.
@(private = "file")
web_console_load_workflows :: proc(h: ^Web_Console) -> bool {
	arena := virtual.arena_allocator(&h.arena)
	out, err := make([]cv.Workflow, h.config.source_count, arena)
	if err != nil {return false}
	scope := "user" if h.store.scope == .User else "project"
	for i in 0 ..< h.config.source_count {
		w := web_console_compile(h.config.sources[i], scope, arena) or_return
		at := i
		for at > 0 && !cv.workflow_key_less(cv.workflow_key(out[at - 1]), cv.workflow_key(w)) {
			if cv.workflow_key(out[at - 1]) == cv.workflow_key(w) {return false}
			out[at] = out[at - 1]
			at -= 1
		}
		out[at] = w
	}
	h.workflows = out
	return true
}

web_console_close :: proc(h: ^Web_Console) {
	if !h.open {return}
	if h.runs_root >= 0 {_ = posix.close(posix.FD(h.runs_root))}
	virtual.arena_destroy(&h.arena)
	h.workflows, h.runs_root, h.open = nil, -1, false
}

@(private = "file")
web_console_granted :: proc(ctx: rawptr) -> bool {
	h := cast(^Web_Console)ctx
	return h.open && pc.published(h.state)
}

// Whether the launch of a request is the one the context was built for.
web_console_bound :: proc(h: ^Web_Console, config: webhost.Console_Config) -> bool {
	if config.source_count != h.config.source_count || config.run_count != h.config.run_count ||
	   config.runs_root != h.config.runs_root || config.sources != h.config.sources {
		return false
	}
	for run, i in config.runs {
		if run.number != h.config.runs[i].number || run.identity != h.config.runs[i].identity {return false}
	}
	return true
}

@(private = "file")
web_console_fail :: proc(principal: rawptr) {
	allocator := webdispatch.failure_allocator(principal)
	body, err := make([]u8, len(pc.UNAVAILABLE_REPLY), allocator)
	if err != nil {return}
	copy(body, pc.UNAVAILABLE_REPLY)
	webdispatch.fail(principal, {body = body, outcome = .Failed, code = .Resolver})
}

// Rows hold environment values.
@(private = "file")
web_console_release :: proc(result: ^ins.Result) {
	if len(result.items) > 0 {mem.zero_explicit(raw_data(result.items), len(result.items) * size_of(ins.Instance))}
	ins.result_release(result)
}

@(private = "file")
web_console_row :: proc(rows: []ins.Instance, identity: string) -> (^ins.Instance, bool) {
	for &row in rows {
		if ins.text_string(&row.identity) == identity {return &row, true}
	}
	return nil, false
}

// Confirm every granted run against its journal and its live row, newest
// session first. One stale or unreadable run fails them all.
@(private = "file")
web_console_runs :: proc(h: ^Web_Console, rows: []ins.Instance, arena: mem.Allocator) -> (out: []cgql.Run_View, ok: bool) {
	count := h.grant.run_count
	if count == 0 {return nil, true}
	if h.config.read_receipt == nil || !webhost.console_run_root_private(h.runs_root) {return}
	sessions, sessions_err := make([]u64, count, arena)
	order, order_err := make([]int, count, arena)
	views, views_err := make([]cgql.Run_View, count, arena)
	if sessions_err != nil || order_err != nil || views_err != nil {return}
	for i in 0 ..< count {sessions[i] = h.grant.runs[i].number}
	if !cv.order_sessions(sessions, order) {return}
	for index, at in order {
		run := &h.grant.runs[index]
		receipt := h.config.read_receipt(h.runs_root, run.number) or_return
		identity := wr.id_string(&run.identity)
		row := web_console_row(rows, identity) or_return
		pinned := pc.Pin{run.pin.revision, wr.id_string(&run.pin.workflow), run.pin.plan_revision, run.pin.plan_instance}
		live := pc.Pin{row.revision, ins.text_string(&row.binding.workflow), row.binding.revision, row.binding.instance}
		if receipt.run != run.number || !pc.run_current(pinned, live, receipt.definition) {return}
		views[at] = {
			run = {instance = identity, workflow = pinned.workflow, status = web_console_run_names[receipt.status], updated_at = pc.UNKNOWN_UPDATE_TIME},
			session = run.number,
		}
	}
	return views, true
}

// The stored row without its values. No generation controller exists here, so
// every instance is stopped.
@(private = "file")
web_console_instance :: proc(h: ^Web_Console, row: ^ins.Instance, observed: cv.Observed, arena: mem.Allocator) -> (view: cgql.Instance_View, ok: bool) {
	names, err := make([]string, int(row.env.count), arena)
	if err != nil {return}
	at, count := 0, 0
	for count < len(names) {
		entry := ins.env_next(&row.env, &at) or_break
		names[count] = entry.name
		count += 1
	}
	identity := ins.text_string(&row.identity)
	workflow := ins.text_string(&row.binding.workflow)
	source := ""
	for w in h.workflows {
		if w.workflow_id == workflow {source = w.source_id}
	}
	view = {
		definition = {id = identity, workflow_id = workflow, source_id = source, name = ins.text_string(&row.display_name), env = names[:count]},
		metadata = {id = identity, kind = .Directory, enabled_at_launch = true},
		observed = observed,
	}
	return view, true
}

// The value copies every string it keeps into arena, so the rows can be wiped
// after this returns.
@(private = "file")
web_console_project :: proc(h: ^Web_Console, request: cgql.Request, rows: []ins.Instance, revision: i64, runs: []cgql.Run_View, arena: mem.Allocator) -> (gql.Value, bool) {
	observed, seen := cv.observe({known = true})
	if !seen {return {}, false}
	selected := rows
	if request.query == .Instance {
		selected = nil
		for &row, i in rows {
			if ins.text_string(&row.identity) == request.identity {selected = rows[i:i + 1]}
		}
	}
	items, err := make([]cgql.Instance_View, len(selected), arena)
	if err != nil {return {}, false}
	for &row, i in selected {
		view, built := web_console_instance(h, &row, observed, arena)
		if !built {return {}, false}
		items[i] = view
	}
	view := cgql.View{profile = h.profile, revision = revision, items = items, workflows = h.workflows, runs = runs}
	return cgql.project(.V1, request, view, arena)
}

@(private = "file")
web_console_query :: proc(q: cgql.Query) -> pc.Query {
	switch q {
	case .Instances:
	case .Instance: return .Instance
	case .Overview: return .Overview
	}
	return .Instances
}

@(private = "file")
web_console_resolve :: proc(ctx, principal: rawptr, _: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	h := cast(^Web_Console)ctx
	request, decoded := cgql.decode(.V1, field, args)
	if !decoded || !pc.published(h.state) {return {}, .Failed}
	entry := pc.admit(h.state, pc.ENTERED if webdispatch.enter(principal) else pc.Caller{})
	if entry != .Ok {return {}, .Failed}

	result := h.instance({h.store.root, h.profile, h.store.scope}, {verb = .List, all = true}, context.allocator)
	defer web_console_release(&result)
	facts := pc.Read_Facts {
		query = web_console_query(request.query),
		sources = len(h.workflows),
		store_ok = pc.list_complete(result.error == .None, result.has_more),
	}
	rows: []ins.Instance
	if facts.store_ok {rows = result.items[:pc.shown(len(result.items))]}
	for &row in rows {facts.max_revision = pc.latest(facts.max_revision, row.revision)}
	runs: []cgql.Run_View
	if request.query == .Overview && facts.store_ok {
		runs, facts.runs_ok = web_console_runs(h, rows, arena)
	}
	if pc.classify(entry, facts) == .Ok {
		revision, _ := pc.revision_of(facts.max_revision)
		if value, projected := web_console_project(h, request, rows, revision, runs, arena); projected {
			return value, .None
		}
	}
	web_console_fail(principal)
	return {}, .Failed
}

web_console_limits :: proc() -> gql.Limits {
	limits := instance_limits()
	limits.container_entries = max(limits.container_entries, idec.MAX_KEYS)
	limits.result_nodes = WEB_CONSOLE_NODES
	limits.projected_nodes = WEB_CONSOLE_NODES
	limits.response_bytes = WEB_CONSOLE_RESPONSE_BYTES
	return limits
}

// Validate the launch grants and register the three read-only roots. A refusal
// releases everything that was opened.
web_console_register :: proc(h: ^Web_Console, dispatcher: ^webdispatch.Dispatcher, config: ^webhost.Graphql_Config, instance: Instance_Execute_Proc) -> (ok: bool) {
	state := pc.Grant_State{config.grants.public, config.grants.console, config.store.root != ""}
	if !pc.published(state) || instance == nil {return false}
	if virtual.arena_init_growing(&h.arena) != nil {return false}
	h.open, h.runs_root = true, -1
	h.state, h.config, h.store, h.profile, h.instance = state, config.console, config.store, config.profile, instance
	defer if !ok {web_console_close(h)}
	// The console routes validate the same grants with the same procedures.
	webhost.console_grant_load(h.config, h.store, h.profile, &h.grant, context.allocator) or_return
	web_console_load_workflows(h) or_return
	if h.grant.run_count > 0 {
		h.runs_root = webhost.console_run_root_open(h.config.runs_root) or_return
	}
	cgql.schema_init(&h.schema, .V1, web_console_resolve)
	for root, i in h.schema.queries {
		h.queries[i] = {root = root, scope = .Read, granted = web_console_granted}
	}
	return webdispatch.register(dispatcher, {
		key = WEB_CONSOLE_DOMAIN, ctx = h, limits = web_console_limits(), types = h.schema.types[:], queries = h.queries[:],
	}) == .None
}
