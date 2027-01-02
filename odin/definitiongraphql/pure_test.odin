#+test
package definitiongraphql

import "core:mem/virtual"
import "core:testing"
import gql "../../vendor/odin-graphql/graphql"

@(test)
versions_are_positive_decimal_without_leading_zero :: proc(t: ^testing.T) {
	value, ok := parse_version("9223372036854775807")
	testing.expect(t, ok && value == max(i64))
	for bad in ([6]string{"", "0", "01", "-1", "+1", "9223372036854775808"}) {
		_, admitted := parse_version(bad)
		testing.expect(t, !admitted, bad)
	}
}

@(test)
differences_escape_pointers_and_change_arrays_as_units :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	before, before_ok := json_parse(`{"l":[1,2],"c~":null,"a/b":1,"same":{"y":1,"x":2}}`, a)
	after, after_ok := json_parse(`{"a/b":2,"l":[2],"same":{"x":2,"y":1}}`, a)
	testing.expect(t, before_ok && after_ok)
	rows := json_diff(before, after, a)
	testing.expect_value(t, len(rows), 3)
	if len(rows) != 3 {return}
	testing.expect_value(t, rows[0].path, "/a~1b")
	testing.expect_value(t, rows[1].path, "/c~0")
	testing.expect_value(t, rows[1].op, "remove")
	testing.expect_value(t, rows[1].before, "null")
	testing.expect(t, !rows[1].has_after)
	testing.expect_value(t, rows[2].before, "[1,2]")
	testing.expect_value(t, rows[2].after, "[2]")
}

@(test)
patches_apply_in_order_or_not_at_all :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	document, _ := json_parse(`{"a/b":[1],"n":1.50}`, a)
	patch, ok := parse_patch(`[{"op":"add","path":"/a~1b/-","value":"é\n"},{"op":"test","path":"/a~1b/0","value":1},{"op":"replace","path":"/a~1b/0","value":2},{"op":"remove","path":"/n"}]`, a)
	testing.expect(t, ok)
	testing.expect(t, apply_patch(&document, patch, a))
	testing.expect_value(t, json_write(document, a), "{\"a/b\":[2,\"é\\n\"]}")
	for refused in ([4]string {
		`[{"op":"remove","path":""}]`,
		`[{"op":"remove","path":"/absent"}]`,
		`[{"op":"replace","path":"/a~1b/01","value":0}]`,
		`[{"op":"test","path":"/a~1b/0","value":7}]`,
	}) {
		operations, parsed := parse_patch(refused, a)
		testing.expect(t, parsed, refused)
		testing.expect(t, !apply_patch(&document, operations, a), refused)
	}
	for malformed in ([6]string {
		`{}`,
		`[{"op":"remove","path":"/n","value":1}]`,
		`[{"op":"add","path":"/n"}]`,
		`[{"op":"move","path":"/n","value":1}]`,
		`[{"op":"add","path":"n","value":1}]`,
		`[{"op":"add","op":"add","path":"/n","value":1}]`,
	}) {
		_, parsed := parse_patch(malformed, a)
		testing.expect(t, !parsed, malformed)
	}
}

@(test)
composition_refuses_repeated_names :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	storage := new(Schema_Storage, a)
	definitions := register(storage, resolve)
	_, twice := compose({definitions, definitions}, a)
	testing.expect(t, !twice)
	fields := [1]gql.Field_Def{{"ok", gql.ty_nn("Boolean")}}
	types := [1]gql.Type_Def{{name = "Unrelated", kind = .Object, fields = fields[:]}}
	queries := [1]gql.Root{{name = "unrelated", result = gql.ty("Unrelated"), resolve = resolve}}
	schema, composed := compose({definitions, {types = types[:], queries = queries[:]}}, a)
	testing.expect(t, composed)
	testing.expect_value(t, len(schema.queries), QUERY_COUNT + 1)
	testing.expect_value(t, len(schema.mutations), MUTATION_COUNT)
	_, err := gql.mount(schema, authorize, nil, limits())
	testing.expect_value(t, err, gql.Config_Error.None)
}

@(test)
routing_admits_only_definition_operations :: proc(t: ^testing.T) {
	api := new(Api)
	defer free(api)
	init(api, {id = "local", grants = {.Read}}, {})
	mine := `{"query":"mutation { undoWorkflowDefinition(input: {workflowName: \"a\", expectedVersionId: \"1\", expectedRevision: 1}) { version { revision } } }"}`
	other := `{"query":"{ catalogList { bytes } }"}`
	testing.expect(t, admits(api, transmute([]u8)mine))
	testing.expect(t, !admits(api, transmute([]u8)other))
}
