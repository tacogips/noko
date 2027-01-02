#+test
package taskcommand

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
INBOUND_TEST_REPLY :: `{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","config":{"textTemplate":"{{input.value}}"}}`

@(test)
inbound_worker_runs_registered_data_without_general_task_admission :: proc(t: ^testing.T) {
	for data_node in ([3]string{
		`{"id":"data","kind":"plugin","pluginId":"noko/array-select","version":"1","config":{"items":"{{rows}}"}}`,
		`{"id":"data","kind":"plugin","pluginId":"noko/array-batch","version":"1","config":{"items":"{{rows}}","size":2}}`,
		`{"id":"data","kind":"plugin","pluginId":"noko/json-transform","version":"1","config":{"input":"{{word}}","steps":[]}}`,
	}) {
		storage: mem.Dynamic_Arena
		mem.dynamic_arena_init(&storage)
		defer mem.dynamic_arena_destroy(&storage)
		arena := mem.dynamic_arena_allocator(&storage)
		source, err := strings.concatenate({
			`{"id":"worker","nodes":[`, data_node, ",", INBOUND_TEST_REPLY,
			`],"steps":[{"id":"start","nodeId":"data"},{"id":"end","nodeId":"reply"}],"transitions":[{"fromStepId":"start","toStepId":"end"}]}`,
		}, arena)
		if !testing.expect(t, err == nil) {return}
		graph, admitted := inbound_parse("worker", source, arena, context.allocator)
		if !testing.expect_value(t, admitted, Inbound_Parse.Worker) {continue}
		_, ordinary := workflow_parse("worker", source, "{}", arena)
		testing.expect(t, !ordinary)
		input, parsed := json_parse(`{"rows":[1,2,3],"word":"synthetic"}`, arena)
		if !testing.expect(t, parsed) {return}
		output, executed := inbound_reply_input(graph, input, {}, context.allocator, arena)
		if !testing.expect(t, executed) {continue}
		if graph.nodes[0].data.data_op == .Transform {
			reply: [INBOUND_MAX_REPLY_BYTES]u8
			text, rendered := inbound_reply_text(graph.nodes[1].text_template, output, reply[:])
			testing.expect(t, rendered && text == "synthetic")
		} else {
			items, given := json_get(output, "items")
			testing.expect(t, given && items.kind == .Array)
		}
		_, previous := json_get(output, "word")
		testing.expect(t, !previous)
	}
}

@(test)
inbound_reply_text_uses_ordered_fallback_and_byte_bound :: proc(t: ^testing.T) {
	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage)
	defer mem.dynamic_arena_destroy(&storage)
	arena := mem.dynamic_arena_allocator(&storage)
	input, parsed := json_parse(`{"replyText":" ","text":"second","payload":{"replyText":"third","text":"fourth"}}`, arena)
	if !testing.expect(t, parsed) {return}
	buf: [INBOUND_MAX_REPLY_BYTES]u8
	text, rendered := inbound_reply_text("{{input.replyText}}", input, buf[:])
	testing.expect(t, rendered && text == "second")
	text, rendered = inbound_reply_text("{{inbox.latest.output.payload.payload.replyText}}", input, buf[:])
	testing.expect(t, rendered && text == "third")
	for template in ([?]string{"", "{{input.absent}}", "{{other.value}}", "stray }}", "{{input..text}}", "abc\x00"}) {
		value, fixture_ok := json_parse("{}", arena)
		if !testing.expect(t, fixture_ok) {return}
		out, ok := inbound_reply_text(template, value, buf[:])
		testing.expect(t, !ok && out == "")
	}
	exact, err := strings.repeat("é", INBOUND_MAX_REPLY_BYTES/2, arena)
	if !testing.expect(t, err == nil) {return}
	_, rendered = inbound_reply_text(exact, input, buf[:])
	testing.expect(t, rendered)
	too_long, longer := strings.concatenate({exact, "é"}, arena)
	if !testing.expect(t, longer == nil) {return}
	out, valid := inbound_reply_text(too_long, input, buf[:])
	testing.expect(t, !valid && out == "")
}

@(test)
inbound_worker_parser_preserves_allocation_failure :: proc(t: ^testing.T) {
	source :: `{"id":"worker","nodes":[` + INBOUND_TEST_REPLY + `],"steps":[{"id":"reply","nodeId":"reply"}]}`
	// A sized arena exercises each parser allocation in order without leaving
	// allocations behind on an early refusal.
	complete := false
	backing: [32 * 1024]u8
	for amount in 0 ..< len(backing) {
		storage: mem.Arena
		mem.arena_init(&storage, backing[:amount])
		graph, status := inbound_parse("worker", source, mem.arena_allocator(&storage), context.allocator)
		if status == .Worker {
			complete = true
			break
		}
		if !testing.expect(t, status == .Out_Of_Memory && graph.steps == nil && graph.nodes == nil) {return}
	}
	testing.expect(t, complete)
}
