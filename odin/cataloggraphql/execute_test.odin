#+test
package cataloggraphql

import "core:mem"
import "core:strings"
import "core:testing"
import gql "../../vendor/odin-graphql/graphql"

@(private="file") FULL :: Grants{.Read, .Source, .Author, .Delete, .Execution}

@(private="file")
Fake :: struct { reads, writes: int, execution: Execution_Read }

@(private="file")
fake_entry :: proc(active: bool) -> Entry {
 return {workflow_id = "demo", origin_id = "aa/demo", revision = "aa/demo/1", active = active}
}

@(private="file")
fake_list :: proc(data: rawptr, arena: mem.Allocator) -> ([]Entry, Code) {
 (cast(^Fake)data).reads += 1
 entries := make([]Entry, 2, arena)
 entries[0] = fake_entry(true)
 entries[1] = {workflow_id = "Other", origin_id = "aa/Other", active = false}
 return entries, .None
}

@(private="file")
fake_detail :: proc(data: rawptr, target: Target, with_definition: bool, arena: mem.Allocator) -> (Entry, Code) {
 (cast(^Fake)data).reads += 1
 entry := fake_entry(true)
 if with_definition { entry.definition = transmute([]u8)string(`{"id":"demo"}`) }
 return entry, .None
}

@(private="file")
fake_register :: proc(data: rawptr, request: Register_Request, with_definition: bool, arena: mem.Allocator) -> (Entry, Code) {
 (cast(^Fake)data).writes += 1
 return fake_entry(request.active), .None
}

@(private="file")
fake_update :: proc(data: rawptr, request: Update_Request, with_definition: bool, arena: mem.Allocator) -> (Entry, Code) {
 (cast(^Fake)data).writes += 1
 return fake_entry(true), .None
}

@(private="file")
fake_delete :: proc(data: rawptr, request: Delete_Request, arena: mem.Allocator) -> Code {
 (cast(^Fake)data).writes += 1
 return .None
}

@(private="file")
fake_execution :: proc(data: rawptr, id: string, arena: mem.Allocator) -> (string, Execution_Read) {
 fake := cast(^Fake)data
 fake.reads += 1
 return id, fake.execution
}

@(private="file")
ask :: proc(t: ^testing.T, fake: ^Fake, grants: Grants, body: string) -> (string, bool) {
 host := Host{data = rawptr(fake), list = fake_list, detail = fake_detail, register = fake_register, update = fake_update, delete = fake_delete, execution = fake_execution}
 principal: int
 limits := gql.default_limits()
 response, handled := execute(&host, rawptr(&principal), grants, transmute([]u8)body, limits, context.allocator)
 if !handled { return "", false }
 defer gql.destroy_response(&response, context.allocator)
 return strings.clone(string(response.body), context.temp_allocator), true
}

@(private="file") REGISTER :: `{"query":"mutation { registerMutableWorkflow(input: {definition: {id: \"demo\"}}) { accepted errors { code } } }"}`

@(test)
registry_foreign_document_is_not_handled :: proc(t: ^testing.T) {
 fake: Fake
 _, handled := ask(t, &fake, FULL, `{"query":"{ catalogList { bytes } }"}`)
 testing.expect(t, !handled)
 testing.expect_value(t, fake.reads + fake.writes, 0)
}

@(test)
registry_grants_gate_every_root :: proc(t: ^testing.T) {
 fake: Fake
 for grants in ([]Grants{{}, {.Read}, {.Read, .Delete}}) {
  body, handled := ask(t, &fake, grants, REGISTER)
  testing.expect(t, handled && strings.contains(body, "Forbidden"))
 }
 body, _ := ask(t, &fake, {.Author}, `{"query":"mutation { deleteMutableWorkflow(input: {target: {workflowId: \"demo\", scope: USER, originId: \"aa/demo\"}, expectedDefinitionRevision: \"aa/demo/1\"}) { accepted } }"}`)
 testing.expect(t, strings.contains(body, "Forbidden"))
 testing.expect_value(t, fake.writes, 0)
 body, _ = ask(t, &fake, {.Author}, REGISTER)
 testing.expect_value(t, body, `{"data":{"registerMutableWorkflow":{"accepted":true,"errors":[]}}}`)
 testing.expect_value(t, fake.writes, 1)
}

@(test)
registry_protected_definition_needs_read_and_source :: proc(t: ^testing.T) {
 fake: Fake
 aliased := `{"query":"mutation { registerMutableWorkflow(input: {definition: {id: \"demo\"}}) { workflow { ...F } } } fragment F on WorkflowRegistryEntry { hidden: definition }"}`
 for grants in ([]Grants{{.Author}, {.Author, .Read}, {.Author, .Source}}) {
  body, _ := ask(t, &fake, grants, aliased)
  testing.expect(t, strings.contains(body, "Forbidden"))
 }
 testing.expect_value(t, fake.writes, 0)
 skipped := `{"query":"{ workflow(target: {workflowId: \"demo\", scope: USER, originId: \"aa/demo\"}) { workflow { workflowId definition @skip(if: true) } } }"}`
 body, _ := ask(t, &fake, {.Read}, skipped)
 testing.expect_value(t, body, `{"data":{"workflow":{"workflow":{"workflowId":"demo"}}}}`)
 body, _ = ask(t, &fake, {.Read, .Source}, `{"query":"{ workflow(target: {workflowId: \"demo\", scope: USER, originId: \"aa/demo\"}) { workflow { definition } } }"}`)
 testing.expect_value(t, body, `{"data":{"workflow":{"workflow":{"definition":{"id":"demo"}}}}}`)
}

@(test)
registry_refusals_never_reach_the_host :: proc(t: ^testing.T) {
 fake: Fake
 // An empty expectation means the document does not plan against these roots.
 cases := [?][2]string{
  {`{"query":"mutation { a: registerMutableWorkflow(input: {definition: {id: \"a\"}}) { accepted } b: registerMutableWorkflow(input: {definition: {id: \"b\"}}) { accepted } }"}`, "Forbidden"},
  {`{"query":"mutation { registerMutableWorkflow(input: {definition: {id: \"demo\"}, overwrite: true}) { errors { code } } }"}`, "INVALID_WORKFLOW"},
  {`{"query":"mutation { registerMutableWorkflow(input: {bundle: {kind: LOCAL_PATH, value: \"/x\"}}) { errors { code } } }"}`, "UNSUPPORTED_BUNDLE_REFERENCE"},
  {`{"query":"mutation { registerMutableWorkflow(input: {}) { errors { code } } }"}`, "INVALID_WORKFLOW"},
  {`{"query":"mutation { updateMutableWorkflow(input: {target: {workflowId: \"demo\"}, definition: {id: \"demo\"}, expectedDefinitionRevision: \"r\"}) { errors { code } } }"}`, "INVALID_WORKFLOW"},
  {`{"query":"mutation { updateMutableWorkflow(input: {target: {workflowId: \"demo\", scope: USER, originId: \"aa/demo\"}, definition: {id: \"other\"}, expectedDefinitionRevision: \"r\"}) { errors { code } } }"}`, "INVALID_WORKFLOW"},
  {`{"query":"mutation { registerMutableWorkflow(input: {definition: [1]}) { accepted } }"}`, ""},
  {`{"query":"{ workflows(filter: {scope: PROJECT}) { errors { code } } }"}`, "INVALID_FILTER"},
  {`{"query":"{ workflowExecution(workflowExecutionId: \"7\") { session { workflowName } } }"}`, ""},
 }
 for row in cases {
  body, handled := ask(t, &fake, FULL, row[0])
  testing.expect_value(t, handled, row[1] != "")
  if handled { testing.expect(t, strings.contains(body, row[1]), body) }
 }
 testing.expect_value(t, fake.reads + fake.writes, 0)
}

@(test)
registry_list_filters_in_catalog_order :: proc(t: ^testing.T) {
 fake: Fake
 body, _ := ask(t, &fake, {.Read}, `{"query":"{ workflows(filter: {query: \"OTH\"}) { workflows { workflowId definition definitionRevision } } }"}`)
 testing.expect_value(t, body, `{"data":{"workflows":{"workflows":[{"workflowId":"Other","definition":null,"definitionRevision":null}]}}}`)
 body, _ = ask(t, &fake, {.Read}, `{"query":"{ workflows(filter: {description: \"d\"}) { workflows { workflowId } } }"}`)
 testing.expect_value(t, body, `{"data":{"workflows":{"workflows":[]}}}`)
}

@(test)
registry_execution_outcomes :: proc(t: ^testing.T) {
 fake := Fake{execution = .Confirmed}
 query := `{"query":"query($id: String!) { workflowExecution(workflowExecutionId: $id) { session { sessionId } } }","variables":{"id":"7"}}`
 body, _ := ask(t, &fake, FULL, query)
 testing.expect_value(t, body, `{"data":{"workflowExecution":{"session":{"sessionId":"7"}}}}`)
 fake.execution = .Missing
 body, _ = ask(t, &fake, FULL, query)
 testing.expect_value(t, body, `{"data":{"workflowExecution":null}}`)
 fake.execution = .Failed
 body, _ = ask(t, &fake, FULL, query)
 testing.expect_value(t, body, EXECUTION_FAILURE_BODY)
}

@(test)
registry_definition_encoding_is_canonical_and_bounded :: proc(t: ^testing.T) {
 inner := [2]gql.Field_Value{{"z", gql.v_int(1)}, {"b", gql.v_str("\"\n")}}
 outer := [2]gql.Field_Value{{"z", gql.v_int(3)}, {"a", gql.v_obj(inner[:])}}
 bytes, ok := encode_definition(gql.v_obj(outer[:]), context.temp_allocator)
 testing.expect(t, ok)
 testing.expect_value(t, string(bytes), `{"a":{"b":"\"\u000a","z":1},"z":3}`)
 value := gql.v_int(1)
 nested: [DEFINITION_MAX_DEPTH + 1][1]gql.Field_Value
 for level in 0..<DEFINITION_MAX_DEPTH - 1 {
  nested[level][0] = {"k", value}
  value = gql.v_obj(nested[level][:])
 }
 _, ok = encode_definition(value, context.temp_allocator)
 testing.expect(t, ok)
 nested[DEFINITION_MAX_DEPTH][0] = {"k", value}
 _, ok = encode_definition(gql.v_obj(nested[DEFINITION_MAX_DEPTH][:]), context.temp_allocator)
 testing.expect(t, !ok)
 repeated := [2]gql.Field_Value{{"a", gql.v_int(1)}, {"a", gql.v_int(2)}}
 _, ok = encode_definition(gql.v_obj(repeated[:]), context.temp_allocator)
 testing.expect(t, !ok)
}
