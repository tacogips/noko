#+test
package flowapi

import "core:testing"
import ph "../planhost"
import gql "../../vendor/odin-graphql/graphql"

@(private="file")
pair :: proc(name, value: string, storage: []gql.Field_Value) -> gql.Value {
	storage[0] = {CATALOG_PARAM_NAME, gql.v_str(name)}
	storage[1] = {CATALOG_PARAM_VALUE, gql.v_str(value)}
	return gql.v_obj(storage[:2])
}

@(test)
catalog_params_decode_test :: proc(t: ^testing.T) {
	a, b: [2]gql.Field_Value
	items := [2]gql.Value{pair("topic", "a=b é", a[:]), pair("depth", "3", b[:])}
	set: ph.Input_Set
	testing.expect(t, catalog_decode_params(&set, gql.v_list(items[:])))
	view := ph.input_view(&set)
	testing.expect_value(t, len(view.bindings), 2)
	testing.expect_value(t, view.bindings[0].name, "topic")
	testing.expect_value(t, view.bindings[0].value, "a=b é")
	testing.expect_value(t, view.bindings[1].name, "depth")
	// An empty list is the exact empty input.
	empty: ph.Input_Set
	testing.expect(t, catalog_decode_params(&empty, gql.v_list(nil)))
	testing.expect(t, ph.inputs_empty(ph.input_view(&empty)))
}

@(test)
catalog_params_reject_shape_test :: proc(t: ^testing.T) {
	good: [2]gql.Field_Value
	bad_items := [?]gql.Value{
		gql.v_str("topic"),
		gql.v_null(),
		gql.v_obj(nil),
		gql.v_obj([]gql.Field_Value{{CATALOG_PARAM_NAME, gql.v_str("x")}}),
		gql.v_obj([]gql.Field_Value{{CATALOG_PARAM_NAME, gql.v_str("x")}, {CATALOG_PARAM_NAME, gql.v_str("y")}}),
		gql.v_obj([]gql.Field_Value{{CATALOG_PARAM_NAME, gql.v_str("x")}, {CATALOG_PARAM_VALUE, gql.v_int(1)}}),
		gql.v_obj([]gql.Field_Value{{CATALOG_PARAM_NAME, gql.v_str("x")}, {CATALOG_PARAM_VALUE, gql.v_null()}}),
		gql.v_obj([]gql.Field_Value{{CATALOG_PARAM_NAME, gql.v_str("x")}, {"other", gql.v_str("y")}}),
	}
	for item in bad_items {
		set: ph.Input_Set
		one := [1]gql.Value{item}
		testing.expect(t, !catalog_decode_params(&set, gql.v_list(one[:])))
	}
	// No coercion of null, scalars or objects to a list.
	set: ph.Input_Set
	testing.expect(t, !catalog_decode_params(&set, gql.v_null()))
	testing.expect(t, !catalog_decode_params(&set, gql.Value{}))
	testing.expect(t, !catalog_decode_params(&set, gql.v_str("a=b")))
	testing.expect(t, !catalog_decode_params(&set, pair("x", "y", good[:])))
	testing.expect(t, !catalog_decode_params(nil, gql.v_list(nil)))
}

@(test)
catalog_dependencies_decode_test :: proc(t: ^testing.T) {
	ids := [2]gql.Value{gql.v_str("alpha"), gql.v_str("beta")}
	set: ph.Input_Set
	testing.expect(t, catalog_decode_dependencies(&set, gql.v_list(ids[:])))
	view := ph.input_view(&set)
	testing.expect_value(t, len(view.dependencies), 2)
	testing.expect_value(t, view.dependencies[1], "beta")
	for bad in ([]gql.Value{gql.v_null(), gql.v_str("alpha"), gql.Value{}, gql.v_obj(nil)}) {
		other: ph.Input_Set
		testing.expect(t, !catalog_decode_dependencies(&other, bad))
	}
	for item in ([]gql.Value{gql.v_null(), gql.v_int(1), gql.v_list(nil)}) {
		other: ph.Input_Set
		one := [1]gql.Value{item}
		testing.expect(t, !catalog_decode_dependencies(&other, gql.v_list(one[:])))
	}
}

@(test)
catalog_reject_implicit_list_test :: proc(t: ^testing.T) {
	fields: [2]gql.Field_Value
	one_pair := [1]gql.Value{pair("topic", "x", fields[:])}
	one_id := [1]gql.Value{gql.v_str("alpha")}
	implicit :: proc(value: gql.Value) -> gql.Value {
		out := value
		out.implicit_list = true
		return out
	}
	// A singleton wrapped by the engine is refused for both kinds, even when
	// the wrapped item has the right shape.
	params_set, deps_set: ph.Input_Set
	testing.expect(t, !catalog_decode_params(&params_set, implicit(gql.v_list(one_pair[:]))))
	testing.expect(t, !catalog_decode_dependencies(&deps_set, implicit(gql.v_list(one_id[:]))))
	testing.expect(t, ph.inputs_empty(ph.input_view(&params_set)))
	testing.expect(t, ph.inputs_empty(ph.input_view(&deps_set)))
	// An implicit empty wrapper is refused too, while an explicit empty list stays exact.
	empty_set: ph.Input_Set
	testing.expect(t, !catalog_decode_params(&empty_set, implicit(gql.v_list(nil))))
	testing.expect(t, !catalog_decode_dependencies(&empty_set, implicit(gql.v_list(nil))))
	testing.expect(t, catalog_decode_params(&empty_set, gql.v_list(nil)))
	testing.expect(t, catalog_decode_dependencies(&empty_set, gql.v_list(nil)))
	// Explicit one item lists are still accepted.
	explicit_params, explicit_deps: ph.Input_Set
	testing.expect(t, catalog_decode_params(&explicit_params, gql.v_list(one_pair[:])))
	testing.expect(t, catalog_decode_dependencies(&explicit_deps, gql.v_list(one_id[:])))
	// The same refusal holds through the once per kind entry point.
	set: ph.Input_Set
	seen: bit_set[Catalog_Input_Kind]
	testing.expect(t, !catalog_decode_input(&set, &seen, .Dependencies, implicit(gql.v_list(one_id[:]))))
	testing.expect(t, ph.inputs_empty(ph.input_view(&set)))
}

@(test)
catalog_inputs_limits_test :: proc(t: ^testing.T) {
	fields: [ph.MAX_INPUT_BINDINGS+1][2]gql.Field_Value
	pairs: [ph.MAX_INPUT_BINDINGS+1]gql.Value
	ids: [ph.MAX_INPUT_DEPENDENCIES+1]gql.Value
	for i in 0..<len(pairs) { pairs[i] = pair("n", "v", fields[i][:]); ids[i] = gql.v_str("id") }
	full, over: ph.Input_Set
	testing.expect(t, catalog_decode_params(&full, gql.v_list(pairs[:ph.MAX_INPUT_BINDINGS])))
	testing.expect(t, !catalog_decode_params(&over, gql.v_list(pairs[:])))
	testing.expect_value(t, over.n_pairs, ph.MAX_INPUT_BINDINGS)
	full, over = {}, {}
	testing.expect(t, catalog_decode_dependencies(&full, gql.v_list(ids[:ph.MAX_INPUT_DEPENDENCIES])))
	testing.expect(t, !catalog_decode_dependencies(&over, gql.v_list(ids[:])))
	// The total byte limit is checked before text is stored.
	big := make([]u8, ph.MAX_INPUT_BYTES)
	defer delete(big)
	text := string(big)
	bytes_set: ph.Input_Set
	two: [2][2]gql.Field_Value
	list := [2]gql.Value{pair("", text, two[0][:]), pair("x", "", two[1][:])}
	testing.expect(t, !catalog_decode_params(&bytes_set, gql.v_list(list[:])))
	testing.expect_value(t, bytes_set.n_pairs, 1)
}

@(test)
catalog_decode_input_once_test :: proc(t: ^testing.T) {
	set: ph.Input_Set
	seen: bit_set[Catalog_Input_Kind]
	testing.expect(t, catalog_decode_input(&set, &seen, .Params, gql.v_list(nil)))
	testing.expect(t, !catalog_decode_input(&set, &seen, .Params, gql.v_list(nil)))
	testing.expect(t, catalog_decode_input(&set, &seen, .Dependencies, gql.v_list(nil)))
	testing.expect(t, !catalog_decode_input(&set, &seen, .None, gql.v_list(nil)))
	testing.expect(t, !catalog_decode_input(&set, nil, .Params, gql.v_list(nil)))
}

@(test)
catalog_input_kind_test :: proc(t: ^testing.T) {
	kind, right := catalog_input_kind(CATALOG_PARAMS)
	testing.expect(t, kind == .Params && !right && !catalog_input_compare_field(CATALOG_PARAMS))
	kind, right = catalog_input_kind(CATALOG_LEFT_DEPENDENCIES)
	testing.expect(t, kind == .Dependencies && !right && catalog_input_compare_field(CATALOG_LEFT_DEPENDENCIES))
	kind, right = catalog_input_kind(CATALOG_RIGHT_PARAMS)
	testing.expect(t, kind == .Params && right && catalog_input_compare_field(CATALOG_RIGHT_PARAMS))
	kind, right = catalog_input_kind(CATALOG_RIGHT_DEPENDENCIES)
	testing.expect(t, kind == .Dependencies && right)
	kind, _ = catalog_input_kind("id")
	testing.expect(t, kind == .None)
}

@(test)
catalog_input_descriptors_test :: proc(t: ^testing.T) {
	has :: proc(args: []gql.Input_Field, name: string) -> bool {
		for arg in args {
			// An optional list of non-null items, so [T!].
			if arg.name == name { return len(arg.type.wrap) == 2 && arg.type.wrap[0] == .List && arg.type.wrap[1] == .Non_Null }
		}
		return false
	}
	for field in CATALOG_FIELDS {
		storage: [10]gql.Input_Field
		args := catalog_input_fields(field.action, &storage)
		content := field.action == .Show || field.action == .Export || field.action == .Inspect || field.action == .Validate || field.action == .Update || field.action == .Restore
		testing.expect_value(t, has(args, CATALOG_PARAMS), content)
		testing.expect_value(t, has(args, CATALOG_DEPENDENCIES), content)
		for name in ([]string{CATALOG_LEFT_PARAMS, CATALOG_LEFT_DEPENDENCIES, CATALOG_RIGHT_PARAMS, CATALOG_RIGHT_DEPENDENCIES}) {
			testing.expect_value(t, has(args, name), field.action == .Compare)
		}
	}
}

@(test)
catalog_schema_input_types_test :: proc(t: ^testing.T) {
	storage: Catalog_Schema_Storage
	testing.expect(t, catalog_schema_init(&storage, {.Read, .Source, .Author, .Delete}, catalog_probe_resolve))
	found_input, found_param := false, false
	for def in storage.schema.types {
		if def.name == "CatalogInput" {
			found_input = true
			testing.expect_value(t, len(def.inputs), 4)
		}
		if def.name == CATALOG_PARAM_TYPE {
			found_param = true
			testing.expect_value(t, len(def.inputs), 2)
			for input in def.inputs { testing.expect(t, len(input.type.wrap) == 1 && input.type.wrap[0] == .Non_Null) }
		}
	}
	testing.expect(t, found_input && found_param)
}
