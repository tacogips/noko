#+build darwin
package main

// The GraphQL side of `noko instance serve`. It mounts typed resolvers over the
// one domain operation of odin/instances and reuses the single-request loopback
// transport of oneshot_darwin.odin. The whole request is first executed against
// a probe that returns the largest possible answer and touches no store or
// file. Only an accepted probe is followed by the one real dispatch.

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"
import flowapi "../../flowapi"
import ins "../../instances"
import d "../../instances/decision"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

Instance_Mode :: enum u8 {
	Read,
	Write,
}

// The domain call, injected so tests can count it.
Instance_Execute_Proc :: #type proc(target: ins.Target, op: ins.Operation, allocator: mem.Allocator) -> ins.Result

// Keep this storage at a stable address until the mounted server is unused.
Instance_Schema :: struct {
	// Argument storage of the launch-selected historical JSON schema.
	old_list_args:   [3]gql.Input_Field,
	old_show_args:   [3]gql.Input_Field,
	old_input_args:  [1]gql.Input_Field,
	old_remove_args: [4]gql.Input_Field,
	row_fields:     [10]gql.Field_Def,
	list_fields:    [2]gql.Field_Def,
	removal_fields: [3]gql.Field_Def,
	types:          [3]gql.Type_Def,
	show_args:      [1]gql.Input_Field,
	list_args:      [3]gql.Input_Field,
	create_args:    [4]gql.Input_Field,
	update_args:    [3]gql.Input_Field,
	remove_args:    [2]gql.Input_Field,
	queries:        [2]gql.Root,
	mutations:      [3]gql.Root,
	schema:         gql.Schema,
}

// The launch tuple is immutable. Strings borrow argv for the whole run.
Instance_Server :: struct {
	session:          rs.Runtime_Session,
	schema:           Instance_Schema,
	principal:        u8, // its address is the one principal of this host
	target:           ins.Target,
	mode:             Instance_Mode,
	definition:       string,
	historical:       bool,
	grant:            d.Grant, // launch data, without a catalog unless set
	run:             Instance_Execute_Proc,
	probing:          bool,
	failure:          ins.Error,
	failure_revision: u64,
	calls:            int, // domain entries started
}

instance_execute_native :: proc(target: ins.Target, op: ins.Operation, allocator: mem.Allocator) -> ins.Result {
	return ins.execute(target, op, allocator)
}

instance_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

instance_principal :: proc(server: ^Instance_Server) -> rawptr {
	return rawptr(&server.principal)
}

@(private = "file")
instance_schema_init :: proc(server: ^Instance_Server) {
	s := &server.schema
	s^ = {}
	s.row_fields = {
		{name = "identity", type = gql.ty_nn("String")},
		{name = "profile", type = gql.ty_nn("String")},
		{name = "scope", type = gql.ty_nn("String")},
		{name = "workflowId", type = gql.ty_nn("String")},
		{name = "workflowScope", type = gql.ty_nn("String")},
		{name = "displayName", type = gql.ty_nn("String")},
		{name = "workflowRevision", type = gql.ty_nn("String")},
		{name = "planInstance", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "environmentVariables", type = gql.ty_nn_list_nn_items("String")},
	}
	s.list_fields = {
		{name = "instances", type = gql.ty_nn_list_nn_items("WorkflowInstance")},
		{name = "hasMore", type = gql.ty_nn("Boolean")},
	}
	s.removal_fields = {
		{name = "identity", type = gql.ty_nn("String")},
		{name = "removed", type = gql.ty_nn("Boolean")},
		{name = "revision", type = gql.ty_nn("String")},
	}
	s.types = {
		{name = "WorkflowInstance", kind = .Object, fields = s.row_fields[:]},
		{name = "WorkflowInstanceList", kind = .Object, fields = s.list_fields[:]},
		{name = "WorkflowInstanceRemoval", kind = .Object, fields = s.removal_fields[:]},
	}
	text := gql.ty_nn("String")
	s.show_args = {{name = "identity", type = text}}
	s.list_args = {{name = "workflow", type = gql.ty("String")}, {name = "after", type = gql.ty("String")}, {name = "limit", type = gql.ty("Int")}}
	s.create_args = {{name = "identity", type = text}, {name = "workflow", type = text}, {name = "displayName", type = text}, {name = "ifRevision", type = text}}
	s.update_args = {{name = "identity", type = text}, {name = "displayName", type = text}, {name = "ifRevision", type = text}}
	s.remove_args = {{name = "identity", type = text}, {name = "ifRevision", type = text}}
	s.queries = {
		{name = "workflowInstance", args = s.show_args[:], result = gql.ty_nn("WorkflowInstance"), resolve = instance_resolve},
		{name = "workflowInstances", args = s.list_args[:], result = gql.ty_nn("WorkflowInstanceList"), resolve = instance_resolve},
	}
	s.mutations = {
		{name = "updateWorkflowInstance", args = s.update_args[:], result = gql.ty_nn("WorkflowInstance"), resolve = instance_resolve},
		{name = "deleteWorkflowInstance", args = s.remove_args[:], result = gql.ty_nn("WorkflowInstanceRemoval"), resolve = instance_resolve},
		{name = "createWorkflowInstance", args = s.create_args[:], result = gql.ty_nn("WorkflowInstance"), resolve = instance_resolve},
	}
	if server.historical {
		optional := gql.ty("String")
		s.old_list_args = {{name = "scope", type = optional}, {name = "workflow", type = optional}, {name = "workflowScope", type = optional}}
		s.old_show_args = {{name = "identity", type = text}, {name = "scope", type = optional}, {name = "workflowScope", type = optional}}
		s.old_input_args = {{name = "input", type = gql.ty_nn("JSON")}}
		// ifRevision is nullable so an old client fails with a domain reason.
		s.old_remove_args = {{name = "identity", type = text}, {name = "scope", type = optional}, {name = "workflowScope", type = optional}, {name = "ifRevision", type = optional}}
		s.queries[0].args, s.queries[1].args = s.old_show_args[:], s.old_list_args[:]
		s.mutations[0].args, s.mutations[1].args, s.mutations[2].args = s.old_input_args[:], s.old_remove_args[:], s.old_input_args[:]
		for &root in s.queries { root.result = gql.ty_nn("JSON") }
		for &root in s.mutations { root.result = gql.ty_nn("JSON") }
	}
	// Create is mounted only when the operator chose a definition.
	mounted := 3 if server.definition != "" else 2
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:mounted]}
}

instance_server_init :: proc(server: ^Instance_Server, target: ins.Target, mode: Instance_Mode, definition: string, run: Instance_Execute_Proc, historical := false) -> bool {
	if server == nil { return false }
	server^ = {}
	if !ins.path_ok(target.root) || !ins.public_id(target.profile) || run == nil { return false }
	if definition != "" && (mode != .Write || !ins.path_ok(definition)) { return false }
	server.target, server.mode, server.definition, server.run = target, mode, definition, run
	server.historical = historical
	server.grant.launch = target.scope
	rs.rs_init(&server.session)
	instance_schema_init(server)
	return true
}

instance_server_mount_ok :: proc(server: ^Instance_Server) -> bool {
	_, err := gql.mount(server.schema.schema, instance_authorize, rawptr(server), instance_limits())
	return err == .None
}

// Exact principal, launch mode, operation kind and field.
@(private = "file")
instance_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Instance_Server)host
	if server == nil { return .Deny }
	allowed := false
	if principal != nil && principal == instance_principal(server) {
		switch field {
		case "workflowInstance", "workflowInstances":
			allowed = server.mode == .Read && kind == .Query
		case "updateWorkflowInstance", "deleteWorkflowInstance":
			allowed = server.mode == .Write && kind == .Mutation
		case "createWorkflowInstance":
			allowed = server.mode == .Write && kind == .Mutation && server.definition != ""
		}
	}
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

@(private = "file")
selector_decode :: proc(op: ^ins.Operation, text: string) -> bool {
	for name, selector in ins.workflow_scope_names {
		if name == text {
			op.workflow_scope, op.has_workflow_scope = selector, true
			return true
		}
	}
	return false
}

// The launch partition is the default. Only an explicit grant admits the other.
// selected receives the partition of this request.
@(private = "file")
scope_admits :: proc(server: ^Instance_Server, text: string, selected: ^ins.Scope) -> bool {
	requested: ins.Scope
	switch text {
	case "user": requested = .User
	case "project": requested = .Project
	case: return false
	}
	partition, ok := d.partition(server.grant, true, requested)
	if ok && selected != nil { selected^ = partition }
	return ok
}

// The structured input object. Null members are omitted. Unknown or repeated
// members fail, including every configuration member without durable support.
@(private = "file")
instance_input :: proc(server: ^Instance_Server, op: ^ins.Operation, input: gql.Value, arena: mem.Allocator, selected: ^ins.Scope) -> bool {
	if input.kind != .Object { return false }
	has_identity, has_workflow, has_revision := false, false, false
	op.keep_name = true
	for f, i in input.fields {
		for other in input.fields[:i] {
			if other.name == f.name { return false }
		}
		// A catalog client may omit its revision but may not send a null one.
		if server.grant.catalog && f.name == "ifRevision" && f.value.kind == .Null { return false }
		if f.value.kind == .Null || f.value.kind == .Absent { continue }
		if f.name == "configuration" {
			if server.grant.catalog {
				if !web_instance_configuration(op, f.value, arena) { return false }
			} else if !configuration_input(op, f.value, arena) {
				return false
			}
			continue
		}
		if f.value.kind != .String { return false }
		switch f.name {
		case "identity": op.identity, has_identity = f.value.s, true
		case "workflowId":
			op.workflow, has_workflow = f.value.s, true
			op.has_workflow = op.verb == .Update
		case "ifRevision":
			value, ok := ins.parse_revision(f.value.s)
			if !ok { return false }
			op.expected, has_revision = value, true
		case "scope":
			if !scope_admits(server, f.value.s, selected) { return false }
		case "workflowScope":
			if !selector_decode(op, f.value.s) { return false }
		case "displayName":
			op.display_name, op.keep_name = f.value.s, false
		case: return false
		}
	}
	if op.verb == .Create && !op.has_workflow_scope { op.workflow_scope, op.has_workflow_scope = .Auto, true }
	expectation, admitted := d.expectation(server.grant, has_revision)
	op.expectation = expectation
	return has_identity && admitted && (has_workflow || op.verb == .Update)
}

@(private = "file")
configuration_input :: proc(op: ^ins.Operation, value: gql.Value, arena: mem.Allocator) -> bool {
	if value.kind != .Object { return false }
	seen := false
	for f in value.fields {
		if f.name != "environmentVariables" || seen { return false }
		seen = true
		if f.value.kind == .Null || f.value.kind == .Absent { continue }
		if f.value.kind != .Object { return false }
		vars, err := make([]ins.Env_Var, len(f.value.fields), arena)
		if err != nil { return false }
		for entry, i in f.value.fields {
			if entry.value.kind != .String { return false }
			vars[i] = {entry.name, entry.value.s}
		}
		op.env = vars
	}
	return true
}

// An explicit null on an optional argument means it was omitted. A missing
// required value or an unexpected shape fails. The public dispatcher shares it
// and the historical projections below.
instance_decode :: proc(server: ^Instance_Server, field: string, args: gql.Value, arena: mem.Allocator, selected: ^ins.Scope = nil) -> (op: ins.Operation, ok: bool) {
	switch field {
	case "workflowInstance": op.verb = .Show
	case "workflowInstances": op.verb = .List
	case "createWorkflowInstance": op.verb, op.definition = .Create, server.definition
	case "updateWorkflowInstance": op.verb = .Update
	case "deleteWorkflowInstance": op.verb = .Remove
	case: return {}, false
	}
	if args.kind != .Object { return {}, false }
	has_revision := false
	for f in args.fields {
		if server.grant.catalog && f.name == "ifRevision" && f.value.kind == .Null { return {}, false }
		if f.value.kind == .Absent || f.value.kind == .Null { continue }
		if f.name == "input" {
			if !instance_input(server, &op, f.value, arena, selected) { return {}, false }
			has_revision = true
			continue
		}
		if f.name == "limit" {
			if f.value.kind != .Int || f.value.i < 1 || f.value.i > ins.PAGE_LIMIT { return {}, false }
			op.limit, op.has_limit = int(f.value.i), true
			continue
		}
		if f.value.kind != .String { return {}, false }
		switch f.name {
		case "identity": op.identity = f.value.s
		case "displayName": op.display_name = f.value.s
		case "after": op.after, op.has_after = f.value.s, true
		case "workflow":
			op.workflow = f.value.s
			op.has_workflow = op.verb == .List
		case "scope":
			if !scope_admits(server, f.value.s, selected) { return {}, false }
		case "workflowScope":
			if !selector_decode(&op, f.value.s) { return {}, false }
		case "ifRevision":
			value, value_ok := ins.parse_revision(f.value.s)
			if !value_ok { return {}, false }
			op.expected, has_revision = value, true
		case: return {}, false
		}
	}
	// Every write names its precondition unless the catalog grant implies it.
	mutation := op.verb == .Create || op.verb == .Update || op.verb == .Remove
	if mutation && !has_revision {
		expectation, admitted := d.expectation(server.grant, false)
		if !admitted { return {}, false }
		op.expectation = expectation
	}
	// The historical list is the whole partition, never one page.
	op.all = server.historical && op.verb == .List
	return op, ins.operation_ok(op)
}

instance_copy :: proc(text: string, arena: mem.Allocator) -> (gql.Value, bool) {
	out, err := strings.clone(text, arena)
	return gql.v_str(out), err == nil
}

@(private = "file")
instance_value :: proc(item: ^ins.Instance, arena: mem.Allocator) -> (gql.Value, bool) {
	scope := "user" if item.scope == .User else "project"
	hex: [2][64]u8
	alphabet := "0123456789abcdef"
	for i in 0 ..< 32 {
		hex[0][2 * i], hex[0][2 * i + 1] = alphabet[item.binding.revision[i] >> 4], alphabet[item.binding.revision[i] & 15]
		hex[1][2 * i], hex[1][2 * i + 1] = alphabet[item.binding.instance[i] >> 4], alphabet[item.binding.instance[i] & 15]
	}
	digits: [24]u8
	texts := [9]string {
		ins.text_string(&item.identity), ins.text_string(&item.profile), scope,
		ins.text_string(&item.binding.workflow), ins.workflow_scope_names[item.workflow_scope], ins.text_string(&item.display_name),
		string(hex[0][:]), string(hex[1][:]), strconv.write_uint(digits[:], item.revision, 10),
	}
	names := [9]string{"identity", "profile", "scope", "workflowId", "workflowScope", "displayName", "workflowRevision", "planInstance", "revision"}
	fields, err := make([]gql.Field_Value, 10, arena)
	if err != nil { return {}, false }
	for text, i in texts {
		value, ok := instance_copy(text, arena)
		if !ok { return {}, false }
		fields[i] = {name = names[i], value = value}
	}
	env, env_ok := instance_env_names(item, arena)
	if !env_ok { return {}, false }
	fields[9] = {name = "environmentVariables", value = env}
	return gql.v_obj(fields), true
}

// Sorted names. No projection reads a value.
@(private = "file")
instance_env_names :: proc(item: ^ins.Instance, arena: mem.Allocator) -> (gql.Value, bool) {
	names, err := make([]gql.Value, int(item.env.count), arena)
	if err != nil { return {}, false }
	at := 0
	for &slot in names {
		entry, more := ins.env_next(&item.env, &at)
		if !more { return {}, false }
		value, ok := instance_copy(entry.name, arena)
		if !ok { return {}, false }
		slot = value
	}
	return gql.v_list(names), true
}

// The key names of one stored map, each with a null placeholder.
@(private = "file")
instance_key_placeholders :: proc(names: ^ins.Key_Names, arena: mem.Allocator) -> (gql.Value, bool) {
	count := 0 if names == nil else int(names.count)
	fields, err := make([]gql.Field_Value, count, arena)
	if err != nil { return {}, false }
	for &slot, i in fields {
		name, ok := instance_copy(ins.key_name(names, i), arena)
		if !ok { return {}, false }
		slot = {name = name.s, value = gql.v_null()}
	}
	return gql.v_obj(fields), true
}

// The historical redacted definition. Absent members are left out. maps adds
// the value-free default variable and node patch members of catalog clients.
historical_value :: proc(item: ^ins.Instance, arena: mem.Allocator, keys: ^ins.Item_Keys = nil, maps := false) -> (gql.Value, bool) {
	fields, err := make([]gql.Field_Value, 7, arena)
	config, config_err := make([]gql.Field_Value, 3, arena)
	if err != nil || config_err != nil { return {}, false }
	env, env_ok := instance_env_names(item, arena)
	if !env_ok { return {}, false }
	config[0] = {name = "environmentVariables", value = env}
	members := 1
	if maps {
		defaults, defaults_ok := instance_key_placeholders(nil if keys == nil else &keys.defaults, arena)
		patches, patches_ok := instance_key_placeholders(nil if keys == nil else &keys.patches, arena)
		if !defaults_ok || !patches_ok { return {}, false }
		config[1] = {name = ins.DEFAULT_VARIABLES, value = defaults}
		config[2] = {name = ins.NODE_PATCHES, value = patches}
		members = 3
	}
	digits: [24]u8
	texts := [6][2]string {
		{"identity", ins.text_string(&item.identity)},
		{"workflowId", ins.text_string(&item.binding.workflow)},
		{"scope", "user" if item.scope == .User else "project"},
		{"workflowScope", ins.workflow_scope_names[item.workflow_scope]},
		{"revision", strconv.write_uint(digits[:], item.revision, 10)},
		{"displayName", ins.text_string(&item.display_name)},
	}
	count := 0
	for pair in texts {
		if pair[1] == "" { continue }
		value, ok := instance_copy(pair[1], arena)
		if !ok { return {}, false }
		fields[count] = {name = pair[0], value = value}
		count += 1
	}
	fields[count] = {name = "configuration", value = gql.v_obj(config[:members])}
	return gql.v_obj(fields[:count + 1]), true
}

historical_list :: proc(items: []ins.Instance, arena: mem.Allocator, keys: []ins.Item_Keys = nil, maps := false) -> (gql.Value, bool) {
	rows, err := make([]gql.Value, len(items), arena)
	if err != nil { return {}, false }
	for &item, i in items {
		value, ok := historical_value(&item, arena, &keys[i] if keys != nil else nil, maps)
		if !ok { return {}, false }
		rows[i] = value
	}
	return gql.v_list(rows), true
}

@(private = "file")
instance_result_value :: proc(server: ^Instance_Server, item: ^ins.Instance, arena: mem.Allocator) -> (gql.Value, bool) {
	if server.historical { return historical_value(item, arena) }
	return instance_value(item, arena)
}

@(private = "file")
instance_list_value :: proc(items: []ins.Instance, has_more: bool, arena: mem.Allocator) -> (gql.Value, bool) {
	rows, rows_err := make([]gql.Value, len(items), arena)
	top, top_err := make([]gql.Field_Value, 2, arena)
	if rows_err != nil || top_err != nil { return {}, false }
	for &item, i in items {
		value, ok := instance_value(&item, arena)
		if !ok { return {}, false }
		rows[i] = value
	}
	top[0] = {name = "instances", value = gql.v_list(rows)}
	top[1] = {name = "hasMore", value = gql.v_bool(has_more)}
	return gql.v_obj(top), true
}

@(private = "file")
instance_removal_value :: proc(identity: string, revision: u64, arena: mem.Allocator) -> (gql.Value, bool) {
	fields, err := make([]gql.Field_Value, 3, arena)
	if err != nil { return {}, false }
	digits: [24]u8
	name, name_ok := instance_copy(identity, arena)
	version, version_ok := instance_copy(strconv.write_uint(digits[:], revision, 10), arena)
	if !name_ok || !version_ok { return {}, false }
	fields[0] = {name = "identity", value = name}
	fields[1] = {name = "removed", value = gql.v_bool(true)}
	fields[2] = {name = "revision", value = version}
	return gql.v_obj(fields), true
}

// The largest answer the verb can produce, so budgets fail before any write.
instance_probe_value :: proc(server: ^Instance_Server, op: ins.Operation, arena: mem.Allocator) -> (gql.Value, bool) {
	wide: [ins.TEXT_BYTES]u8
	for &b in wide { b = 'x' }
	text, _ := ins.text_make(string(wide[:]))
	item := ins.Instance{identity = text, profile = text, scope = .Project, workflow_scope = .Project, display_name = text, revision = u64(max(i64))}
	item.binding.workflow = text
	// The widest environment: sixteen names at their bound.
	for i in 0 ..< 16 {
		at := int(item.env.used)
		for k in 0 ..< 64 { item.env.b[at + k] = 'N' }
		item.env.b[at + 63] = u8('A' + i)
		item.env.used += 66
		item.env.count += 1
	}
	#partial switch op.verb {
	case .List:
		// A read cannot write, and its real size is checked when encoded.
		if server.historical { return gql.v_list(nil), true }
		items, err := make([]ins.Instance, ins.PAGE_LIMIT, arena)
		if err != nil { return {}, false }
		for &row in items { row = item }
		return instance_list_value(items, false, arena)
	case .Remove:
		return instance_removal_value(string(wide[:]), u64(max(i64)), arena)
	}
	if server.grant.catalog {
		keys, err := new(ins.Item_Keys, arena)
		if err != nil { return {}, false }
		for names in ([2]^ins.Key_Names{&keys.defaults, &keys.patches}) {
			names.count = ins.KEY_MAX
			for i in 0 ..< ins.KEY_MAX {
				names.n[i] = ins.KEY_BYTES
				for k in 0 ..< ins.KEY_BYTES { names.b[i][k] = 'N' }
				names.b[i][ins.KEY_BYTES - 1] = u8('A' + i)
			}
		}
		return historical_value(&item, arena, keys, true)
	}
	return instance_result_value(server, &item, arena)
}

@(private = "file")
instance_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Instance_Server)host
	if server == nil || principal == nil || principal != instance_principal(server) || !server.session.base.admitted { return {}, .Failed }
	op, decoded := instance_decode(server, field, args, arena)
	if !decoded {
		server.failure = .Invalid_Input
		return {}, .Failed
	}
	if server.probing {
		value, ok := instance_probe_value(server, op, arena)
		return value, .None if ok else .Failed
	}
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.calls += 1
	result := server.run(server.target, op, context.allocator)
	defer ins.result_release(&result)
	value: gql.Value
	ok := result.error == .None
	if ok {
		switch op.verb {
		case .Create, .Show, .Update: value, ok = instance_result_value(server, &result.items[0], arena)
		case .List:
			if server.historical {
				value, ok = historical_list(result.items, arena)
			} else {
				value, ok = instance_list_value(result.items, result.has_more, arena)
			}
		case .Remove: value, ok = instance_removal_value(ins.text_string(&result.identity), result.revision, arena)
		}
		// The store already holds the change if this was a mutation.
		if !ok { server.failure = .Resource if op.verb == .Show || op.verb == .List else .Indeterminate }
	} else {
		server.failure, server.failure_revision = result.error, result.revision
	}
	if !rs.rs_settle(&server.session, ok) || !ok { return {}, .Failed }
	return value, .None
}

// A domain failure with its stable reason and no success data.
instance_error_response :: proc(why: ins.Error, revision: u64, allocator: mem.Allocator) -> gql.Response {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER","reason":"`)
	strings.write_string(&b, ins.error_names[why])
	strings.write_byte(&b, '"')
	if revision != 0 {
		digits: [24]u8
		strings.write_string(&b, `,"revision":"`)
		strings.write_string(&b, strconv.write_uint(digits[:], revision, 10))
		strings.write_byte(&b, '"')
	}
	strings.write_string(&b, `}}]}`)
	defer strings.builder_destroy(&b)
	body, err := make([]u8, strings.builder_len(b), allocator)
	if err != nil { return gql.error_response(.Internal, allocator = allocator) }
	copy(body, strings.to_string(b))
	return {body = body, outcome = .Failed, code = .Resolver}
}

// Production transport callback. ctx must be the Instance_Server and principal
// its own principal.
instance_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Instance_Server)ctx
	if server == nil || principal == nil || principal != instance_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	bounded := limits
	bounded.root_fields = 1
	mounted, err := gql.mount(server.schema.schema, instance_authorize, rawptr(server), bounded)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	server.failure, server.failure_revision = .None, 0
	for probing in ([2]bool{true, false}) {
		server.probing = probing
		response, exec_err := gql.execute_single_json(&mounted, principal, body, bounded, allocator)
		if exec_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
		if server.failure != .None {
			gql.destroy_response(&response, allocator)
			return instance_error_response(server.failure, server.failure_revision, allocator), .None
		}
		if !probing || response.outcome != .Data { return response, .None }
		gql.destroy_response(&response, allocator)
	}
	return gql.error_response(.Internal, allocator = allocator), .None
}

Instance_Serve :: struct {
	server:     Instance_Server,
	using shot: Oneshot,
}

@(private = "file")
instance_mount_proc :: proc(ctx: rawptr) -> bool {
	return instance_server_mount_ok(cast(^Instance_Server)ctx)
}

// Entry for a parsed `noko instance serve` command.
instance_serve_main :: proc(cmd: Instance_Command) -> int {
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	serve: Instance_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !instance_server_init(&serve.server, cmd.target, cmd.mode, cmd.op.definition, instance_execute_native, cmd.historical) {
		return catalog_serve_fail("operands", 1)
	}
	defer oneshot_close(&serve.shot, &serve.server.session)
	serve.session = &serve.server.session
	serve.principal = instance_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, instance_mount_proc, rawptr(&serve.server),
		instance_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		instance_limits(), start,
	)
}
