package flowapi

import gql "../../vendor/odin-graphql/graphql"

// Keep this storage at a stable address until the mounted server is no longer used.
Catalog_Schema_Storage :: struct {
 args: [12][10]gql.Input_Field,
 input_fields: [4]gql.Input_Field,
 param_fields: [2]gql.Input_Field,
 output_fields: [4]gql.Field_Def,
 types: [3]gql.Type_Def,
 queries: [12]gql.Root,
 mutations: [12]gql.Root,
 schema: gql.Schema,
}

catalog_schema_init :: proc(storage: ^Catalog_Schema_Storage, grants: Catalog_Grants, resolve: gql.Resolve_Proc) -> bool {
 if storage == nil || resolve == nil { return false }
 storage^ = {}
 storage.input_fields = {{name = "id", type = gql.ty_nn("String")}, {name = "bytes", type = gql.ty_nn("String")}, {name = CATALOG_PARAMS, type = gql.ty_list_nn_items(CATALOG_PARAM_TYPE)}, {name = CATALOG_DEPENDENCIES, type = gql.ty_list_nn_items("String")}}
 storage.param_fields = {{name = CATALOG_PARAM_NAME, type = gql.ty_nn("String")}, {name = CATALOG_PARAM_VALUE, type = gql.ty_nn("String")}}
 storage.output_fields = {{name = "id", type = gql.ty("String")}, {name = "snapshot", type = gql.ty("String")}, {name = "bytes", type = gql.ty("String")}, {name = "request", type = gql.ty("String")}}
 storage.types = {{name = "CatalogInput", kind = .Input_Object, inputs = storage.input_fields[:]}, {name = CATALOG_PARAM_TYPE, kind = .Input_Object, inputs = storage.param_fields[:]}, {name = "CatalogResult", kind = .Object, fields = storage.output_fields[:]}}
 fields, count := catalog_allowed_fields(grants)
 q, m := 0, 0
 for i in 0..<count {
  field := fields[i]
  root := gql.Root{name = field.name, args = catalog_input_fields(field.action, &storage.args[i]), result = gql.ty("CatalogResult"), resolve = resolve}
  if field.kind == .Query { storage.queries[q] = root; q += 1 } else { storage.mutations[m] = root; m += 1 }
 }
 storage.schema = {types = storage.types[:], queries = storage.queries[:q], mutations = storage.mutations[:m]}
 return true
}
