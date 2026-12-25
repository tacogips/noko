#+test
package workcli

import operator "../operator"
import wb "../workboard"
import wp "../workplan"
import wv "../workview"
import "core:strings"
import "core:testing"

topic :: proc(text: string) -> wb.Topic_ID {
	id, _ := wb.topic_make(text)
	return id
}

@(test)
registry_matches_workplan :: proc(t: ^testing.T) {
	for op in wp.Operation {
		id := strings.concatenate({wp.OP_PREFIX, wp.op_name(op)}, context.temp_allocator)
		e, ok := operator.lookup(id)
		testing.expectf(t, ok, "%s missing from the registry", id)
		testing.expect_value(t, e.group, wp.operation_action(op) != .None || op == .Handover_Show ? operator.Group.Handover : operator.Group.Work)
		edit := wp.is_edit(op)
		testing.expect_value(t, .Writes_Store in e.effect, edit)
		testing.expect_value(t, .Reads_Store in e.effect, true)
		testing.expect_value(t, e.grant, edit ? operator.Grant.Store_Write : operator.Grant.None)
		// The example parses and names the same action.
		testing.expect(t, strings.contains(e.example, strings.concatenate({"noko work ", wp.op_name(op), " "}, context.temp_allocator)))
		testing.expect(t, strings.has_prefix(e.syntax, "noko work "))
		if edit {testing.expect(t, strings.contains(e.example, id))}
	}
}

@(test)
numbers_are_canonical :: proc(t: ^testing.T) {
	v, ok := parse_u64("18446744073709551615")
	testing.expect(t, ok && v == max(u64))
	v, ok = parse_u64("0")
	testing.expect(t, ok && v == 0)
	for bad in ([]string{"", "01", "+1", "-1", "1 ", " 1", "1a", "18446744073709551616", "99999999999999999999", "100000000000000000000", "0x10", "１"}) {
		_, ok = parse_u64(bad)
		testing.expectf(t, !ok, "%q", bad)
	}
	_, ok = parse_id("0")
	testing.expect(t, !ok)
}

@(test)
text_and_paths_are_checked :: proc(t: ^testing.T) {
	testing.expect(t, text_ok("plain title"))
	testing.expect(t, text_ok("ünïcode ✓"))
	for bad in ([]string{"", "  ", "a\x1bb", "a\nb", "a\x7fb", "a\u0085b", "a‮b", "a b", "a\x00b", "\xff", "a\xc3"}) {
		testing.expectf(t, !text_ok(bad), "%q", bad)
	}
	big := strings.repeat("x", 4097, context.temp_allocator)
	testing.expect(t, !text_ok(big))
	testing.expect(t, text_ok(big[:4096]))
	for good in ([]string{"/a", "/a/b c/d", "/Volumes/x y/z"}) {
		testing.expectf(t, path_ok(good), "%q", good)
	}
	for bad in ([]string{"", "/", "a", "a/b", "//a", "/a//b", "/a/", "/a/./b", "/a/../b", "/..", "/a\x01", "/a\nb", "/\xff"}) {
		testing.expectf(t, !path_ok(bad), "%q", bad)
	}
}

edit_args :: proc(action: string, rest: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, action, "--store", "/a/b", "--topic", "topic:demo", "--profile", "local", "--target", "local")
	append(&out, "--operation", strings.concatenate({wp.OP_PREFIX, action}, context.temp_allocator), "--write", "--expected", "3")
	append(&out, ..rest)
	return out[:]
}

@(test)
parse_builds_typed_requests :: proc(t: ^testing.T) {
	p, why := parse(edit_args("create", "task", "Write docs", "2"))
	testing.expect_value(t, why, Usage.None)
	c, ok := p.request.(wp.Create_Req)
	testing.expect(t, ok && c.kind == .Task && c.title == "Write docs" && c.parent == 2)
	testing.expect(t, p.cap.write && p.cap.has_expected && p.cap.expected == 3)
	testing.expect_value(t, wp.admit(p.request, func_cap(p.cap)), wp.Refusal.None)

	p, why = parse(edit_args("status", "5", "todo", "0"))
	testing.expect_value(t, why, Usage.None)
	s, sok := p.request.(wp.Status_Req)
	testing.expect(t, sok && s.task == 5 && s.status == .Todo && s.revision == 0)

	p, why = parse(edit_args("move", "5", "none"))
	testing.expect_value(t, why, Usage.None)
	m, mok := p.request.(wp.Move_Req)
	testing.expect(t, mok && m.parent == 0)

	p, why = parse(edit_args("comment", "5", "body", "9"))
	testing.expect_value(t, why, Usage.None)
	cm, cok := p.request.(wp.Comment_Req)
	testing.expect(t, cok && cm.reply == 9 && cm.body == "body")

	p, why = parse([]string{"list", "--store", "/a/b", "--topic", "topic:demo", "--json"})
	testing.expect_value(t, why, Usage.None)
	testing.expect(t, p.json)
	_, lok := p.request.(wp.List_Req)
	testing.expect(t, lok)
	// A title may look like an option once the positionals start.
	p, why = parse(edit_args("create", "task", "--json"))
	testing.expect_value(t, why, Usage.None)
	testing.expect(t, !p.json)
}

func_cap :: proc(c: wp.Capability) -> wp.Capability {
	out := c
	out.store = true
	return out
}

@(test)
parse_rejects_bad_argv_with_a_fixed_reason :: proc(t: ^testing.T) {
	Row :: struct {
		args: []string,
		want: Usage,
	}
	base := []string{"--store", "/a/b", "--topic", "topic:demo"}
	rows := []Row {
		{{}, .Missing_Action},
		{{"nope"}, .Unknown_Action},
		{{"List"}, .Unknown_Action},
		{{"list"}, .Missing_Store},
		{{"list", "--store", "/a/b"}, .Missing_Topic},
		{{"list", "--store", "rel", "--topic", "topic:demo"}, .Invalid_Store},
		{{"list", "--store", "/a/../b", "--topic", "topic:demo"}, .Invalid_Store},
		{{"list", "--store", "/a/b", "--topic", "Topic:demo"}, .Invalid_Topic},
		{{"list", "--store", "/a/b", "--topic", "topic:"}, .Invalid_Topic},
		{{"list", "--store", "/a/b", "--topic", "topic:a", "--topic", "topic:b"}, .Repeated_Option},
		{{"list", "--json", "--store", "/a/b", "--topic", "topic:a", "--json"}, .Repeated_Option},
		{{"list", "--store"}, .Missing_Value},
		{{"list", "--bogus"}, .Unknown_Option},
		{{"list", "--help", "--store", "/a/b"}, .Help_Not_Alone},
		{{"list", "--store", "/a/b", "--topic", "topic:a", "extra"}, .Wrong_Arguments},
		{{"list", "--store", "/a/b", "--topic", "topic:a", "--write"}, .Write_Option_On_Read},
		{{"list", "--store", "/a/b", "--topic", "topic:a", "--expected", "1"}, .Write_Option_On_Read},
		{{"list", "--store", "/a/b", "--topic", "topic:a", "--profile", "local"}, .Write_Option_On_Read},
		{{"show", "--store", "/a/b", "--topic", "topic:a", "0"}, .Invalid_Number},
		{{"show", "--store", "/a/b", "--topic", "topic:a", "01"}, .Invalid_Number},
		{{"show", "--store", "/a/b", "--topic", "topic:a", "18446744073709551616"}, .Invalid_Number},
		{{"show", "--store", "/a/b", "--topic", "topic:a"}, .Wrong_Arguments},
		{{"create", "--store", "/a/b", "--topic", "topic:a", "epic", "x"}, .Invalid_Kind},
		{{"create", "--store", "/a/b", "--topic", "topic:a", "topic", "x"}, .Invalid_Kind},
		{{"create", "--store", "/a/b", "--topic", "topic:a", "task", "a\x1b[2Jb"}, .Invalid_Text},
		{{"create", "--store", "/a/b", "--topic", "topic:a", "task", "x", "0"}, .Invalid_Number},
		{{"status", "--store", "/a/b", "--topic", "topic:a", "1", "bogus", "0"}, .Invalid_Status},
		{{"status", "--store", "/a/b", "--topic", "topic:a", "1", "todo", "-1"}, .Invalid_Number},
		{{"locate", "--store", "/a/b", "--topic", "topic:a", "1", "none"}, .Invalid_Number},
		{{"link", "--store", "/a/b", "--topic", "topic:a", "1"}, .Wrong_Arguments},
		{{"list", "--store", "/a/b", "--topic", "topic:a", "--expected", "x", "--write"}, .Write_Option_On_Read},
		{{"register", "--store", "/a/b", "--topic", "topic:a", "--expected", "01"}, .Invalid_Number},
	}
	for row in rows {
		_, why := parse(row.args)
		testing.expectf(t, why == row.want, "%v: want %v got %v", row.args, row.want, why)
	}
	_ = base
	// Statuses accept the board spellings only.
	_, why := parse([]string{"status", "--store", "/a/b", "--topic", "topic:a", "1", "InProgress", "0"})
	testing.expect_value(t, why, Usage.None)
}

@(test)
help_is_exact_and_offline :: proc(t: ^testing.T) {
	for args in ([][]string{{"--help"}, {"-h"}}) {
		p, why := parse(args)
		testing.expect(t, why == .None && p.help && p.any_help)
	}
	for op in wp.Operation {
		for flag in ([]string{"--help", "-h"}) {
			p, why := parse([]string{wp.op_name(op), flag})
			testing.expect(t, why == .None && p.help && !p.any_help && p.op == op)
		}
		b: Buffer
		testing.expect(t, render_help(&b, false, op))
		text := string(b.data[:])
		testing.expect(t, strings.contains(text, wp.op_name(op)))
		testing.expect(t, strings.contains(text, "example:"))
		buffer_release(&b)
	}
	b: Buffer
	defer buffer_release(&b)
	testing.expect(t, render_help(&b, true, .Register))
	text := string(b.data[:])
	for op in wp.Operation {
		testing.expect(t, strings.contains(text, wp.op_name(op)))
	}
	testing.expect(t, !strings.contains(text, "/Users") && !strings.contains(text, "/Volumes") && !strings.contains(text, "/tmp"))
}

@(test)
text_is_escaped_in_both_formats :: proc(t: ^testing.T) {
	hostile := "a\x1b[31m\u009b‮ \"\\\n\t\x7f b\xff"
	for json in ([]bool{false, true}) {
		b: Buffer
		put_escaped(&b, hostile, json)
		text := string(b.data[:])
		for c in transmute([]u8)text {
			testing.expectf(t, c >= 0x20 && c != 0x7f, "raw control byte %d survived", c)
		}
		testing.expect(t, !strings.contains(text, "\u009b") && !strings.contains(text, "‮") && !strings.contains(text, " "))
		testing.expect(t, strings.contains(text, "\\\"") && strings.contains(text, "\\\\") && strings.contains(text, "\\n"))
		buffer_release(&b)
	}
}

make_state :: proc(t: ^testing.T) -> (s: wb.State, root, child: wb.Task_ID) {
	s = wb.state_init()
	r := wb.apply(&s, 0, wb.Create{topic = topic("topic:demo"), kind = .Project, title = "Root \x1b[2J\"q\""})
	testing.expect_value(t, r.reason, wb.Reason.None)
	root = r.task
	r = wb.apply(&s, s.version, wb.Create{topic = topic("topic:demo"), kind = .Task, title = "child", parent = root})
	testing.expect_value(t, r.reason, wb.Reason.None)
	child = r.task
	r = wb.apply(&s, s.version, wb.Add_Comment{task = child, body = "note‮"})
	testing.expect_value(t, r.reason, wb.Reason.None)
	return
}

@(test)
reports_render_one_projection_in_both_formats :: proc(t: ^testing.T) {
	s, root, child := make_state(t)
	defer wb.state_release(&s)
	for kind in ([]wv.Query_Kind{.List, .Lanes, .Detail}) {
		view := wv.project(&s, wv.Query{kind = kind, topic = topic("topic:demo"), task = child})
		rep := Report{op = .List, outcome = .Ok, topic = topic("topic:demo"), has_version = true, version = s.version, view = &view}
		for json in ([]bool{false, true}) {
			b: Buffer
			render(&rep, json, &b)
			text := string(b.data[:])
			testing.expect(t, !b.overflow && len(text) > 0)
			for c in transmute([]u8)text {
				testing.expectf(t, c == '\n' || (c >= 0x20 && c != 0x7f), "raw control byte %d", c)
			}
			if json {
				testing.expect(t, strings.has_prefix(text, `{"schema":"noko.work.v1"`) && strings.has_suffix(text, "}\n"))
				testing.expect_value(t, strings.count(text, "\n"), 1)
				// u64 values are decimal strings.
				testing.expect(t, strings.contains(text, `"store_version":"3"`))
			} else {
				testing.expect(t, strings.contains(text, "store-version: 3"))
			}
			buffer_release(&b)
		}
		wv.view_release(&view)
	}
	_ = root
}

@(test)
output_limit_is_checked :: proc(t: ^testing.T) {
	b: Buffer
	defer buffer_release(&b)
	chunk := strings.repeat("x", 1 << 20, context.temp_allocator)
	for _ in 0 ..< 17 {put(&b, chunk)}
	testing.expect(t, b.overflow)
	testing.expect(t, len(b.data) <= MAX_OUTPUT)
}

@(test)
outcomes_map_to_distinct_exit_codes :: proc(t: ^testing.T) {
	for o in Outcome {
		code := exit_code(o)
		testing.expect_value(t, code, (o == .Ok || o == .Unchanged || o == .Empty) ? 0 : 1)
	}
	for a in 0 ..< len(Outcome) {
		for b in a + 1 ..< len(Outcome) {
			testing.expect(t, OUTCOME_NAMES[Outcome(a)] != OUTCOME_NAMES[Outcome(b)])
		}
	}
	testing.expect_value(t, outcome_of_reason(.Stale_Version), Outcome.Stale_Store)
	testing.expect_value(t, outcome_of_reason(.Stale_Revision), Outcome.Stale_Task)
	testing.expect_value(t, outcome_of_reason(.Indeterminate), Outcome.Indeterminate)
	testing.expect_value(t, outcome_of_reason(.Unsafe_Path), Outcome.Unsafe)
	testing.expect_value(t, outcome_of_refusal(.Denied_Write), Outcome.Denied)
	testing.expect_value(t, outcome_of_refusal(.Stale_Store), Outcome.Stale_Store)
}

@(test)
denied_requests_never_reach_the_host :: proc(t: ^testing.T) {
	// execute stops at static admission for every missing or wrong grant, so
	// the (nonexistent) store path below is never opened.
	base := []string{"--store", "/definitely/not/a/store", "--topic", "topic:demo"}
	cases := [][]string{
		{"register"},
		{"register", "--profile", "local", "--target", "local", "--operation", "noko.work.register", "--expected", "0"},
		{"register", "--profile", "local", "--target", "local", "--operation", "noko.work.create", "--write", "--expected", "0"},
		{"register", "--profile", "other", "--target", "local", "--operation", "noko.work.register", "--write", "--expected", "0"},
		{"register", "--profile", "local", "--target", "other", "--operation", "noko.work.register", "--write", "--expected", "0"},
		{"register", "--profile", "local", "--target", "local", "--operation", "register", "--write", "--expected", "0"},
		{"register", "--profile", "local", "--target", "local", "--operation", "noko.work.register", "--write"},
	}
	for c in cases {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, c[0])
		append(&args, ..base)
		append(&args, ..c[1:])
		b: Buffer
		code, to_err := execute(args[:], &b)
		text := string(b.data[:])
		testing.expectf(t, code == 1 && !to_err, "%v -> %d", c, code)
		testing.expectf(t, strings.contains(text, ": denied"), "%v: %s", c, text)
		testing.expect(t, !strings.contains(text, "definitely"))
		buffer_release(&b)
	}
}
