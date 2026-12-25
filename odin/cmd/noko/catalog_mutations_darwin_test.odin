#+test
#+build darwin
package main

import "core:testing"
import catalog "../../catalog"
import cg "../../cataloggraphql"

@(test)
catalog_run_store_binding_test :: proc(t: ^testing.T) {
 words: [8]string
 rest, root, ok := catalog_run_store_split([]string{"--catalog", "--read"}, words[:])
 testing.expect(t, ok && root == "" && len(rest) == 2)
 rest, root, ok = catalog_run_store_split([]string{"--catalog", "--run-store", "/private/runs", "--read", "--allow-run-read"}, words[:])
 testing.expect(t, ok && root == "/private/runs" && len(rest) == 2 && rest[0] == "--catalog" && rest[1] == "--read")
 invalid := [?][]string{
  {"--catalog", "--run-store", "/private/runs"}, {"--catalog", "--allow-run-read"},
  {"--catalog", "--run-store", "relative", "--allow-run-read"}, {"--catalog", "--allow-run-read", "--run-store"},
  {"--catalog", "--allow-run-read", "--allow-run-read", "--run-store", "/r"},
  {"--catalog", "--run-store", "/r", "--run-store", "/r", "--allow-run-read"},
 }
 for form in invalid {
  _, _, valid := catalog_run_store_split(form, words[:])
  testing.expect(t, !valid)
 }
}

@(test)
catalog_registry_grants_follow_the_caller_test :: proc(t: ^testing.T) {
 caller := catalog.Caller{principal = "local", source = true}
 server := Catalog_Server{caller = &caller}
 testing.expect(t, catalog_registry_grants(&server) == cg.Grants{})
 caller.read = true
 testing.expect(t, catalog_registry_grants(&server) == cg.Grants{.Read, .Source})
 caller.delete = true
 server.run_store = "/private/runs"
 testing.expect(t, catalog_registry_grants(&server) == cg.Grants{.Read, .Source, .Delete, .Execution})
}
