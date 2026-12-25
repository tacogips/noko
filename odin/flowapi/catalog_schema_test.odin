#+test
package flowapi

import "core:testing"
import gql "../../vendor/odin-graphql/graphql"

@(test)
catalog_schema_mount_test :: proc(t: ^testing.T) {
 grant_sets := [2]Catalog_Grants{{.Read, .Source, .Author, .Delete}, {.Read}}
 for grants in grant_sets {
  storage: Catalog_Schema_Storage
  testing.expect(t, catalog_schema_init(&storage, grants, resolve))
  _, err := gql.mount(storage.schema, authorize, nil, service_limits())
  testing.expect_value(t, err, gql.Config_Error.None)
  for field in CATALOG_FIELDS {
   present := false
   for root in storage.schema.queries { if root.name == field.name { present = true } }
   for root in storage.schema.mutations { if root.name == field.name { present = true } }
   testing.expect_value(t, present, field.grants & grants == field.grants)
  }
 }
}
