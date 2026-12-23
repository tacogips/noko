package consolegraphql

// The reusable console queries: typed descriptors, argument decoding,
// authorization and the one projector. The host supplies the principal and a
// typed read. No CLI, storage or controller package is imported.
// (docs/migration/noko-graphql-console-inventory.md)

import "core:mem"
import cv "../consoleview"
import gql "../../vendor/odin-graphql/graphql"

INSTANCES_FIELD :: "consoleInstances"
INSTANCE_FIELD :: "consoleInstance"
OVERVIEW_FIELD :: "opsOverview"

ARG_IDENTITY :: "identity"
ARG_AFTER :: "after"
ARG_LIMIT :: "limit"

TYPE_COUNT :: 11
QUERY_COUNT :: 3

@(private)
V1_INSTANCE_FIELDS :: 16
@(private)
V2_INSTANCE_FIELDS :: 18
@(private)
V1_LIST_FIELDS :: 3
@(private)
V2_LIST_FIELDS :: 4

// V1 is the single parent supplied instance. V2 is the durable inventory and
// adds partition scopes and list paging.
Version :: enum u8 {
	V1,
	V2,
}

Query :: enum u8 {
	Instances,
	Instance,
	Overview,
}

Request :: struct {
	query:     Query,
	identity:  string,
	after:     string,
	has_after: bool,
	limit:     int,
}

Instance_View :: struct {
	definition:            cv.Definition,
	metadata:              cv.Metadata,
	observed:              cv.Observed,
	scope, workflow_scope: string,
}

Run_View :: struct {
	run:     cv.Run,
	session: u64,
}

// One accepted observation. For the detail query items holds at most one entry.
View :: struct {
	profile:             string,
	revision:            i64,
	items:               []Instance_View,
	has_more:            bool,
	workflows:           []cv.Workflow,
	runs:                []Run_View,
	workflows_truncated: bool,
	runs_truncated:      bool,
}

// The borrowed host of one mount.
Host :: struct {
	version:   Version,
	ctx:       rawptr,
	// The only principal that may read.
	principal: proc(ctx: rawptr) -> rawptr,
	granted:   proc(ctx: rawptr) -> bool,
	// Record the authorization outcome and return the decision.
	check:     proc(ctx: rawptr, allowed: bool) -> gql.Decision,
	dispatch:  proc(ctx: rawptr) -> bool,
	read:      proc(ctx: rawptr, request: Request, arena: mem.Allocator) -> (View, bool),
	// Release or discard the read. False discards the result.
	done:      proc(ctx: rawptr, ok: bool) -> bool,
}

// Fixed caller owned storage. Keep it at one address while mounted.
Schema :: struct {
	env_fields:        [3]gql.Field_Def,
	required_fields:   [2]gql.Field_Def,
	instance_fields:   [V2_INSTANCE_FIELDS]gql.Field_Def,
	list_fields:       [V2_LIST_FIELDS]gql.Field_Def,
	item_fields:       [3]gql.Field_Def,
	transition_fields: [3]gql.Field_Def,
	step_fields:       [4]gql.Field_Def,
	node_fields:       [4]gql.Field_Def,
	workflow_fields:   [10]gql.Field_Def,
	run_fields:        [7]gql.Field_Def,
	overview_fields:   [7]gql.Field_Def,
	identity_args:     [1]gql.Input_Field,
	list_args:         [2]gql.Input_Field,
	types:             [TYPE_COUNT]gql.Type_Def,
	queries:           [QUERY_COUNT]gql.Root,
}

schema :: proc(s: ^Schema) -> gql.Schema {
	return {types = s.types[:], queries = s.queries[:]}
}

schema_init :: proc(s: ^Schema, version: Version, resolver: gql.Resolve_Proc) {
	str, opt := gql.ty_nn("String"), gql.ty("String")
	num, truth := gql.ty_nn("Int"), gql.ty_nn("Boolean")
	v2 := version == .V2
	s.env_fields = {{name = "name", type = str}, {name = "isSet", type = truth}, {name = "masked", type = str}}
	s.required_fields = {{name = "name", type = str}, {name = "present", type = gql.ty("Boolean")}}
	s.instance_fields = {
		{name = "id", type = str},
		{name = "workflowId", type = str},
		{name = "sourceId", type = opt},
		{name = "sourceKind", type = opt},
		{name = "isDefault", type = gql.ty("Boolean")},
		{name = "enabledAtLaunch", type = gql.ty("Boolean")},
		{name = "name", type = opt},
		{name = "status", type = str},
		{name = "statusDetail", type = str},
		{name = "active", type = truth},
		{name = "generation", type = opt},
		{name = "admissionOpen", type = gql.ty("Boolean")},
		{name = "running", type = num},
		{name = "queued", type = num},
		{name = "environmentVariables", type = gql.ty_nn_list_nn_items("ConsoleEnvironmentVariable")},
		{name = "requiredEnvironment", type = gql.ty_nn_list_nn_items("ConsoleRequiredEnvironment")},
		{name = "scope", type = str},
		{name = "workflowScope", type = str},
	}
	s.list_fields = {
		{name = "profile", type = str},
		{name = "revision", type = num},
		{name = "items", type = gql.ty_nn_list_nn_items("ConsoleInstance")},
		{name = "hasMore", type = truth},
	}
	s.item_fields = {{name = "profile", type = str}, {name = "revision", type = num}, {name = "item", type = gql.ty("ConsoleInstance")}}
	s.transition_fields = {{name = "toStepId", type = str}, {name = "label", type = opt}, {name = "fanoutJoinStepId", type = opt}}
	s.step_fields = {
		{name = "id", type = str},
		{name = "nodeId", type = str},
		{name = "role", type = opt},
		{name = "transitions", type = gql.ty_nn_list_nn_items("OpsOverviewTransition")},
	}
	s.node_fields = {{name = "id", type = str}, {name = "kind", type = opt}, {name = "role", type = opt}, {name = "addon", type = opt}}
	s.workflow_fields = {
		{name = "sourceId", type = str},
		{name = "name", type = str},
		{name = "workflowId", type = str},
		{name = "scope", type = str},
		{name = "sourceKind", type = str},
		{name = "entryStepId", type = str},
		{name = "managerStepId", type = opt},
		{name = "steps", type = gql.ty_nn_list_nn_items("OpsOverviewStep")},
		{name = "nodes", type = gql.ty_nn_list_nn_items("OpsOverviewNode")},
		{name = "stepsTruncated", type = truth},
	}
	s.run_fields = {
		{name = "instanceId", type = str},
		{name = "sessionId", type = str},
		{name = "workflowId", type = str},
		{name = "status", type = str},
		{name = "currentStepId", type = opt},
		{name = "activeStepIds", type = gql.ty_nn_list_nn_items("String")},
		{name = "updatedAt", type = str},
	}
	s.overview_fields = {
		{name = "profile", type = str},
		{name = "revision", type = num},
		{name = "instances", type = gql.ty_nn_list_nn_items("ConsoleInstance")},
		{name = "workflows", type = gql.ty_nn_list_nn_items("OpsOverviewWorkflow")},
		{name = "workflowsTruncated", type = truth},
		{name = "runs", type = gql.ty_nn_list_nn_items("OpsOverviewRun")},
		{name = "runsTruncated", type = truth},
	}
	s.identity_args = {{name = ARG_IDENTITY, type = str}}
	s.list_args = {{name = ARG_AFTER, type = opt}, {name = ARG_LIMIT, type = gql.ty("Int")}}
	instance_count := V2_INSTANCE_FIELDS if v2 else V1_INSTANCE_FIELDS
	list_count := V2_LIST_FIELDS if v2 else V1_LIST_FIELDS
	s.types = {
		{name = "ConsoleEnvironmentVariable", kind = .Object, fields = s.env_fields[:]},
		{name = "ConsoleRequiredEnvironment", kind = .Object, fields = s.required_fields[:]},
		{name = "ConsoleInstance", kind = .Object, fields = s.instance_fields[:instance_count]},
		{name = "ConsoleInstanceListPayload", kind = .Object, fields = s.list_fields[:list_count]},
		{name = "ConsoleInstancePayload", kind = .Object, fields = s.item_fields[:]},
		{name = "OpsOverviewTransition", kind = .Object, fields = s.transition_fields[:]},
		{name = "OpsOverviewStep", kind = .Object, fields = s.step_fields[:]},
		{name = "OpsOverviewNode", kind = .Object, fields = s.node_fields[:]},
		{name = "OpsOverviewWorkflow", kind = .Object, fields = s.workflow_fields[:]},
		{name = "OpsOverviewRun", kind = .Object, fields = s.run_fields[:]},
		{name = "OpsOverviewPayload", kind = .Object, fields = s.overview_fields[:]},
	}
	s.queries = {
		{name = INSTANCES_FIELD, result = gql.ty_nn("ConsoleInstanceListPayload"), resolve = resolver},
		{name = INSTANCE_FIELD, args = s.identity_args[:], result = gql.ty_nn("ConsoleInstancePayload"), resolve = resolver},
		{name = OVERVIEW_FIELD, result = gql.ty_nn("OpsOverviewPayload"), resolve = resolver},
	}
	if v2 { s.queries[0].args = s.list_args[:] }
}

// Mount the descriptors into a composed schema. Any name or capacity collision
// refuses before the destination changes.
register :: proc(s: ^Schema, types: []gql.Type_Def, type_count: ^int, queries: []gql.Root, query_count: ^int) -> bool {
	if type_count^ < 0 || query_count^ < 0 { return false }
	if len(types) - type_count^ < TYPE_COUNT || len(queries) - query_count^ < QUERY_COUNT { return false }
	for mine in s.types {
		for other in types[:type_count^] {
			if other.name == mine.name { return false }
		}
	}
	for mine in s.queries {
		for other in queries[:query_count^] {
			if other.name == mine.name { return false }
		}
	}
	type_count^ += copy(types[type_count^:], s.types[:])
	query_count^ += copy(queries[query_count^:], s.queries[:])
	return true
}

// Typed arguments of one query. Anything else is refused before dispatch.
decode :: proc(version: Version, field: string, args: gql.Value) -> (out: Request, ok: bool) {
	out.limit = cv.MAX_KEYS
	switch field {
	case INSTANCES_FIELD:
		out.query = .Instances
		if version == .V1 { return out, len(args.fields) == 0 }
		for f in args.fields {
			if f.value.kind == .Null && (f.name == ARG_AFTER || f.name == ARG_LIMIT) { continue }
			switch {
			case f.name == ARG_AFTER && f.value.kind == .String && cv.id_ok(f.value.s):
				out.after, out.has_after = f.value.s, true
			case f.name == ARG_LIMIT && f.value.kind == .Int && cv.page_limit_ok(f.value.i):
				out.limit = int(f.value.i)
			case:
				return {}, false
			}
		}
		return out, true
	case INSTANCE_FIELD:
		out.query = .Instance
		identity, found := gql.value_get(args, ARG_IDENTITY)
		if !found || len(args.fields) != 1 || identity.kind != .String { return {}, false }
		out.identity = identity.s
		return out, true
	case OVERVIEW_FIELD:
		out.query = .Overview
		return out, len(args.fields) == 0
	}
	return {}, false
}

authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	h := cast(^Host)host
	if h == nil { return .Deny }
	_, decoded := decode(h.version, field, args)
	allowed := principal != nil && principal == h.principal(h.ctx) && kind == .Query && decoded && h.granted(h.ctx)
	return h.check(h.ctx, allowed)
}

resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	h := cast(^Host)host
	if h == nil || authorize(host, principal, kind, field, args) != .Allow { return {}, .Failed }
	request, decoded := decode(h.version, field, args)
	if !decoded || !h.dispatch(h.ctx) { return {}, .Failed }
	view, ok := h.read(h.ctx, request, arena)
	value: gql.Value
	if ok { value, ok = project(h.version, request, view, arena) }
	if !h.done(h.ctx, ok) || !ok { return {}, .Failed }
	return value, .None
}

// ---------------------------------------------------------------- projection

@(private)
Build :: struct {
	version: Version,
	arena:   mem.Allocator,
	failed:  bool,
}

@(private)
obj_of :: proc(b: ^Build, fields: []gql.Field_Value) -> gql.Value {
	out, err := make([]gql.Field_Value, len(fields), b.arena)
	if err != nil {
		b.failed = true
		return gql.v_null()
	}
	copy(out, fields)
	return gql.v_obj(out)
}

@(private)
obj :: proc(b: ^Build, fields: ..gql.Field_Value) -> gql.Value {
	return obj_of(b, fields)
}

@(private)
list :: proc(b: ^Build, n: int) -> []gql.Value {
	out, err := make([]gql.Value, n, b.arena)
	if err != nil { b.failed = true }
	return out
}

@(private)
optional :: proc(s: string) -> gql.Value {
	return gql.v_null() if s == "" else gql.v_str(s)
}

@(private)
decimal :: proc(b: ^Build, v: u64) -> gql.Value {
	digits: [20]u8
	i := len(digits)
	x := v
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	out, err := make([]u8, len(digits) - i, b.arena)
	if err != nil {
		b.failed = true
		return gql.v_null()
	}
	copy(out, digits[i:])
	return gql.v_str(string(out))
}

@(private)
project_instance :: proc(b: ^Build, view: Instance_View) -> gql.Value {
	d, m, seen := view.definition, view.metadata, view.observed
	env_store: [cv.MAX_ENV]string
	names := cv.sorted_names(d.env, &env_store)
	env := list(b, len(names))
	required := list(b, len(d.required))
	if b.failed { return gql.v_null() }
	for name, i in names {
		env[i] = obj(b, {"name", gql.v_str(name)}, {"isSet", gql.v_bool(true)}, {"masked", gql.v_str(cv.MASK)})
	}
	for name, i in d.required {
		present := gql.v_bool(true) if cv.configured(d, name) else gql.v_null()
		required[i] = obj(b, {"name", gql.v_str(name)}, {"present", present})
	}
	generation, open := gql.v_null(), gql.v_null()
	if seen.active {
		generation = decimal(b, seen.generation)
		open = gql.v_bool(seen.admission_open)
	}
	fields := [V2_INSTANCE_FIELDS]gql.Field_Value{
		{"id", gql.v_str(d.id)},
		{"workflowId", gql.v_str(d.workflow_id)},
		{"sourceId", optional(d.source_id)},
		{"sourceKind", gql.v_str(cv.source_kind_name(m.kind))},
		{"isDefault", gql.v_bool(m.is_default)},
		{"enabledAtLaunch", gql.v_bool(m.enabled_at_launch)},
		{"name", optional(d.name)},
		{"status", gql.v_str(seen.status)},
		{"statusDetail", gql.v_str(seen.detail)},
		{"active", gql.v_bool(seen.active)},
		{"generation", generation},
		{"admissionOpen", open},
		{"running", gql.v_int(i64(seen.running))},
		{"queued", gql.v_int(i64(seen.queued))},
		{"environmentVariables", gql.v_list(env)},
		{"requiredEnvironment", gql.v_list(required)},
		{"scope", gql.v_str(view.scope)},
		{"workflowScope", gql.v_str(view.workflow_scope)},
	}
	return obj_of(b, fields[:V2_INSTANCE_FIELDS if b.version == .V2 else V1_INSTANCE_FIELDS])
}

@(private)
project_workflow :: proc(b: ^Build, w: cv.Workflow) -> gql.Value {
	steps := list(b, len(w.steps))
	nodes := list(b, len(w.nodes))
	if b.failed { return gql.v_null() }
	for s, i in w.steps {
		count := 0
		for t in w.transitions {
			if t.from == s.id { count += 1 }
		}
		transitions := list(b, count)
		if b.failed { return gql.v_null() }
		at := 0
		for t in w.transitions {
			if t.from != s.id { continue }
			transitions[at] = obj(b, {"toStepId", gql.v_str(t.to)}, {"label", optional(t.label)}, {"fanoutJoinStepId", optional(t.join)})
			at += 1
		}
		steps[i] = obj(b, {"id", gql.v_str(s.id)}, {"nodeId", gql.v_str(s.node_id)}, {"role", optional(s.role)}, {"transitions", gql.v_list(transitions)})
	}
	for n, i in w.nodes {
		nodes[i] = obj(b, {"id", gql.v_str(n.id)}, {"kind", optional(n.kind)}, {"role", optional(n.role)}, {"addon", optional(n.addon)})
	}
	return obj(b,
		{"sourceId", gql.v_str(w.source_id)},
		{"name", gql.v_str(w.name)},
		{"workflowId", gql.v_str(w.workflow_id)},
		{"scope", gql.v_str(w.scope)},
		{"sourceKind", gql.v_str(w.source_kind)},
		{"entryStepId", gql.v_str(w.entry)},
		{"managerStepId", optional(w.manager)},
		{"steps", gql.v_list(steps)},
		{"nodes", gql.v_list(nodes)},
		{"stepsTruncated", gql.v_bool(w.steps_truncated)},
	)
}

@(private)
project_run :: proc(b: ^Build, view: Run_View) -> gql.Value {
	r := view.run
	active := list(b, len(r.active))
	if b.failed { return gql.v_null() }
	for id, i in r.active { active[i] = gql.v_str(id) }
	return obj(b,
		{"instanceId", gql.v_str(r.instance)},
		{"sessionId", decimal(b, view.session)},
		{"workflowId", gql.v_str(r.workflow)},
		{"status", gql.v_str(r.status)},
		{"currentStepId", optional(r.current)},
		{"activeStepIds", gql.v_list(active)},
		{"updatedAt", gql.v_str(r.updated_at)},
	)
}

// Strings of the value move into the arena, so no response borrows host
// storage. Field names are static.
@(private)
own :: proc(b: ^Build, value: gql.Value) -> gql.Value {
	out := value
	#partial switch value.kind {
	case .String:
		bytes, err := make([]u8, len(value.s), b.arena)
		if err != nil {
			b.failed = true
			return gql.v_null()
		}
		copy(bytes, value.s)
		out.s = string(bytes)
	case .List:
		for item, i in value.items { value.items[i] = own(b, item) }
	case .Object:
		for f, i in value.fields { value.fields[i].value = own(b, f.value) }
	}
	return out
}

// Copy one accepted view into the request arena.
project :: proc(version: Version, request: Request, view: View, arena: mem.Allocator) -> (gql.Value, bool) {
	b := Build{version = version, arena = arena}
	value := build(&b, request, view)
	if b.failed { return {}, false }
	value = own(&b, value)
	return value, !b.failed
}

@(private)
build :: proc(b: ^Build, request: Request, view: View) -> gql.Value {
	version := b.version
	profile := gql.v_str(view.profile)
	revision := gql.v_int(view.revision)
	if request.query == .Instance {
		item := gql.v_null()
		if len(view.items) == 1 { item = project_instance(b, view.items[0]) }
		return obj(b, {"profile", profile}, {"revision", revision}, {"item", item})
	}
	items := list(b, len(view.items))
	if b.failed { return gql.v_null() }
	for item, i in view.items { items[i] = project_instance(b, item) }
	if request.query == .Instances {
		fields := [V2_LIST_FIELDS]gql.Field_Value{
			{"profile", profile},
			{"revision", revision},
			{"items", gql.v_list(items)},
			{"hasMore", gql.v_bool(view.has_more)},
		}
		return obj_of(b, fields[:V2_LIST_FIELDS if version == .V2 else V1_LIST_FIELDS])
	}
	workflows := list(b, len(view.workflows))
	runs := list(b, len(view.runs))
	if b.failed { return gql.v_null() }
	for w, i in view.workflows { workflows[i] = project_workflow(b, w) }
	for r, i in view.runs { runs[i] = project_run(b, r) }
	return obj(b,
		{"profile", profile},
		{"revision", revision},
		{"instances", gql.v_list(items)},
		{"workflows", gql.v_list(workflows)},
		{"workflowsTruncated", gql.v_bool(view.workflows_truncated)},
		{"runs", gql.v_list(runs)},
		{"runsTruncated", gql.v_bool(view.runs_truncated)},
	)
}
