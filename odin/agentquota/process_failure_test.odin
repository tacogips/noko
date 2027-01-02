#+test
package agentquota

import "core:testing"
import "core:fmt"
import "core:os"
import "core:strings"

// Isolate nonexistent spawn targets beside the test binary. Never execute
// a predictable filename in a shared writable directory.
@(private)
fixture_root :: proc() -> string {
 path, err := os.get_executable_path(context.temp_allocator)
 assert(err == nil)
 slash := strings.last_index_byte(path, '/')
 assert(slash > 0)
 return path[:slash]
}

@(private)
missing_fixture :: proc(t: ^testing.T) -> (string, string) {
 root, err := os.make_directory_temp(fixture_root(), "quota-missing.", context.temp_allocator)
 testing.expect(t, err == nil)
 if err != nil {return "", ""}
 return root, fmt.tprintf("%s/absent", root)
}

@(private)
expiry_before_setup_clock :: proc(ctx: rawptr) -> (u64, u64, bool) {
 calls := (^int)(ctx)
 calls^ += 1
 if calls^ >= 3 { return 10, 0, true }
 return 1, 0, true
}

@(test)
test_process_expiry_before_setup :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 1))
 key := Key{route = .Claude, source = .OAuth, transport = .Process, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 100}
 grant := Grant{key = key, id = 1, expiry_ms = 10, executable = "/usr/bin/true", cwd = fixture_root(), home = fixture_root()}
 calls := 0
 ticket, code := begin(&r, req, grant, Clock{ctx = &calls, sample = expiry_before_setup_clock})
 testing.expect_value(t, code, Code.Ok)
 out := acquire(&r, ticket, Input{transport = .Process})
 testing.expect_value(t, out.code, Code.Expired_Grant)
 testing.expect_value(t, read(&r, ticket).code, Code.Expired_Grant)
 testing.expect_value(t, calls, 3)
}

@(test)
test_spawn_missing_cwd_and_executable :: proc(t: ^testing.T) {
 key := Key{route = .Claude, source = .OAuth, transport = .Process, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 100}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 root, missing := missing_fixture(t)
 if root == "" {return}
 defer os.remove_all(root)
 cases := [?]struct { executable, cwd: string, want: Code } {
  {"/usr/bin/true", missing, .Temporary},
  {missing, fixture_root(), .Unavailable},
 }
 for c in cases {
  r: Reader
  testing.expect(t, init(&r, 1))
  grant := Grant{key = key, id = 1, expiry_ms = 1000, executable = c.executable, cwd = c.cwd, home = fixture_root()}
  ticket, code := begin(&r, req, grant, clock)
  testing.expect_value(t, code, Code.Ok)
  out := acquire(&r, ticket, Input{transport = .Process})
  testing.expect_value(t, out.code, c.want)
 }
}
