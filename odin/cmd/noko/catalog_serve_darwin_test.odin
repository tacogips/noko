#+test
#+build darwin
package main

import "core:testing"
import catalog "../../catalog"
import flowapi "../../flowapi"
import "../../../vendor/odin-graphql/graphql/transport"

@(test)
catalog_serve_parse_test :: proc(t: ^testing.T) {
 opts, help, ok := catalog_serve_parse([]string{"--catalog", "--read"})
 testing.expect(t, ok && !help && !opts.once && opts.caller.read && !opts.caller.source)
 opts, help, ok = catalog_serve_parse([]string{"--catalog", "--once", "--delete", "--author", "--read", "--source"})
 testing.expect(t, ok && opts.once && opts.caller.read && opts.caller.source && opts.caller.author && opts.caller.delete)
 _, help, ok = catalog_serve_parse([]string{"--catalog", "--help"})
 testing.expect(t, ok && help)
 invalid := [?][]string{
  {"--catalog"}, {"--catalog", "--once"}, {"--catalog", "--source"}, {"--catalog", "--read", "--read"},
  {"--catalog", "--read", "file.json"}, {"--catalog", "--help", "--read"}, {"--once", "--catalog", "--read"},
  {"--catalog", "--read", "--bogus"}, {},
 }
 for form in invalid {
  _, _, valid := catalog_serve_parse(form)
  testing.expect(t, !valid)
 }
}

@(test)
catalog_serve_ceiling_test :: proc(t: ^testing.T) {
 opts, _, ok := catalog_serve_parse([]string{"--catalog", "--read"})
 testing.expect(t, ok && len(catalog_serve_ceiling(&opts)) == 0)
 opts, _, ok = catalog_serve_parse([]string{"--catalog", "--allow-dependency", "a.b", "--read", "--allow-dependency", "c"})
 ceiling := catalog_serve_ceiling(&opts)
 testing.expect(t, ok && len(ceiling) == 2 && ceiling[0] == "a.b" && ceiling[1] == "c")
 invalid := [?][]string{
  {"--catalog", "--read", "--allow-dependency"}, {"--catalog", "--read", "--allow-dependency", ""},
  {"--catalog", "--read", "--allow-dependency", "a", "--allow-dependency", "a"},
  {"--catalog", "--allow-dependency", "a"},
 }
 for form in invalid {
  _, _, valid := catalog_serve_parse(form)
  testing.expect(t, !valid)
 }
 many := make([dynamic]string, context.temp_allocator)
 append(&many, "--catalog", "--read")
 names: [65][4]u8
 for i in 0..<65 {
  names[i] = {'d', u8('a' + i/26), u8('a' + i%26), 0}
  append(&many, "--allow-dependency", string(names[i][:3]))
  _, _, valid := catalog_serve_parse(many[:])
  testing.expect_value(t, valid, i < 64)
 }
}

@(test)
catalog_serve_grants_test :: proc(t: ^testing.T) {
 caller := catalog.Caller{principal = "local", read = true}
 testing.expect(t, catalog_serve_grants(&caller) == flowapi.Catalog_Grants{.Read})
 caller.author = true
 testing.expect(t, catalog_serve_grants(&caller) == flowapi.Catalog_Grants{.Read, .Author})
 caller = catalog.Caller{principal = "local", source = true}
 testing.expect(t, catalog_serve_grants(&caller) == {})
 caller = catalog.Caller{principal = "local", read = true, source = true, author = true, delete = true}
 testing.expect(t, catalog_serve_grants(&caller) == flowapi.Catalog_Grants{.Read, .Source, .Author, .Delete})
}

@(test)
catalog_serve_identify_test :: proc(t: ^testing.T) {
 caller := catalog.Caller{principal = "local", read = true}
 serve: Catalog_Serve
 serve.server = Catalog_Server{caller = &caller}
 for i in 0..<CATALOG_SERVE_TOKEN_BYTES { serve.token[i] = 'a' }
 serve.authority_len = catalog_serve_authority(serve.authority[:], 8080)
 testing.expect_value(t, string(serve.authority[:serve.authority_len]), "127.0.0.1:8080")
 good_buf, bad_buf: [7 + CATALOG_SERVE_TOKEN_BYTES]u8
 copy(good_buf[:], "Bearer ")
 copy(bad_buf[:], "Bearer ")
 for i in 0..<CATALOG_SERVE_TOKEN_BYTES { good_buf[7+i] = 'a'; bad_buf[7+i] = 'a' }
 bad_buf[7] = 'b'
 bearer := string(good_buf[:])
 good := []transport.Header{{"Host", "127.0.0.1:8080"}, {"authorization", bearer}}
 principal, ok := catalog_serve_identify(&serve, good, context.allocator)
 testing.expect(t, ok && principal == rawptr(&caller))
 wrong_host := []transport.Header{{"Host", "localhost:8080"}, {"Authorization", bearer}}
 _, ok = catalog_serve_identify(&serve, wrong_host, context.allocator)
 testing.expect(t, !ok)
 no_auth := []transport.Header{{"Host", "127.0.0.1:8080"}}
 _, ok = catalog_serve_identify(&serve, no_auth, context.allocator)
 testing.expect(t, !ok)
 bad := []transport.Header{{"Host", "127.0.0.1:8080"}, {"Authorization", string(bad_buf[:])}}
 _, ok = catalog_serve_identify(&serve, bad, context.allocator)
 testing.expect(t, !ok)
 twice := []transport.Header{{"Host", "127.0.0.1:8080"}, {"Authorization", bearer}, {"Authorization", bearer}}
 _, ok = catalog_serve_identify(&serve, twice, context.allocator)
 testing.expect(t, !ok)
 _, ok = catalog_serve_identify(nil, good, context.allocator)
 testing.expect(t, !ok)
}
