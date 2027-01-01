#+test
package webdispatch

import "core:mem"
import "core:strings"
import "core:testing"
import lw "../localweb"
import gql "../../vendor/odin-graphql/graphql"

// An independent domain of an importing caller.
@(private = "file")
Sample :: struct {
	granted:       bool,
	reads, writes: int,
	sizings:       int,
	value_args:    [1]gql.Input_Field,
	queries:       [2]Root,
	mutations:     [1]Root,
	fields:        [1]gql.Field_Def,
	types:         [1]gql.Type_Def,
}

@(private = "file")
sample_granted :: proc(ctx: rawptr) -> bool {
	return (cast(^Sample)ctx).granted
}

@(private = "file")
sample_resolve :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	sample := cast(^Sample)ctx
	if sizing(principal) {
		sample.sizings += 1
		return gql.v_str("xxxxxxxx"), .None
	}
	if !enter(principal) { return {}, .Failed }
	// One field has one entry.
	if enter(principal) { return {}, .Failed }
	if kind == .Mutation { sample.writes += 1 } else { sample.reads += 1 }
	return gql.v_str(field), .None
}

@(private = "file")
sample_limits :: proc() -> gql.Limits {
	limits := gql.default_limits()
	limits.root_fields = 1
	return limits
}

@(private = "file")
sample_domain :: proc(s: ^Sample, granted: bool) -> Domain {
	s.granted = granted
	s.value_args = {{name = "v", type = gql.ty_nn("String")}}
	s.queries = {
		{root = {name = "first", result = gql.ty_nn("JSON"), resolve = sample_resolve}, scope = .Read, granted = sample_granted},
		{root = {name = "second", args = s.value_args[:], result = gql.ty_nn("JSON"), resolve = sample_resolve}, scope = .Read, granted = sample_granted},
	}
	s.mutations = {{root = {name = "store", args = s.value_args[:], result = gql.ty_nn("JSON"), resolve = sample_resolve}, scope = .Operate, granted = sample_granted}}
	s.fields = {{name = "n", type = gql.ty_nn("Int")}}
	s.types = {{name = "Shared", kind = .Object, fields = s.fields[:]}}
	return {key = "sample", ctx = s, limits = sample_limits(), types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

@(private = "file")
publication_current :: proc(ctx: rawptr) -> bool {
	return (cast(^bool)ctx)^
}

@(private = "file")
refusing_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(private = "file")
attempt_of :: proc() -> (a: lw.Graphql_Attempt) {
	_ = lw.graphql_head(&a, true, 0, 8)
	_ = lw.graphql_dispatch(&a, true, true)
	return
}

// The caller deletes the returned text.
@(private = "file")
ask :: proc(t: ^testing.T, d: ^Dispatcher, scope: lw.Graphql_Scope, write_grant: bool, current: ^bool, attempt: ^lw.Graphql_Attempt, body: string) -> string {
	admission := Admission{attempt = attempt, scope = scope, write_grant = write_grant, live = publication_current, live_ctx = current}
	response, ok := execute(d, admission, transmute([]u8)body, context.allocator)
	testing.expect(t, ok)
	return string(response.body)
}

@(test)
webdispatch_registration_refuses_collisions_and_freezes :: proc(t: ^testing.T) {
	d := new(Dispatcher)
	defer free(d)
	first, second: Sample
	testing.expect_value(t, register(d, sample_domain(&first, true)), Register_Error.None)
	testing.expect_value(t, register(d, sample_domain(&second, true)), Register_Error.Duplicate_Domain)

	other := sample_domain(&second, true)
	other.key = "other"
	testing.expect_value(t, register(d, other), Register_Error.Duplicate_Field)
	other.queries, other.mutations = nil, nil
	second.fields[0].type = gql.ty_nn("String")
	testing.expect_value(t, register(d, other), Register_Error.Incompatible_Type)
	second.types[0].name = "JSON"
	testing.expect_value(t, register(d, other), Register_Error.Reserved_Type)
	missing := Domain{key = "missing", ctx = &second, queries = []Root{{root = {name = "third", result = gql.ty_nn("JSON"), resolve = sample_resolve}}}}
	testing.expect_value(t, register(d, missing), Register_Error.Missing_Callback)
	testing.expect_value(t, d.domains, 1)
	testing.expect_value(t, d.type_count, 1)

	// An identical shared definition is stored once.
	shared := sample_domain(&second, true)
	shared.key, shared.queries, shared.mutations = "shared", nil, nil
	testing.expect_value(t, register(d, shared), Register_Error.None)
	testing.expect_value(t, d.type_count, 1)

	testing.expect_value(t, mount(d), gql.Config_Error.None)
	testing.expect_value(t, d.limits.root_fields, ROOT_FIELDS)
	testing.expect_value(t, register(d, shared), Register_Error.Frozen)
}

@(test)
webdispatch_reads_spend_one_slot_per_included_field :: proc(t: ^testing.T) {
	d := new(Dispatcher)
	defer free(d)
	s: Sample
	testing.expect_value(t, register(d, sample_domain(&s, true)), Register_Error.None)
	testing.expect_value(t, mount(d), gql.Config_Error.None)
	current := true
	attempt := attempt_of()
	body := `{"query":"query($a: String!) { first x: second(v: $a) y: second(v: \"b\") z: first @skip(if: true) }","variables":{"a":"a"}}`
	text := ask(t, d, .Read, false, &current, &attempt, body)
	defer delete(text)
	testing.expect_value(t, text, `{"data":{"first":"first","x":"second","y":"second"}}`)
	testing.expect_value(t, s.reads, 3)
	testing.expect_value(t, attempt.used, u8(3))
}

@(test)
webdispatch_mutation_is_sized_then_written_once :: proc(t: ^testing.T) {
	d := new(Dispatcher)
	defer free(d)
	s: Sample
	testing.expect_value(t, register(d, sample_domain(&s, true)), Register_Error.None)
	testing.expect_value(t, mount(d), gql.Config_Error.None)
	current := true
	attempt := attempt_of()
	text := ask(t, d, .Operate, true, &current, &attempt, `{"query":"mutation { a: store(v: \"x\") }"}`)
	defer delete(text)
	testing.expect_value(t, text, `{"data":{"a":"store"}}`)
	testing.expect_value(t, s.sizings, 1)
	testing.expect_value(t, s.writes, 1)
	testing.expect_value(t, attempt.writes, u8(1))

	// The same attempt cannot write again.
	again := ask(t, d, .Operate, true, &current, &attempt, `{"query":"mutation { store(v: \"x\") }"}`)
	defer delete(again)
	testing.expect(t, strings.contains(again, `"data":null`))
	testing.expect_value(t, s.writes, 1)
}

@(test)
webdispatch_refusals_change_nothing :: proc(t: ^testing.T) {
	d := new(Dispatcher)
	defer free(d)
	s: Sample
	testing.expect_value(t, register(d, sample_domain(&s, true)), Register_Error.None)
	testing.expect_value(t, mount(d), gql.Config_Error.None)
	current := true
	write := `{"query":"mutation { store(v: \"x\") }"}`
	Case :: struct { scope: lw.Graphql_Scope, grant, live, resource: bool, body: string }
	cases := []Case {
		{.Read, false, true, true, write},
		{.Read, true, true, true, write},
		{.Operate, false, true, true, write},
		{.Operate, true, false, true, write},
		{.Operate, true, true, false, write},
		{.Operate, true, true, true, `{"query":"mutation { a: store(v: \"x\") b: store(v: \"y\") }"}`},
		{.Operate, true, true, true, `{"query":"mutation M { store(v: \"x\") } query Q { missing }","operationName":"M"}`},
		{.Operate, true, true, true, `{"query":"mutation { store(v: \"x\") first }"}`},
		{.Operate, true, true, true, `{"query":"mutation($v: String!) { store(v: $v) }","variables":{"v":1}}`},
		{.Operate, true, true, true, `{"query":`},
		// An unselected operation is authorized too.
		{.Read, false, true, true, `{"query":"query Q { first } mutation M { store(v: \"x\") }","operationName":"Q"}`},
	}
	for c in cases {
		s.granted, current = c.resource, c.live
		attempt := attempt_of()
		text := ask(t, d, c.scope, c.grant, &current, &attempt, c.body)
		defer delete(text)
		testing.expectf(t, strings.contains(text, `"errors"`) && !strings.contains(text, `"data":{`), "answered %s", c.body)
		testing.expect_value(t, attempt.writes, u8(0))
		testing.expect_value(t, attempt.used, u8(0))
	}
	testing.expect_value(t, s.writes, 0)
	testing.expect_value(t, s.reads, 0)
}

@(test)
webdispatch_allocation_failure_releases_and_recovers :: proc(t: ^testing.T) {
	d := new(Dispatcher)
	defer free(d)
	s: Sample
	testing.expect_value(t, register(d, sample_domain(&s, true)), Register_Error.None)
	testing.expect_value(t, mount(d), gql.Config_Error.None)
	current := true
	attempt := attempt_of()
	admission := Admission{attempt = &attempt, scope = .Read, live = publication_current, live_ctx = &current}
	body := `{"query":"{ first }"}`
	response, ok := execute(d, admission, transmute([]u8)body, {procedure = refusing_allocator})
	testing.expect(t, !ok && response.body == nil && d.active == nil)
	testing.expect_value(t, s.reads, 0)
	text := ask(t, d, .Read, false, &current, &attempt, body)
	defer delete(text)
	testing.expect_value(t, text, `{"data":{"first":"first"}}`)
}

// The fixture and dispatcher stay at fixed addresses until the last answer.
// Resolver results borrow fixture storage, or use the supplied request arena.
@(private = "file")
Depth_Fixture :: struct {
	args: [3]gql.Input_Field,
	echo_arg: [1]gql.Input_Field,
	fields: [2]gql.Field_Def,
	types: [2]gql.Type_Def,
	queries: [8]Root,
	mutations: [1]Root,
	chain: [gql.MAX_DEPTH_LIMIT]gql.Value,
	edges: [66]gql.Field_Value,
	children: [65]gql.Value,
	value, tree, written_value: gql.Value,
	granted, live, revoke_on_enter, fail_progress, copy_value: bool,
	grant_calls: int,
	calls: [32]byte,
	call_count: int,
	double_enter: bool,
}

@(private = "file")
depth_granted :: proc(ctx: rawptr) -> bool {
	f := cast(^Depth_Fixture)ctx
	f.grant_calls += 1
	return f.granted && !(f.revoke_on_enter && f.grant_calls >= 3)
}

@(private = "file")
depth_resolve :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	f := cast(^Depth_Fixture)ctx
	toggle, _ := gql.value_get(args, "includeChildren")
	event: byte
	switch field {
	case "sessionProgress": event = 'T' if toggle.b else 'F'
	case "ordinary": event = 'O'
	case "small": event = 'S'
	case "echo", "opaque": event = 'E'
	case "tree": event = 'G'
	case "fault": event = 'X'
	case "required": event = 'R'
	}
	is_sizing := sizing(principal)
	if kind == .Mutation { event = 'Z' if is_sizing else 'W' }
	if f.call_count == len(f.calls) { return {}, .Failed }
	f.calls[f.call_count] = event
	f.call_count += 1
	if field == "sessionProgress" {
		id, _ := gql.value_get(args, "sessionId")
		// The generic fixture treats only "7" as a valid native ID.
		if id.kind != .String || id.s != "7" { return f.value, .Failed }
	}
	if !is_sizing {
		if !enter(principal) { return {}, .Failed }
		if enter(principal) {
			f.double_enter = true
			return {}, .Failed
		}
	}
	switch field {
	case "small": return gql.v_int(1), .None
	case "fault": return f.value, .Failed
	case "echo", "opaque":
		input, _ := gql.value_get(args, "input")
		return input, .None
	case "tree": return f.tree, .None
	case "sessionProgress":
		if f.fail_progress { return f.value, .Failed }
	}
	if kind == .Mutation && !is_sizing && f.written_value.kind != .Absent {
		return f.written_value, .None
	}
	if f.copy_value {
		// Force request-scratch growth after spending the slot.
		value, err := strings.clone(f.value.s, arena)
		if err != nil { return {}, .Failed }
		wrapped := gql.v_str(value)
		for _ in 0 ..< 12 {
			items, item_err := make([]gql.Value, 2, arena)
			if item_err != nil { return {}, .Failed }
			items[0] = wrapped
			wrapped = gql.v_list(items[:1])
		}
		return wrapped, .None
	}
	return f.value, .None
}

@(private = "file")
depth_domain :: proc(f: ^Depth_Fixture, ceiling: int) -> Domain {
	f.granted, f.live = true, true
	f.args = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "includeChildren", type = gql.ty_nn("Boolean"), default = gql.v_bool(false), has_default = true},
		{name = "other", type = gql.ty("Boolean")},
	}
	f.echo_arg = {{name = "input", type = gql.ty("JSON")}}
	f.fields = {{"child", gql.ty("DepthTree")}, {"n", gql.ty("Int")}}
	f.types = {
		{name = "DepthTree", kind = .Object, fields = f.fields[:]},
		{name = "DepthOpaque", kind = .JSON_Object},
	}
	f.queries = {
		{root = {"sessionProgress", f.args[:], gql.ty_nn("JSON"), depth_resolve}, scope = .Read, granted = depth_granted},
		{root = {"ordinary", f.args[:], gql.ty_nn("JSON"), depth_resolve}, scope = .Read, granted = depth_granted},
		{root = {"small", nil, gql.ty_nn("Int"), depth_resolve}, scope = .Read, granted = depth_granted},
		{root = {"echo", f.echo_arg[:], gql.ty("JSON"), depth_resolve}, scope = .Read, granted = depth_granted},
		{root = {"tree", nil, gql.ty("DepthTree"), depth_resolve}, scope = .Read, granted = depth_granted},
		{root = {"fault", nil, gql.ty("JSON"), depth_resolve}, scope = .Read, granted = depth_granted},
		{root = {"required", f.args[:2], gql.ty_nn("JSON"), depth_resolve}, scope = .Read, granted = depth_granted},
		{root = {"opaque", nil, gql.ty("JSON"), depth_resolve}, scope = .Read, granted = depth_granted},
	}
	f.mutations = {{root = f.queries[0].root, scope = .Operate, granted = depth_granted}}
	if ceiling != 0 { f.queries[0].result_depth = gql.Root_Result_Depth{"sessionProgress", "includeChildren", ceiling} }
	return {
		key = "depth", ctx = f, types = f.types[:1], queries = f.queries[:7], mutations = f.mutations[:],
		limits = {32768, 8192, 1024, 12, 128, 512, 128, 32, 16, 32, 2048, 4096, 65536},
	}
}

@(private = "file")
depth_mount :: proc(t: ^testing.T, d: ^Dispatcher, domain: Domain, loc := #caller_location) -> bool {
	reg := register(d, domain)
	if !testing.expect_value(t, reg, Register_Error.None, loc = loc) { return false }
	return testing.expect_value(t, mount(d), gql.Config_Error.None, loc = loc)
}

// These strings belong to the test's temporary allocator.
@(private = "file")
depth_join :: proc(parts: []string) -> string {
	joined, err := strings.concatenate(parts, context.temp_allocator)
	assert(err == nil)
	return joined
}

@(private = "file")
depth_repeat :: proc(s: string, count: int) -> string {
	repeated, err := strings.repeat(s, count, context.temp_allocator)
	assert(err == nil)
	return repeated
}

// Generate distinct GraphQL names and JSON keys within the fixture bounds.
@(private = "file")
depth_numbered :: proc(prefix: string, index: int) -> string {
	digits :: "0123456789abcdef"
	assert(index >= 0 && index < 256)
	hi, lo := index / 16, index % 16
	return depth_join({prefix, digits[hi:hi+1], digits[lo:lo+1]})
}

@(private = "file")
depth_body :: proc(document: string) -> string {
	return depth_join({`{"query":"`, document, `"}`})
}

@(private = "file")
depth_data :: proc(key, value: string) -> string {
	return depth_join({`{"data":{"`, key, `":`, value, `}}`})
}

@(private = "file")
depth_wire :: proc(level: int, leaf := "7") -> string {
	return depth_join({depth_repeat("[", level - 1), leaf, depth_repeat("]", level - 1)})
}

@(private = "file")
depth_chain :: proc(f: ^Depth_Fixture, level: int, leaf: gql.Value = {}) -> gql.Value {
	value := gql.v_int(7) if leaf.kind == .Absent else leaf
	for i in 0 ..< level - 1 {
		f.chain[i] = value
		value = gql.v_list(f.chain[i:i+1])
	}
	return value
}

@(private = "file")
depth_edge_value :: proc(f: ^Depth_Fixture, edges: int) -> gql.Value {
	f.edges[0] = {"value", gql.v_int(7)}
	f.edges[1] = {"digest", gql.v_obj(f.edges[:1])}
	value := gql.v_obj(f.edges[1:2])
	for i in 0 ..< edges {
		f.children[i] = value
		f.edges[i+2] = {"children", gql.v_list(f.children[i:i+1])}
		value = gql.v_obj(f.edges[i+2:i+3])
	}
	return value
}

@(private = "file")
depth_request :: proc(d: ^Dispatcher, f: ^Depth_Fixture, attempt: ^lw.Graphql_Attempt, body: string, allocator: mem.Allocator, write: bool) -> (gql.Response, bool) {
	f.call_count, f.grant_calls, f.double_enter = 0, 0, false
	return execute(d, {
		attempt = attempt, scope = .Operate if write else .Read, write_grant = write,
		live = publication_current, live_ctx = &f.live,
	}, transmute([]byte)body, allocator)
}

@(private = "file")
depth_expect :: proc(
	t: ^testing.T, d: ^Dispatcher, f: ^Depth_Fixture, body, want, calls: string,
	outcome := gql.Outcome.Data, code := gql.Error_Code.None, limit := gql.Limit_Kind.None,
	reads := -1, writes := 0, write := false, loc := #caller_location,
) {
	attempt := attempt_of()
	a := context.allocator
	response, answered := depth_request(d, f, &attempt, body, a, write)
	defer gql.destroy_response(&response, a)
	testing.expect(t, answered && d.active == nil && !f.double_enter, loc = loc)
	testing.expectf(t, string(response.body) == want, "request %s\n got %s\nwant %s", body, string(response.body), want, loc = loc)
	testing.expect_value(t, response.outcome, outcome, loc = loc)
	testing.expect_value(t, response.code, code, loc = loc)
	testing.expect_value(t, response.limit, limit, loc = loc)
	testing.expect_value(t, string(f.calls[:f.call_count]), calls, loc = loc)
	spent := len(calls) if reads < 0 else reads
	testing.expect_value(t, int(attempt.used), spent, loc = loc)
	testing.expect_value(t, int(attempt.slots), spent, loc = loc)
	testing.expect_value(t, int(attempt.writes), writes, loc = loc)
}

@(private = "file")
depth_error :: proc(
	t: ^testing.T, d: ^Dispatcher, f: ^Depth_Fixture, body: string, code: gql.Error_Code,
	limit := gql.Limit_Kind.None, calls := "", terminal := false, write := false,
	reads := -1, loc := #caller_location,
) {
	prefix := `{"data":null,"errors":[` if terminal else `{"errors":[`
	detail := ""
	if limit != .None { detail = depth_join({`,"limit":"`, gql.limit_name(limit), `"`}) }
	wire := depth_join({prefix, `{"message":"`, gql.error_message(code),
		`","extensions":{"code":"`, gql.error_code_name(code), `"`, detail, `}}]}`})
	depth_expect(t, d, f, body, wire, calls, .Failed if terminal else .Rejected, code, limit, reads, write = write, loc = loc)
}

@(private = "file")
depth_limited :: proc(t: ^testing.T, d: ^Dispatcher, f: ^Depth_Fixture, body, calls: string,
	limit := gql.Limit_Kind.Depth, write := false, reads := -1, loc := #caller_location) {
	depth_error(t, d, f, body, .Resource_Limit, limit, calls, true, write, reads, loc)
}

@(private = "file")
Depth_On :: `{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true) }"}`
@(private = "file")
Depth_Off :: `{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: false) }"}`

@(private = "file")
depth_unpublished :: proc(t: ^testing.T, d: ^Dispatcher, f: ^Depth_Fixture, loc := #caller_location) {
	testing.expect(t, !d.frozen && d.active == nil && d.server.rules == nil &&
		d.server.server.host == nil && d.server.server.authorize == nil &&
		d.server.server.schema.types == nil && d.server.server.schema.queries == nil &&
		d.server.server.schema.mutations == nil && d.server.server.limits == (gql.Limits{}), loc = loc)
	attempt := attempt_of()
	a := context.allocator
	reply, answered := depth_request(d, f, &attempt, Depth_On, a, false)
	defer gql.destroy_response(&reply, a)
	testing.expect(t, !answered && reply.body == nil && f.call_count == 0 && attempt.used == 0, loc = loc)
}

@(private = "file")
depth_registration :: proc(t: ^testing.T) {
	for mutation in ([?]bool{false, true}) {
		d: Dispatcher
		f, other: Depth_Fixture
		base := depth_domain(&f, 131)
		base.queries, base.mutations = base.queries[:1], nil
		if !testing.expect_value(t, register(&d, base), Register_Error.None) { return }
		addition := depth_domain(&other, 131)
		addition.key, addition.queries, addition.mutations = "other", addition.queries[1:2], nil
		addition.limits.depth = 200
		if mutation {
			other.mutations[0].result_depth = gql.Root_Result_Depth{"sessionProgress", "includeChildren", 131}
			addition.mutations = other.mutations[:]
		} else {
			other.queries[1].result_depth = gql.Root_Result_Depth{"sessionProgress", "includeChildren", 131}
		}
		testing.expect_value(t, register(&d, addition), Register_Error.Invalid_Result_Depth)
		testing.expect(t, d.domains == 1 && d.type_count == 1 && d.rule_count == 1 &&
			d.tables[.Query].count == 1 && d.tables[.Mutation].count == 0 && d.limits == base.limits)
		testing.expect_value(t, d.rules[0], gql.Root_Result_Depth{"sessionProgress", "includeChildren", 131})
		other.mutations[0].result_depth, other.queries[1].result_depth = nil, nil
		duplicate := addition
		duplicate.queries = other.queries[:2]
		testing.expect_value(t, register(&d, duplicate), Register_Error.Duplicate_Field)
		testing.expect(t, d.domains == 1 && d.rule_count == 1 && d.tables[.Query].count == 1)
		addition.limits = base.limits
		if !depth_mount(t, &d, addition) { return }
		testing.expect_value(t, register(&d, addition), Register_Error.Frozen)
		testing.expect_value(t, mount(&d), gql.Config_Error.Duplicate)
	}

	for c in ([?]struct{arg: string, depth: int, kind: string, err: gql.Config_Error}{
		{"absent", 131, "", .Bad_Name},
		{"includeChildren", 131, "result", .Bad_Type_Ref},
		{"includeChildren", 131, "list result", .Bad_Type_Ref},
		{"includeChildren", 131, "argument", .Bad_Type_Ref},
		{"includeChildren", 131, "list argument", .Bad_Type_Ref},
		{"includeChildren", -1, "", .Invalid_Limits},
		{"includeChildren", 0, "", .Invalid_Limits},
		{"includeChildren", 257, "", .Invalid_Limits},
		{"includeChildren", 257, "default", .Bad_Default},
		{"includeChildren", 257, "schema", .Bad_Type_Ref},
	}) {
		d: Dispatcher
		f: Depth_Fixture
		domain := depth_domain(&f, 131)
		f.queries[0].result_depth = gql.Root_Result_Depth{"sessionProgress", c.arg, c.depth}
		switch c.kind {
		case "result": f.queries[0].root.result = gql.ty("String")
		case "list result": f.queries[0].root.result = gql.ty_list("JSON")
		case "argument", "list argument":
			f.args[1].type = gql.ty("String") if c.kind == "argument" else gql.ty_list("Boolean")
			f.args[1].has_default = false
		case "default": f.args[1].default = gql.v_int(7)
		case "schema": f.queries[0].root.result = gql.ty("Missing")
		}
		if !testing.expect_value(t, register(&d, domain), Register_Error.None) { return }
		testing.expect_value(t, mount(&d), c.err)
		depth_unpublished(t, &d, &f)
	}

	d: Dispatcher
	f: Depth_Fixture
	domain := depth_domain(&f, 131)
	roots: [ROOTS_MAX+1]Root
	for &root, i in roots {
		name := depth_numbered("root", i)
		root = f.queries[0]
		root.root.name = name
		root.result_depth = gql.Root_Result_Depth{name, "includeChildren", 131}
	}
	domain.queries = roots[:]
	testing.expect_value(t, register(&d, domain), Register_Error.Capacity)
	testing.expect(t, d.domains == 0 && d.type_count == 0 && d.rule_count == 0 &&
		d.tables[.Query].count == 0 && d.tables[.Mutation].count == 0 && d.limits == (gql.Limits{}))
	domain.queries = roots[:ROOTS_MAX]
	if !testing.expect_value(t, register(&d, domain), Register_Error.None) { return }
	duplicate := domain
	duplicate.key, duplicate.queries, duplicate.mutations = "duplicate", roots[:1], nil
	// At capacity the next contribution is refused before scanning its roots.
	testing.expect_value(t, register(&d, duplicate), Register_Error.Capacity)
	if !testing.expect_value(t, mount(&d), gql.Config_Error.None) { return }
	testing.expect_value(t, len(d.server.rules), ROOTS_MAX)
	testing.expect(t, raw_data(d.server.rules) == raw_data(d.rules[:]))
	for rule, i in d.server.rules {
		testing.expect_value(t, rule.field, roots[i].root.name)
	}
}

@(private = "file")
depth_field_cases :: proc(t: ^testing.T) {
	plain, ruled: Dispatcher
	p, f: Depth_Fixture
	if !depth_mount(t, &plain, depth_domain(&p, 0)) ||
	   !depth_mount(t, &ruled, depth_domain(&f, 131)) { return }
	testing.expect_value(t, len(plain.server.rules), 0)
	if !testing.expect_value(t, len(ruled.server.rules), 1) { return }
	testing.expect_value(t, ruled.server.rules[0], gql.Root_Result_Depth{"sessionProgress", "includeChildren", 131})
	testing.expect(t, raw_data(ruled.server.rules) == raw_data(ruled.rules[:]))
	testing.expect_value(t, ruled.limits.depth, 12)
	// The rule is copied by value. The caller's Root wrapper is no longer
	// borrowed once registration succeeds.
	f.queries[0].result_depth = gql.Root_Result_Depth{"sessionProgress", "other", 1}
	for level in 12 ..= 13 {
		f.value, p.value = depth_chain(&f, level), depth_chain(&p, level)
		want := depth_data("sessionProgress", depth_wire(level))
		depth_expect(t, &ruled, &f, Depth_On, want, "T")
		if level == 12 {
			depth_expect(t, &ruled, &f, Depth_Off, want, "F")
			depth_expect(t, &plain, &p, Depth_On, want, "T")
		} else {
			depth_limited(t, &ruled, &f, Depth_Off, "F")
			depth_limited(t, &plain, &p, Depth_On, "T")
		}
	}
	for edges in ([?]int{4, 5, 64}) {
		f.value, p.value = depth_edge_value(&f, edges), depth_edge_value(&p, edges)
		wire := depth_join({depth_repeat(`{"children":[`, edges), `{"digest":{"value":7}}`, depth_repeat("]}", edges)})
		depth_expect(t, &ruled, &f, Depth_On, depth_data("sessionProgress", wire), "T")
		if edges == 4 {
			depth_expect(t, &ruled, &f, Depth_Off, depth_data("sessionProgress", wire), "F")
			depth_expect(t, &plain, &p, Depth_On, depth_data("sessionProgress", wire), "T")
		} else {
			depth_limited(t, &ruled, &f, Depth_Off, "F")
			depth_limited(t, &plain, &p, Depth_On, "T")
		}
	}
	wrapped := [1]gql.Value{f.value}
	f.value = gql.v_list(wrapped[:])
	depth_limited(t, &ruled, &f, Depth_On, "T")
	f.value = depth_chain(&f, 13)
	wire := depth_wire(13)
	want := depth_data("sessionProgress", wire)

	for body in ([?]string{
		Depth_On,
		`{"query":"query($b: Boolean!) { sessionProgress(sessionId: \"7\", includeChildren: $b) }","variables":{"b":true}}`,
		`{"query":"query($b: Boolean = true) { sessionProgress(sessionId: \"7\", includeChildren: $b) }"}`,
		`{"query":"query($b: Boolean!) { sessionProgress(sessionId: \"7\", includeChildren: true) ...F } fragment F on Query { sessionProgress(includeChildren: $b, sessionId: \"7\") }","variables":{"b":true}}`,
		`{"query":"query Main { sessionProgress(sessionId: \"7\", includeChildren: true) } query Extra { ordinary(sessionId: \"7\", includeChildren: true) }","operationName":"Main"}`,
	}) {
		depth_expect(t, &ruled, &f, body, want, "T")
	}
	depth_expect(t, &ruled, &f, depth_body(`{ renamed: sessionProgress(sessionId: \"7\", includeChildren: true) }`), depth_data("renamed", wire), "T")
	depth_expect(t, &ruled, &f, depth_body(`{ sessionProgress(sessionId: \"7\", includeChildren: true) @skip(if: true) small }`), `{"data":{"small":1}}`, "S")
	for body in ([?]string{
		Depth_Off,
		`{"query":"{ sessionProgress(sessionId: \"7\") }"}`,
		`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: false, other: true) }"}`,
		`{"query":"query($b: Boolean = true) { sessionProgress(sessionId: \"7\", includeChildren: $b) }","variables":{"b":false}}`,
		`{"query":"query sessionProgress($includeChildren: Boolean!) { sessionProgress(sessionId: \"7\") @include(if: $includeChildren) }","variables":{"includeChildren":true}}`,
		`{"query":"query Main { sessionProgress(sessionId: \"7\") } query Extra { sessionProgress(sessionId: \"7\", includeChildren: true) }","operationName":"Main"}`,
	}) {
		depth_limited(t, &ruled, &f, body, "F")
	}
	for c in ([?]struct{document, calls: string}{
		{`{ sessionProgress: ordinary(sessionId: \"7\", includeChildren: true) small }`, "O"},
		{`{ sessionProgress(sessionId: \"7\", includeChildren: true) ordinary(sessionId: \"7\", includeChildren: true) small }`, "TO"},
		{`{ ordinary(sessionId: \"7\", includeChildren: true) sessionProgress(sessionId: \"7\", includeChildren: true) small }`, "O"},
		{`{ a: sessionProgress(sessionId: \"7\", includeChildren: true) b: sessionProgress(sessionId: \"7\") small }`, "TF"},
		{`{ b: sessionProgress(sessionId: \"7\") a: sessionProgress(sessionId: \"7\", includeChildren: true) small }`, "F"},
	}) {
		depth_limited(t, &ruled, &f, depth_body(c.document), c.calls)
	}
	mutation := depth_body(`mutation { sessionProgress(sessionId: \"7\", includeChildren: true) }`)
	depth_limited(t, &ruled, &f, mutation, "Z", write = true, reads = 0)
	f.value = gql.v_int(7)
	depth_expect(t, &ruled, &f, mutation, `{"data":{"sessionProgress":7}}`, "ZW", reads = 0, writes = 1, write = true)
	f.written_value = depth_chain(&f, 13)
	depth_expect(t, &ruled, &f, mutation, INDETERMINATE_REPLY, "ZW", .Failed, .Resolver, reads = 0, writes = 1, write = true)
	f.value, f.written_value = f.written_value, {}
	depth_expect(t, &ruled, &f, Depth_On, want, "T")

	// End the empty mount's lifetime before reusing its own backing storage.
	plain, p = {}, {}
	if !depth_mount(t, &plain, depth_domain(&p, 1)) { return }
	p.value = depth_chain(&p, 12)
	depth_expect(t, &plain, &p, Depth_On, depth_data("sessionProgress", depth_wire(12)), "T")
	p.value = depth_chain(&p, 13)
	depth_limited(t, &plain, &p, Depth_On, "T")
}

@(private = "file")
depth_admission :: proc(t: ^testing.T) {
	d: Dispatcher
	f: Depth_Fixture
	domain := depth_domain(&f, 131)
	// Use an independent required Boolean argument to distinguish omission
	// without a default from omission of the registered false default.
	required_args := [2]gql.Input_Field{f.args[0], f.args[1]}
	required_args[1].has_default = false
	f.queries[6].root.args = required_args[:]
	opaque_arg := [1]gql.Input_Field{{name = "input", type = gql.ty("DepthOpaque")}}
	f.queries[7].root.args = opaque_arg[:]
	domain.queries, domain.types = f.queries[:], f.types[:]
	if !depth_mount(t, &d, domain) { return }
	f.value = depth_chain(&f, 13)
	wire := depth_wire(13)
	want := depth_data("sessionProgress", wire)

	for c in ([?]struct{body: string, code: gql.Error_Code}{
		{`{"query":`, .Bad_Request},
		{`{"query":"?"}`, .Syntax},
		{`{"query":"{ small }","variables":{"x":1,"x":2}}`, .Bad_Request},
		{`{"query":"{ small }","limit":131}`, .Bad_Request},
		{`{"query":"query A { small } query B { small }"}`, .Operation_Selection},
		{`{"query":"query A { small }","operationName":"absent"}`, .Operation_Selection},
		{`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: null) }"}`, .Coercion},
		{`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: 1) }"}`, .Coercion},
		{`{"query":"{ sessionProgress(sessionId: 7, includeChildren: true) }"}`, .Coercion},
		{`{"query":"{ sessionProgress(includeChildren: true) }"}`, .Coercion},
		{`{"query":"{ required(sessionId: \"7\") }"}`, .Coercion},
		{`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true, includeChildren: true) }"}`, .Validation},
		{`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true, limit: 131) }"}`, .Validation},
		{`{"query":"{ a: sessionProgress(sessionId: \"7\", includeChildren: true) a: sessionProgress(sessionId: \"7\") @skip(if: true) }"}`, .Validation},
		{`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true) ghost @skip(if: true) }"}`, .Unknown_Field},
		{`{"query":"query Main { sessionProgress(sessionId: \"7\", includeChildren: true) } query Extra { ghost }","operationName":"Main"}`, .Unknown_Field},
		{`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true) ...F } fragment F on Query { ...F }"}`, .Validation},
		{`{"query":"query($b: Boolean!) { sessionProgress(sessionId: \"7\", includeChildren: $b) }","variables":{"b":"true"}}`, .Coercion},
		{`{"query":"query($b: JSON) { sessionProgress(sessionId: \"7\", includeChildren: $b) }","variables":{"b":true}}`, .Validation},
	}) {
		depth_error(t, &d, &f, c.body, c.code)
	}

	failed := `{"data":null,"errors":[{"message":"Resolver failed","path":["sessionProgress"],"extensions":{"code":"RESOLVER"}}]}`
	for id in ([?]string{"", "0", "07", "18446744073709551616"}) {
		body := depth_body(depth_join({`{ sessionProgress(sessionId: \"`, id, `\", includeChildren: true) small }`}))
		depth_expect(t, &d, &f, body, failed, "T", .Failed, .Resolver, reads = 0)
	}
	f.live = false
	depth_expect(t, &d, &f, Depth_On, failed, "", .Failed, .Resolver)
	f.live, f.revoke_on_enter = true, true
	depth_expect(t, &d, &f, Depth_On, failed, "T", .Failed, .Resolver, reads = 0)
	testing.expect_value(t, f.grant_calls, 3)
	f.revoke_on_enter = false
	depth_expect(t, &d, &f, Depth_On, want, "T")

	for width in 128 ..= 129 {
		body := depth_join({`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true) }","variables":{"unused":[7`,
			depth_repeat(",7", width - 1), "]}}"})
		if width == 128 {
			depth_expect(t, &d, &f, body, want, "T")
		} else {
			depth_error(t, &d, &f, body, .Resource_Limit, .Container_Entries)
		}
	}
	for level in 12 ..= 13 {
		input := depth_wire(level)
		opaque := depth_join({`{"v":`, depth_wire(level - 1), "}"})
		tree := depth_join({"tree { ", depth_repeat("child { ", level - 2), "n", depth_repeat(" }", level - 2), " }"})
		// A real recursive output type keeps selection depth independent of
		// coercion and the extended raw depth on the progress result.
		tree_fields: [11]gql.Field_Value
		tree_fields[0] = {"n", gql.v_int(7)}
		f.tree = gql.v_obj(tree_fields[:1])
		for i in 1 ..< len(tree_fields) {
			tree_fields[i] = {"child", f.tree}
			f.tree = gql.v_obj(tree_fields[i:i+1])
		}
		defer f.tree = {}
		tree_wire := depth_join({depth_repeat(`{"child":`, 10), `{"n":7}`, depth_repeat("}", 10)})
		fragment_parts: [13]string
		fragment_parts[0] = "{ ...F01 }"
		for i in 1 ..< level {
			open := depth_join({" fragment ", depth_numbered("F", i), " on Query {"})
			child := depth_join({" ...", depth_numbered("F", i + 1)})
			if i == level - 1 { child = ` sessionProgress(sessionId: \"7\", includeChildren: true)` }
			fragment_parts[i] = depth_join({open, child, " }"})
		}
		both := depth_join({`{"data":{"sessionProgress":`, wire, `,"echo":`, input, `}}`})
		for c in ([?]struct{body, response, calls: string}{
			{depth_join({`{"query":"query($x: JSON) { sessionProgress(sessionId: \"7\", includeChildren: true) echo(input: $x) }","variables":{"x":`, input, `}}`}), both, "TE"},
			{depth_join({`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true) }","variables":{"unused":`, input, `}}`}), want, "T"},
			{depth_body(depth_join({`{ sessionProgress(sessionId: \"7\", includeChildren: true) echo(input: `, input, `) }`})), both, "TE"},
			{depth_body(depth_join({`query($x: JSON = `, input, `) { sessionProgress(sessionId: \"7\", includeChildren: true) echo(input: $x) }`})), both, "TE"},
			{depth_join({`{"query":"query($x: DepthOpaque) { sessionProgress(sessionId: \"7\", includeChildren: true) opaque(input: $x) }","variables":{"x":`, opaque, `}}`}),
			 depth_join({`{"data":{"sessionProgress":`, wire, `,"opaque":`, opaque, `}}`}), "TE"},
			{depth_body(depth_join(fragment_parts[:level])), want, "T"},
			{depth_body(depth_join({`{ sessionProgress(sessionId: \"7\", includeChildren: true) `, tree, " }"})),
			 depth_join({`{"data":{"sessionProgress":`, wire, `,"tree":`, tree_wire, `}}`}), "TG"},
			{depth_body(depth_join({`{ sessionProgress(sessionId: \"7\", includeChildren: true) tree @skip(if: true) `, tree[5:], " }"})), want, "T"},
			{depth_join({`{"query":"query Main { sessionProgress(sessionId: \"7\", includeChildren: true) } query Extra { `, tree, ` }","operationName":"Main"}`}), want, "T"},
		}) {
			if level == 12 {
				depth_expect(t, &d, &f, c.body, c.response, c.calls)
			} else {
				depth_error(t, &d, &f, c.body, .Resource_Limit, .Depth)
			}
		}

		defaults: Dispatcher
		df, storage: Depth_Fixture
		with_default := depth_domain(&df, 131)
		df.echo_arg[0].default, df.echo_arg[0].has_default = depth_chain(&storage, level), true
		if !testing.expect_value(t, register(&defaults, with_default), Register_Error.None) { return }
		if level == 12 {
			if !testing.expect_value(t, mount(&defaults), gql.Config_Error.None) { return }
			df.value = depth_chain(&df, 13)
			depth_expect(t, &defaults, &df, depth_body(`{ sessionProgress(sessionId: \"7\", includeChildren: true) echo }`), both, "TE")
		} else {
			testing.expect_value(t, mount(&defaults), gql.Config_Error.Bad_Default)
			depth_unpublished(t, &defaults, &df)
		}
	}
	depth_error(t, &d, &f, depth_join({`{"query":"?","variables":{"unused":`, depth_wire(13), "}}"}),
		.Resource_Limit, .Depth)
}

@(private = "file")
depth_authority :: proc(t: ^testing.T) {
	for swapped in ([?]bool{false, true}) {
		d: Dispatcher
		f, other: Depth_Fixture
		ruled := depth_domain(&f, 131)
		ruled.queries, ruled.mutations = ruled.queries[:1], nil
		field := "ordinary" if swapped else "sessionProgress"
		f.queries[0].authority = lw.Graphql_Authority{field, .Read, false}
		if !testing.expect_value(t, register(&d, ruled), Register_Error.None) { return }
		plain := depth_domain(&other, 0)
		plain.key, plain.queries, plain.mutations = "other", plain.queries[1:3], nil
		other.queries[1].authority = lw.Graphql_Authority{"ordinary", .Read, false}
		if !depth_mount(t, &d, plain) { return }
		f.value, other.value = depth_chain(&f, 13), gql.v_int(7)
		if !swapped {
			depth_expect(t, &d, &f, Depth_On, depth_data("sessionProgress", depth_wire(13)), "T")
			f.granted = false
		}
		depth_error(t, &d, &f, depth_body(`{ ordinary: sessionProgress(sessionId: \"7\", includeChildren: true) }`), .Forbidden)
		testing.expect_value(t, other.call_count, 0)
		if !swapped {
			f.granted, other.granted = true, false
			for body in ([?]string{
				`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true) ordinary(sessionId: \"7\") }"}`,
				`{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true) ordinary(sessionId: \"7\") @skip(if: true) }"}`,
				`{"query":"query A { sessionProgress(sessionId: \"7\", includeChildren: true) } query B { ordinary(sessionId: \"7\") }","operationName":"A"}`,
			}) {
				depth_error(t, &d, &f, body, .Forbidden)
				testing.expect_value(t, other.call_count, 0)
			}
		}
	}
}

@(private = "file")
depth_input_budgets :: proc(t: ^testing.T) {
	document :: "{ sessionProgress(sessionId: \"7\", includeChildren: true) }"
	diamond :: `{"query":"{ ...F ...F } fragment F on Query { sessionProgress(sessionId: \"7\", includeChildren: true) ...G } fragment G on Query { small @skip(if: true) }"}`
	aliases :: `{"query":"{ a: sessionProgress(sessionId: \"7\", includeChildren: true) b: small @skip(if: true) }"}`
	for kind in ([?]gql.Limit_Kind{.Body_Bytes, .Document_Bytes, .Tokens, .Input_Value_Nodes, .Selections, .Aliases, .Fragment_Expansions, .Root_Fields}) {
		for over in 0 ..= 1 {
			d: Dispatcher
			f: Depth_Fixture
			domain := depth_domain(&f, 131)
			body, key := string(Depth_On), "sessionProgress"
			#partial switch kind {
			case .Body_Bytes: domain.limits.body_bytes = len(Depth_On) - over
			case .Document_Bytes: domain.limits.document_bytes = len(document) - over
			case .Tokens: domain.limits.tokens = 11 - over
			case .Input_Value_Nodes: domain.limits.input_value_nodes = 2 - over
			case .Selections: domain.limits.selections, body = 8 - over, diamond
			case .Aliases: domain.limits.aliases, body, key = 2 - over, aliases, "a"
			case .Fragment_Expansions: domain.limits.fragment_expansions, body = 4 - over, diamond
			case .Root_Fields:
				domain.limits.root_fields = 1
				body = depth_body(depth_join({`{ sessionProgress(sessionId: \"7\", includeChildren: true)`,
					depth_repeat(" small @skip(if: true)", ROOT_FIELDS - 1 + over), " }"}))
			}
			if !depth_mount(t, &d, domain) { return }
			f.value = depth_chain(&f, 13)
			if over == 0 {
				depth_expect(t, &d, &f, body, depth_data(key, depth_wire(13)), "T")
			} else {
				depth_error(t, &d, &f, body, .Resource_Limit, kind)
			}
		}
	}
}

@(private = "file")
depth_output_budgets :: proc(t: ^testing.T) {
	for over in 0 ..= 1 {
		d: Dispatcher
		f: Depth_Fixture
		if !depth_mount(t, &d, depth_domain(&f, 131)) { return }
		width := d.limits.container_entries + over
		fields: [129]gql.Field_Value
		items: [129]gql.Value
		keys: [129]string
		for i in 0 ..< width {
			name := depth_numbered("k", i)
			fields[i], items[i] = {name, gql.v_int(7)}, gql.v_int(7)
			keys[i] = depth_join({`,"`, name, `":7`})
		}
		for shape in ([?]struct{value: gql.Value, wire: string}{
			{gql.v_list(items[:width]), depth_join({"[7", depth_repeat(",7", width - 1), "]"})},
			{gql.v_obj(fields[:width]), depth_join({"{", depth_join(keys[:width])[1:], "}"})},
		}) {
			f.value = depth_chain(&f, 13, shape.value)
			if over == 0 {
				depth_expect(t, &d, &f, Depth_On, depth_data("sessionProgress", depth_wire(13, shape.wire)), "T")
			} else {
				depth_limited(t, &d, &f, depth_body(`{ sessionProgress(sessionId: \"7\", includeChildren: true) small }`), "T", .Container_Entries)
			}
		}
	}
	for kind in ([?]gql.Limit_Kind{.Result_Nodes, .Projected_Nodes}) {
		for over in 0 ..= 1 {
			d: Dispatcher
			f: Depth_Fixture
			domain := depth_domain(&f, 131)
			// Each alias independently consumes 131 raw and projected nodes.
			if kind == .Result_Nodes { domain.limits.result_nodes = 262 - over }
			if kind == .Projected_Nodes { domain.limits.projected_nodes = 262 - over }
			if !depth_mount(t, &d, domain) { return }
			f.value = depth_chain(&f, 131)
			wire := depth_wire(131)
			if over == 0 {
				depth_expect(t, &d, &f, depth_body(`{ a: sessionProgress(sessionId: \"7\", includeChildren: true) b: sessionProgress(sessionId: \"7\", includeChildren: true) }`),
					depth_join({`{"data":{"a":`, wire, `,"b":`, wire, `}}`}), "TT")
			} else {
				depth_limited(t, &d, &f, depth_body(`{ a: sessionProgress(sessionId: \"7\", includeChildren: true) b: sessionProgress(sessionId: \"7\", includeChildren: true) small }`), "TT", kind)
			}
		}
	}
	for over in 0 ..= 1 {
		d: Dispatcher
		f: Depth_Fixture
		domain := depth_domain(&f, 131)
		text := depth_repeat("\x01", 80)
		quoted := depth_join({`"`, depth_repeat(`\u0001`, 80), `"`})
		field := [1]gql.Field_Value{{"\n\"\\", gql.v_str(text)}}
		wire := depth_wire(13, depth_join({`{"\n\"\\":`, quoted, "}"}))
		want := depth_data("sessionProgress", wire)
		domain.limits.response_bytes = len(want) - over
		if !depth_mount(t, &d, domain) { return }
		f.value = depth_chain(&f, 13, gql.v_obj(field[:]))
		if over == 0 {
			depth_expect(t, &d, &f, Depth_On, want, "T")
		} else {
			depth_limited(t, &d, &f, Depth_On, "T", .Response_Bytes)
			depth_limited(t, &d, &f, depth_body(`{ sessionProgress(sessionId: \"7\", includeChildren: true) small }`), "T", .Response_Bytes)
		}
	}
	{
		d: Dispatcher
		f: Depth_Fixture
		domain := depth_domain(&f, 131)
		domain.limits.response_bytes = 512
		if !depth_mount(t, &d, domain) { return }
		prefix :: `{"data":{"fault":null,"sessionProgress":`
		suffix :: `},"errors":[{"message":"Resolver failed","path":["fault"],"extensions":{"code":"RESOLVER"}}]}`
		// The exact-fit reply includes the prior nullable error and both final sections.
		payload := 512 - len(prefix) - len(suffix) - 24 - 2
		text := depth_repeat("x", payload)
		f.value = depth_chain(&f, 13, gql.v_str(text))
		want := depth_join({prefix, depth_wire(13, depth_join({`"`, text, `"`})), suffix})
		depth_expect(t, &d, &f, depth_body(`{ fault sessionProgress(sessionId: \"7\", includeChildren: true) }`), want, "XT", .Partial, .Resolver)
		f.value = depth_chain(&f, 13, gql.v_str(depth_repeat("x", payload + 1)))
		depth_limited(t, &d, &f, depth_body(`{ fault sessionProgress(sessionId: \"7\", includeChildren: true) small }`), "XT", .Response_Bytes)
		f.value = depth_chain(&f, 132)
		f.fail_progress = true
		depth_expect(t, &d, &f, depth_body(`{ sessionProgress(sessionId: \"7\", includeChildren: true) small }`),
			`{"data":null,"errors":[{"message":"Resolver failed","path":["sessionProgress"],"extensions":{"code":"RESOLVER"}}]}`,
			"T", .Failed, .Resolver)
	}
	{
		d: Dispatcher
		f: Depth_Fixture
		domain := depth_domain(&f, 131)
		domain.limits.result_nodes = 131
		if !depth_mount(t, &d, domain) { return }
		f.value = depth_chain(&f, 132)
		// Depth wins over the simultaneous 132nd raw node charge.
		depth_limited(t, &d, &f, Depth_On, "T")
		f.value = depth_chain(&f, 13)
		hidden := [2]gql.Field_Value{{"n", gql.v_int(7)}, {"hidden", f.value}}
		f.tree = gql.v_obj(hidden[:])
		depth_limited(t, &d, &f, depth_body("{ tree { n } small }"), "G")
	}
	{
		d: Dispatcher
		f: Depth_Fixture
		if !depth_mount(t, &d, depth_domain(&f, gql.MAX_DEPTH_LIMIT)) { return }
		f.value = depth_chain(&f, 256)
		depth_expect(t, &d, &f, Depth_On, depth_data("sessionProgress", depth_wire(256)), "T")
		f.value = depth_chain(&f, 257)
		depth_limited(t, &d, &f, Depth_On, "T")
	}
}

@(private = "file")
Depth_Allocator :: struct {
	backing: mem.Allocator,
	stop, attempts, resizes, denied_size: int,
	denied: bool,
	last: rawptr,
}

@(private = "file")
depth_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	probe := cast(^Depth_Allocator)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if probe.attempts == probe.stop {
			if !probe.denied { probe.denied_size = size }
			probe.denied = true
			return nil, .Out_Of_Memory
		}
		probe.attempts += 1
		if mode == .Resize || mode == .Resize_Non_Zeroed { probe.resizes += 1 }
		bytes, err := probe.backing.procedure(probe.backing.data, mode, size, alignment, old, old_size, loc)
		probe.last = raw_data(bytes)
		return bytes, err
	}
	return probe.backing.procedure(probe.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
depth_mount_allocated :: proc(d: ^Dispatcher, a: mem.Allocator) -> gql.Config_Error {
	context.allocator = a
	return mount(d)
}

@(private = "file")
depth_allocations :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)
	backing := mem.tracking_allocator(&track)
	mount_count := 0
	for ordinal := -1; ordinal < mount_count; ordinal += 1 {
		d: Dispatcher
		f: Depth_Fixture
		if !testing.expect_value(t, register(&d, depth_domain(&f, 131)), Register_Error.None) { return }
		probe := Depth_Allocator{backing = backing, stop = ordinal}
		err := depth_mount_allocated(&d, {procedure = depth_alloc, data = &probe})
		if ordinal == -1 {
			if !testing.expect_value(t, err, gql.Config_Error.None) { return }
			mount_count = probe.attempts
			testing.expect(t, mount_count > 0)
		} else {
			testing.expectf(t, probe.denied && err == .Out_Of_Memory, "mount allocation ordinal %d", ordinal)
			depth_unpublished(t, &d, &f)
			if !testing.expect_value(t, mount(&d), gql.Config_Error.None) { return }
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	d: Dispatcher
	f: Depth_Fixture
	if !depth_mount(t, &d, depth_domain(&f, 131)) { return }
	f.copy_value = true
	f.value = gql.v_str(depth_repeat("x", 8192))
	want := depth_data("sessionProgress", depth_wire(13, depth_join({`"`, f.value.s, `"`})))
	request_count := 0
	for ordinal := -1; ordinal < request_count; ordinal += 1 {
		probe := Depth_Allocator{backing = backing, stop = ordinal}
		a := mem.Allocator{procedure = depth_alloc, data = &probe}
		attempt := attempt_of()
		reply, answered := depth_request(&d, &f, &attempt, Depth_On, a, false)
		if ordinal == -1 {
			request_count = probe.attempts
			testing.expect(t, answered && !probe.denied && request_count > 1 && probe.resizes > 0)
			testing.expect_value(t, string(f.calls[:f.call_count]), "T")
			testing.expect_value(t, attempt.used, u8(1))
			testing.expect_value(t, string(reply.body), want)
			testing.expect_value(t, len(track.allocation_map), 1)
			entry, live := track.allocation_map[raw_data(reply.body)]
			testing.expect(t, live && entry.size == len(want) && raw_data(reply.body) == probe.last)
		} else {
			testing.expectf(t, probe.denied && !answered && reply.body == nil, "request allocation ordinal %d", ordinal)
			if ordinal == request_count - 1 {
				testing.expect_value(t, string(f.calls[:f.call_count]), "T")
				testing.expect_value(t, attempt.used, u8(1))
				testing.expect_value(t, probe.denied_size, len(want))
			}
		}
		gql.destroy_response(&reply, a)
		testing.expect(t, d.active == nil && !f.double_enter)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		depth_expect(t, &d, &f, Depth_On, want, "T")
	}
}

@(test)
webdispatch_result_depth_is_field_local :: proc(t: ^testing.T) {
	depth_registration(t)
	depth_field_cases(t)
	depth_admission(t)
	depth_authority(t)
	depth_input_budgets(t)
	depth_output_budgets(t)
	depth_allocations(t)
}
