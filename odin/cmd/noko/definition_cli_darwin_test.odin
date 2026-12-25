#+test
#+build darwin
package main

import "core:testing"

@(test)
definition_cli_dispatch_claims_only_its_words :: proc(t: ^testing.T) {
 for args in ([][]string{{"versions"}, {"versions", "demo"}, {"version", "show"}, {"version", "bogus"}, {"definition", "history"}, {"definition", "show"}, {"definition", "diff"}, {"definition", "update"}, {"definition", "restore"}, {"definition", "import"}, {"definition", "export"}, {"restore"}, {"restore", "demo"}}) {
  testing.expect(t, lifecycle_selected(args))
 }
 for args in ([][]string{{"version"}, {"catalog", "versions"}}) {
  testing.expect(t, !lifecycle_selected(args))
 }
 bare, bare_claimed := workflow_definition_unsupported({"definition"})
 testing.expect(t, bare_claimed && bare == WORKFLOW_UNSUPPORTED)
 unknown, unknown_claimed := workflow_definition_unsupported({"definition", "other"})
 testing.expect(t, unknown_claimed && unknown == "unknown definition action other\n")
 version, version_claimed := workflow_definition_unsupported({"version"})
 testing.expect(t, version_claimed && version == WORKFLOW_UNSUPPORTED)
 _, run_claimed := workflow_definition_unsupported({"run", "definition"})
 testing.expect(t, !run_claimed)
}

@(test)
definition_cli_paths_collapse_and_refuse_parents :: proc(t: ^testing.T) {
 relative, relative_ok := definition_cli_path("/work/dir", "./out//bundle/", context.temp_allocator)
 testing.expect(t, relative_ok && relative == "/work/dir/out/bundle")
 absolute, absolute_ok := definition_cli_path("/work", "/else/x", context.temp_allocator)
 testing.expect(t, absolute_ok && absolute == "/else/x")
 for path in ([]string{"", "..", "a/../b", "/"}) {
  _, ok := definition_cli_path("/work", path, context.temp_allocator)
  testing.expect(t, !ok)
 }
}
