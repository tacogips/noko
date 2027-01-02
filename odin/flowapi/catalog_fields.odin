package flowapi

Catalog_Action :: enum { List, Versions, Show, Export, Compare, Receipt, Inspect, Validate, Import, Update, Restore, Delete, Activate, Deactivate }
Catalog_Capability :: enum { Read, Source, Author, Delete, Activate, Deactivate }
Catalog_Grants :: bit_set[Catalog_Capability; u8]
Catalog_Field_Kind :: enum { Query, Mutation }
Catalog_Field :: struct {
 action: Catalog_Action,
 name: string,
 kind: Catalog_Field_Kind,
 grants: Catalog_Grants,
}

CATALOG_FIELDS := [?]Catalog_Field {
 {.List, "catalogList", .Query, {.Read}},
 {.Versions, "catalogVersions", .Query, {.Read}},
 {.Show, "catalogShow", .Query, {.Read}},
 {.Export, "catalogExport", .Query, {.Source}},
 {.Compare, "catalogCompare", .Query, {.Source}},
 {.Receipt, "catalogReceipt", .Query, {.Read}},
 {.Inspect, "catalogInspect", .Query, {.Source}},
 {.Validate, "catalogValidate", .Query, {.Source}},
 {.Import, "catalogImport", .Mutation, {.Author}},
 {.Update, "catalogUpdate", .Mutation, {.Author}},
 {.Restore, "catalogRestore", .Mutation, {.Author}},
 {.Delete, "catalogDelete", .Mutation, {.Delete}},
 {.Activate, "activateWorkflow", .Mutation, {.Activate}},
 {.Deactivate, "deactivateWorkflow", .Mutation, {.Deactivate}},
}

// The caller owns the fixed-size result; entries are ordered as in CATALOG_FIELDS.
catalog_allowed_fields :: proc(grants: Catalog_Grants) -> (fields: [14]Catalog_Field, count: int) {
 for field in CATALOG_FIELDS {
  if field.grants != {} && field.grants & grants == field.grants {
   fields[count] = field
   count += 1
  }
 }
 return
}
