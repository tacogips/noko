#+test
package agentquota

import "core:mem"
import "core:testing"

@(private)
quota_failing_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
  (^int)(data)^ += 1
  return nil, .Out_Of_Memory
 }
 return nil, nil
}

@(test)
test_process_allocation_failure_and_pre_setup_expiry :: proc(t: ^testing.T) {
 key := Key{route = .Claude, source = .OAuth, transport = .Process, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 100}
 grant := Grant{key = key, id = 1, expiry_ms = 10, executable = "/usr/bin/true", cwd = fixture_root(), home = fixture_root()}
 cases := [2]bool{false, true}
 for expires in cases {
  r: Reader
  testing.expect(t, init(&r, 128))
  calls := 0
  now: u64 = 1
  clock := Clock{ctx = &now, sample = sample_test_clock}
  if expires { clock = Clock{ctx = &calls, sample = expiry_before_setup_clock} }
  ticket, code := begin(&r, req, grant, clock)
  testing.expect_value(t, code, Code.Ok)
  allocations := 0
  original := context.allocator
  context.allocator = mem.Allocator{procedure = quota_failing_allocator, data = &allocations}
  out := acquire(&r, ticket, Input{transport = .Process})
  context.allocator = original
  if expires {
   testing.expect_value(t, out.code, Code.Expired_Grant)
   testing.expect_value(t, allocations, 0)
  } else {
   testing.expect_value(t, out.code, Code.Out_Of_Memory)
   testing.expect_value(t, allocations, 1)
  }
  testing.expect_value(t, read(&r, ticket).code, out.code)
  testing.expect_value(t, out.snapshot.window_count, 0)
  testing.expect_value(t, acquire(&r, ticket, Input{transport = .Process}).code, Code.Already_Claimed)
 }
}
