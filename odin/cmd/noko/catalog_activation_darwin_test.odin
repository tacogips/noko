#+test
#+build darwin
package main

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
