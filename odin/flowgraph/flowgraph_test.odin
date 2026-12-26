#+test
package flowgraph

import "core:mem"
import "core:strings"
import "core:testing"
import fp "../flowplan"

// Package tests: pure pipeline, analyzer guards, limits, injected allocation,
// read and write failures, and cleanup (the test runner runs with
// ODIN_TEST_FAIL_ON_BAD_MEMORY, so a leak or double free fails the test).

SECRET :: "SYNTHETIC-FLOWGRAPH-SECRET"

// Run the pure pipeline and return a copy of the line (or "") and the code.
inspect_text :: proc(src: string) -> (line: string, code: Code) {
	out, n, c := inspect_bytes(transmute([]u8)src, context.allocator)
	if c != .None { return "", c }
	defer delete(out)
	return strings.clone(string(out[:n]), context.temp_allocator), .None
}

expect_line :: proc(t: ^testing.T, src, want: string, loc := #caller_location) {
	line, code := inspect_text(src)
	testing.expect_value(t, code, Code.None, loc)
	testing.expect_value(t, line, want, loc)
}

expect_code :: proc(t: ^testing.T, src: string, want: Code, loc := #caller_location) {
	_, code := inspect_text(src)
	testing.expect_value(t, code, want, loc)
}

LINEAR :: `{"id":"simple","nodes":[{"id":"one","kind":"agent"},{"id":"two","kind":"agent"},{"id":"compose","kind":"plugin","pluginId":"x","version":"1","config":{"payload":{"value":"{{input.value}}"}}}],"steps":[{"id":"one","nodeId":"one"},{"id":"two","nodeId":"two"},{"id":"compose","nodeId":"compose"}],"transitions":[{"fromStepId":"one","target":{"kind":"local","toStepId":"two"}},{"fromStepId":"two","target":{"kind":"local","toStepId":"compose"}}]}`
BRANCH :: `{"id":"branch","nodes":[{"id":"start","kind":"agent"},{"id":"approved","kind":"agent"},{"id":"other","kind":"agent"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"approved","condition":"payload.decision == \"approved\""}},{"fromStepId":"start","target":{"kind":"local","toStepId":"other","condition":"payload.decision == \"rejected\""}}]}`
CONVERGENCE :: `{"id":"review-loop","nodes":[{"id":"work","kind":"agent"},{"id":"review","kind":"agent"},{"id":"done","kind":"agent"}],"transitions":[{"fromStepId":"work","target":{"kind":"local","toStepId":"review"}},{"fromStepId":"review","target":{"kind":"local","toStepId":"work","condition":"payload.decision == \"needs_work\""}},{"fromStepId":"review","target":{"kind":"local","toStepId":"done","condition":"payload.decision == \"accepted\""}}],"loop":{"gates":[{"id":"gate","stepId":"review"}],"convergence":{"enabled":true,"maxGateVisits":4}}}`

@(test)
test_sample_shapes :: proc(t: ^testing.T) {
	expect_line(t, LINEAR, "{\"entry\":\"one\",\"steps\":3,\"transitions\":2,\"unreachable\":[],\"cyclic\":[]}\n")
	expect_line(t, BRANCH, "{\"entry\":\"start\",\"steps\":3,\"transitions\":2,\"unreachable\":[],\"cyclic\":[]}\n")
	expect_line(t, CONVERGENCE, "{\"entry\":\"work\",\"steps\":3,\"transitions\":3,\"unreachable\":[],\"cyclic\":[\"work\",\"review\"]}\n")
}

@(test)
test_shapes :: proc(t: ^testing.T) {
	// Isolated entry: reachable, not cyclic. Others are unreachable.
	expect_line(t, `{"id":"w","nodes":[{"id":"a"},{"id":"b"}]}`,
		"{\"entry\":\"a\",\"steps\":2,\"transitions\":0,\"unreachable\":[\"b\"],\"cyclic\":[]}\n")
	// Explicit non-first entry.
	expect_line(t, `{"id":"w","entryStepId":"b","nodes":[{"id":"a"},{"id":"b"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`,
		"{\"entry\":\"b\",\"steps\":2,\"transitions\":1,\"unreachable\":[\"a\"],\"cyclic\":[]}\n")
	// Two steps share one node.
	expect_line(t, `{"id":"w","nodes":[{"id":"n"}],"steps":[{"id":"s1","nodeId":"n"},{"id":"s2","nodeId":"n"}]}`,
		"{\"entry\":\"s1\",\"steps\":2,\"transitions\":0,\"unreachable\":[\"s2\"],\"cyclic\":[]}\n")
	// Duplicate edges count twice; a self-loop is cyclic.
	expect_line(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"a"}}]}`,
		"{\"entry\":\"a\",\"steps\":1,\"transitions\":2,\"unreachable\":[],\"cyclic\":[\"a\"]}\n")
	// Diamond has no cycle.
	expect_line(t, `{"id":"w","nodes":[{"id":"a"},{"id":"b"},{"id":"c"},{"id":"d"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"c"}},{"fromStepId":"b","target":{"kind":"local","toStepId":"d"}},{"fromStepId":"c","target":{"kind":"local","toStepId":"d"}}]}`,
		"{\"entry\":\"a\",\"steps\":4,\"transitions\":4,\"unreachable\":[],\"cyclic\":[]}\n")
	// Cycle b <-> c with incoming tail a, outgoing tail d, and a disconnected
	// cycle e <-> f. Tails are never members.
	expect_line(t, `{"id":"w","nodes":[{"id":"a"},{"id":"b"},{"id":"c"},{"id":"d"},{"id":"e"},{"id":"f"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}},{"fromStepId":"c","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"c","target":{"kind":"local","toStepId":"d"}},{"fromStepId":"e","target":{"kind":"local","toStepId":"f"}},{"fromStepId":"f","target":{"kind":"local","toStepId":"e"}}]}`,
		"{\"entry\":\"a\",\"steps\":6,\"transitions\":6,\"unreachable\":[\"e\",\"f\"],\"cyclic\":[\"b\",\"c\",\"e\",\"f\"]}\n")
	// Reordered keys, ignored node payload and extras (escapes: test_escaped_keys).
	expect_line(t, `{"nodes":[{"id":"a","x":[1,2.5e3,{"y":null}]},{"id":"b"}],"transitions":[{"target":{"toStepId":"b","kind":"local","label":"l"},"fromStepId":"a"}],"id":"w","extra":{"p":true}}`,
		"{\"entry\":\"a\",\"steps\":2,\"transitions\":1,\"unreachable\":[],\"cyclic\":[]}\n")
	// Whitespace around the single value.
	expect_line(t, " \t\r\n{\"id\":\"w\",\"nodes\":[{\"id\":\"a\"}]}\n ",
		"{\"entry\":\"a\",\"steps\":1,\"transitions\":0,\"unreachable\":[],\"cyclic\":[]}\n")
}

@(test)
test_error_codes :: proc(t: ^testing.T) {
	// Phase 2 beats every Phase 3 error.
	expect_code(t, ``, .Invalid_Json)
	expect_code(t, "\xEF\xBB\xBF{}", .Invalid_Json)
	expect_code(t, `{"id":1,"p":[}`, .Invalid_Json)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}]} x`, .Invalid_Json)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],}`, .Invalid_Json)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"n":01}`, .Invalid_Json)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"n":"\ud800"}`, .Invalid_Json)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"n":"\q"}`, .Invalid_Json)
	expect_code(t, "{\"id\":\"w\",\"nodes\":[{\"id\":\"a\"}],\"n\":\"\x01\"}", .Invalid_Json)
	expect_code(t, "{\"id\":\"w\",\"nodes\":[{\"id\":\"a\"}],\"n\":\"\xC0\x80\"}", .Invalid_Json)
	expect_code(t, "{\"id\":\"w\",\"nodes\":[{\"id\":\"a\"}],\"n\":\"\xED\xA0\x80\"}", .Invalid_Json)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"n":// c
1}`, .Invalid_Json)

	expect_code(t, `[]`, .Schema)
	expect_code(t, `{"id":"w"}`, .Schema)
	expect_code(t, `{"nodes":[{"id":"a"}]}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[]}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[1]}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[{}]}`, .Schema)
	expect_code(t, `{"id":null,"nodes":[{"id":"a"}]}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"steps":[]}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"steps":null}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":null}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"steps":[{"id":"s"}]}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"a"}]}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"a","target":{"toStepId":"a"}}]}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"a","target":{"kind":"local"}}]}`, .Schema)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"a","condition":3}}]}`, .Schema)

	expect_code(t, `{"extends":null}`, .Unsupported)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"extends":[]}`, .Unsupported)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"steps":[{"id":"a","nodeId":"a","transitions":[]}]}`, .Unsupported)
	for kind in ([]string{"crossWorkflow", "dynamicWorkflow", "fanout", "other"}) {
		src := strings.concatenate({`{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"a","target":{"kind":"`, kind, `","toStepId":"a"}}]}`}, context.temp_allocator)
		expect_code(t, src, .Unsupported)
	}

	expect_code(t, `{"id":"w","id":"v","nodes":[{"id":"a"}]}`, .Duplicate_Key)
	expect_code(t, `{"id":"w","nodes":[{"id":"a","id":"b"}]}`, .Duplicate_Key)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"entryStepId":"a","entryStepId":null}`, .Duplicate_Key)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","kind":"local","toStepId":"a"}}]}`, .Duplicate_Key)

	expect_code(t, `{"id":"-w","nodes":[{"id":"a"}]}`, .Invalid_Id)
	expect_code(t, `{"id":"w","nodes":[{"id":"a..b"}]}`, .Invalid_Id)
	expect_code(t, `{"id":"w","nodes":[{"id":"a b"}]}`, .Invalid_Id)
	expect_code(t, `{"id":"w","nodes":[{"id":""}]}`, .Invalid_Id)
	expect_code(t, `{"id":"w","nodes":[{"id":"é"}]}`, .Invalid_Id)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"steps":[{"id":"s","nodeId":"a/b"}]}`, .Invalid_Id)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"a!"}}]}`, .Invalid_Id)

	expect_code(t, `{"id":"w","nodes":[{"id":"a"},{"id":"a"}]}`, .Duplicate_Node)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"steps":[{"id":"s","nodeId":"a"},{"id":"s","nodeId":"a"}]}`, .Duplicate_Step)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"steps":[{"id":"s","nodeId":"zz"}]}`, .Missing_Node)
	// Declaration order: transition 0 fails on its target before transition 1's source.
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"q"}},{"fromStepId":"r","target":{"kind":"local","toStepId":"a"}}]}`, .Missing_Target)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"transitions":[{"fromStepId":"r","target":{"kind":"local","toStepId":"q"}}]}`, .Missing_Source)

	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"entryStepId":"zz"}`, .Invalid_Entry)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"entryStepId":null}`, .Invalid_Entry)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"entryStepId":5}`, .Invalid_Entry)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"entryStepId":"a..b"}`, .Invalid_Entry)
}

repeat_text :: proc(s: string, n: int) -> string {
	return strings.repeat(s, n, context.temp_allocator)
}

@(test)
test_limits :: proc(t: ^testing.T) {
	// Depth: the root counts as 1; 64 passes, 65 is limit, and it beats Phase 3.
	deep64 := strings.concatenate({`{"id":"w","nodes":[{"id":"a"}],"p":`, repeat_text("[", 63), repeat_text("]", 63), `}`}, context.temp_allocator)
	deep65 := strings.concatenate({`{"id":"w","nodes":[{"id":"a"}],"p":`, repeat_text("[", 64), repeat_text("]", 64), `}`}, context.temp_allocator)
	expect_code(t, deep64, .None)
	expect_code(t, deep65, .Limit)
	expect_code(t, strings.concatenate({`{"id":1,"p":`, repeat_text("[", 70)}, context.temp_allocator), .Limit)

	// ID lengths 128 and 129.
	id128 := repeat_text("a", 128)
	id129 := repeat_text("a", 129)
	expect_code(t, strings.concatenate({`{"id":"w","nodes":[{"id":"`, id128, `"}]}`}, context.temp_allocator), .None)
	expect_code(t, strings.concatenate({`{"id":"w","nodes":[{"id":"`, id129, `"}]}`}, context.temp_allocator), .Invalid_Id)

	// Node cap 128 and 129.
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for count in ([]int{128, 129}) {
		strings.builder_reset(&b)
		strings.write_string(&b, `{"id":"w","nodes":[`)
		for i in 0 ..< count {
			if i > 0 { strings.write_string(&b, ",") }
			strings.write_string(&b, `{"id":"n`)
			strings.write_int(&b, i)
			strings.write_string(&b, `"}`)
		}
		strings.write_string(&b, `]}`)
		expect_code(t, strings.to_string(b), .None if count == 128 else .Limit)
	}

	// Transition cap 1024 and 1025 over one self-looping node.
	for count in ([]int{1024, 1025}) {
		strings.builder_reset(&b)
		strings.write_string(&b, `{"id":"w","nodes":[{"id":"a"}],"transitions":[`)
		for i in 0 ..< count {
			if i > 0 { strings.write_string(&b, ",") }
			strings.write_string(&b, `{"fromStepId":"a","target":{"kind":"local","toStepId":"a"}}`)
		}
		strings.write_string(&b, `]}`)
		expect_code(t, strings.to_string(b), .None if count == 1024 else .Limit)
	}

	// Input bytes: exactly 1 MiB passes the byte cap, one more is limit.
	pad_ok := MAX_INPUT_BYTES - len(`{"id":"w","nodes":[{"id":"a"}],"p":""}`)
	over := strings.concatenate({`{"id":"w","nodes":[{"id":"a"}],"p":"`, repeat_text("x", pad_ok), `"}`}, context.temp_allocator)
	testing.expect_value(t, len(over), MAX_INPUT_BYTES)
	expect_code(t, over, .None)
	expect_code(t, strings.concatenate({over, " "}, context.temp_allocator), .Limit)
}

@(test)
test_max_output :: proc(t: ^testing.T) {
	// 128 steps with 128-byte IDs, 1024 transitions (a self-loop on every
	// step, 8 times each): 127 unreachable and 128 cyclic IDs.
	ids: [MAX_STEPS]string
	for i in 0 ..< MAX_STEPS {
		head := strings.concatenate({"n", repeat_text("0", 3 - len(itoa(i))), itoa(i)}, context.temp_allocator)
		ids[i] = strings.concatenate({head, repeat_text("x", MAX_ID_BYTES - len(head))}, context.temp_allocator)
	}
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	strings.write_string(&b, `{"id":"w","nodes":[`)
	for id, i in ids {
		if i > 0 { strings.write_string(&b, ",") }
		strings.write_string(&b, `{"id":"`)
		strings.write_string(&b, id)
		strings.write_string(&b, `"}`)
	}
	strings.write_string(&b, `],"transitions":[`)
	for rep in 0 ..< 8 {
		for id, i in ids {
			if rep > 0 || i > 0 { strings.write_string(&b, ",") }
			strings.write_string(&b, `{"fromStepId":"`)
			strings.write_string(&b, id)
			strings.write_string(&b, `","target":{"kind":"local","toStepId":"`)
			strings.write_string(&b, id)
			strings.write_string(&b, `"}}`)
		}
	}
	strings.write_string(&b, `]}`)
	line, code := inspect_text(strings.to_string(b))
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, len(line), 33604)
	testing.expect(t, len(line) <= MAX_OUTPUT_BYTES)
}

// Test inputs below are written with '@' standing for a JSON backslash, then
// converted to real bytes (92, 'u', 4 hex digits) at runtime. This keeps the
// source free of ambiguous escape sequences that tooling can silently decode.
ESC_AT :: u8(64)
ESC_BACKSLASH :: u8(92)

is_hex_digit :: proc(c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

// Replace every '@' with byte 92 and assert that each replacement is a real
// backslash-u escape (92, 117, four hex digits) and that none was lost.
real_escapes :: proc(t: ^testing.T, tmpl: string, loc := #caller_location) -> string {
	buf := make([]u8, len(tmpl), context.temp_allocator)
	replaced := 0
	for i in 0 ..< len(tmpl) {
		c := tmpl[i]
		if c == ESC_AT { c = ESC_BACKSLASH; replaced += 1 }
		buf[i] = c
	}
	found := 0
	for i in 0 ..< len(buf) {
		if buf[i] != ESC_BACKSLASH { continue }
		if i + 5 < len(buf) && buf[i + 1] == 117 &&
		   is_hex_digit(buf[i + 2]) && is_hex_digit(buf[i + 3]) &&
		   is_hex_digit(buf[i + 4]) && is_hex_digit(buf[i + 5]) {
			found += 1
		} else {
			testing.fail_now(t, "backslash not followed by u and four hex digits", loc = loc)
		}
	}
	testing.expect(t, replaced > 0, "template has no escape placeholders", loc = loc)
	testing.expect_value(t, found, replaced, loc)
	return string(buf)
}

expect_esc_line :: proc(t: ^testing.T, tmpl, want: string, loc := #caller_location) {
	expect_line(t, real_escapes(t, tmpl, loc), want, loc)
}

expect_esc_code :: proc(t: ^testing.T, tmpl: string, want: Code, loc := #caller_location) {
	expect_code(t, real_escapes(t, tmpl, loc), want, loc)
}

@(test)
test_escape_helper_produces_real_bytes :: proc(t: ^testing.T) {
	s := real_escapes(t, `{"@u0069d":1}`)
	testing.expect_value(t, len(s), 13)
	testing.expect_value(t, s[2], u8(92))
	testing.expect_value(t, s[3], u8(117))
	testing.expect_value(t, s[4:8], "0069")
	testing.expect(t, !strings.contains_rune(s, '@'), "placeholder survived")
}

@(test)
test_escaped_keys :: proc(t: ^testing.T) {
	ok := "{\"entry\":\"a\",\"steps\":2,\"transitions\":1,\"unreachable\":[],\"cyclic\":[]}\n"
	// Root id/nodes/transitions/entryStepId, Node id, Transition fromStepId and
	// target, Target kind (key and value), toStepId, condition and label.
	expect_esc_line(t, `{"@u0069d":"w","@u006eodes":[{"@u0069d":"a"},{"@u0069d":"b"}],"@u0074ransitions":[{"from@u0053tepId":"a","t@u0061rget":{"k@u0069nd":"loc@u0061l","toSt@u0065pId":"b","@u0063ondition":"c","@u006cabel":"l"}}],"@u0065ntryStepId":"@u0061"}`, ok)
	// Explicit steps: Root steps, Step id and nodeId.
	expect_esc_line(t, `{"@u0069d":"w","@u006eodes":[{"@u0069d":"a"},{"@u0069d":"b"}],"@u0073teps":[{"@u0069d":"a","@u006eodeId":"a"},{"@u0069d":"b","@u006eodeId":"b"}],"@u0074ransitions":[{"from@u0053tepId":"a","t@u0061rget":{"k@u0069nd":"local","toSt@u0065pId":"b"}}],"@u0065ntryStepId":"a"}`, ok)
	// Escaped forms of the rejected keys and kinds are still those.
	expect_esc_code(t, `{"@u0069d":"w","@u006eodes":[{"@u0069d":"a"}],"@u0065xtends":null}`, .Unsupported)
	expect_esc_code(t, `{"@u0069d":"w","@u006eodes":[{"@u0069d":"a"}],"@u0073teps":[{"@u0069d":"a","@u006eodeId":"a","@u0074ransitions":[]}]}`, .Unsupported)
	expect_esc_code(t, `{"@u0069d":"w","@u006eodes":[{"@u0069d":"a"}],"@u0074ransitions":[{"from@u0053tepId":"a","t@u0061rget":{"k@u0069nd":"fan@u006fut","toSt@u0065pId":"a"}}]}`, .Unsupported)
	// Escaped duplicates at every level, escaped against escaped and plain.
	expect_esc_code(t, `{"@u0069d":"w","@u0069d":"v","@u006eodes":[{"@u0069d":"a"}]}`, .Duplicate_Key)
	expect_esc_code(t, `{"@u0069d":"w","id":"v","@u006eodes":[{"@u0069d":"a"}]}`, .Duplicate_Key)
	expect_esc_code(t, `{"id":"w","@u006eodes":[{"@u0069d":"a","id":"b"}]}`, .Duplicate_Key)
	expect_esc_code(t, `{"id":"w","@u006eodes":[{"@u0069d":"a"}],"@u0073teps":[{"@u0069d":"a","@u006eodeId":"a","nodeId":"a"}]}`, .Duplicate_Key)
	expect_esc_code(t, `{"id":"w","@u006eodes":[{"@u0069d":"a"}],"@u0074ransitions":[{"from@u0053tepId":"a","fromStepId":"a","target":{"kind":"local","toStepId":"a"}}]}`, .Duplicate_Key)
	expect_esc_code(t, `{"id":"w","@u006eodes":[{"@u0069d":"a"}],"@u0074ransitions":[{"fromStepId":"a","t@u0061rget":{"k@u0069nd":"local","toSt@u0065pId":"a","toStepId":"a"}}]}`, .Duplicate_Key)
	expect_esc_code(t, `{"id":"w","@u006eodes":[{"@u0069d":"a"}],"@u0065ntryStepId":"a","entryStepId":"a"}`, .Duplicate_Key)
	// Escaped keys that merely resemble recognized ones are ignored extras.
	expect_esc_line(t, `{"@u0069d":"w","@u006eodes":[{"@u0069d":"a"},{"@u0069d":"b"}],"@u0069dx":1,"@u0065ntryStepId1":"zz","@u0074ransitions":[{"from@u0053tepId":"a","t@u0061rget":{"k@u0069nd":"local","toSt@u0065pId":"b","toSt@u0065pId2":"zz"}}]}`, ok)
}

// Builds {"id":"w","nodes":[...n0..],"steps":[...] (explicit) ,"transitions":[chain]}.
chain_text :: proc(count: int, explicit_steps: bool, chain: bool) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	strings.write_string(&b, `{"id":"w","nodes":[`)
	if explicit_steps {
		strings.write_string(&b, `{"id":"a"}],"steps":[`)
		for i in 0 ..< count {
			if i > 0 { strings.write_string(&b, ",") }
			strings.write_string(&b, `{"id":"s`)
			strings.write_int(&b, i)
			strings.write_string(&b, `","nodeId":"a"}`)
		}
	} else {
		for i in 0 ..< count {
			if i > 0 { strings.write_string(&b, ",") }
			strings.write_string(&b, `{"id":"n`)
			strings.write_int(&b, i)
			strings.write_string(&b, `"}`)
		}
	}
	strings.write_string(&b, `]`)
	if chain {
		strings.write_string(&b, `,"transitions":[`)
		for i in 0 ..< count - 1 {
			if i > 0 { strings.write_string(&b, ",") }
			strings.write_string(&b, `{"fromStepId":"n`)
			strings.write_int(&b, i)
			strings.write_string(&b, `","target":{"kind":"local","toStepId":"n`)
			strings.write_int(&b, i + 1)
			strings.write_string(&b, `"}}`)
		}
		strings.write_string(&b, `]`)
	}
	strings.write_string(&b, `}`)
	return strings.to_string(b)
}

@(test)
test_step_cap_and_chain :: proc(t: ^testing.T) {
	// Explicit steps: 128 passes, 129 is limit (all sharing one node).
	expect_code(t, chain_text(128, true, false), .None)
	expect_code(t, chain_text(129, true, false), .Limit)
	// The cap is checked before the 129th element's type: 128 valid steps, then
	// a non-object, is limit; the same non-object at position 1 is schema.
	valid128 := repeat_text(`{"id":"s","nodeId":"a"},`, 128)
	expect_code(t, strings.concatenate({`{"id":"w","nodes":[{"id":"a"}],"steps":[`, valid128, `1]}`}, context.temp_allocator), .Limit)
	expect_code(t, `{"id":"w","nodes":[{"id":"a"}],"steps":[1]}`, .Schema)

	// Maximal chain: 128 steps, 127 transitions, one entry, nothing cyclic.
	expect_line(t, chain_text(128, false, true),
		"{\"entry\":\"n0\",\"steps\":128,\"transitions\":127,\"unreachable\":[],\"cyclic\":[]}\n")
	// Closing the chain into a ring makes all 128 steps cyclic.
	ring := strings.concatenate({chain_text(128, false, true)[:len(chain_text(128, false, true)) - 2],
		`,{"fromStepId":"n127","target":{"kind":"local","toStepId":"n0"}}]}`}, context.temp_allocator)
	line, code := inspect_text(ring)
	testing.expect_value(t, code, Code.None)
	testing.expect(t, strings.has_prefix(line, "{\"entry\":\"n0\",\"steps\":128,\"transitions\":128,\"unreachable\":[],\"cyclic\":[\"n0\",\"n1\","))
	testing.expect(t, strings.has_suffix(line, "\"n127\"]}\n"))
}

itoa :: proc(i: int) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	strings.write_int(&b, i)
	return strings.to_string(b)
}

@(test)
test_analyzer :: proc(t: ^testing.T) {
	a: Analyzer
	analyzer_init(&a)
	unreachable, cyclic: [MAX_STEPS]int
	// Out of phase and bad inputs are refused without a state change.
	testing.expect(t, !analyzer_pivot(&a))
	testing.expect(t, !analyzer_load(&a, 0, 0, nil))
	testing.expect(t, !analyzer_load(&a, 2, 2, nil))
	testing.expect(t, !analyzer_load(&a, 2, 0, []Edge{{0, 2}}))
	testing.expect(t, !analyzer_load(&a, 2, 0, []Edge{{-1, 0}}))
	testing.expect(t, !analyzer_load(&a, MAX_STEPS + 1, 0, nil))
	testing.expect_value(t, a.phase, Phase.Empty)
	testing.expect_value(t, a.n, 0)

	// Entry 0 with an incoming-only tail and a cycle 1 <-> 2, tail 3.
	edges := []Edge{{0, 1}, {1, 2}, {2, 1}, {2, 3}}
	testing.expect(t, analyzer_load(&a, 4, 0, edges))
	testing.expect_value(t, a.phase, Phase.Running)
	testing.expect_value(t, a.edge_count, 4)
	testing.expect(t, !analyzer_load(&a, 1, 0, nil)) // not Empty
	nu, nc := analyzer_report(&a, unreachable[:], cyclic[:])
	testing.expect_value(t, nu + nc, 0) // empty until Done
	for _ in 0 ..< 4 {
		testing.expect_value(t, a.phase, Phase.Running)
		testing.expect(t, analyzer_pivot(&a))
	}
	testing.expect_value(t, a.phase, Phase.Done)
	testing.expect(t, !analyzer_pivot(&a))
	nu, nc = analyzer_report(&a, unreachable[:], cyclic[:])
	testing.expect_value(t, nu, 0)
	testing.expect_value(t, nc, 2)
	testing.expect_value(t, cyclic[0], 1)
	testing.expect_value(t, cyclic[1], 2)

	// The base matrix is the edge relation: no identity seeding.
	analyzer_init(&a)
	testing.expect(t, analyzer_load(&a, 2, 0, []Edge{{0, 1}}))
	testing.expect(t, a.r[0][1] && !a.r[0][0] && !a.r[1][1])
}

@(test)
test_id_grammar :: proc(t: ^testing.T) {
	testing.expect(t, valid_id(transmute([]u8)string("a")))
	testing.expect(t, valid_id(transmute([]u8)string("A9._-z")))
	testing.expect(t, !valid_id(nil))
	testing.expect(t, !valid_id(transmute([]u8)string(".a")))
	testing.expect(t, !valid_id(transmute([]u8)string("_a")))
	testing.expect(t, !valid_id(transmute([]u8)string("a..b")))
	testing.expect(t, !valid_id(transmute([]u8)string("a\"b")))
	testing.expect(t, !valid_id(transmute([]u8)string("a\\b")))
	testing.expect(t, !valid_id(transmute([]u8)string("a\nb")))
}

// ---------------------------------------------------------------------------
// Allocation, host and write failures
// ---------------------------------------------------------------------------

// Fails the allocation numbered `fail_at` (0-based); all others go to the
// context allocator so the test runner's leak check sees them.
Fail_Alloc :: struct {
	fail_at: int,
	count:   int,
	backing: mem.Allocator,
}

fail_alloc_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := (^Fail_Alloc)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		n := f.count
		f.count += 1
		if n == f.fail_at { return nil, .Out_Of_Memory }
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_allocation_failure :: proc(t: ^testing.T) {
	for at in 0 ..< 4 {
		f := Fail_Alloc{fail_at = at, backing = context.allocator}
		a := mem.Allocator{fail_alloc_proc, &f}
		out, n, code := inspect_bytes(transmute([]u8)string(BRANCH), a)
		testing.expect_value(t, code, Code.Out_Of_Memory)
		testing.expect(t, out == nil && n == 0)
	}
	// A projection error after all allocations releases everything.
	f := Fail_Alloc{fail_at = 99, backing = context.allocator}
	a := mem.Allocator{fail_alloc_proc, &f}
	_, _, code := inspect_bytes(transmute([]u8)string(`{"id":"w","nodes":[{"id":"a"}],"entryStepId":"z"}`), a)
	testing.expect_value(t, code, Code.Invalid_Entry)
}

Fake :: struct {
	out, err:      strings.Builder,
	fail_out:      bool,
	fail_err:      bool,
	status:        Snapshot_Status,
	data:          string,
	snapshots:     int,
	last_path_len: int,
}

fake_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	f := (^Fake)(ctx)
	f.snapshots += 1
	f.last_path_len = len(path)
	if f.status != .Ok { return Snapshot{status = f.status} }
	buf := make([]u8, len(f.data), a)
	copy(buf, f.data)
	return Snapshot{status = .Ok, bytes = buf, backing = buf}
}

fake_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	f := (^Fake)(ctx)
	switch stream {
	case .Out:
		if f.fail_out { strings.write_string(&f.out, data[:len(data) / 2]); return false }
		strings.write_string(&f.out, data)
	case .Err:
		if f.fail_err { return false }
		strings.write_string(&f.err, data)
	}
	return true
}

run_fake :: proc(f: ^Fake, tail: []string) -> int {
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h := Host{ctx = f, snapshot = fake_snapshot, write = fake_write}
	return execute(h, tail, context.allocator)
}

@(test)
test_command_surface :: proc(t: ^testing.T) {
	f: Fake
	for flag in ([]string{"--help", "-h"}) {
		f = {}
		testing.expect_value(t, run_fake(&f, {flag}), 0)
		testing.expect_value(t, strings.to_string(f.out), HELP_TEXT)
		testing.expect_value(t, strings.to_string(f.err), "")
		testing.expect_value(t, f.snapshots, 0)
		// The syntax as odin/workflowconvert parses it, once.
		convert := "\n  convert      PATH... [--base PATH]... [--dir DIR] [--output text|json]\n"
		testing.expect_value(t, strings.count(strings.to_string(f.out), convert), 1)
	}
	testing.expect(t, strings.has_prefix(HELP_TEXT, "usage: noko workflow ACTION"))
	testing.expect(t, HELP_TEXT == #load("tests/workflow_help.golden", string), "help differs from tests/workflow_help.golden")
	// Authored here, not derived from the text: every action of the command.
	actions := [?]string {
		"list", "show", "register", "import", "export", "update", "delete", "activate", "deactivate",
		"checkout", "create", "consolidate", "self-improve", "catalog", "versions", "version", "restore",
		"definition", "inspect", "usage", "validate", "convert", "manifest", "package", "run", "review-run",
		"status", "cancel", "resume", "continue", "reconcile", "rerun", "run-child", "resume-child",
		"cancel-child", "model", "manager", "git-finalize", "serve",
	}
	testing.expect_value(t, len(actions), 39)
	for name in actions {
		line := strings.concatenate({"\n  ", name, " "}, context.temp_allocator)
		testing.expectf(t, strings.contains(HELP_TEXT, line), "help lacks %s", name)
	}

	// Every other tail is usage, exit 2, never opens input, never echoes argv.
	bad := [][]string{
		{}, {"-h", "x"}, {"--help", "x"}, {"inspect"}, {"inspect", ""}, {"inspect", "-x"},
		{"inspect", "--", "x"}, {"inspect", "a", "b"}, {"inspect", "a\x00b"}, {"validate", "a"},
		{"inspect", SECRET, "--bogus"}, {SECRET},
	}
	for tail in bad {
		f = {}
		testing.expect_value(t, run_fake(&f, tail), 2)
		testing.expect_value(t, strings.to_string(f.err), "noko: workflow: usage\n")
		testing.expect_value(t, strings.to_string(f.out), "")
		testing.expect_value(t, f.snapshots, 0)
	}

	// Success: stdout only, empty stderr.
	f = {data = BRANCH}
	testing.expect_value(t, run_fake(&f, {"inspect", "./x.json"}), 0)
	testing.expect_value(t, strings.to_string(f.out), "{\"entry\":\"start\",\"steps\":3,\"transitions\":2,\"unreachable\":[],\"cyclic\":[]}\n")
	testing.expect_value(t, strings.to_string(f.err), "")
	testing.expect_value(t, f.snapshots, 1)

	// Snapshot failures map to their codes; nothing from the path appears.
	cases := [?]struct {
		st:   Snapshot_Status,
		text: string,
	}{{.Io, "io"}, {.Limit, "limit"}, {.Out_Of_Memory, "out_of_memory"}}
	for c in cases {
		f = {status = c.st}
		testing.expect_value(t, run_fake(&f, {"inspect", SECRET}), 1)
		testing.expect_value(t, strings.to_string(f.err), strings.concatenate({"noko: workflow: ", c.text, "\n"}, context.temp_allocator))
		testing.expect_value(t, strings.to_string(f.out), "")
	}

	// A path over 4,096 bytes is io before the host is called.
	f = {data = BRANCH}
	testing.expect_value(t, run_fake(&f, {"inspect", repeat_text("p", MAX_PATH_BYTES + 1)}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: io\n")
	testing.expect_value(t, f.snapshots, 0)

	// Payload secrets never leave the process, even in failures.
	f = {data = strings.concatenate({`{"id":"w","nodes":[{"id":"a","secret":"`, SECRET, `"}],"entryStepId":"zz"}`}, context.temp_allocator)}
	testing.expect_value(t, run_fake(&f, {"inspect", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: invalid_entry\n")
	testing.expect(t, !strings.contains(strings.to_string(f.err), SECRET))
	f = {data = strings.concatenate({`{"id":"w","nodes":[{"id":"a","secret":"`, SECRET, `"}]}`}, context.temp_allocator)}
	testing.expect_value(t, run_fake(&f, {"inspect", "f"}), 0)
	testing.expect(t, !strings.contains(strings.to_string(f.out), SECRET))

	// Domain error codes keep exit 1.
	f = {data = `{`}
	testing.expect_value(t, run_fake(&f, {"inspect", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: invalid_json\n")
}

@(test)
test_write_failure :: proc(t: ^testing.T) {
	// Help and result: a prefix may remain, write_failed goes to stderr once.
	f := Fake{fail_out = true}
	testing.expect_value(t, run_fake(&f, {"--help"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: write_failed\n")
	f = Fake{fail_out = true, data = BRANCH}
	testing.expect_value(t, run_fake(&f, {"inspect", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: write_failed\n")
	// A failing stderr too still exits 1.
	f = Fake{fail_out = true, fail_err = true, data = BRANCH}
	testing.expect_value(t, run_fake(&f, {"inspect", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "")
}

@(test)
test_code_table :: proc(t: ^testing.T) {
	testing.expect_value(t, exit_code(.None), 0)
	testing.expect_value(t, exit_code(.Usage), 2)
	count := 0
	for c in Code {
		if c == .None { continue }
		count += 1
		testing.expect(t, len(code_text(c)) > 0)
		if c != .Usage { testing.expect_value(t, exit_code(c), 1) }
	}
	testing.expect_value(t, count, 19) // 16 legacy + invalid_plan, denied, internal
}

// ---------------------------------------------------------------------------
// Planhost integration: versioned admission, compact mapping, strict reads
// ---------------------------------------------------------------------------

VERSIONED_FANOUT :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

VERSIONED_LINE :: "{\"revision\":\"92adcf60b69a683b5297e90afec2a1f282a84e9e194e731266ea1086b939ef45\",\"instance\":\"0500ce6108b734086e9afc10c29f0fee91d881beb0781371c84644bbdab0608b\",\"maxIssues\":256,\"entryStep\":0,\"nodeCount\":2,\"stepCount\":3,\"dependencyCount\":2,\"diagnosticCount\":0}\n"

@(test)
test_versioned_inspect_bytes_numeric_summary :: proc(t: ^testing.T) {
	expect_line(t, VERSIONED_FANOUT, VERSIONED_LINE)
	// Unversioned preview is unchanged.
	expect_line(t, `{"id":"w","nodes":[{"id":"A"}]}`,
		"{\"entry\":\"A\",\"steps\":1,\"transitions\":0,\"unreachable\":[],\"cyclic\":[]}\n")
}

@(test)
test_has_format_key_routing :: proc(t: ^testing.T) {
	testing.expect(t, has_format_key(transmute([]u8)string(`{"format":"noko-local-v1"}`)))
	testing.expect(t, has_format_key(transmute([]u8)string(`{"x":1,"format":null}`)))
	testing.expect(t, has_format_key(transmute([]u8)string(`{"format":1,"format":2}`)))
	testing.expect(t, has_format_key(transmute([]u8)string("{\"\\u0066ormat\":\"x\"}")))
	testing.expect(t, !has_format_key(transmute([]u8)string(`{"x":{"format":1}}`)))
	testing.expect(t, !has_format_key(transmute([]u8)string(`{"x":"format"}`)))
	testing.expect(t, !has_format_key(transmute([]u8)string(`{"id":"w"}`)))
	testing.expect(t, !has_format_key(transmute([]u8)string(`[1,2]`)))
}

@(test)
test_strict_execute_surfaces :: proc(t: ^testing.T) {
	f := Fake{data = VERSIONED_FANOUT}
	testing.expect_value(t, run_fake(&f, {"inspect", "--file", "f"}), 0)
	testing.expect_value(t, strings.to_string(f.out), VERSIONED_LINE)
	testing.expect_value(t, strings.to_string(f.err), "")

	f = {data = VERSIONED_FANOUT}
	testing.expect_value(t, run_fake(&f, {"validate", "--file", "f"}), 0)
	testing.expect_value(t, strings.to_string(f.out),
		"{\"revision\":\"92adcf60b69a683b5297e90afec2a1f282a84e9e194e731266ea1086b939ef45\",\"instance\":\"0500ce6108b734086e9afc10c29f0fee91d881beb0781371c84644bbdab0608b\",\"maxIssues\":256}\n")

	bad, _ := strings.replace_all(VERSIONED_FANOUT, "\"concurrency\":2", "\"concurrency\":3", context.temp_allocator)
	f = {data = bad}
	testing.expect_value(t, run_fake(&f, {"inspect", "--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.out), "")
	testing.expect_value(t, strings.to_string(f.err),
		"noko: workflow: Schema Invalid_Value None $.transitions[0].target.fanoutDecl.concurrency@398\n")

	// Plain inspect of the same bytes is compact and never describes.
	f = {data = bad}
	testing.expect_value(t, run_fake(&f, {"inspect", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: invalid_plan\n")

	// Strict inspect of unversioned bytes rejects in the compiler.
	f = {data = `{"id":"w","nodes":[{"id":"A"}]}`}
	testing.expect_value(t, run_fake(&f, {"inspect", "--file", "f"}), 1)
	testing.expect(t, strings.has_prefix(strings.to_string(f.err), "noko: workflow: Schema Missing_Field None $.format@"))
}

@(test)
test_compact_code_table :: proc(t: ^testing.T) {
	cases := [?]struct{d: fp.Diagnostic, want: Code} {
		{{}, .None},
		{{code = .Out_Of_Memory, phase = .Syntax}, .Out_Of_Memory},
		{{code = .Internal, phase = .Graph}, .Internal},
		{{code = .Invalid_Json, phase = .Syntax}, .Invalid_Json},
		{{code = .Limit, phase = .Syntax}, .Limit},
		{{code = .Denied, denial = .Agent, phase = .Admission}, .Denied},
		{{code = .Denied, denial = .Role, phase = .Admission}, .Denied},
		{{code = .Invalid_Value, phase = .Schema}, .Invalid_Plan},
		{{code = .Count_Limit, phase = .Resolution}, .Invalid_Plan},
		{{code = .Role_Conflict, phase = .Graph}, .Invalid_Plan},
		{{code = .Count_Limit, phase = .Admission}, .Internal},
		{{code = .Invalid_Id, phase = .Admission}, .Internal},
		{{code = .Duplicate_Id, phase = .Admission}, .Internal},
		{{code = .Usage, phase = .Admission}, .Internal},
	}
	for c in cases {
		testing.expect_value(t, compact_code(c.d), c.want)
	}
}
