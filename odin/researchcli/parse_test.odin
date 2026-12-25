#+test
package researchcli

import "core:testing"

@(test)
five_forms_parse_with_each_pair_once :: proc(t: ^testing.T) {
	implicit, d0 := parse({"why"}, context.temp_allocator)
	testing.expect(t, d0 == "" && implicit.op == .Ask && implicit.argument == "why")
	explicit, d1 := parse({"ask", "show", "--output", "jsonl", "--topic", "-x", "--thread", "r"}, context.temp_allocator)
	testing.expect(t, d1 == "" && explicit.op == .Ask && explicit.argument == "show")
	testing.expect_value(t, explicit.topic.? or_else "", "-x")
	testing.expect_value(t, explicit.thread.? or_else "", "r")
	show, d2 := parse({"show", "r", "--output", "json"}, context.temp_allocator)
	testing.expect(t, d2 == "" && show.op == .Show)
	close, d3 := parse({"close", "r"}, context.temp_allocator)
	testing.expect(t, d3 == "" && close.op == .Close)
	promote, d4 := parse({"promote", "r", "--title", "T"}, context.temp_allocator)
	testing.expect(t, d4 == "" && promote.op == .Promote)
}

@(test)
parser_diagnostics_keep_their_order :: proc(t: ^testing.T) {
	Case :: struct {
		tail: []string,
		diag: string,
	}
	cases := []Case{
		{{}, "missing research argument"},
		{{"ask"}, "missing research argument"},
		{{"--topic", "a"}, "missing research argument"},
		{{"q", "extra"}, "invalid argument: extra"},
		{{"q", "--topic=a"}, "invalid flag: --topic=a"},
		{{"q", "--title", "a"}, "invalid flag: --title"},
		{{"close", "r", "--output", "json"}, "invalid flag: --output"},
		{{"q", "--topic", "a", "--topic", "b"}, "invalid flag: --topic"},
		{{"q", "--topic"}, "missing value for --topic"},
		{{"q", "--topic", "--thread"}, "missing value for --topic"},
		{{"promote", "r"}, "promote requires --title"},
		{{"q", "--output", "yaml"}, "invalid output format"},
		{{"q", "--output", "yaml", "x"}, "invalid argument: x"},
	}
	for c in cases {
		_, diag := parse(c.tail, context.temp_allocator)
		testing.expect_value(t, diag, c.diag)
	}
}
