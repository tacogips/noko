// An importing package sees only the exported catalog rules. It composes them in
// the order a host does: resolve a target, admit the rights, then decide.
package consumer

import "core:testing"
import catalog "../../../odin/publiccatalog"

@(test)
consumer_composes_resolution_rights_and_mutation :: proc(t: ^testing.T) {
 entries := []catalog.Facts{
  {workflow_id = "demo", origin_id = "user/demo", partition = .User, mutable = true, active = true},
  {workflow_id = "demo", origin_id = "project/demo", partition = .Project, source_kind = .Package, provenance = .Immutable},
 }
 index, found := catalog.resolve_target(entries, "demo", .Auto, "", false)
 testing.expect_value(t, found, catalog.Code.None)
 testing.expect_value(t, catalog.mutation_admit(entries[index]), catalog.Code.Immutable_Workflow)

 index, found = catalog.resolve_target(entries, "demo", .Auto, "user/demo", true)
 testing.expect_value(t, found, catalog.Code.None)
 testing.expect_value(t, catalog.rights_admit({.Author}, .Delete), catalog.Code.Forbidden)
 testing.expect_value(t, catalog.rights_admit({.Author, .Delete}, .Delete), catalog.Code.None)
 testing.expect_value(t, catalog.mutation_admit(entries[index]), catalog.Code.None)
}

@(test)
consumer_reads_the_default_consolidation_bounds :: proc(t: ^testing.T) {
 one := []catalog.Facts{{workflow_id = "a", partition = .User, mutable = true, active = true}}
 rights := catalog.Rights{.Author, .Consolidate}
 testing.expect_value(t, catalog.consolidate_admit(catalog.DEFAULT_SOURCE_LIMITS, rights, .Deactivate, one, "merged", false), catalog.Code.Invalid_Workflow)
 testing.expect_value(t, catalog.consolidate_admit({1, catalog.SOURCES_CEILING}, rights, .Deactivate, one, "merged", false), catalog.Code.None)
 testing.expect_value(t, catalog.consolidate_admit({1, catalog.SOURCES_CEILING}, rights, .Delete, one, "merged", false), catalog.Code.Forbidden)
}
