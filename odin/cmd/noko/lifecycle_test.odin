#+test
#+build darwin
package main

import "core:strings"
import "core:testing"
import catalog "../../catalog"

@(test)
lifecycle_dispatch_takes_exact_words_only :: proc(t: ^testing.T) {
 for args in ([][]string{{"activate"}, {"deactivate", "a"}, {"consolidate"}, {"definition", "undo"}, {"definition", "redo"}, {"definition", "serve"}, {"definition", "update-prompt"}}) {
  testing.expect(t, lifecycle_selected(args))
 }
 for args in ([][]string{{}, {"definition"}, {"definition", "other"}, {"activated"}, {"serve"}, {"run"}}) {
  testing.expect(t, !lifecycle_selected(args))
 }
}

@(test)
definition_retention_operands_and_confirmation_are_exact :: proc(t: ^testing.T) {
 testing.expect(t, lifecycle_selected({"definition", "prune"}) && lifecycle_selected({"definition", "purge-history"}))
 KEY :: "000000000000000000000000000000ab"
 PLAN :: "00000000000000000000000000000000000000000000000000000000000000cd"
 preview, preview_ok := retention_parse({"prune", "demo", "--keep", "007", "--dry-run"})
 testing.expect(t, preview_ok && preview.dry_run && preview.request.keep == 7 && preview.request.id == "demo" && !preview.request.all && !preview.request.has_fences)
 named, named_ok := retention_parse({"purge-history", "demo", "--yes", "--request-id", KEY, "--expected-version", "2", "--expected-revision", "3"})
 testing.expect(t, named_ok && named.request.operation == .Purge && named.request.has_fences && named.request.keep == 0 && named.request.actor == "cli")
 batch, batch_ok := retention_parse({"prune", "--all-workflows", "--yes", "--request-id", KEY, "--expected-plan", PLAN})
 testing.expect(t, batch_ok && batch.request.all && batch.request.has_plan && batch.request.plan[31] == 0xcd)
 for args in ([][]string{
  {"prune"},
  {"prune", "--dry-run"},
  {"prune", "demo", "--all-workflows", "--dry-run"},
  {"prune", "demo", "other", "--dry-run"},
  {"prune", "demo"},
  {"prune", "demo", "--yes"},
  {"prune", "demo", "--dry-run", "--yes"},
  {"prune", "demo", "--dry-run", "--keep"},
  {"prune", "demo", "--dry-run", "--keep", "-1"},
  {"prune", "demo", "--dry-run", "--keep", "99999999999999999999"},
  {"prune", "demo", "--dry-run", "--keep", "1", "--keep", "1"},
  {"purge-history", "demo", "--dry-run", "--keep", "0"},
  {"prune", "demo", "--dry-run", "--history-retention", "1"},
  {"prune", "demo", "--dry-run", "--text", "x"},
  {"prune", "demo", "--dry-run", "--expected-version", "1"},
  {"prune", "demo", "--dry-run", "--expected-plan", PLAN},
  {"prune", "demo", "--yes", "--request-id", KEY},
  {"prune", "--all-workflows", "--yes", "--request-id", KEY},
  {"prune", "--all-workflows", "--dry-run", "--expected-version", "1", "--expected-revision", "1"},
  {"prune", "demo", "--yes", "--request-id", "00000000000000000000000000000000", "--expected-version", "1", "--expected-revision", "1"},
 }) {
  _, accepted := retention_parse(args)
  testing.expect(t, !accepted)
 }
}

@(test)
definition_retention_replies_are_sorted_and_complete :: proc(t: ^testing.T) {
 first := [2]i64{9, 10}
 targets := [2]catalog.Retention_Target{{id = "a", removed = first[:]}, {id = "b"}}
 out := strings.builder_make()
 defer strings.builder_destroy(&out)
 single := Retention_Options{output = "json", dry_run = true}
 testing.expect(t, retention_render(&out, single, {targets = targets[:1]}))
 testing.expect_value(t, strings.to_string(out), "{\"dryRun\":true,\"removed\":[\"10\",\"9\"]}\n")
 strings.builder_reset(&out)
 batch := Retention_Options{output = "text", request = {all = true}}
 testing.expect(t, retention_render(&out, batch, {targets = targets[1:]}))
 testing.expect_value(t, strings.to_string(out), "{\n  \"workflows\": [\n    {\n      \"result\": {\n        \"dryRun\": false,\n        \"removed\": []\n      },\n      \"workflow\": \"b\"\n    }\n  ]\n}\n")
 strings.builder_reset(&out)
 table := Retention_Options{output = "table"}
 testing.expect(t, retention_render(&out, table, {targets = targets[:1]}))
 testing.expect_value(t, strings.to_string(out), "FIELD\tVALUE\ndryRun\tfalse\nremoved\t[\"10\",\"9\"]\n")
}

@(test)
lifecycle_serve_grants_are_explicit :: proc(t: ^testing.T) {
 opts, ok := lifecycle_serve_parse([]string{"--catalog", "--lifecycle", "--once", "--read", "--author", "--activate", "--consolidate", "--replacement-bundle", "h=r.json"})
 testing.expect(t, ok && opts.consolidate && opts.catalog.once && opts.bundles.count == 1)
 testing.expect(t, opts.catalog.caller.consolidate && opts.catalog.caller.activate && !opts.catalog.caller.deactivate && !opts.catalog.caller.source && !opts.catalog.caller.delete)
 plain, plain_ok := lifecycle_serve_parse([]string{"--catalog", "--lifecycle", "--read"})
 testing.expect(t, plain_ok && !plain.catalog.caller.consolidate && !plain.catalog.caller.author)
 for tail in ([][]string{
  {"--catalog", "--lifecycle"},
  {"--catalog", "--read", "--lifecycle"},
  {"--catalog", "--lifecycle", "--source"},
  {"--catalog", "--lifecycle", "--read", "--consolidate", "--replacement-bundle", "h=r.json"},
  {"--catalog", "--lifecycle", "--read", "--author", "--consolidate"},
  {"--catalog", "--lifecycle", "--read", "--author", "--replacement-bundle", "h=r.json"},
  {"--catalog", "--lifecycle", "--read", "--author", "--consolidate", "--replacement-bundle", "h="},
  {"--catalog", "--lifecycle", "--read", "--read"},
 }) {
  _, accepted := lifecycle_serve_parse(tail)
  testing.expect(t, !accepted)
 }
}
