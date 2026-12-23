package definitiongraphql

// The shape of workflowDefinitionHistory, kept in one place for the full
// schema and for a host that composes only the history query.

import gql "../../vendor/odin-graphql/graphql"

// Caller-owned storage. Keep it at one address while the registration is used.
History_Storage :: struct {
	audit_fields: [8]gql.Field_Def,
	args:         [4]gql.Input_Field,
	types:        [1]gql.Type_Def,
	queries:      [1]gql.Root,
}

register_history :: proc(s: ^History_Storage, resolver: gql.Resolve_Proc) -> Registration {
	text := gql.ty_nn("String")
	optional := gql.ty("String")
	s.audit_fields = {
		{"auditId", text},
		{"workflowName", text},
		{"versionId", text},
		{"operation", text},
		{"actor", text},
		{"reason", text},
		{"createdAt", optional},
		{"retained", gql.ty_nn("Boolean")},
	}
	s.args = {
		{name = "workflowName", type = text},
		{name = "nodeId", type = optional},
		{name = "limit", type = gql.ty("Int")},
		{name = "storeScope", type = optional},
	}
	s.types = {{name = "DefinitionAuditRecord", kind = .Object, fields = s.audit_fields[:]}}
	s.queries = {{
		name = OPERATION_NAMES[.History],
		args = s.args[:],
		result = gql.ty_nn_list_nn_items("DefinitionAuditRecord"),
		resolve = resolver,
	}}
	return {types = s.types[:], queries = s.queries[:]}
}
