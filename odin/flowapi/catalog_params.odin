package flowapi

import ph "../planhost"
import gql "../../vendor/odin-graphql/graphql"

// Explicit catalog inputs. Parameters and dependency permissions are optional
// lists on each content field. Omission means empty. The decoders below accept
// only a real list of the declared shape. An explicit null, a scalar or an
// object of another shape is refused, and nothing falls back to an empty set.
// A list the engine made from a single value is refused as well.
// Strings are borrowed from the request value. Content rules stay with
// flowplan, so only counts and capacity are checked here.

CATALOG_PARAMS :: "params"
CATALOG_DEPENDENCIES :: "dependencies"
CATALOG_LEFT_PARAMS :: "leftParams"
CATALOG_LEFT_DEPENDENCIES :: "leftDependencies"
CATALOG_RIGHT_PARAMS :: "rightParams"
CATALOG_RIGHT_DEPENDENCIES :: "rightDependencies"
CATALOG_PARAM_TYPE :: "CatalogParam"
CATALOG_PARAM_NAME :: "name"
CATALOG_PARAM_VALUE :: "value"

Catalog_Input_Kind :: enum u8 { None, Params, Dependencies }

// Which list a field name carries. Compare sides are told apart by the caller.
catalog_input_kind :: proc(name: string) -> (kind: Catalog_Input_Kind, right: bool) {
	switch name {
	case CATALOG_PARAMS, CATALOG_LEFT_PARAMS: return .Params, false
	case CATALOG_DEPENDENCIES, CATALOG_LEFT_DEPENDENCIES: return .Dependencies, false
	case CATALOG_RIGHT_PARAMS: return .Params, true
	case CATALOG_RIGHT_DEPENDENCIES: return .Dependencies, true
	}
	return .None, false
}

// True for the side-prefixed names that only compare accepts.
catalog_input_compare_field :: proc(name: string) -> bool {
	switch name {
	case CATALOG_LEFT_PARAMS, CATALOG_LEFT_DEPENDENCIES, CATALOG_RIGHT_PARAMS, CATALOG_RIGHT_DEPENDENCIES: return true
	}
	return false
}

// True only for a list the caller wrote as a list. A singleton the engine
// wrapped on its own, from a literal, a variable, a nested default or a merge
// of occurrences, keeps its origin and is refused like any other bad shape.
catalog_explicit_list :: proc(value: gql.Value) -> bool {
	return value.kind == .List && !gql.list_was_implicit(value)
}

// Adds every pair of one params list to set. A pair is an object with exactly
// the String fields name and value, each given once.
catalog_decode_params :: proc(set: ^ph.Input_Set, value: gql.Value) -> bool {
	if set == nil || !catalog_explicit_list(value) { return false }
	for item in value.items {
		if item.kind != .Object || len(item.fields) != 2 { return false }
		name, text: string
		have_name, have_text := false, false
		for part in item.fields {
			if part.value.kind != .String { return false }
			switch part.name {
			case CATALOG_PARAM_NAME:
				if have_name { return false }
				have_name = true
				name = part.value.s
			case CATALOG_PARAM_VALUE:
				if have_text { return false }
				have_text = true
				text = part.value.s
			case: return false
			}
		}
		if !have_name || !have_text || ph.input_add_binding(set, name, text) != .None { return false }
	}
	return true
}

// Adds every permission ID of one dependencies list to set.
catalog_decode_dependencies :: proc(set: ^ph.Input_Set, value: gql.Value) -> bool {
	if set == nil || !catalog_explicit_list(value) { return false }
	for item in value.items {
		if item.kind != .String || ph.input_add_dependency(set, item.s) != .None { return false }
	}
	return true
}

// Decodes one list into set by kind. Seen records the kinds already taken for
// this set, so a repeated field is refused.
catalog_decode_input :: proc(set: ^ph.Input_Set, seen: ^bit_set[Catalog_Input_Kind], kind: Catalog_Input_Kind, value: gql.Value) -> bool {
	if seen == nil || kind == .None || kind in seen^ { return false }
	seen^ += {kind}
	if kind == .Params { return catalog_decode_params(set, value) }
	return catalog_decode_dependencies(set, value)
}
