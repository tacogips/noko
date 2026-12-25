#+test
package flowapi

import "core:testing"
import "core:mem"
import gql "../../vendor/odin-graphql/graphql"

@(test)
catalog_probe_rejects_repeated_resolution_test :: proc(t: ^testing.T) {
 principal := 1
 probe := Catalog_Probe{principal = &principal, grants = {.Read}}
 _, first := catalog_probe_resolve(&probe, &principal, .Query, "catalogList", gql.Value{}, context.allocator)
 _, second := catalog_probe_resolve(&probe, &principal, .Query, "catalogList", gql.Value{}, context.allocator)
 testing.expect(t, first == .None && second == .Failed)
}

@(test)
catalog_admission_probe_test :: proc(t: ^testing.T) {
 principal := 1
 grants := Catalog_Grants{.Author}
 limits := service_limits()
 bounds := Catalog_Projection_Bounds{known = true}
 requests := [?]string{
  `{"query":"mutation { catalogImport(items: [], request: \"r\", reason: \"test\") { unknown } }"}`,
  `{"query":"mutation { x: catalogImport(items: [], request: \"r\", reason: \"test\") { id } }"}`,
  `{"query":"mutation { catalogImport(items: [], request: \"r\", reason: \"test\") @skip(if: true) { id } }"}`,
  `{"query":"mutation { catalogImport(items: [], request: \"r\", reason: \"test\") { id } catalogImport(items: [], request: \"r\", reason: \"test\") { id } }"}`,
 }
 for request in requests {
  _, ok := catalog_admit(&principal, grants, transmute([]byte)request, bounds, limits)
  testing.expect(t, !ok)
 }
}

@(test)
catalog_admission_grants_and_selection_test :: proc(t: ^testing.T) {
 principal := 1
 limits := service_limits()
 bounds := Catalog_Projection_Bounds{known = true}
 list := `{"query":"{ catalogList { id } }"}`
 action, ok := catalog_admit(&principal, {.Read}, transmute([]byte)list, bounds, limits)
 testing.expect(t, ok)
 testing.expect_value(t, action, Catalog_Action.List)
 _, ok = catalog_admit(&principal, {}, transmute([]byte)list, bounds, limits)
 testing.expect(t, !ok)
 invalid := `{"query":"{ catalogList { id unknown } }"}`
 _, ok = catalog_admit(&principal, {.Read}, transmute([]byte)invalid, bounds, limits)
 testing.expect(t, !ok)
 alias := `{"query":"{ x: catalogList { id } }"}`
 _, ok = catalog_admit(&principal, {.Read}, transmute([]byte)alias, bounds, limits)
 testing.expect(t, !ok)
}

catalog_count_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 count := cast(^int)host
 count^ += 1
 return gql.v_null(), .None
}

@(test)
catalog_execution_rejects_repeated_resolution_test :: proc(t: ^testing.T) {
 principal, count := 1, 0
 execution := Catalog_Execution{principal = &principal, grants = {.Author}, action = .Import, host = &count, resolve = catalog_count_resolve}
 _, first := catalog_execution_resolve(&execution, &principal, .Mutation, "catalogImport", gql.Value{}, context.allocator)
 _, second := catalog_execution_resolve(&execution, &principal, .Mutation, "catalogImport", gql.Value{}, context.allocator)
 testing.expect(t, first == .None && second == .Failed && count == 1)
}
