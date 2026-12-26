#+test
#+build darwin
package main

import "core:strings"
import "core:testing"
import catalog "../../catalog"
import flowapi "../../flowapi"
import gql "../../../vendor/odin-graphql/graphql"

@(test)
catalog_activation_serve_grants_test :: proc(t: ^testing.T) {
 opts, _, ok := catalog_serve_parse([]string{"--catalog", "--activate"})
 testing.expect(t, ok && opts.caller.activate && !opts.caller.deactivate && !opts.caller.read && !opts.caller.author)
 testing.expect(t, catalog_serve_grants(&opts.caller) == flowapi.Catalog_Grants{.Activate})
 opts, _, ok = catalog_serve_parse([]string{"--catalog", "--deactivate"})
 testing.expect(t, ok && catalog_serve_grants(&opts.caller) == flowapi.Catalog_Grants{.Deactivate})
 _, _, ok = catalog_serve_parse([]string{"--catalog", "--activate", "--activate"})
 testing.expect(t, !ok)
 _, _, ok = catalog_serve_parse([]string{"--catalog", "--source", "--activate"})
 testing.expect(t, !ok)
 caller := catalog.Caller{principal = "local", read = true, source = true, author = true, delete = true}
 testing.expect(t, catalog_server_grants("activate", &caller) == {})
 testing.expect(t, catalog_server_grants("deactivate", &caller) == {})
}

@(test)
catalog_activation_request_decoding_test :: proc(t: ^testing.T) {
 origin := "01000000000000000000000000000000/demo"
 revision := "01000000000000000000000000000000/demo/3"
 target := [3]gql.Field_Value{{name = "workflowId", value = gql.v_str("demo")}, {name = "scope", value = gql.v_enum("USER")}, {name = "originId", value = gql.v_str(origin)}}
 input := [3]gql.Field_Value{{name = "target", value = gql.v_obj(target[:])}, {name = "expectedDefinitionRevision", value = gql.v_str(revision)}, {name = "expectedActivationState", value = gql.v_enum("ACTIVE")}}
 args := [1]gql.Field_Value{{name = "input", value = gql.v_obj(input[:])}}
 request, scope, ok := catalog_server_activation_request(false, gql.v_obj(args[:]))
 testing.expect(t, ok && scope == "USER" && !request.active && request.id == "demo")
 testing.expect(t, request.has_origin && request.has_expected && request.has_expected_active && request.expected_active)
 testing.expect(t, request.expected.sequence == 3 && request.origin.id == "demo")
 // A malformed token stays zero and is refused before the catalog opens.
 input[1].value = gql.v_str("3")
 request, _, ok = catalog_server_activation_request(true, gql.v_obj(args[:]))
 testing.expect(t, ok && request.expected == (catalog.Snapshot{}))
 input[2].value = gql.v_enum("PAUSED")
 _, _, ok = catalog_server_activation_request(true, gql.v_obj(args[:]))
 testing.expect(t, !ok)
 _, _, ok = catalog_server_activation_request(true, gql.v_obj(nil))
 testing.expect(t, !ok)
}

@(test)
catalog_activation_output_test :: proc(t: ^testing.T) {
 result := catalog.Activation_Result{key = {id = "demo", sequence = 3}}
 result.key.authority[0] = 1
 buf: [1024]u8
 output, ok := activation_json(buf[:], result)
 testing.expect(t, ok)
 testing.expect_value(t, output, `{"id":"demo","workflow_id":"demo","active":false,"revision":3,"snapshot":"01000000000000000000000000000000/demo/3","originId":"01000000000000000000000000000000/demo"}` + "\n")
 short: [16]u8
 _, ok = activation_json(short[:], result)
 testing.expect(t, !ok)
 codes := [?]struct { err: catalog.Error, code: string }{
  {.Missing, "WORKFLOW_NOT_FOUND"}, {.Invalid_Input, "INVALID_WORKFLOW"}, {.Invalid_Target, "INVALID_ORIGIN"},
  {.Unauthorized, "FORBIDDEN"}, {.Conflict, "REGISTRY_CONFLICT"}, {.Reserved, "REGISTRY_CONFLICT"},
  {.Busy, "WORKFLOW_REGISTRY_UNAVAILABLE"}, {.In_Use, "WORKFLOW_REGISTRY_UNAVAILABLE"},
  {.Unknown, "REGISTRY_IO_FAILURE"}, {.Corrupt, "REGISTRY_IO_FAILURE"},
 }
 for row in codes {
  code, message := activation_error_code(row.err)
  testing.expect_value(t, code, row.code)
  testing.expect(t, message != "")
 }
}

// The standalone activation host admits one plain root. The zero root cannot
// open, so an admitted request answers with a refusal payload and no effect.
@(test)
catalog_activation_single_root_test :: proc(t: ^testing.T) {
 root: catalog.Verified_Root
 caller := catalog.Caller{principal = "local", activate = true}
 server := Catalog_Server{root = &root, caller = &caller, grants = {.Activate}}
 limits := flowapi.service_limits()
 field :: `activateWorkflow(input: {target: {workflowId: \"demo\", scope: USER, originId: \"01000000000000000000000000000000/demo\"}, expectedDefinitionRevision: \"01000000000000000000000000000000/demo/3\", expectedActivationState: DEACTIVATED})`
 Case :: struct { query: string, admitted: bool }
 cases := [?]Case{
  {"mutation { " + field + " { accepted } }", true},
  {"mutation { a: " + field + " { accepted } }", false},
  {"mutation { activateWorkflow: " + field + " { accepted } }", false},
  {"mutation { " + field + " { ok: accepted } }", false},
  {"mutation { " + field + " { ...F } } fragment F on WorkflowMutationPayload { ok: accepted }", false},
  {"mutation { " + field + " { accepted } " + field + " { accepted } }", false},
  {"mutation { " + field + " { accepted } " + field + " @skip(if: true) { accepted } }", false},
 }
 for c in cases {
  body := strings.concatenate({`{"query":"`, c.query, `"}`}, context.temp_allocator)
  response, err := catalog_server_execute_proc(rawptr(&server), rawptr(&caller), transmute([]byte)body, limits, context.allocator)
  defer gql.destroy_response(&response, context.allocator)
  testing.expect_value(t, err, gql.Exec_Error.None)
  testing.expectf(t, response.outcome == (.Data if c.admitted else .Rejected), "%s: %v", c.query, response.outcome)
  if c.admitted { testing.expect_value(t, string(response.body), `{"data":{"activateWorkflow":{"accepted":false}}}`) }
  else { testing.expect_value(t, response.code, gql.Error_Code.Forbidden) }
 }
}

// Consolidation honors aliases on its one root. The same engine helper serves both.
@(test)
consolidate_host_honors_aliases_test :: proc(t: ^testing.T) {
 root: catalog.Verified_Root
 caller := catalog.Caller{principal = "local", read = true, author = true, consolidate = true}
 server := Consolidate_Server{root = &root, caller = &caller}
 field :: `consolidateWorkflows(input: {sources: [], replacement: {kind: MANAGED_REFERENCE, value: \"b\"}, retireMode: DEACTIVATE})`
 body := `{"query":"mutation { a: ` + field + ` { ok: accepted } }"}`
 response, err := consolidate_server_execute_proc(rawptr(&server), rawptr(&caller), transmute([]byte)string(body), flowapi.service_limits(), context.allocator)
 defer gql.destroy_response(&response, context.allocator)
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, string(response.body), `{"data":{"a":{"ok":false}}}`)
}
