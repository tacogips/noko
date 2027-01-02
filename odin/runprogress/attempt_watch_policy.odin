package runprogress

import "core:unicode"
import "core:unicode/utf8"
import fr "../flowrun"
import rc "../recovery"

WATCH_DEFAULT_PROMPT :: "continue"
WATCH_MAX_PROMPT_BYTES :: 4096

Watch_Request :: struct {
	layer: rc.Layer,
	prompt_set: bool,
	prompt: string, // borrowed from the request owner
}

// The same domain checks apply to parsed and typed requests. An unset field
// must have its zero value, so hidden tuning never survives validation.
watch_policy :: proc(r: Watch_Request, deadline_ms: u64) -> (rc.Policy, string, bool) {
	layer := r.layer
	if layer.monitoring != .Enabled || layer.final_limit != {} ||
	   (!layer.strategy_set && layer.strategy != .Nudge) ||
	   (!r.prompt_set && r.prompt != "") {
		return {}, "", false
	}
	fields := [?]rc.Field{layer.check_s, layer.stall_s, layer.grace_s,
	                     layer.max_nudges, layer.max_replacements}
	for field in fields {
		if !field.set && field.value != 0 {return {}, "", false}
	}
	prompt := r.prompt if r.prompt_set else WATCH_DEFAULT_PROMPT
	if !watch_prompt_valid(prompt) {return {}, "", false}
	layers: [4]rc.Layer
	layers[0] = layer
	policy, status := rc.resolve_policy(layers)
	if status != .Ok || !rc.policy_valid(policy) ||
	   policy.stall_ms >= deadline_ms || deadline_ms > fr.MAX_DEADLINE_MS {
		return {}, "", false
	}
	return policy, prompt, true
}

watch_prompt_valid :: proc(prompt: string) -> bool {
	if len(prompt) == 0 || len(prompt) > WATCH_MAX_PROMPT_BYTES || !utf8.valid_string(prompt) {
		return false
	}
	nonblank := false
	for c in prompt {
		if c == 0 {return false}
		if !unicode.is_space(c) {nonblank = true}
	}
	return nonblank
}
