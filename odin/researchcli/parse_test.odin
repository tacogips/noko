#+test
package researchcli

import rs "../research"
import "core:mem"
import "core:strings"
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

@(test)
list_is_a_first_token_read_form :: proc(t: ^testing.T) {
	for args in ([][]string{{"list"}, {"ask", "list"}}) {
		cmd, diag := parse(args, context.temp_allocator)
		testing.expect(t, diag == "" && cmd.op == .Ask && cmd.argument == "list" && cmd.page == nil)
	}
	_, later := parse({"q", "--list"}, context.temp_allocator)
	testing.expect_value(t, later, "invalid flag: --list")
	anchor := rs.thread_ref_v7(1, {})
	token := rs.page_cursor_token({anchor, {}})
	cmd, diag := parse({"--list", "--cursor", string(token[:]), "--output", "json", "--limit", "100"}, mem.nil_allocator())
	page := cmd.page.? or_else {}
	testing.expect(t, diag == "" && cmd.op == .Show && page.limit == 100)
	cursor, parsed := page.cursor.?
	testing.expect(t, parsed && cursor.anchor == anchor)
	for limit in ([7]string{"0", "01", "101", "+1", "1.0", "999999999999999999999", " "}) {
		_, refusal := parse({"--list", "--limit", limit}, mem.nil_allocator())
		testing.expect_value(t, refusal, "invalid research page limit")
	}
	for args in ([][]string{
		{"--list", "--owner", "8"}, {"--list", "--topic", "ops"}, {"--list", "--thread", "ref"},
		{"--list", "--limit", "1", "--limit", "2"}, {"--list", "--cursor"}, {"--list", "--output", "jsonl"},
		{"--list", "--cursor", "private-input"}, {"--list", "positional"}, {"--list", "--output", "json", "--output", "json"},
		{"--list", "--cursor", string(token[:]), "--cursor", string(token[:])},
	}) {
		invalid, refusal := parse(args, mem.nil_allocator())
		testing.expect(t, invalid.page == nil && refusal != "" && !strings.contains(refusal, "private-input"))
	}
	defaulted, d := parse({"--list"}, mem.nil_allocator())
	testing.expect(t, d == "" && (defaulted.page.? or_else {}).limit == 20)
	minimum, m := parse({"--list", "--limit", "1"}, mem.nil_allocator())
	testing.expect(t, m == "" && (minimum.page.? or_else {}).limit == 1)
}

@(private = "file")
Render_Allocation :: struct {
	backing: mem.Allocator,
	cut, attempts, wrong: int,
	live: rawptr,
	size: int,
}

@(private = "file")
render_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                     old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := (^Render_Allocation)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		at := state.attempts
		state.attempts += 1
		if at >= state.cut {return nil, .Out_Of_Memory}
	}
	if old != nil && (old != state.live || old_size != state.size) {state.wrong += 1}
	result, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
	if err == nil {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			state.live, state.size = raw_data(result), size
		case .Free:
			state.live, state.size = nil, 0
		}
	}
	return result, err
}

@(test)
page_renderer_survives_every_growth_cut :: proc(t: ^testing.T) {
	rows: [rs.PAGE_MAX]rs.Page_Row
	for &row, i in rows {
		row.ref = rs.thread_ref_v7(u64(i + 1), {})
		row.topic_len = copy(row.topic[:], "topic:ops")
		row.status, row.failed, row.revision = .Closed, true, max(u64) >> 1
	}
	cursor := rs.page_cursor_token({rows[len(rows) - 1].ref, {}})
	for cut in 0 ..< 80 {
		state := Render_Allocation{backing = context.allocator, cut = cut}
		out := out_make(mem.Allocator{render_alloc, &state})
		render_page(&out, rows[:], cursor)
		ok := !out.failed
		if ok {
			wire := out_string(&out)
			testing.expect_value(t, strings.count(wire, `"status":"Failed","revision":9223372036854775807`), len(rows))
			testing.expect(t, strings.has_prefix(wire, `{"threads":[`) && strings.has_suffix(wire, "\"}\n"))
			testing.expect(t, strings.contains(wire, string(cursor[:])))
		}
		out_release(&out)
		testing.expect(t, state.live == nil && state.wrong == 0)
		if ok {
			testing.expect_value(t, state.attempts, cut)
			return
		}
	}
	testing.fail(t)
}
