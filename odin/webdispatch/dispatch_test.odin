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
