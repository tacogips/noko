package agentpolicy

import "core:testing"
import agent "../../vendor/miko/agent"

@(test)
usage_presence_and_validation :: proc(t: ^testing.T) {
 input := agent.Usage{present = {.Input, .Cost_USD}, input_tokens = 0, output_tokens = 99, cost_usd = 0}
 out, ok := normalize_usage(input)
 testing.expect(t, ok)
 testing.expect_value(t, out.present, input.present)
 testing.expect_value(t, out.input_tokens, u64(0))
 testing.expect_value(t, out.output_tokens, u64(0))
 input.cost_usd = -1
 _, ok = normalize_usage(input)
 testing.expect(t, !ok)
 input.cost_usd = transmute(f64)u64(0x7ff0000000000000)
 _, ok = normalize_usage(input)
 testing.expect(t, !ok)
 input.present = {}
 out, ok = normalize_usage(input)
 testing.expect(t, ok)
 testing.expect_value(t, out.cost_usd, f64(0))
}

@(test)
usage_copies_only_present_fields :: proc(t: ^testing.T) {
 input := agent.Usage{
  present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Used, .Context_Window, .Cost_USD},
  input_tokens = 1, output_tokens = 2, cached_input_tokens = 3, total_tokens = 4,
  reasoning_output_tokens = 5, context_used = 6, context_window = 7, cost_usd = 1.25,
 }
 out, ok := normalize_usage(input)
 testing.expect(t, ok)
 testing.expect_value(t, out, input)
 input.present = {.Output, .Total, .Context_Used}
 out, ok = normalize_usage(input)
 testing.expect(t, ok)
 expected := agent.Usage{present = input.present, output_tokens = 2, total_tokens = 4, context_used = 6}
 testing.expect_value(t, out, expected)
}

@(test)
usage_nonfinite_cost :: proc(t: ^testing.T) {
 invalid := [?]u64{0x7ff0000000000000, 0xfff0000000000000, 0x7ff8000000000000}
 for bits in invalid {
  input := agent.Usage{present = {.Cost_USD}, cost_usd = transmute(f64)bits}
  out, ok := normalize_usage(input)
  testing.expect(t, !ok)
  testing.expect_value(t, out, agent.Usage{})
  input.present = {}
  out, ok = normalize_usage(input)
  testing.expect(t, ok)
  testing.expect_value(t, out, agent.Usage{})
 }
}
