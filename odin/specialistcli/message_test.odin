#+test
package specialistcli

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
node_text :: proc(t: ^testing.T, nodes: []string, index: int) -> string {
	value, found := json_member(nodes[index], "text")
	testing.expect(t, found)
	text, decoded := json_text(value)
	testing.expect(t, decoded)
	return text
}

@(test)
message_fills_only_whole_literals :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := `{"id":"w", "nodes":[
		{"id":"a","kind":"literal","text":"{{message}}"},
		{"id":"b","kind":"literal","text":"say {{message}}"},
		{"id":"c","kind":"agent","text":"{{message}}"},
		{"id":"d","kind":"literal","text":{"param":"p"}},
		{"id":"e","kind":"literal","text":"{{message}}"}
	]}`
	message := "a \"quote\", \"},{\"id\":\"x\",\"kind\":\"agent\"},{\"b\":\"\nnext"
	out := strings.builder_make(context.temp_allocator)
	filled, ok := fill_message(source, message, &out)
	testing.expect(t, filled && ok)
	list, found := json_member(strings.to_string(out), "nodes")
	testing.expect(t, found)
	nodes, listed := json_elements(list)
	testing.expect(t, listed)
	if !testing.expect_value(t, len(nodes), 5) {return}
	testing.expect_value(t, node_text(t, nodes[:], 0), message)
	testing.expect_value(t, node_text(t, nodes[:], 1), "say {{message}}")
	testing.expect_value(t, node_text(t, nodes[:], 2), "{{message}}")
	testing.expect_value(t, node_text(t, nodes[:], 4), message)
	param, has_param := json_member(nodes[3], "text")
	testing.expect(t, has_param)
	testing.expect_value(t, param, `{"param":"p"}`)

	// Refuse one scratch allocation or one output growth, then allow the rest.
	// A success holds both replacements and the three other nodes unchanged.
	want := strings.to_string(out)
	temporary := context.temp_allocator
	for output in ([2]bool{false, true}) {
		failures := 0
		for fail_at := 1; fail_at <= 1000; fail_at += 1 {
			r := Refusing{backing = temporary, fail_at = fail_at}
			if output {r.backing = context.allocator}
			refusing := mem.Allocator{refusing_proc, &r}
			context.temp_allocator = temporary if output else refusing
			again := strings.builder_make(refusing if output else context.allocator)
			done, complete := fill_message(source, message, &again)
			context.temp_allocator = temporary
			if complete {testing.expectf(t, done && strings.to_string(again) == want, "refusal %d changed %q", fail_at, strings.to_string(again))}
			if !complete {failures += 1}
			strings.builder_destroy(&again)
			if !r.refused {
				testing.expect(t, complete)
				break
			}
		}
		testing.expect(t, failures > 0, "no refusal was reported")
	}

	strings.builder_reset(&out)
	plain := `{"nodes":[{"id":"a","kind":"literal","text":"go"}]}`
	none, read := fill_message(plain, message, &out)
	testing.expect(t, !none && read)
	testing.expect_value(t, strings.to_string(out), plain)
	strings.builder_reset(&out)
	_, broken := fill_message("{", message, &out)
	testing.expect(t, !broken)
}
