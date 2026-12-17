package worker

import "core:testing"
import "core:mem"

@(test)
result_validation :: proc(t: ^testing.T) {
 for s in ([]string{"", " ", "\x00", "\xff"}) {
  testing.expect(t, !validate_result(.Text, s, 100, context.allocator).valid)
 }
 testing.expect(t, validate_result(.Text, "hello", 5, context.allocator).valid)
 testing.expect(t, !validate_result(.Text, "hello", 4, context.allocator).valid)
 for s in ([]string{`{"approved":true,"\u0061pproved":false}`, `{"approved":true,"x":1}`, `{"approved":1}`, `{"approved":true}x`, "```json\n{}\n```"}) {
  testing.expect(t, !validate_result(.Approved, s, 100, context.allocator).valid)
 }
 yes := validate_result(.Approved, `{"approved":true}`, 100, context.allocator)
 no := validate_result(.Approved, `{"approved":false}`, 100, context.allocator)
 testing.expect(t, yes.valid && yes.approved_present && yes.approved)
 testing.expect(t, no.valid && no.approved_present && !no.approved)
}

@(test)
terminal_evidence :: proc(t: ^testing.T) {
 testing.expect(t, stop_class("end_turn") == .End_Turn)
 testing.expect(t, stop_class("max_tokens") == .Max_Tokens)
 testing.expect(t, stop_class("refusal") == .Refusal)
 testing.expect(t, stop_class("tool_use") == .Tool_Use)
 testing.expect(t, stop_class("") == .Unknown)
 testing.expect(t, stop_class("success") == .Unknown)
}

Fail_Allocator :: struct { backing: mem.Allocator, fail_at, count: int }
fail_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := (^Fail_Allocator)(data)
 if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
  n := f.count
  f.count += 1
  if n == f.fail_at { return nil, .Out_Of_Memory }
 }
 return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
approved_allocation_failures :: proc(t: ^testing.T) {
 // Count actual allocations first, then fail each site independently. The
 // testing allocator detects leaks in the wiping arena on every exit.
 baseline := Fail_Allocator{backing = context.allocator, fail_at = -1}
 a := mem.Allocator{fail_allocator, &baseline}
 result := validate_result(.Approved, `{"approved":false}`, 18, a)
 testing.expect(t, result.valid && result.approved_present && !result.approved)
 testing.expect(t, baseline.count > 0)
 for at in 0 ..< baseline.count {
  f := Fail_Allocator{backing = context.allocator, fail_at = at}
  result = validate_result(.Approved, `{"approved":false}`, 18, mem.Allocator{fail_allocator, &f})
  testing.expect(t, result.out_of_memory && !result.valid && !result.approved_present)
 }
}

@(test)
invalid_approved_allocation_failures :: proc(t: ^testing.T) {
 // An invalid object must not mask an earlier parser allocation failure.
 input := `{"approved":false,"extra":true}`
 baseline := Fail_Allocator{backing = context.allocator, fail_at = -1}
 result := validate_result(.Approved, input, 100, mem.Allocator{fail_allocator, &baseline})
 testing.expect(t, !result.valid && !result.approved_present && !result.out_of_memory)
 testing.expect(t, baseline.count > 0)
 for at in 0 ..< baseline.count {
  f := Fail_Allocator{backing = context.allocator, fail_at = at}
  result = validate_result(.Approved, input, 100, mem.Allocator{fail_allocator, &f})
  testing.expect(t, result.out_of_memory && !result.valid && !result.approved_present)
 }
}
