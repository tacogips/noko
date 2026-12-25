#+test
package flowplan

import "core:strings"
import "core:testing"

@(private = "file")
SOURCE := `{"format":"noko-local-v1","id":"demo","entryStepId":"s",  "nodes":[{"id":"n","kind":"literal","te\u0078t" : "same"},{"id":"m","kind":"literal","text":"same"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"m"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}` + "\n"

@(test)
text_replacement_changes_only_the_selected_token :: proc(t: ^testing.T) {
	out, err := replace_literal_text(transmute([]u8)SOURCE, nil, "m", "q\"é\n ", context.allocator)
	testing.expect_value(t, err, Text_Edit_Error.None)
	defer delete(out)
	at := strings.last_index(SOURCE, `"same"`)
	want := strings.concatenate({SOURCE[:at], `"q\"é\n "`, SOURCE[at + 6:]})
	defer delete(want)
	testing.expect_value(t, string(out), want)
}

@(test)
text_replacement_refuses_every_other_target :: proc(t: ^testing.T) {
	Case :: struct {
		node, text: string,
		err:        Text_Edit_Error,
	}
	cases := []Case {
		{"", "x", .Ambiguous_Node},
		{"absent", "x", .Missing_Node},
		{"n", "same", .Unchanged},
		{"n", "", .Invalid_Text},
		{"n", " \n", .Invalid_Text},
		{"n", "a\x00b", .Invalid_Text},
		{"n", "\xff", .Invalid_Text},
	}
	for c in cases {
		out, err := replace_literal_text(transmute([]u8)SOURCE, nil, c.node, c.text, context.allocator)
		testing.expect_value(t, err, c.err)
		testing.expect(t, out == nil)
	}
	pass := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	_, err := replace_literal_text(transmute([]u8)pass, nil, "n", "x", context.allocator)
	testing.expect_value(t, err, Text_Edit_Error.Unsupported_Node)
	_, err = replace_literal_text(transmute([]u8)pass, nil, "", "x", context.allocator)
	testing.expect_value(t, err, Text_Edit_Error.Missing_Node)
}

@(test)
text_replacement_enforces_the_decoded_limit :: proc(t: ^testing.T) {
	for size in ([3]int{4095, 4096, 4097}) {
		text := strings.repeat("a", size)
		defer delete(text)
		out, err := replace_literal_text(transmute([]u8)SOURCE, nil, "n", text, context.allocator)
		testing.expect_value(t, err, Text_Edit_Error.None if size <= 4096 else Text_Edit_Error.Invalid_Text)
		delete(out)
	}
}

@(test)
text_replacement_escapes_controls_and_matches_decoded_ids :: proc(t: ^testing.T) {
	escaped, was_allocated := strings.replace(SOURCE, `{"id":"n","kind"`, `{"id":"\u006e","kind"`, 1)
	defer if was_allocated {delete(escaped)}
	out, err := replace_literal_text(transmute([]u8)escaped, nil, "n", "a\x01\\\t\r", context.allocator)
	testing.expect_value(t, err, Text_Edit_Error.None)
	defer delete(out)
	at := strings.index(escaped, `"same"`)
	want := strings.concatenate({escaped[:at], `"a\u0001\\\t\r"`, escaped[at + 6:]})
	defer delete(want)
	testing.expect_value(t, string(out), want)
}

@(test)
text_replacement_enforces_the_escaped_document_limit :: proc(t: ^testing.T) {
	padding := strings.repeat(" ", TEXT_EDIT_MAX_SOURCE - len(SOURCE))
	defer delete(padding)
	full := strings.concatenate({SOURCE, padding})
	defer delete(full)
	// The same encoded width fits exactly at the limit.
	out, err := replace_literal_text(transmute([]u8)full, nil, "n", "abcd", context.allocator)
	testing.expect_value(t, err, Text_Edit_Error.None)
	testing.expect_value(t, len(out), TEXT_EDIT_MAX_SOURCE)
	delete(out)
	// Three decoded bytes need seven encoded bytes and do not fit.
	out, err = replace_literal_text(transmute([]u8)full, nil, "n", "a\n\n", context.allocator)
	testing.expect_value(t, err, Text_Edit_Error.Too_Large)
	testing.expect(t, out == nil)
}

@(test)
text_replacement_refuses_inherited_and_bound_text :: proc(t: ^testing.T) {
	bound := `{"format":"noko-plan-1","id":"r","entryStepId":"s","parameters":[{"name":"p","type":"text","default":"d"}],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	_, err := replace_literal_text(transmute([]u8)bound, nil, "n", "x", context.allocator)
	testing.expect_value(t, err, Text_Edit_Error.Unsupported_Node)
	_, err = replace_literal_text(transmute([]u8)bound, nil, "", "x", context.allocator)
	testing.expect_value(t, err, Text_Edit_Error.Missing_Node)
	inherited := `{"format":"noko-plan-1","id":"root","extends":"base","nodes":[{"id":"work","kind":"literal","text":"replacement"}],"bases":[{"id":"base","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"seed"},{"id":"work","kind":"agent"}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"work","nodeId":"work"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}}]}]}`
	_, err = replace_literal_text(transmute([]u8)inherited, nil, "work", "x", context.allocator)
	testing.expect_value(t, err, Text_Edit_Error.Unsupported_Node)
}
