#+test
package flowapi

import "core:testing"

@(test)
catalog_fields_projection_test :: proc(t: ^testing.T) {
 names := [14]string{"catalogList", "catalogVersions", "catalogShow", "catalogExport", "catalogCompare", "catalogReceipt", "catalogInspect", "catalogValidate", "catalogImport", "catalogUpdate", "catalogRestore", "catalogDelete", "activateWorkflow", "deactivateWorkflow"}
 required := [14]Catalog_Grants{{.Read}, {.Read}, {.Read}, {.Source}, {.Source}, {.Read}, {.Source}, {.Source}, {.Author}, {.Author}, {.Author}, {.Delete}, {.Activate}, {.Deactivate}}
 for mask in 0..<256 {
  grants := transmute(Catalog_Grants)u8(mask)
  fields, count := catalog_allowed_fields(grants)
  index := 0
  for i in 0..<14 {
   if required[i] & grants == required[i] {
    testing.expect(t, index < count)
    if index < count {
     testing.expect_value(t, fields[index].name, names[i])
     testing.expect_value(t, fields[index].action, Catalog_Action(i))
     testing.expect_value(t, fields[index].grants, required[i])
     kind := Catalog_Field_Kind.Query
     if i >= 8 { kind = .Mutation }
     testing.expect_value(t, fields[index].kind, kind)
    }
    index += 1
   }
  }
  testing.expect_value(t, count, index)
 }
}
