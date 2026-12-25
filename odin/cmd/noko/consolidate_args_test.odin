#+test
package main

import "core:testing"

@(test)
consolidate_argv_is_strict :: proc(t: ^testing.T) {
 key := "00000000000000000000000000000001"
 good := []string{"--source", "a", "--source", "b", "--source-origin", "b=ob", "--source-origin", "a=oa", "--replacement", "r.json", "--retire", "deactivate", "--request", key}
 opts, ok := consolidate_parse(good)
 testing.expect(t, ok && opts.count == 2 && opts.origins[0] == "oa" && opts.origins[1] == "ob" && !opts.json)
 bad := [?][2]string{
  {"--retire", "delete"}, {"--replacement", "-"}, {"--request", "00000000000000000000000000000000"}, {"--output", "yaml"}, {"--force", "yes"}, {"--source", "a"}, {"--source-origin", "c=oc"}, {"--source-origin", "a=oa"}, {"--retire", "deactivate"}, {"--replacement", "s.json"},
 }
 for extra in bad {
  argv := make([dynamic]string, context.temp_allocator)
  append(&argv, ..good)
  append(&argv, extra[0], extra[1])
  _, accepted := consolidate_parse(argv[:])
  testing.expect(t, !accepted)
 }
 _, missing := consolidate_parse(good[:len(good)-2])
 testing.expect(t, !missing)
 _, odd := consolidate_parse(good[:len(good)-1])
 testing.expect(t, !odd)
}

@(test)
consolidate_serve_argv_is_its_own_grant :: proc(t: ^testing.T) {
 opts, ok := consolidate_serve_parse([]string{"--catalog", "--once", "--consolidate", "--replacement-bundle", "h=r.json"})
 testing.expect(t, ok && opts.count == 1 && opts.bundles[0].handle == "h" && opts.bundles[0].file == "r.json")
 bad := [?][]string{
  {"--catalog", "--once", "--consolidate"},
  {"--catalog", "--consolidate", "--replacement-bundle", "h=r.json"},
  {"--catalog", "--once", "--replacement-bundle", "h=r.json"},
  {"--catalog", "--once", "--consolidate", "--author", "--replacement-bundle", "h=r.json"},
  {"--catalog", "--once", "--consolidate", "--replacement-bundle", "h=r.json", "--replacement-bundle", "h=s.json"},
  {"--catalog", "--once", "--consolidate", "--replacement-bundle", "h="},
 }
 for argv in bad {
  _, accepted := consolidate_serve_parse(argv)
  testing.expect(t, !accepted)
 }
 testing.expect(t, !consolidate_serve_selected([]string{"--catalog", "--once", "--author"}))
}
