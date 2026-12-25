#+test
package definitionapi

import "core:testing"
import gql "../../vendor/odin-graphql/graphql"

// The probe opens no store, so a zero root is enough.
@(private = "file")
cleared_for :: proc(t: ^testing.T, body: string) -> bool {
	api := new(Api)
	defer free(api)
	init(api, {}, {principal = "local", read = true, author = true}, context.allocator)
	response, err, cleared := without_source(api, transmute([]u8)body, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	if !cleared {gql.destroy_response(&response, context.allocator)}
	return cleared
}

@(test)
source_projection_follows_the_selection_not_the_text :: proc(t: ^testing.T) {
	protected := [?]string {
		`{"query":"{ workflowDefinition(workflowName: \"demo\") { version { documentJson } } }"}`,
		`{"query":"{ a: workflowDefinition(workflowName: \"demo\") { v: version { d: documentJson } } }"}`,
		`{"query":"{ workflowDefinition(workflowName: \"demo\") { ...F } } fragment F on DefinitionNavigationPayload { version { documentJson } }"}`,
		`{"query":"{ workflowDefinition(workflowName: \"demo\") { version { ... on DefinitionVersion { documentJson } } } }"}`,
		`{"query":"query($on: Boolean!) { workflowDefinition(workflowName: \"demo\") { version { documentJson @include(if: $on) } } }","variables":{"on":true}}`,
	}
	for body in protected {testing.expect(t, !cleared_for(t, body), body)}
	open := [?]string {
		`{"query":"{ workflowDefinition(workflowName: \"demo\") { version { versionId revision } } }"}`,
		`{"query":"# documentJson\n{ workflowDefinition(workflowName: \"documentJson\") { version { revision } } }"}`,
		`{"query":"query($on: Boolean!) { workflowDefinition(workflowName: \"demo\") { version { revision documentJson @include(if: $on) } } }","variables":{"on":false}}`,
		`{"query":"{ workflowDefinition(workflowName: \"demo\") { version { documentJson: versionId } } }"}`,
	}
	for body in open {testing.expect(t, cleared_for(t, body), body)}
}

@(test)
routing_admits_only_definition_operations :: proc(t: ^testing.T) {
	api := new(Api)
	defer free(api)
	init(api, {}, {principal = "local", read = true}, context.allocator)
	mine := `{"query":"{ workflowDefinition(workflowName: \"demo\") { version { revision } } }"}`
	other := `{"query":"{ catalogList { bytes } }"}`
	two := `{"query":"{ a: workflowDefinition(workflowName: \"demo\") { version { revision } } b: workflowDefinition(workflowName: \"demo\") { version { revision } } }"}`
	testing.expect(t, admits(api, transmute([]u8)mine))
	testing.expect(t, !admits(api, transmute([]u8)other))
	testing.expect(t, !admits(api, transmute([]u8)two))
}
