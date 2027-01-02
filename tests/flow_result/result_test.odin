package flow_result_tests

import "core:testing"
import fc "../../odin/flowcore"
import shared "../../odin/flowcore/result"
import fr "../../odin/flowrun"

@(private)
Facade :: struct {
	name: string,
	traits: proc "contextless" (fc.Node_Kind) -> fc.Kind_Traits,
	limit: proc "contextless" (fc.Node_Kind, u32) -> int,
	result_valid: proc(fc.Node_Kind, u32, []u8) -> bool,
	text_ok: proc([]u8, int) -> bool,
	text_valid: proc([]u8) -> bool,
}

@(private)
facades :: proc() -> [2]Facade {
	return {
		{"flowcore", fc.kind_traits, fc.result_limit, fc.result_valid, fc.text_ok, fc.text_valid},
		{"flowrun", fr.kind_traits, fr.result_limit, fr.result_valid, fr.text_ok, fr.text_valid},
	}
}

@(private)
Kind_Row :: struct {
	kind: fc.Node_Kind,
	traits: fc.Kind_Traits,
	wave_limit: int,
}

// The array order is the public numeric identity. The ordinary and wave
// bounds are literal expectations from the reviewed contract.
@(private)
ROWS :: [12]Kind_Row{
	{.Literal,   {}, 0},
	{.Pass,      {}, 0},
	{.Fail,      {}, 0},
	{.Agent,     {true, true, false, false, .Never, 4096}, 4096},
	{.Command,   {true, true, true, true, .Declared, 4096}, 4096},
	{.Sleep,     {false, true, false, true, .Always, 4096}, 4096},
	{.Data,      {true, true, true, true, .Always, 65536}, 4096},
	{.Records,   {true, true, true, true, .Declared, 65536}, 4096},
	{.Plugin,    {true, true, true, true, .Declared, 65536}, 4096},
	{.Container, {true, true, true, true, .Declared, 4096}, 4096},
	{.Workflow,  {true, true, true, true, .Always, 65536}, 4096},
	{.Git,       {true, true, true, true, .Declared, 65536}, 4096},
}

@(private)
WAVES :: [3]u32{0, 1, max(u32)}

@(test)
result_facades_preserve_public_constants_and_kind_rows :: proc(t: ^testing.T) {
	// Both signed and unsigned uses are part of the untyped constant API.
	core_result: int = fc.MAX_RESULT_BYTES
	run_result: u32 = fr.MAX_RESULT_BYTES
	core_text: u32 = fc.MAX_TEXT_BYTES
	run_text: int = fr.MAX_TEXT_BYTES
	core_joined: int = fc.MAX_JOINED_BYTES
	run_joined: u32 = fr.MAX_JOINED_BYTES
	test_kind: fr.Node_Kind = fc.Node_Kind.Plugin
	test_repeat: fr.Repeat_Rule = fc.Repeat_Rule.Declared
	testing.expect_value(t, core_result, 65536)
	testing.expect_value(t, run_result, 65536)
	testing.expect_value(t, core_text, 4096)
	testing.expect_value(t, run_text, 4096)
	testing.expect_value(t, core_joined, 196633)
	testing.expect_value(t, run_joined, 196633)
	testing.expect_value(t, shared.MAX_RESULT_BYTES, 65536)
	testing.expect_value(t, shared.PLUGIN_LIMIT, 65536)
	testing.expect_value(t, test_kind, fc.Node_Kind.Plugin)
	testing.expect_value(t, test_repeat, fc.Repeat_Rule.Declared)

	kinds: bit_set[fc.Node_Kind]
	for kind in fc.Node_Kind {kinds += {kind}}
	testing.expect_value(t, card(kinds), len(ROWS))
	for row, id in ROWS {
		testing.expect_value(t, int(row.kind), id)
		for facade in facades() {
			traits: fr.Kind_Traits = facade.traits(row.kind)
			testing.expectf(t, traits == row.traits, "%s %v traits: got %v, want %v",
				facade.name, row.kind, traits, row.traits)
			for wave in WAVES {
				want := row.traits.limit if wave == 0 else row.wave_limit
				got := facade.limit(row.kind, wave)
				testing.expectf(t, got == want, "%s %v wave %d limit: got %d, want %d",
					facade.name, row.kind, wave, got, want)
			}
		}
	}
}

@(private)
Input :: struct {
	name, bytes: string,
	limit: int,
	at_limit: bool,
	// Literal decisions for result rows allowing 4096 and 65536 bytes.
	short, ordinary: bool,
}

@(private)
SMALL_INPUTS :: [?]Input{
	{"empty", "", 1, false, false, false},
	{"empty at zero", "", 0, false, false, false},
	{"empty at negative limit", "", -1, false, false, false},
	{"negative limit", "x", -1, false, true, true},
	{"zero limit", "x", 0, false, true, true},
	{"exact ASCII", "x", 1, true, true, true},
	{"ASCII whitespace", " \t\r\n", 4, false, false, false},
	{"Unicode whitespace", "\u00a0\u2003\u3000", 8, false, false, false},
	{"space around content", " \t\u2003x\u00a0\n", 9, true, true, true},
	{"embedded NUL", "a\x00b", 3, false, false, false},
	{"invalid continuation", "a\x80b", 3, false, false, false},
	{"overlong encoding", "a\xc0\xaf", 3, false, false, false},
	{"UTF-8 surrogate", "a\xed\xa0\x80", 4, false, false, false},
	{"truncated UTF-8", "a\xf0\x9f\x98", 4, false, false, false},
	{"exact multibyte", "€", 3, true, true, true},
	{"multibyte over limit", "€", 2, false, true, true},
}

@(private)
expect_decision :: proc(t: ^testing.T, got, want: bool, input, api, facade: string, limit: int) {
	testing.expectf(t, got == want, "%s %s.%s limit %d: got %v, want %v",
		input, facade, api, limit, got, want)
}

@(private)
exercise_input :: proc(t: ^testing.T, input: Input, bytes: []u8) {
	predicate: proc([]u8, int) -> bool = shared.text_ok
	expect_decision(t, predicate(bytes, input.limit), input.at_limit, input.name, "text_ok", "flowresult", input.limit)
	testing.expectf(t, string(bytes) == input.bytes, "%s: flowresult.text_ok changed the input", input.name)

	plugin := predicate(bytes, shared.PLUGIN_LIMIT)
	expect_decision(t, plugin, input.ordinary, input.name, "text_ok", "flowresult", 65536)
	testing.expectf(t, string(bytes) == input.bytes, "%s: plugin predicate changed the input", input.name)
	expect_decision(t, predicate(bytes, 4096), input.short, input.name, "text_ok", "flowresult", 4096)
	testing.expectf(t, string(bytes) == input.bytes, "%s: short predicate changed the input", input.name)

	for facade in facades() {
		expect_decision(t, facade.text_ok(bytes, input.limit), input.at_limit, input.name, "text_ok", facade.name, input.limit)
		testing.expectf(t, string(bytes) == input.bytes, "%s: %s.text_ok changed the input", input.name, facade.name)
		expect_decision(t, facade.text_valid(bytes), input.short, input.name, "text_valid", facade.name, 4096)
		testing.expectf(t, string(bytes) == input.bytes, "%s: %s.text_valid changed the input", input.name, facade.name)

		for row in ROWS {
			for wave in WAVES {
				limit := row.traits.limit if wave == 0 else row.wave_limit
				want := (limit == 4096 && input.short) || (limit == 65536 && input.ordinary)
				got := facade.result_valid(row.kind, wave, bytes)
				testing.expectf(t, got == want, "%s %s.result_valid(%v, %d): got %v, want %v",
					input.name, facade.name, row.kind, wave, got, want)
				if row.kind == .Plugin && wave == 0 {
					testing.expectf(t, got == plugin, "%s: %s plugin result differs from shared predicate",
						input.name, facade.name)
				}
				testing.expectf(t, string(bytes) == input.bytes, "%s: %s.result_valid(%v, %d) changed the input",
					input.name, facade.name, row.kind, wave)
			}
		}
	}
}

@(test)
result_predicates_match_independent_byte_cases :: proc(t: ^testing.T) {
	exercise_input(t, {"nil", "", -1, false, false, false}, nil)
	exercise_input(t, {"nil at zero", "", 0, false, false, false}, nil)
	exercise_input(t, {"nil at positive limit", "", 1, false, false, false}, nil)
	buffer: [16]u8
	for input in SMALL_INPUTS {
		bytes := buffer[:len(input.bytes)]
		copy(bytes, input.bytes)
		exercise_input(t, input, bytes)
	}
}

@(private)
Length_Case :: struct {
	name: string,
	size: int,
	fill: u8,
	tail: string,
	short, ordinary: bool,
}

@(private)
LENGTH_CASES :: [?]Length_Case{
	{"ASCII 4095", 4095, 'x', "", true, true},
	{"ASCII 4096", 4096, 'x', "", true, true},
	{"ASCII 4097", 4097, 'x', "", false, true},
	{"multibyte 4095", 4095, 'x', "😀", true, true},
	{"multibyte 4096", 4096, 'x', "😀", true, true},
	{"multibyte 4097", 4097, 'x', "😀", false, true},
	{"ASCII 65535", 65535, 'x', "", false, true},
	{"ASCII 65536", 65536, 'x', "", false, true},
	{"ASCII 65537", 65537, 'x', "", false, false},
	{"multibyte 65535", 65535, 'x', "😀", false, true},
	{"multibyte 65536", 65536, 'x', "😀", false, true},
	{"multibyte 65537", 65537, 'x', "😀", false, false},
	{"malformed exact", 65536, 'x', "\x80", false, false},
	{"malformed oversized", 65537, 'x', "\x80", false, false},
	{"truncated oversized", 65537, 'x', "\xf0\x9f\x98", false, false},
	{"blank exact", 65536, ' ', "\u2003", false, false},
	{"blank oversized", 65537, ' ', "\u2003", false, false},
	{"larger valid input", 131072, 'x', "€", false, false},
}

@(test)
result_predicates_match_independent_length_cases :: proc(t: ^testing.T) {
	buffer, allocation := make([]u8, 131072)
	if !testing.expect(t, allocation == nil) {return}
	defer delete(buffer)
	reference, reference_allocation := make([]u8, 131072)
	if !testing.expect(t, reference_allocation == nil) {return}
	defer delete(reference)
	for row in LENGTH_CASES {
		source := reference[:row.size]
		fill_end := len(source) - len(row.tail)
		for &b in source[:fill_end] {b = row.fill}
		copy(source[fill_end:], row.tail)
		bytes := buffer[:row.size]
		copy(bytes, source)
		exercise_input(t, {row.name, string(source), 65536, row.ordinary, row.short, row.ordinary}, bytes)
	}
}
