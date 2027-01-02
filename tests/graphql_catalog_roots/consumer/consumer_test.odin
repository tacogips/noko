package consumer

// Documents follow a5e62e1a
// crates/services/noko-graphql/tests/integration/workflow_registry_schema.rs.
// Where the admitted contract differs from that schema fixture (explicit user
// scope and origin, one mutation root, no overwrite) the difference is asserted.

import "core:strings"
import "core:testing"
import cg "../../../odin/cataloggraphql"

@(private="file")
OPERATE :: cg.Grants{.Read, .Author, .Delete}

@(test)
consumer_scope_covers_unselected_operations :: proc(t: ^testing.T) {
 recorder: Recorder
 document := `{"query":"query Allowed { workflows { workflows { name } } } mutation Denied { deleteMutableWorkflow(input: {target: {workflowId: \"fixture\"}}) { accepted } }","operationName":"Allowed"}`
 body, handled := ask(&recorder, {.Read}, document)
 testing.expect(t, handled && strings.contains(body, "Forbidden"), body)
 // An unmounted root in an unselected operation is left to the strict route.
 _, handled = ask(&recorder, OPERATE, `{"query":"query Allowed { workflows { workflows { name } } } mutation Unsupported { runPluginAction }","operationName":"Allowed"}`)
 testing.expect(t, !handled)
 testing.expect_value(t, calls(recorder), 0)
}

@(test)
consumer_queries_dispatch_typed_inputs_and_domain_failures :: proc(t: ^testing.T) {
 recorder: Recorder
 body, _ := ask(&recorder, {.Read}, `{"query":"{ workflows(filter: {query: \"query-fixture\", scope: USER}) { workflows { workflowId } errors { code } } workflow(target: {workflowId: \"missing\", scope: USER, originId: \"fixture-origin\"}) { workflow { name } errors { code message } } }"}`)
 testing.expect_value(t, body, `{"data":{"workflows":{"workflows":[{"workflowId":"query-fixture-listed"}],"errors":[]},"workflow":{"workflow":null,"errors":[{"code":"WORKFLOW_NOT_FOUND","message":"workflow was not found"}]}}}`)
 testing.expect_value(t, recorder, Recorder{lists = 1, details = 1})
 body, _ = ask(&recorder, {.Read}, `{"query":"{ workflow(target: {workflowId: \"missing\"}) { workflow { name } errors { code } } }"}`)
 testing.expect_value(t, body, `{"data":{"workflow":{"workflow":null,"errors":[{"code":"INVALID_WORKFLOW"}]}}}`)
 testing.expect_value(t, recorder, Recorder{lists = 1, details = 1})
}

@(test)
consumer_admission_refusals_cause_no_side_effect :: proc(t: ^testing.T) {
 recorder: Recorder
 cases := [?][2]string{
  {`{"query":"mutation { registerMutableWorkflow(input: {}) { accepted errors { code } } }"}`, "INVALID_WORKFLOW"},
  {`{"query":"mutation { registerMutableWorkflow(input: {definition: {}, bundle: {kind: MANAGED_REFERENCE, value: \"valid\"}}) { accepted errors { code } } }"}`, "INVALID_WORKFLOW"},
  {`{"query":"mutation { updateMutableWorkflow(input: {target: {workflowId: \"fixture\"}, definition: {nodes: []}}) { accepted errors { code } } }"}`, "INVALID_WORKFLOW"},
  {`{"query":"mutation { updateMutableWorkflow(input: {target: {workflowId: \"fixture\", scope: USER, originId: \"fixture-origin\"}, bundle: {kind: MANAGED_REFERENCE, value: \"valid\"}, expectedDefinitionRevision: \"unexpected\"}) { accepted errors { code } } }"}`, "INVALID_WORKFLOW"},
  {`{"query":"mutation { registerMutableWorkflow(input: {bundle: {kind: LOCAL_PATH, value: \"fixture-bundle\"}}) { accepted errors { code } } }"}`, "UNSUPPORTED_BUNDLE_REFERENCE"},
 }
 for row in cases {
  body, handled := ask(&recorder, OPERATE, row[0])
  testing.expect(t, handled && strings.contains(body, `"accepted":false`) && strings.contains(body, row[1]), body)
 }
 testing.expect_value(t, calls(recorder), 0)
}

// The whole input passed as one variable, on both sides of each definition bound.
@(private="file")
register_variable :: proc(recorder: ^Recorder, definition: []string) -> string {
 head := `{"query":"mutation($input: RegisterMutableWorkflowInput!) { registerMutableWorkflow(input: $input) { accepted errors { code } } }","variables":{"input":{"definition":`
 parts := make([dynamic]string, context.temp_allocator)
 append(&parts, head)
 append(&parts, ..definition)
 append(&parts, `}}}`)
 body, _ := ask(recorder, OPERATE, strings.concatenate(parts[:], context.temp_allocator))
 return body
}

@(test)
consumer_variable_definition_is_bounded_before_dispatch :: proc(t: ^testing.T) {
 recorder: Recorder
 accepted :: `{"data":{"registerMutableWorkflow":{"accepted":true,"errors":[]}}}`
 refused :: `{"data":{"registerMutableWorkflow":{"accepted":false,"errors":[{"code":"INVALID_WORKFLOW"}]}}}`
 // The root object counts as one, so eight children keep the leaf at depth ten.
 for children in ([]int{cg.DEFINITION_MAX_DEPTH - 2, cg.DEFINITION_MAX_DEPTH - 1}) {
  open := strings.repeat(`{"child":`, children, context.temp_allocator)
  shut := strings.repeat(`}`, children, context.temp_allocator)
  body := register_variable(&recorder, {`{"id":"deep","child":`, open, `0`, shut, `}`})
  testing.expect_value(t, body, accepted if children == cg.DEFINITION_MAX_DEPTH - 2 else refused)
 }
 large := strings.repeat("d", cg.DEFINITION_MAX_BYTES, context.temp_allocator)
 testing.expect_value(t, register_variable(&recorder, {`{"id":"large","text":"`, large, `"}`}), refused)
 testing.expect_value(t, recorder, Recorder{registers = 1})
}

@(test)
consumer_revisions_are_preserved_and_stale_updates_conflict :: proc(t: ^testing.T) {
 recorder: Recorder
 update :: `{"query":"mutation($revision: String!) { updateMutableWorkflow(input: {target: {workflowId: \"fixture\", scope: USER, originId: \"fixture-origin\"}, definition: {id: \"fixture\", nodes: []}, expectedDefinitionRevision: $revision}) { accepted errors { code } } }","variables":{"revision":"`
 body, _ := ask(&recorder, OPERATE, update + `fixture-revision"}}`)
 testing.expect_value(t, body, `{"data":{"updateMutableWorkflow":{"accepted":true,"errors":[]}}}`)
 body, _ = ask(&recorder, OPERATE, update + `stale"}}`)
 testing.expect_value(t, body, `{"data":{"updateMutableWorkflow":{"accepted":false,"errors":[{"code":"REGISTRY_CONFLICT"}]}}}`)
 testing.expect_value(t, recorder, Recorder{updates = 2})
}
