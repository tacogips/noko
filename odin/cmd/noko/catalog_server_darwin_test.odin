package main

import "core:testing"
import catalog "../../catalog"
import flowapi "../../flowapi"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

@(test)
catalog_server_grants_test :: proc(t: ^testing.T) {
 caller := catalog.Caller{principal = "local", read = true, source = true, author = true, delete = true}
 testing.expect(t, catalog_server_grants("list", &caller) == flowapi.Catalog_Grants{.Read})
 testing.expect(t, catalog_server_grants("export", &caller) == flowapi.Catalog_Grants{.Source})
 testing.expect(t, catalog_server_grants("update", &caller) == flowapi.Catalog_Grants{.Author})
 testing.expect(t, catalog_server_grants("delete", &caller) == flowapi.Catalog_Grants{.Delete})
 testing.expect(t, catalog_server_grants("init", &caller) == {})
 testing.expect(t, catalog_server_grants("unknown", &caller) == {})
 caller.author = false
 testing.expect(t, catalog_server_grants("update", &caller) == {})
 caller.read = false
 testing.expect(t, catalog_server_grants("export", &caller) == {})
 testing.expect(t, catalog_server_grants("list", nil) == {})
}

@(test)
catalog_server_query_invalid_test :: proc(t: ^testing.T) {
 fields := [2]gql.Field_Value{{name = "limit", value = gql.v_int(0)}, {name = "limit", value = gql.v_int(1)}}
 _, ok := catalog_server_query(.List, gql.v_obj(fields[:1])); testing.expect(t, !ok)
 fields[0].value = gql.v_int(1)
 _, duplicate := catalog_server_query(.List, gql.v_obj(fields[:])); testing.expect(t, !duplicate)
 _, missing := catalog_server_query(.Receipt, gql.v_obj(nil)); testing.expect(t, !missing)
 _, bad := catalog_server_source(gql.v_str("AB=="), context.allocator); testing.expect(t, !bad)
}

@(test)
catalog_server_query_required_fields_test :: proc(t: ^testing.T) {
 q, ok := catalog_server_query(.List, gql.v_obj(nil))
 testing.expect(t, ok && q.kind == .List && q.limit == CATALOG_DEFAULT_PAGE_LIMIT)
 // Versions requires an id, and the id is the only field that satisfies it.
 _, no_id := catalog_server_query(.Versions, gql.v_obj(nil)); testing.expect(t, !no_id)
 id := [1]gql.Field_Value{{name = "id", value = gql.v_str("demo")}}
 v, with_id := catalog_server_query(.Versions, gql.v_obj(id[:]))
 testing.expect(t, with_id && v.id == "demo" && v.kind == .Versions)
 // An id is refused for list, where it names nothing.
 _, list_id := catalog_server_query(.List, gql.v_obj(id[:])); testing.expect(t, !list_id)
 // Fields owned by another action never satisfy a receipt lookup.
 limit := [1]gql.Field_Value{{name = "limit", value = gql.v_int(1)}}
 _, receipt_limit := catalog_server_query(.Receipt, gql.v_obj(limit[:])); testing.expect(t, !receipt_limit)
}

@(test)
catalog_server_project_detail_test :: proc(t: ^testing.T) {
 d := catalog.Detail{id_len = 1, sequence = 7}
 d.id[0] = 'a'; d.authority[0] = 1
 result, ok := catalog_server_project_detail(&d, context.allocator)
 testing.expect(t, ok)
 if !ok { return }
 defer delete(result.fields, context.allocator)
 defer delete(transmute([]u8)result.fields[0].value.s, context.allocator)
 defer delete(transmute([]u8)result.fields[1].value.s, context.allocator)
 d.id[0] = 'b'
 testing.expect(t, result.fields[0].value.s == "a")
 testing.expect(t, result.fields[1].value.s == "01000000000000000000000000000000/a/7")
}

@(test)
catalog_server_mutation_denied_test :: proc(t: ^testing.T) {
 root: catalog.Verified_Root
 caller := catalog.Caller{principal = "local", read = true}
 server := Catalog_Server{root = &root, caller = &caller, grants = {.Read}}
 _, denied := catalog_server_resolve(&server, &caller, .Mutation, "catalogDelete", gql.v_obj(nil), context.allocator)
 testing.expect(t, denied == .Failed)
 server.grants = {.Delete}; caller.delete = true
 _, invalid := catalog_server_resolve(&server, &caller, .Mutation, "catalogDelete", gql.v_obj(nil), context.allocator)
 testing.expect(t, invalid == .Failed)
}

@(test)
catalog_server_execute_proc_typed_denials_test :: proc(t: ^testing.T) {
 root: catalog.Verified_Root
 caller := catalog.Caller{principal = "local", read = true}
 other := catalog.Caller{principal = "other", read = true}
 server: Catalog_Server
 testing.expect(t, catalog_server_init(&server, &root, &caller, "list"))
 limits := flowapi.service_limits()
 limits.response_bytes = 8 * 1024 * 1024
 execute: transport.Execute_Proc = catalog_server_execute_proc
 list := `{"query":"{ catalogList { bytes } }"}`
 mutation := `{"query":"mutation { catalogDelete(id: \"a\", expected: \"x\", request: \"r\", reason: \"t\") { bytes } }"}`
 aliased := `{"query":"{ x: catalogList { bytes } }"}`
 Denial :: struct { principal: rawptr, body: string, code: gql.Error_Code }
 cases := [?]Denial{
  {rawptr(&other), list, .Unauthenticated},
  {nil, list, .Unauthenticated},
  {rawptr(&caller), mutation, .Forbidden},
  {rawptr(&caller), aliased, .Forbidden},
 }
 for c in cases {
  response, err := execute(rawptr(&server), c.principal, transmute([]byte)c.body, limits, context.allocator)
  testing.expect_value(t, err, gql.Exec_Error.None)
  testing.expect_value(t, response.outcome, gql.Outcome.Rejected)
  testing.expect_value(t, response.code, c.code)
  gql.destroy_response(&response, context.allocator)
 }
 // A valid read is admitted and reaches the resolver; the zero root cannot be
 // opened, so the result is a typed failure and never a data success.
 response, err := execute(rawptr(&server), rawptr(&caller), transmute([]byte)list, limits, context.allocator)
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect(t, response.outcome != .Data)
 gql.destroy_response(&response, context.allocator)
 refused, nil_err := execute(nil, rawptr(&caller), transmute([]byte)list, limits, context.allocator)
 testing.expect_value(t, nil_err, gql.Exec_Error.None)
 testing.expect_value(t, refused.code, gql.Error_Code.Unauthenticated)
 gql.destroy_response(&refused, context.allocator)
}

@(test)
catalog_server_dispatch_rejects_unauthenticated_test :: proc(t: ^testing.T) {
 root: catalog.Verified_Root
 caller := catalog.Caller{read = true}
 server := Catalog_Server{root = &root, caller = &caller, grants = {.Read}}
 limits: gql.Limits
 request := `{"query":"{ catalogList { bytes } }"}`
 _, ok := catalog_server_execute(&server, transmute([]byte)request, limits)
 testing.expect(t, !ok)
}

@(test)
catalog_server_dispatch_rejects_invalid_mutations_test :: proc(t: ^testing.T) {
 root: catalog.Verified_Root
 caller := catalog.Caller{principal = "local", author = true}
 server: Catalog_Server
 testing.expect(t, catalog_server_init(&server, &root, &caller, "import"))
 defer catalog_server_destroy(&server)
 limits := flowapi.service_limits()
 limits.response_bytes = 8 * 1024 * 1024
 requests := [?]string{
  `{"query":"mutation { catalogImport(items: [], request: \"r\", reason: \"test\") { unknown } }"}`,
  `{"query":"mutation { x: catalogImport(items: [], request: \"r\", reason: \"test\") { bytes } }"}`,
  `{"query":"mutation { catalogImport(items: [], request: \"r\", reason: \"test\") { bytes } catalogImport(items: [], request: \"r\", reason: \"test\") { bytes } }"}`,
 }
 for request in requests {
  response, ok := catalog_server_execute(&server, transmute([]byte)request, limits)
  if ok { gql.destroy_response(&response, context.allocator) }
  testing.expect(t, !ok)
 }
 request := `{"query":"mutation { catalogImport(items: [], request: \"r\", reason: \"test\") { bytes } }"}`
 limits.response_bytes = 1024
 response, ok := catalog_server_execute(&server, transmute([]byte)request, limits)
 if ok { gql.destroy_response(&response, context.allocator) }
 testing.expect(t, !ok)
}
