#+build darwin
package main

// The four session roots of the public profile over one granted private session
// store. Each included field binds its own session ID, spends one read slot and
// reads confirmed durable records. See
// docs/migration/noko-legacy-graphql-public-sessions.md.
//
// The public readers give the full projections. Where one is absent, or the run
// is an inline run-child family, the field answers from the base reader of the
// one-shot hosts. A family is refused for includeChildren, because its
// confirmed view names no child session that could be followed in this store.

import "core:mem"
import "core:strings"
import ps "../../publicsessions"
import runhost "../../runhost"
import sd "../../sessiondirectory"
import sv "../../sessionview"
import "../../webdispatch"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
WEB_PROGRESS_RESULT_DEPTH :: 2 * ps.ROLLUP_MAX_DEPTH + 3
#assert(WEB_PROGRESS_RESULT_DEPTH >= 1 && WEB_PROGRESS_RESULT_DEPTH <= gql.MAX_DEPTH_LIMIT)

// The confirmed family read, injected like the other three.
Web_Family_Read_Proc :: #type proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_View, sv.Code)

// The public reads. Each result is owned by the caller.
Web_Public_Session_Proc :: #type proc(ctx: rawptr, root: string, id: u64, a: mem.Allocator) -> runhost.Public_Session
Web_Public_List_Proc :: #type proc(ctx: rawptr, root: string, request: ps.List_Request, a: mem.Allocator) -> (ps.Page, bool)
Web_Public_Tree_Proc :: #type proc(ctx: rawptr, root: string, id: u64, limit: int, a: mem.Allocator) -> runhost.Public_Tree

// The native reads, injected so tests can count and fail them. The first four
// are required.
Web_Session_Reads :: struct {
	directory: Directory_Read_Proc,
	snapshot:  Snapshot_Read_Proc,
	activity:  Activity_Read_Proc,
	family:    Web_Family_Read_Proc,
	session:   Web_Public_Session_Proc,
	list:      Web_Public_List_Proc,
	tree:      Web_Public_Tree_Proc,
	ctx:       rawptr,
}

web_family_read_confirmed :: proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_View, sv.Code) {
	return runhost.session_view_read(root, id, .Family)
}

web_public_session_confirmed :: proc(ctx: rawptr, root: string, id: u64, a: mem.Allocator) -> runhost.Public_Session {
	return runhost.session_public_read(root, id, a)
}

web_public_list_confirmed :: proc(ctx: rawptr, root: string, request: ps.List_Request, a: mem.Allocator) -> (ps.Page, bool) {
	return runhost.session_public_list(root, request, a)
}

web_public_tree_confirmed :: proc(ctx: rawptr, root: string, id: u64, limit: int, a: mem.Allocator) -> runhost.Public_Tree {
	return runhost.session_public_tree(root, id, limit, a)
}

web_session_reads_native :: proc() -> Web_Session_Reads {
	return {
		directory = directory_read_confirmed,
		snapshot  = snapshot_read_confirmed,
		activity  = activity_read_confirmed,
		family    = web_family_read_confirmed,
		session   = web_public_session_confirmed,
		list      = web_public_list_confirmed,
		tree      = web_public_tree_confirmed,
	}
}

// Keep at a stable address while registered.
Web_Sessions :: struct {
	root:          string, // borrowed launch operand
	reads:         Web_Session_Reads,
	list_args:     [3]gql.Input_Field,
	id_args:       [1]gql.Input_Field,
	progress_args: [2]gql.Input_Field,
	queries:       [4]webdispatch.Root,
}

@(private = "file")
web_sessions_granted :: proc(ctx: rawptr) -> bool {
	return (cast(^Web_Sessions)ctx).root != ""
}

web_sessions_init :: proc(w: ^Web_Sessions, root: string, reads: Web_Session_Reads) -> bool {
	PROGRESS_FIELD :: "sessionProgress"
	INCLUDE_CHILDREN :: "includeChildren"
	w^ = {}
	if !runhost.root_spelling_ok(root) || reads.directory == nil || reads.snapshot == nil ||
	   reads.activity == nil || reads.family == nil {
		return false
	}
	w.root, w.reads = root, reads
	w.list_args = {
		{name = "workflow", type = gql.ty("String")},
		{name = "status", type = gql.ty("String")},
		{name = "limit", type = gql.ty("Int")},
	}
	w.id_args = {{name = "sessionId", type = gql.ty_nn("String")}}
	w.progress_args = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = INCLUDE_CHILDREN, type = gql.ty_nn("Boolean"), default = gql.v_bool(false), has_default = true},
	}
	roots := [4]gql.Root {
		{name = DIRECTORY_ROOT_FIELD, args = w.list_args[:], resolve = web_session_list},
		{name = "workflowSession", args = w.id_args[:], resolve = web_session_snapshot},
		{name = PROGRESS_FIELD, args = w.progress_args[:], resolve = web_session_progress},
		{name = "sessionHealth", args = w.id_args[:], resolve = web_session_health},
	}
	for root_field, i in roots {
		w.queries[i] = {root = root_field, scope = .Read, granted = web_sessions_granted}
		w.queries[i].root.result = gql.ty_nn("JSON")
		if root_field.name == PROGRESS_FIELD {
			w.queries[i].result_depth = gql.Root_Result_Depth{
				field    = root_field.name,
				argument = INCLUDE_CHILDREN,
				depth    = WEB_PROGRESS_RESULT_DEPTH,
			}
		}
	}
	return true
}

web_sessions_domain :: proc(w: ^Web_Sessions) -> webdispatch.Domain {
	return {key = "workflowSessions", ctx = w, limits = runtime_limits(), queries = w.queries[:]}
}

// Absence in a valid store is the one disclosed failure. Every other failure
// stays a plain resolver error.
@(private = "file")
web_session_missing :: proc(principal: rawptr) {
	allocator := webdispatch.failure_allocator(principal)
	body, err := make([]u8, len(ACTIVITY_NOT_FOUND), allocator)
	if err != nil { return }
	copy(body, ACTIVITY_NOT_FOUND)
	webdispatch.fail(principal, {body = body, outcome = .Failed, code = .Resolver})
}

@(private = "file")
web_session_id :: proc(args: gql.Value) -> (u64, bool) {
	value, found := gql.value_get(args, "sessionId")
	if !found || value.kind != .String { return 0, false }
	id, ok := runhost.canonical_run_id(value.s)
	return id, ok && id != 0
}

// The public list arguments. The legacy status grammar is wider than the
// one-shot grammar. The strings are borrowed for the resolver call.
web_list_request :: proc(args: gql.Value) -> (request: ps.List_Request, ok: bool) {
	request = {limit = sd.DEFAULT_LIMIT}
	if args.kind != .Object { return request, args.kind == .Absent || args.kind == .Null }
	for f in args.fields {
		if f.value.kind == .Null || f.value.kind == .Absent { continue }
		switch f.name {
		case "workflow":
			if f.value.kind != .String || !sd.workflow_ok(f.value.s) { return {}, false }
			request.workflow = f.value.s
		case "status":
			if f.value.kind != .String { return {}, false }
			filter, known := ps.filter_parse(f.value.s)
			if !known { return {}, false }
			request.filter = filter
		case "limit":
			if f.value.kind != .Int || f.value.i < 0 || f.value.i > sd.MAX_PAGE { return {}, false }
			request.limit = int(f.value.i)
		case:
			return {}, false
		}
	}
	return request, true
}

// Copy text into the request arena. Empty means null.
@(private = "file")
web_text :: proc(text: string, arena: mem.Allocator) -> (gql.Value, bool) {
	if text == "" { return gql.v_null(), true }
	copied, err := strings.clone(text, arena)
	if err != nil { return {}, false }
	return gql.v_str(copied), true
}

// A nonzero number as canonical decimal text. Zero means null.
@(private = "file")
web_id :: proc(id: u64, arena: mem.Allocator) -> (gql.Value, bool) {
	if id == 0 { return gql.v_null(), true }
	text, ok := runtime_decimal(id, arena)
	if !ok { return {}, false }
	return gql.v_str(text), true
}

@(private = "file")
web_decimal :: proc(v: u64, arena: mem.Allocator) -> (gql.Value, bool) {
	text, ok := runtime_decimal(v, arena)
	if !ok { return {}, false }
	return gql.v_str(text), true
}

@(private = "file")
web_object :: proc(fields: []gql.Field_Value, arena: mem.Allocator) -> (gql.Value, bool) {
	owned, err := make([]gql.Field_Value, len(fields), arena)
	if err != nil { return {}, false }
	copy(owned, fields)
	return gql.v_obj(owned), true
}

web_public_page_project :: proc(page: ^ps.Page, arena: mem.Allocator) -> (gql.Value, bool) {
	items, err := make([]gql.Value, page.count, arena)
	if err != nil { return {}, false }
	for i in 0 ..< page.count {
		row := &page.items[i]
		id, id_ok := web_decimal(row.run_id, arena)
		workflow, workflow_ok := web_text(string(row.workflow[:row.workflow_len]), arena)
		if !id_ok || !workflow_ok { return {}, false }
		value, ok := web_object({
			{name = "sessionId", value = id},
			{name = "workflowId", value = workflow},
			{name = "status", value = gql.v_str(ps.status_name(row.status))},
		}, arena)
		if !ok { return {}, false }
		items[i] = value
	}
	return gql.v_list(items), true
}

@(private = "file")
web_executions :: proc(s: ^runhost.Public_Session, arena: mem.Allocator) -> (gql.Value, bool) {
	items, err := make([]gql.Value, len(s.executions), arena)
	if err != nil { return {}, false }
	for item, i in s.executions {
		serial, serial_ok := runtime_decimal(u64(item.serial), arena)
		attempt, attempt_ok := runtime_decimal(item.attempt, arena)
		if !serial_ok || !attempt_ok { return {}, false }
		key, key_err := strings.concatenate({"exec-", serial, "-", attempt}, arena)
		step, step_ok := web_text(item.step, arena)
		if key_err != nil || !step_ok { return {}, false }
		number, number_ok := web_decimal(item.attempt, arena)
		if !number_ok { return {}, false }
		value, ok := web_object({
			{name = "executionId", value = gql.v_str(key)},
			{name = "stepId", value = step},
			{name = "attempt", value = number},
			{name = "status", value = gql.v_str(ps.exec_status_name(item.status))},
		}, arena)
		if !ok { return {}, false }
		items[i] = value
	}
	return gql.v_list(items), true
}

// The full snapshot. Only safe durable scalars leave the store.
web_public_snapshot_project :: proc(s: ^runhost.Public_Session, arena: mem.Allocator) -> (gql.Value, bool) {
	status, known := ps.lifecycle_status({s.cause, s.revision, s.wait_pending})
	if !known { return {}, false }
	parent, parent_ok := web_id(s.parent, arena)
	root, root_ok := web_id(s.root, arena)
	id, id_ok := web_id(s.id, arena)
	workflow, workflow_ok := web_text(s.workflow_id, arena)
	failure, failure_ok := web_text(ps.failure_kind(s.cause), arena)
	current, current_ok := web_text(s.current_step, arena)
	revision, revision_ok := web_decimal(s.revision, arena)
	executions, executions_ok := web_executions(s, arena)
	start, start_ok := web_decimal(s.start_ms, arena)
	deadline, deadline_ok := web_decimal(s.deadline_ms, arena)
	if !parent_ok || !root_ok || !id_ok || !workflow_ok || !failure_ok || !current_ok || !revision_ok ||
	   !executions_ok || !start_ok || !deadline_ok {
		return {}, false
	}
	lineage, lineage_ok := web_id(s.lineage_revision, arena)
	if !lineage_ok { return {}, false }
	fields := [6]gql.Field_Value {
		{name = "revision", value = revision},
		{name = "effectiveStepBudget", value = gql.v_int(i64(s.step_limit))},
		{name = "startMs", value = start},
		{name = "deadlineMs", value = deadline},
		{name = "monitored", value = gql.v_bool(s.monitored)},
		{name = "lineageRevision", value = lineage},
	}
	// A run without a lineage has no lineageRevision key.
	count := 6 if s.lineage_revision != 0 else 5
	metadata, metadata_ok := web_object(fields[:count], arena)
	if !metadata_ok { return {}, false }
	return web_object({
		{name = "parentSessionId", value = parent},
		{name = "rootSessionId", value = root},
		{name = "sessionId", value = id},
		{name = "workflowId", value = workflow},
		{name = "status", value = gql.v_str(ps.status_name(status))},
		{name = "failureKind", value = failure},
		{name = "currentStepId", value = current},
		{name = "revision", value = revision},
		{name = "executions", value = executions},
		{name = "metadata", value = metadata},
	}, arena)
}

// The activity of one confirmed public session. A monitored run must be read
// at the same revision. An unmonitored run has no engine and no event age.
@(private = "file")
web_public_report :: proc(w: ^Web_Sessions, s: ^runhost.Public_Session) -> (runhost.Activity_Report, bool) {
	if !s.monitored {
		return {view = {id = s.id, revision = s.revision}, code = .Ok}, true
	}
	report := w.reads.activity(w.reads.ctx, w.root, s.id)
	return report, report.code == .Ok && report.view.id == s.id && report.view.revision == s.revision
}

// The 18 compatibility keys in their canonical order.
web_public_progress_project :: proc(s: ^runhost.Public_Session, report: runhost.Activity_Report, arena: mem.Allocator) -> (gql.Value, bool) {
	status, known := ps.lifecycle_status({s.cause, s.revision, s.wait_pending})
	if !known { return {}, false }
	view := report.view
	view.terminal = ps.cause_name(s.cause)
	value, projected := progress_project(.Compatibility, view, {report.age_known, report.age_ms}, arena)
	if !projected || len(value.fields) != len(progress_keys) { return {}, false }
	parent, parent_ok := web_id(s.parent, arena)
	workflow, workflow_ok := web_text(s.workflow_id, arena)
	failure, failure_ok := web_text(ps.failure_kind(s.cause), arena)
	current, current_ok := web_text(s.current_step, arena)
	if !parent_ok || !workflow_ok || !failure_ok || !current_ok { return {}, false }
	for &field in value.fields {
		switch field.name {
		case "status": field.value = gql.v_str(ps.status_name(status))
		case "parentSessionId": field.value = parent
		case "workflowId": field.value = workflow
		case "failureKind": field.value = failure
		case "currentStep": field.value = current
		case "newExecutionCount": field.value = gql.v_int(i64(len(s.executions)))
		case "effectiveStepBudget": if s.step_limit > 0 { field.value = gql.v_int(i64(s.step_limit)) }
		case "gateVisitCounts": field.value = gql.v_obj(nil)
		}
	}
	return value, true
}

// `fields` plus the rollup keys.
@(private = "file")
web_extend :: proc(value: gql.Value, extra: []gql.Field_Value, arena: mem.Allocator) -> (gql.Value, bool) {
	fields, err := make([]gql.Field_Value, len(value.fields) + len(extra), arena)
	if err != nil { return {}, false }
	at := copy(fields, value.fields)
	copy(fields[at:], extra)
	return gql.v_obj(fields), true
}

@(private = "file")
web_tree_digest :: proc(w: ^Web_Sessions, s: ^runhost.Public_Session, arena: mem.Allocator) -> (gql.Value, bool) {
	report, read := web_public_report(w, s)
	if !read { return {}, false }
	return web_public_progress_project(s, report, arena)
}

// The children of one visited node, in traversal order.
@(private = "file")
web_tree_children :: proc(w: ^Web_Sessions, tree: ^runhost.Public_Tree, above: int, arena: mem.Allocator) -> (gql.Value, bool) {
	count := 0
	for entry in tree.entries {
		if entry.above == above { count += 1 }
	}
	items, err := make([]gql.Value, count, arena)
	if err != nil { return {}, false }
	at := 0
	for entry, i in tree.entries {
		if entry.above != above { continue }
		digest, digest_ok := web_tree_digest(w, &tree.sessions[i], arena)
		children, children_ok := web_tree_children(w, tree, i, arena)
		if !digest_ok || !children_ok { return {}, false }
		node, node_ok := web_object({
			{name = "digest", value = digest},
			{name = "children", value = children},
			{name = "truncatedChildren", value = gql.v_bool(entry.truncated_children)},
		}, arena)
		if !node_ok { return {}, false }
		items[at] = node
		at += 1
	}
	return gql.v_list(items), true
}

@(private = "file")
web_session_list :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	w := cast(^Web_Sessions)ctx
	if w.reads.list != nil {
		request, decoded := web_list_request(args)
		if !decoded || !webdispatch.enter(principal) { return {}, .Failed }
		page, read := w.reads.list(w.reads.ctx, w.root, request, context.allocator)
		if !read { return {}, .Failed }
		value, projected := web_public_page_project(&page, arena)
		return value, .None if projected else .Failed
	}
	request, decoded := directory_query_request(args)
	if !decoded || !webdispatch.enter(principal) { return {}, .Failed }
	page, read := w.reads.directory(w.reads.ctx, w.root, request)
	if !read { return {}, .Failed }
	value, projected := directory_project(&page, arena)
	return value, .None if projected else .Failed
}

@(private = "file")
web_session_snapshot :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	w := cast(^Web_Sessions)ctx
	id, decoded := web_session_id(args)
	if !decoded || !webdispatch.enter(principal) { return {}, .Failed }
	if w.reads.session != nil {
		session := w.reads.session(w.reads.ctx, w.root, id, context.allocator)
		defer runhost.public_session_release(&session)
		if session.outcome == .Missing {
			web_session_missing(principal)
			return {}, .Failed
		}
		if session.outcome != .Confirmed || session.id != id { return {}, .Failed }
		if !session.family {
			value, projected := web_public_snapshot_project(&session, arena)
			return value, .None if projected else .Failed
		}
	}
	read := w.reads.snapshot(w.reads.ctx, w.root, id)
	if read.outcome == .Missing {
		web_session_missing(principal)
		return {}, .Failed
	}
	if read.outcome != .Confirmed || read.id != id { return {}, .Failed }
	value, projected := snapshot_project(read, arena)
	return value, .None if projected else .Failed
}

// One confirmed report of the requested run, or a failure.
@(private = "file")
web_session_report :: proc(w: ^Web_Sessions, principal: rawptr, id: u64) -> (runhost.Activity_Report, bool) {
	report := w.reads.activity(w.reads.ctx, w.root, id)
	if report.code != .Ok {
		if report.absent { web_session_missing(principal) }
		return {}, false
	}
	return report, report.view.id == id
}

@(private = "file")
web_session_health :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	w := cast(^Web_Sessions)ctx
	id, decoded := web_session_id(args)
	if !decoded || !webdispatch.enter(principal) { return {}, .Failed }
	if w.reads.session != nil {
		session := w.reads.session(w.reads.ctx, w.root, id, context.allocator)
		defer runhost.public_session_release(&session)
		if session.outcome == .Missing {
			web_session_missing(principal)
			return {}, .Failed
		}
		if session.outcome != .Confirmed || session.id != id { return {}, .Failed }
		// An unmonitored run keeps the earlier public health refusal of the
		// base read below, which the dispatch gate pins.
		if !session.family && session.monitored {
			report, read := web_public_report(w, &session)
			if !read { return {}, .Failed }
			value, projected := activity_project_health(report, arena)
			progress, progress_ok := web_public_progress_project(&session, report, arena)
			if !projected || !progress_ok || len(value.fields) != 3 { return {}, .Failed }
			value.fields[2].value = progress
			return value, .None
		}
	}
	report, read := web_session_report(w, principal, id)
	if !read { return {}, .Failed }
	value, projected := activity_project_health(report, arena)
	return value, .None if projected else .Failed
}

@(private = "file")
web_session_progress :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	w := cast(^Web_Sessions)ctx
	id, decoded := web_session_id(args)
	children, found := gql.value_get(args, "includeChildren")
	if !decoded || !found || children.kind != .Bool || !webdispatch.enter(principal) { return {}, .Failed }
	if w.reads.session != nil && (!children.b || w.reads.tree != nil) {
		session := w.reads.session(w.reads.ctx, w.root, id, context.allocator)
		defer runhost.public_session_release(&session)
		if session.outcome == .Missing {
			web_session_missing(principal)
			return {}, .Failed
		}
		if session.outcome != .Confirmed || session.id != id { return {}, .Failed }
		if !session.family {
			if !children.b {
				value, projected := web_tree_digest(w, &session, arena)
				return value, .None if projected else .Failed
			}
			tree := w.reads.tree(w.reads.ctx, w.root, id, ps.ROLLUP_DEFAULT_LIMIT, context.allocator)
			defer runhost.public_tree_release(&tree)
			// The tree is one consistent read, so the root comes from it.
			if tree.outcome != .Confirmed || len(tree.entries) == 0 || tree.entries[0].id != id {
				return {}, .Failed
			}
			digest, digest_ok := web_tree_digest(w, &tree.sessions[0], arena)
			list, list_ok := web_tree_children(w, &tree, 0, arena)
			if !digest_ok || !list_ok { return {}, .Failed }
			value, projected := web_extend(digest, {
				{name = "children", value = list},
				{name = "truncated", value = gql.v_bool(tree.truncated)},
			}, arena)
			return value, .None if projected else .Failed
		}
	}
	report, read := web_session_report(w, principal, id)
	if !read { return {}, .Failed }
	value, projected := activity_project_progress(report, arena)
	if !projected { return {}, .Failed }
	if !children.b { return value, .None }
	family, code := w.reads.family(w.reads.ctx, w.root, id)
	if code != .Ok || family.id != id || family.family || family.has_child { return {}, .Failed }
	extended, ok := web_extend(value, {
		{name = "children", value = gql.v_list(nil)},
		{name = "truncated", value = gql.v_bool(false)},
	}, arena)
	return extended, .None if ok else .Failed
}
