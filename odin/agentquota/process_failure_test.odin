package agentquota

import "core:testing"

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
 grant := Grant{key = key, id = 1, expiry_ms = 10, executable = "/private/tmp/noko-agentquota-missing-executable-932877", cwd = "/private/tmp", home = "/private/tmp"}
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
 cases := [?]struct { executable, cwd: string, want: Code } {
  {"/usr/bin/true", "/private/tmp/noko-agentquota-missing-cwd-932877", .Temporary},
  {"/private/tmp/noko-agentquota-missing-executable-932877", "/private/tmp", .Unavailable},
 }
 for c in cases {
  r: Reader
  testing.expect(t, init(&r, 1))
  grant := Grant{key = key, id = 1, expiry_ms = 1000, executable = c.executable, cwd = c.cwd, home = "/private/tmp"}
  ticket, code := begin(&r, req, grant, clock)
  testing.expect_value(t, code, Code.Ok)
  out := acquire(&r, ticket, Input{transport = .Process})
  testing.expect_value(t, out.code, c.want)
 }
}
