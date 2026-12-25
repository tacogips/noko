#+test
package worker

import "core:testing"
import "core:mem"
import policy ".."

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
result_limit_counts_utf8_bytes :: proc(t: ^testing.T) {
 // A multibyte result must fit the byte budget, not merely its rune count.
 text := "日a"
 testing.expect(t, validate_result(.Text, text, 4, context.allocator).valid)
 testing.expect(t, !validate_result(.Text, text, 3, context.allocator).valid)
}

// Invalid bytes embedded in otherwise valid output must not be hidden by a
// valid prefix or reach the fallible JSON parser.
@(test)
result_embedded_invalid_bytes_do_not_parse :: proc(t: ^testing.T) {
 for input in ([4]string{"hello\x00world", "hello\xffworld", "{\"approved\":true}\x00", "{\"approved\":true}\xff"}) {
  for mode in ([2]policy.Output_Mode{.Text, .Approved}) {
   f := Fail_Allocator{backing = context.allocator, fail_at = 0}
   result := validate_result(mode, input, u64(len(input)), mem.Allocator{fail_allocator, &f})
   testing.expect(t, !result.valid && !result.approved_present && !result.out_of_memory)
   testing.expect(t, f.count == 0)
  }
 }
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

@(test)
approved_decoded_key_and_complete_document :: proc(t: ^testing.T) {
 // JSON key identity is determined after decoding; surrounding JSON whitespace
 // is allowed, but a second value must never be accepted as a complete result.
 valid := "  {\"\\u0061pproved\":false} \n"
 result := validate_result(.Approved, valid, u64(len(valid)), context.allocator)
 testing.expect(t, result.valid && result.approved_present && !result.approved)
 for input in ([3]string{`{"approved":true} true`, `{"approved":true}{}`, `{"approved":true} null`}) {
  result = validate_result(.Approved, input, u64(len(input)), context.allocator)
  testing.expect(t, !result.valid && !result.approved_present && !result.out_of_memory)
 }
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
result_preflight_rejects_without_allocating :: proc(t: ^testing.T) {
 // Invalid bytes, empty content and the byte limit are checked before parsing.
 for input in ([]string{"", " ", "\x00", "\xff", `{"approved":true}`}) {
  f := Fail_Allocator{backing = context.allocator, fail_at = 0}
  result := validate_result(.Approved, input, 0, mem.Allocator{fail_allocator, &f})
  testing.expect(t, !result.valid && !result.approved_present && !result.out_of_memory)
  testing.expect(t, f.count == 0)
 }
 for input in ([]string{"", " ", "\x00", "\xff"}) {
  f := Fail_Allocator{backing = context.allocator, fail_at = 0}
  result := validate_result(.Approved, input, 100, mem.Allocator{fail_allocator, &f})
  testing.expect(t, !result.valid && !result.approved_present && !result.out_of_memory)
  testing.expect(t, f.count == 0)
 }
}

@(test)
text_and_unsupported_mode_do_not_parse :: proc(t: ^testing.T) {
 // Text is borrowed and unsupported modes must be rejected before JSON parsing.
 // A failing allocator makes an accidental parser call observable.
 for mode in ([2]policy.Output_Mode{.Text, policy.Output_Mode(255)}) {
  f := Fail_Allocator{backing = context.allocator, fail_at = 0}
  result := validate_result(mode, `{"approved":true}`, 100, mem.Allocator{fail_allocator, &f})
  testing.expect(t, result.valid == (mode == .Text))
  testing.expect(t, !result.approved_present && !result.out_of_memory)
  testing.expect(t, f.count == 0)
 }
}

@(test)
approved_allocation_failures :: proc(t: ^testing.T) {
 // Count actual allocations first, then fail each site independently. The
 // testing allocator detects leaks in the wiping arena on every exit.
 for example in ([2]struct{input: string, expected: bool}{{`{"approved":false}`, false}, {`{"approved":true}`, true}}) {
  baseline := Fail_Allocator{backing = context.allocator, fail_at = -1}
  result := validate_result(.Approved, example.input, 18, mem.Allocator{fail_allocator, &baseline})
  testing.expect(t, result.valid && result.approved_present && result.approved == example.expected)
  testing.expect(t, baseline.count > 0)
  for at in 0 ..< baseline.count {
   f := Fail_Allocator{backing = context.allocator, fail_at = at}
   result = validate_result(.Approved, example.input, 18, mem.Allocator{fail_allocator, &f})
   testing.expect(t, result.out_of_memory && !result.valid && !result.approved_present)
  }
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

@(test)
escaped_duplicate_approved_allocation_failures :: proc(t: ^testing.T) {
 // Duplicate decoded keys must never publish a decision, including when any
 // allocation used to decode the escaped spelling fails.
 input := `{"approved":true,"\u0061pproved":false}`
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

@(test)
escaped_approved_allocation_failures :: proc(t: ^testing.T) {
 // Decoding a valid escaped key must either produce the decision or report
 // allocation failure without publishing a partially decoded decision.
 input := `{"\u0061pproved":true}`
 baseline := Fail_Allocator{backing = context.allocator, fail_at = -1}
 result := validate_result(.Approved, input, u64(len(input)), mem.Allocator{fail_allocator, &baseline})
 testing.expect(t, result.valid && result.approved_present && result.approved && !result.out_of_memory)
 testing.expect(t, baseline.count > 0)
 for at in 0 ..< baseline.count {
  f := Fail_Allocator{backing = context.allocator, fail_at = at}
  result = validate_result(.Approved, input, u64(len(input)), mem.Allocator{fail_allocator, &f})
  testing.expect(t, result.out_of_memory && !result.valid && !result.approved_present && !result.approved)
 }
}

@(test)
trailing_value_allocation_failures :: proc(t: ^testing.T) {
 // A complete decision followed by another JSON value is invalid. Allocation
 // failures while parsing the first value must still be reported as such.
 input := `{"approved":true} {}`
 baseline := Fail_Allocator{backing = context.allocator, fail_at = -1}
 result := validate_result(.Approved, input, u64(len(input)), mem.Allocator{fail_allocator, &baseline})
 testing.expect(t, !result.valid && !result.approved_present && !result.out_of_memory)
 testing.expect(t, baseline.count > 0)
 for at in 0 ..< baseline.count {
  f := Fail_Allocator{backing = context.allocator, fail_at = at}
  result = validate_result(.Approved, input, u64(len(input)), mem.Allocator{fail_allocator, &f})
  testing.expect(t, result.out_of_memory && !result.valid && !result.approved_present && !result.approved)
 }
}

@(test)
nested_invalid_approved_allocation_failures :: proc(t: ^testing.T) {
 // A nested value cannot satisfy the scalar decision contract. Fail each
 // allocation made while decoding it, including allocations for its children.
 input := `{"approved":{"nested":[true,false,"value"]}}`
 baseline := Fail_Allocator{backing = context.allocator, fail_at = -1}
 result := validate_result(.Approved, input, u64(len(input)), mem.Allocator{fail_allocator, &baseline})
 testing.expect(t, !result.valid && !result.approved_present && !result.out_of_memory)
 testing.expect(t, baseline.count > 0)
 for at in 0 ..< baseline.count {
  f := Fail_Allocator{backing = context.allocator, fail_at = at}
  result = validate_result(.Approved, input, u64(len(input)), mem.Allocator{fail_allocator, &f})
  testing.expect(t, result.out_of_memory && !result.valid && !result.approved_present && !result.approved)
 }
}

@(test)
truncated_approved_allocation_failures :: proc(t: ^testing.T) {
 // Parsing an incomplete object may allocate before discovering truncation.
 // Neither the partial boolean nor an allocation failure may be published.
 for input in ([2]string{`{"approved":true`, `{"approved":"unfinished`}) {
  baseline := Fail_Allocator{backing = context.allocator, fail_at = -1}
  result := validate_result(.Approved, input, u64(len(input)), mem.Allocator{fail_allocator, &baseline})
  testing.expect(t, !result.valid && !result.approved_present && !result.out_of_memory)
  testing.expect(t, baseline.count > 0)
  for at in 0 ..< baseline.count {
   f := Fail_Allocator{backing = context.allocator, fail_at = at}
   result = validate_result(.Approved, input, u64(len(input)), mem.Allocator{fail_allocator, &f})
   testing.expect(t, result.out_of_memory && !result.valid && !result.approved_present && !result.approved)
  }
 }
}
