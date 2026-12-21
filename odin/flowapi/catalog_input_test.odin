package flowapi

import "core:testing"
import gql "../../vendor/odin-graphql/graphql"

@(test)
catalog_input_contract_test :: proc(t: ^testing.T) {
 for field in CATALOG_FIELDS {
  storage: [10]gql.Input_Field
  args := catalog_input_fields(field.action, &storage)
  reason, expected, after, before, limit := false, false, false, false, false
  for arg in args {
   testing.expect(t, arg.name != "role" && arg.name != "path")
   switch arg.name {
   case "reason": reason = len(arg.type.wrap) > 0 && arg.type.wrap[0] == .Non_Null
   case "expected": expected = len(arg.type.wrap) > 0 && arg.type.wrap[0] == .Non_Null
   case "after": after = true
   case "beforeSnapshot": before = true
   case "limit": limit = true
   }
  }
  testing.expect_value(t, reason, field.kind == .Mutation)
  testing.expect_value(t, expected, field.action == .Update || field.action == .Restore || field.action == .Delete)
  testing.expect_value(t, after, field.action == .List)
  testing.expect_value(t, before, field.action == .Versions)
  testing.expect_value(t, limit, field.action == .List || field.action == .Versions)
 }
}
