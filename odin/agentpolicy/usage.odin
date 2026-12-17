package agentpolicy

import "core:math"
import agent "../../vendor/miko/agent"

// Copies only reported fields; absence is distinct from a measured zero.
normalize_usage :: proc(input: agent.Usage) -> (out: agent.Usage, valid: bool) {
 known: bit_set[agent.Usage_Field] = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Used, .Context_Window, .Cost_USD}
 if input.present - known != {} { return {}, false }
 if .Cost_USD in input.present && (math.is_nan(input.cost_usd) || math.is_inf(input.cost_usd) || input.cost_usd < 0) { return {}, false }
 out.present = input.present
 if .Input in input.present { out.input_tokens = input.input_tokens }
 if .Output in input.present { out.output_tokens = input.output_tokens }
 if .Cached_Input in input.present { out.cached_input_tokens = input.cached_input_tokens }
 if .Total in input.present { out.total_tokens = input.total_tokens }
 if .Reasoning_Output in input.present { out.reasoning_output_tokens = input.reasoning_output_tokens }
 if .Context_Used in input.present { out.context_used = input.context_used }
 if .Context_Window in input.present { out.context_window = input.context_window }
 if .Cost_USD in input.present { out.cost_usd = input.cost_usd }
 return out, true
}
