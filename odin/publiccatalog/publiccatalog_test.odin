#+test
package publiccatalog

import "core:testing"

@(private="file")
user_entry :: proc(id, origin: string) -> Facts {
 return {workflow_id = id, origin_id = origin, partition = .User, mutable = true, active = true}
}

@(private="file")
project_entry :: proc(id, origin: string) -> Facts {
 return {workflow_id = id, origin_id = origin, partition = .Project, source_kind = .Package, provenance = .Immutable, active = true}
}

@(test)
public_catalog_auto_prefers_project_and_origin_pins :: proc(t: ^testing.T) {
 entries := [2]Facts{user_entry("demo", "u/demo"), project_entry("demo", "p/demo")}
 index, code := resolve_target(entries[:], "demo", .Auto, "", false)
 testing.expect_value(t, index, 1)
 testing.expect_value(t, code, Code.None)
 index, code = resolve_target(entries[:], "demo", .Auto, "u/demo", true)
 testing.expect_value(t, index, 0)
 index, code = resolve_target(entries[:], "demo", .User, "", false)
 testing.expect_value(t, index, 0)
 _, code = resolve_target(entries[:], "demo", .User, "p/demo", true)
 testing.expect_value(t, code, Code.Invalid_Origin)
 _, code = resolve_target(entries[:], "demo", .Auto, "  ", true)
 testing.expect_value(t, code, Code.Invalid_Origin)
 _, code = resolve_target(entries[:], "ghost", .Auto, "u/demo", true)
 testing.expect_value(t, code, Code.Workflow_Not_Found)
}

@(test)
public_catalog_filters_intersect :: proc(t: ^testing.T) {
 entry := project_entry("Demo", "p/demo")
 entry.description, entry.has_description = "Nightly Report", true
 matches :: proc(filter: Filter, entry: Facts) -> bool { return filter_matches(filter, entry, context.temp_allocator) }
 testing.expect(t, matches({}, entry))
 testing.expect(t, matches({query = "report", has_query = true}, entry))
 testing.expect(t, matches({description = "NIGHTLY", has_description = true, source_kind = .Package, has_source_kind = true}, entry))
 testing.expect(t, !matches({query = "demo", has_query = true, scope = .User}, entry))
 testing.expect(t, !matches({provenance = .Mutable, has_provenance = true}, entry))
 testing.expect(t, !matches({mutable = true, has_mutable = true}, entry))
 testing.expect(t, !matches({active = false, has_active = true}, entry))
 testing.expect(t, !matches({description = "report", has_description = true}, user_entry("report", "u/report")))
 free_all(context.temp_allocator)
}

@(test)
public_catalog_mutations_keep_refusals_strict :: proc(t: ^testing.T) {
 user, project := user_entry("demo", "u/demo"), project_entry("demo", "p/demo")
 testing.expect_value(t, mutation_admit(user), Code.None)
 testing.expect_value(t, mutation_admit(project), Code.Immutable_Workflow)
 testing.expect_value(t, rights_admit({.Author}, .Delete), Code.Forbidden)
 testing.expect_value(t, rights_admit({.Activate}, .Deactivate), Code.Forbidden)
 testing.expect_value(t, check_revision("", false, "r/2"), Code.None)
 testing.expect_value(t, check_revision(" ", true, "r/2"), Code.Invalid_Workflow)
 testing.expect_value(t, check_revision("r/1", true, "r/2"), Code.Registry_Conflict)
 _, stale := activation_decide(false, true, true, false)
 testing.expect_value(t, stale, Code.Registry_Conflict)
 write, same := activation_decide(true, false, false, true)
 testing.expect(t, !write && same == .None)

 overwritten, code := register_decide(user, true, false, true)
 testing.expect(t, overwritten && code == .None)
 _, code = register_decide(user, true, false, false)
 testing.expect_value(t, code, Code.Duplicate_Workflow)
 _, code = register_decide(project, true, false, true)
 testing.expect_value(t, code, Code.Immutable_Workflow)
 _, code = register_decide({}, false, true, true)
 testing.expect_value(t, code, Code.Duplicate_Workflow)
 overwritten, code = register_decide({}, false, false, true)
 testing.expect(t, !overwritten && code == .None)
}

@(test)
public_catalog_consolidation_bounds_and_retirement :: proc(t: ^testing.T) {
 sources := [2]Facts{user_entry("a", "u/a"), user_entry("b", "u/b")}
 all := Rights{.Author, .Consolidate, .Delete}
 admit :: proc(granted: Rights, mode: Retire_Mode, sources: []Facts, replacement := "merged") -> Code {
  return consolidate_admit(DEFAULT_SOURCE_LIMITS, granted, mode, sources, replacement, false)
 }
 testing.expect_value(t, admit(all, .Delete, sources[:]), Code.None)
 testing.expect_value(t, admit({.Author, .Consolidate}, .Deactivate, sources[:]), Code.None)
 testing.expect_value(t, admit({.Author, .Consolidate}, .Delete, sources[:]), Code.Forbidden)
 testing.expect_value(t, admit(all, .Delete, sources[:1]), Code.Invalid_Workflow)
 testing.expect_value(t, admit(all, .Delete, sources[:], "b"), Code.Invalid_Workflow)
 repeated := [2]Facts{sources[0], sources[0]}
 testing.expect_value(t, admit(all, .Delete, repeated[:]), Code.Invalid_Workflow)
 mixed := [2]Facts{sources[0], project_entry("p", "p/p")}
 testing.expect_value(t, admit(all, .Delete, mixed[:]), Code.Immutable_Workflow)
 testing.expect_value(t, consolidate_admit({1, 7}, all, .Delete, sources[:1], "merged", true), Code.Duplicate_Workflow)
 testing.expect(t, !source_limits_valid({0, 7}) && !source_limits_valid({3, 2}) && !source_limits_valid({1, 8}))
 next, removed := retire(sources[0], .Deactivate)
 testing.expect(t, !next.active && !removed)
 _, removed = retire(sources[0], .Delete)
 testing.expect(t, removed)
}

@(test)
public_catalog_bundles_never_open_client_text :: proc(t: ^testing.T) {
 table := [1]Managed_Bundle{{"release", "/grant/release.json"}}
 file, code := managed_bundle(table[:], "release")
 testing.expect(t, file == "/grant/release.json" && code == .None)
 for bad in ([]string{"", " ", "/grant/release.json", "other", "release\x00"}) {
  _, code = managed_bundle(table[:], bad)
  testing.expect_value(t, code, Code.Unsupported_Bundle_Reference)
 }
 relative, ok := local_bundle_path("/grant", "/grant/a/b.json", true)
 testing.expect(t, relative == "a/b.json" && ok == .None)
 for bad in ([]string{"a/b.json", "/grant", "/grant/", "/grantx/a", "/grant/../a", "/grant/a/./b", "/grant//a", "/grant/a/"}) {
  _, code = local_bundle_path("/grant", bad, true)
  testing.expect_value(t, code, Code.Unsupported_Bundle_Reference)
 }
 _, code = local_bundle_path("/grant", "/grant/a", false)
 testing.expect_value(t, code, Code.Unsupported_Bundle_Reference)
}
