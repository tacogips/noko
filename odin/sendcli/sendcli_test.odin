#+test
package sendcli

import "core:strings"
import "core:testing"

@(private = "file")
ID_A :: "01890a5d-ac96-774b-bcce-b302099a8057"
@(private = "file")
ID_B :: "01890a5d-ac96-774b-bcce-b302099a8058"

@(test)
parse_accepts_every_documented_form :: proc(t: ^testing.T) {
	q, ok := parse({"do it", "--host", "/h", "--topic", "alpha", "--workflow", "delegated", "--working-dir", "/w", "--local", "--after", ID_B, "--after", ID_A, "--detach", "--output", "jsonl"})
	testing.expect(t, ok)
	testing.expect_value(t, q.command, Command.Submit)
	testing.expect_value(t, q.delivery, Delivery.Detach)
	testing.expect_value(t, q.format, Format.Jsonl)
	testing.expect_value(t, string(q.topic.bytes[:q.topic.n]), "topic:alpha")
	testing.expect_value(t, q.after_count, 2)
	testing.expect_value(t, q.after[0][15], u8(0x58))
	full, full_ok := parse({"--host", "/h", "line one\nline two", "--topic", "topic:alpha", "--node", "local", "--immediate"})
	testing.expect(t, full_ok)
	testing.expect_value(t, full.node, "local")
	resumed, r_ok := parse({"--resume", ID_A, "--host", "/h"})
	testing.expect(t, r_ok)
	testing.expect_value(t, resumed.command, Command.Resume)
	status, s_ok := parse({"--status", ID_A, "--host", "/h", "--output", "json"})
	testing.expect(t, s_ok)
	testing.expect_value(t, status.command, Command.Status)
}

@(test)
parse_rejects_malformed_forms :: proc(t: ^testing.T) {
	cases := [][]string{
		{},
		{"x"},
		{"--host", "/h"},
		{"x", "y", "--host", "/h"},
		{"", "--host", "/h"},
		{"-x", "--host", "/h"},
		{" ", "--host", "/h"},
		{"x", "--host", "h"},
		{"x", "--host", "/h/../h"},
		{"x", "--host", "/h", "--host", "/h"},
		{"x", "--host", ""},
		{"x", "--host", "/h", "--bot", "1"},
		{"x", "--host", "/h", "--local", "--node", "n"},
		{"x", "--host", "/h", "--node", "n", "--local"},
		{"x", "--host", "/h", "--detach", "--immediate"},
		{"x", "--host", "/h", "--immediate", "--detach"},
		{"x", "--host", "/h", "--output", "xml"},
		{"x", "--host", "/h", "--after", "nope"},
		{"x", "--host", "/h", "--after", ID_A, "--after", ID_A},
		{"x", "--host", "/h", "--topic", "Bad Topic"},
		{"x", "--host", "/h", "--workflow", "a/b"},
		{"x", "--host", "/h", "--resume", ID_A},
		{"--host", "/h", "--resume", ID_A, "--status", ID_A},
		{"--host", "/h", "--status", ID_A, "--detach"},
		{"--host", "/h", "--resume", "bad"},
	}
	for args in cases {
		_, ok := parse(args)
		testing.expect(t, !ok, strings.join(args, " ", context.temp_allocator))
	}
	nine := make([dynamic]string, context.temp_allocator)
	append(&nine, "x", "--host", "/h")
	digits := "123456789"
	for i in 0 ..< 9 {
		id := strings.concatenate({ID_A[:35], digits[i:i + 1]}, context.temp_allocator)
		append(&nine, "--after", id)
	}
	_, eight_ok := parse(nine[:len(nine) - 2])
	testing.expect(t, eight_ok)
	_, nine_ok := parse(nine[:])
	testing.expect(t, !nine_ok)
}

@(test)
reports_are_sorted_and_exact :: proc(t: ^testing.T) {
	reply := Reply{kind = .Completed, bot = 42, has_id = true}
	reply.id[6], reply.id[8] = 0x70, 0x80
	reply.topic_n = copy(reply.topic[:], "topic:alpha")
	reply.output_n = copy(reply.output[:], "a\"b\n")
	out := strings.builder_make()
	err := strings.builder_make()
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	testing.expect_value(t, render(&reply, .Json, &out, &err), 0)
	testing.expect_value(t, strings.to_string(out), "{\"drone_id\":\"00000000-0000-7000-8000-000000000000\",\"output\":\"a\\\"b\\n\"}\n")
	strings.builder_reset(&out)
	reply.kind = .Detached
	testing.expect_value(t, render(&reply, .Json, &out, &err), 0)
	testing.expect_value(t, strings.to_string(out), "{\"bot_id\":42,\"drone_id\":\"00000000-0000-7000-8000-000000000000\",\"placement_node\":\"local\",\"topic\":\"topic:alpha\"}\n")
	strings.builder_reset(&out)
	reply.kind, reply.reason = .Refused, "busy"
	testing.expect_value(t, render(&reply, .Jsonl, &out, &err), 1)
	testing.expect_value(t, strings.to_string(out), "{\"message\":\"busy\",\"type\":\"error\"}\n")
	testing.expect_value(t, len(strings.to_string(err)), 0)
}
