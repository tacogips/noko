// Package webdispatch composes the roots of independent domains into one
// odin-graphql schema. A domain contributes a key, a context, limits, types and
// roots through `register`. It depends on the engine and the policy types only,
// never on a concrete service. See
// docs/migration/noko-graphql-public-dispatch.md.
package webdispatch

import "core:slice"
import lw "../localweb"
import gql "../../vendor/odin-graphql/graphql"

DOMAINS_MAX :: 16
TYPES_MAX :: 96
ROOTS_MAX :: 48
// Root fields of one combined operation, one per read slot.
ROOT_FIELDS :: lw.GRAPHQL_READ_SLOTS

// Whether the resource behind a field is granted to this launch.
Grant_Proc :: #type proc(ctx: rawptr) -> bool

// One field. root.resolve runs with host = the domain ctx and principal = the
// live ^Request.
Root :: struct {
	root:    gql.Root,
	scope:   lw.Graphql_Scope,
	granted: Grant_Proc,
	// Present when the launch granted this field separately. It then replaces
	// the authority of the request principal for this field only.
	authority: Maybe(lw.Graphql_Authority),
	result_depth: Maybe(gql.Root_Result_Depth),
}

// Slices are borrowed for the life of the dispatcher.
Domain :: struct {
	key:       string,
	ctx:       rawptr,
	limits:    gql.Limits,
	types:     []gql.Type_Def,
	queries:   []Root,
	mutations: []Root,
}

Register_Error :: enum u8 {
	None,
	Frozen,
	Duplicate_Domain,
	Duplicate_Field,
	Incompatible_Type,
	Reserved_Type,
	Missing_Callback,
	Capacity,
	Invalid_Result_Depth,
}

@(private)
Entry :: struct {
	domain:  int,
	scope:   lw.Graphql_Scope,
	granted: Grant_Proc,
	resolve: gql.Resolve_Proc,
	authority: Maybe(lw.Graphql_Authority),
}

@(private)
Table :: struct {
	count:   int,
	roots:   [ROOTS_MAX]gql.Root,
	entries: [ROOTS_MAX]Entry,
}

// Keep at a stable address from the first register until the last execute.
Dispatcher :: struct {
	keys:        [DOMAINS_MAX]string,
	contexts:    [DOMAINS_MAX]rawptr,
	domains:     int,
	types:       [TYPES_MAX]gql.Type_Def,
	type_count:  int,
	tables:      [gql.Op_Kind]Table,
	limits:      gql.Limits,
	rules:       [ROOTS_MAX]gql.Root_Result_Depth,
	rule_count:  int,
	server:      gql.Result_Depth_Server,
	frozen:      bool,
	active:      ^Request, // the one principal that is live
}

@(private)
reserved_type :: proc(name: string) -> bool {
	switch name {
	case "Int", "Float", "String", "Boolean", "ID", "JSON", "Query", "Mutation":
		return true
	}
	return false
}

@(private)
same_ref :: proc(a, b: gql.Type_Ref) -> bool {
	return a.name == b.name && slice.equal(a.wrap, b.wrap)
}

@(private)
same_value :: proc(a, b: gql.Value) -> bool {
	if a.kind != b.kind || a.b != b.b || a.i != b.i || a.f != b.f || a.s != b.s { return false }
	if len(a.items) != len(b.items) || len(a.fields) != len(b.fields) { return false }
	for item, i in a.items {
		if !same_value(item, b.items[i]) { return false }
	}
	for field, i in a.fields {
		if field.name != b.fields[i].name || !same_value(field.value, b.fields[i].value) { return false }
	}
	return true
}

@(private)
same_type :: proc(a, b: gql.Type_Def) -> bool {
	if a.kind != b.kind || len(a.fields) != len(b.fields) || len(a.inputs) != len(b.inputs) { return false }
	for field, i in a.fields {
		if field.name != b.fields[i].name || !same_ref(field.type, b.fields[i].type) { return false }
	}
	for input, i in a.inputs {
		other := b.inputs[i]
		if input.name != other.name || !same_ref(input.type, other.type) || input.has_default != other.has_default {
			return false
		}
		if input.has_default && !same_value(input.default, other.default) { return false }
	}
	return slice.equal(a.values, b.values)
}

@(private)
find_type :: proc(types: []gql.Type_Def, name: string) -> (gql.Type_Def, bool) {
	for def in types {
		if def.name == name { return def, true }
	}
	return {}, false
}

@(private)
has_field :: proc(roots: []gql.Root, name: string) -> bool {
	for root in roots {
		if root.name == name { return true }
	}
	return false
}

// Check a whole contribution before any of it is stored.
@(private)
check :: proc(d: ^Dispatcher, domain: Domain) -> Register_Error {
	if d.frozen { return .Frozen }
	if d.domains == DOMAINS_MAX { return .Capacity }
	if domain.key == "" || domain.ctx == nil { return .Missing_Callback }
	for key in d.keys[:d.domains] {
		if key == domain.key { return .Duplicate_Domain }
	}
	added := 0
	for def, i in domain.types {
		if reserved_type(def.name) { return .Reserved_Type }
		known, found := find_type(d.types[:d.type_count], def.name)
		if !found { known, found = find_type(domain.types[:i], def.name) }
		if found {
			if !same_type(known, def) { return .Incompatible_Type }
			continue
		}
		added += 1
	}
	if d.type_count + added > TYPES_MAX { return .Capacity }
	lists := [gql.Op_Kind][]Root{.Query = domain.queries, .Mutation = domain.mutations}
	for list, kind in lists {
		table := &d.tables[kind]
		if table.count + len(list) > ROOTS_MAX { return .Capacity }
		for root, i in list {
			if root.root.resolve == nil || root.granted == nil { return .Missing_Callback }
			if has_field(table.roots[:table.count], root.root.name) { return .Duplicate_Field }
			for earlier in list[:i] {
				if earlier.root.name == root.root.name { return .Duplicate_Field }
			}
			if rule, present := root.result_depth.?; present {
				if kind != .Query || rule.field != root.root.name { return .Invalid_Result_Depth }
			}
		}
	}
	return .None
}

@(private)
widest :: proc(a, b: gql.Limits) -> gql.Limits {
	return {
		body_bytes          = max(a.body_bytes, b.body_bytes),
		document_bytes      = max(a.document_bytes, b.document_bytes),
		tokens              = max(a.tokens, b.tokens),
		depth               = max(a.depth, b.depth),
		container_entries   = max(a.container_entries, b.container_entries),
		input_value_nodes   = max(a.input_value_nodes, b.input_value_nodes),
		selections          = max(a.selections, b.selections),
		aliases             = max(a.aliases, b.aliases),
		root_fields         = max(a.root_fields, b.root_fields),
		fragment_expansions = max(a.fragment_expansions, b.fragment_expansions),
		result_nodes        = max(a.result_nodes, b.result_nodes),
		projected_nodes     = max(a.projected_nodes, b.projected_nodes),
		response_bytes      = max(a.response_bytes, b.response_bytes),
	}
}

// Add one domain. A refusal changes nothing.
register :: proc(d: ^Dispatcher, domain: Domain) -> Register_Error {
	if why := check(d, domain); why != .None { return why }
	at := d.domains
	d.keys[at], d.contexts[at] = domain.key, domain.ctx
	d.domains += 1
	for def in domain.types {
		if _, found := find_type(d.types[:d.type_count], def.name); found { continue }
		d.types[d.type_count] = def
		d.type_count += 1
	}
	lists := [gql.Op_Kind][]Root{.Query = domain.queries, .Mutation = domain.mutations}
	for list, kind in lists {
		table := &d.tables[kind]
		for root in list {
			table.roots[table.count] = root.root
			table.roots[table.count].resolve = dispatch_resolve
			table.entries[table.count] = {at, root.scope, root.granted, root.root.resolve, root.authority}
			table.count += 1
			// The whole-domain check permits at most one rule per query.
			if rule, present := root.result_depth.?; present {
				d.rules[d.rule_count] = rule
				d.rule_count += 1
			}
		}
	}
	d.limits = widest(d.limits, domain.limits)
	return .None
}

// Freeze the registry and mount it once.
mount :: proc(d: ^Dispatcher) -> gql.Config_Error {
	if d.frozen { return .Duplicate }
	d.limits.root_fields = max(d.limits.root_fields, ROOT_FIELDS)
	schema := gql.Schema {
		types     = d.types[:d.type_count],
		queries   = d.tables[.Query].roots[:d.tables[.Query].count],
		mutations = d.tables[.Mutation].roots[:d.tables[.Mutation].count],
	}
	server, err := gql.mount_with_result_depths(schema, dispatch_authorize, rawptr(d), d.limits, d.rules[:d.rule_count])
	if err != .None { return err }
	d.server, d.frozen = server, true
	return .None
}
