package callstep

import "core:crypto/sha2"

Selector_Input :: struct {
	ordinal: u32,
	node, variant, prompt: string,
	scenario, source: [32]u8,
	mode: enum u8 {Ordinary, Scenario, Create, Continue},
}

selector_fingerprint :: proc(base: [32]u8, input: Selector_Input) -> (out: [32]u8) {
	if input.mode == .Ordinary && input.variant == "" {return base}
	h: sha2.Context_256
	sha2.init_256(&h)
	prior := base
	scenario, source := input.scenario, input.source
	frame(&h, "noko/call-inputs/v1")
	frame(&h, string(prior[:]))
	tag := [5]u8{u8(input.mode),u8(input.ordinal>>24),u8(input.ordinal>>16),u8(input.ordinal>>8),u8(input.ordinal)}
	frame(&h, string(tag[:]))
	frame(&h, input.node)
	frame(&h, input.variant)
	prompt_digest := digest_input(transmute([]u8)input.prompt)
	frame(&h, string(prompt_digest[:]))
	frame(&h, string(scenario[:]))
	frame(&h, string(source[:]))
	sha2.final(&h, out[:])
	return
}

digest_input :: proc(bytes: []u8) -> (out: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, bytes)
	sha2.final(&h, out[:])
	return
}
