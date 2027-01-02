#+test
package main

import "core:mem"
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

// Input shapes the explicit input contract refuses. The zero root cannot open, so
// every outcome here is a typed failure, valid or not. These cases guard each
// refusal path against a panic, a leak or a retained borrow under bad-memory
// failure. The loopback fixture in tests/catalog_admission asserts the refusal
// itself, with the same shapes beside accepted baselines and an unchanged catalog.
Catalog_Shape :: struct { field: string, value: gql.Value }

// A list marked as made by singleton coercion, as the engine reports it.
catalog_implicit_list :: proc(items: []gql.Value) -> gql.Value {
 value := gql.v_list(items)
 value.implicit_list = true
 return value
}

@(test)
catalog_server_input_shapes_refused_test :: proc(t: ^testing.T) {
 root: catalog.Verified_Root
 caller := catalog.Caller{principal = "local", read = true, source = true, author = true, delete = true}
 ceiling := [1]string{"d1"}
 server := Catalog_Server{root = &root, caller = &caller, grants = {.Read, .Source, .Author, .Delete}, ceiling = ceiling[:]}
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 allocator := mem.dynamic_arena_allocator(&arena)

 name := gql.Field_Value{name = "name", value = gql.v_str("p")}
 text := gql.Field_Value{name = "value", value = gql.v_str("x")}
 good := [2]gql.Field_Value{name, text}
 surplus := [3]gql.Field_Value{name, text, {name = "extra", value = gql.v_str("y")}}
 short := [1]gql.Field_Value{name}
 numeric := [2]gql.Field_Value{name, {name = "value", value = gql.v_int(1)}}
 pair := gql.v_obj(good[:])
 one := [1]gql.Value{pair}
 nested := [1]gql.Value{gql.v_list(one[:])}
 nulls := [1]gql.Value{gql.v_null()}
 surplus_pair := [1]gql.Value{gql.v_obj(surplus[:])}
 short_pair := [1]gql.Value{gql.v_obj(short[:])}
 numeric_pair := [1]gql.Value{gql.v_obj(numeric[:])}
 repeated := [2]gql.Value{gql.v_str("d1"), gql.v_str("d1")}
 outside := [1]gql.Value{gql.v_str("elsewhere")}
 number := [1]gql.Value{gql.v_int(1)}
 shapes := [?]Catalog_Shape{
  {"params", gql.v_null()}, {"params", pair}, {"params", gql.v_str("p=x")}, {"params", gql.v_int(1)},
  {"params", gql.v_list(nulls[:])}, {"params", gql.v_list(nested[:])}, {"params", gql.v_list(surplus_pair[:])},
  {"params", gql.v_list(short_pair[:])}, {"params", gql.v_list(numeric_pair[:])},
  {"dependencies", gql.v_null()}, {"dependencies", gql.v_str("d1")}, {"dependencies", gql.v_list(repeated[:])},
  {"dependencies", gql.v_list(outside[:])}, {"dependencies", gql.v_list(nulls[:])}, {"dependencies", gql.v_list(number[:])},
  // Compare-only names never apply to a single snapshot.
  {"leftParams", gql.v_list(one[:])}, {"rightDependencies", gql.v_list(repeated[:1])},
  // A singleton the engine wrapped is refused, even when its item is valid.
  {"params", catalog_implicit_list(one[:])}, {"dependencies", catalog_implicit_list(repeated[:1])},
  {"params", catalog_implicit_list(nil)}, {"dependencies", catalog_implicit_list(nil)},
 }
 id := gql.Field_Value{name = "id", value = gql.v_str("a")}
 expected := gql.Field_Value{name = "expected", value = gql.v_str("01000000000000000000000000000000/a/1")}
 source := gql.Field_Value{name = "bytes", value = gql.v_str("e30=")}
 request := gql.Field_Value{name = "request", value = gql.v_str("00000000000000000000000000000001")}
 reason := gql.Field_Value{name = "reason", value = gql.v_str("shape")}
 reads := [?]string{"catalogShow", "catalogExport", "catalogInspect", "catalogValidate"}
 for shape in shapes {
  input := gql.Field_Value{name = shape.field, value = shape.value}
  read_args := [2]gql.Field_Value{id, input}
  for field in reads {
   _, outcome := catalog_server_resolve(&server, rawptr(&caller), .Query, field, gql.v_obj(read_args[:]), allocator)
   testing.expect(t, outcome == .Failed)
  }
  update_args := [6]gql.Field_Value{id, expected, source, request, reason, input}
  _, update := catalog_server_resolve(&server, rawptr(&caller), .Mutation, "catalogUpdate", gql.v_obj(update_args[:]), allocator)
  testing.expect(t, update == .Failed)
  delete_args := [5]gql.Field_Value{id, expected, request, reason, input}
  _, removed := catalog_server_resolve(&server, rawptr(&caller), .Mutation, "catalogDelete", gql.v_obj(delete_args[:]), allocator)
  testing.expect(t, removed == .Failed)
  item_fields := [3]gql.Field_Value{id, source, input}
  items := [1]gql.Value{gql.v_obj(item_fields[:])}
  import_args := [3]gql.Field_Value{{name = "items", value = gql.v_list(items[:])}, request, reason}
  _, imported := catalog_server_resolve(&server, rawptr(&caller), .Mutation, "catalogImport", gql.v_obj(import_args[:]), allocator)
  testing.expect(t, imported == .Failed)
 }
}

@(test)
catalog_server_compare_sides_refused_test :: proc(t: ^testing.T) {
 root: catalog.Verified_Root
 caller := catalog.Caller{principal = "local", read = true, source = true}
 server := Catalog_Server{root = &root, caller = &caller, grants = {.Read, .Source}}
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 allocator := mem.dynamic_arena_allocator(&arena)
 snapshot := gql.v_str("01000000000000000000000000000000/a/1")
 id := gql.Field_Value{name = "id", value = gql.v_str("a")}
 left := gql.Field_Value{name = "left", value = snapshot}
 right := gql.Field_Value{name = "right", value = snapshot}
 empty := gql.v_list(nil)
 // An unprefixed side field, a repeated side field and a stray snapshot all fail.
 for field in ([?]string{"params", "dependencies", "leftParams", "rightDependencies"}) {
  repeated := [6]gql.Field_Value{id, left, right, {name = field, value = empty}, {name = field, value = empty}, {name = "snapshot", value = snapshot}}
  _, outcome := catalog_server_resolve(&server, rawptr(&caller), .Query, "catalogCompare", gql.v_obj(repeated[:]), allocator)
  testing.expect(t, outcome == .Failed)
 }
 // An implicit singleton on either compare side fails, for both kinds.
 ids := [1]gql.Value{gql.v_str("d1")}
 for field in ([?]string{"leftParams", "leftDependencies", "rightParams", "rightDependencies"}) {
  args := [4]gql.Field_Value{id, left, right, {name = field, value = catalog_implicit_list(ids[:])}}
  _, outcome := catalog_server_resolve(&server, rawptr(&caller), .Query, "catalogCompare", gql.v_obj(args[:]), allocator)
  testing.expect(t, outcome == .Failed)
 }
}
