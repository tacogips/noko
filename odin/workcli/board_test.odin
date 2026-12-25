#+test
package workcli

import wb "../workboard"
import wp "../workplan"
import "core:testing"

@(private = "file")
grant := []string{"--profile", "local", "--target", "local", "--operation", "noko.work.link", "--write", "--expected", "3"}

@(private = "file")
args :: proc(head: []string, tail: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, ..head)
	append(&out, ..tail)
	return out[:]
}

@(test)
board_spellings_build_the_shared_requests :: proc(t: ^testing.T) {
	base := []string{"link", "--store", "/a/b", "--topic", "topic:demo"}
	p, why := parse_board(args(args(base, "7", "--drone", "../d"), ..grant))
	testing.expect_value(t, why, Usage.None)
	link, ok := p.request.(wp.External_Link_Req)
	testing.expect(t, ok && link.task == 7 && link.kind == .Drone && link.target == "../d")
	testing.expect(t, p.board && p.cap.write && p.cap.expected == 3)

	p, why = parse_board({"list", "--store", "/a/b", "--topic", "topic:demo", "--status", "review"})
	sel, selected := p.request.(wp.Select_Req)
	testing.expect(t, why == .None && selected && sel.children && sel.parent == 0)
	testing.expect_value(t, sel.status.?, wb.Status.Pending_Review)
	p, why = parse_board({"list", "--store", "/a/b", "--scope", "topic:demo", "--parent", "4", "--output", "json"})
	sel, selected = p.request.(wp.Select_Req)
	testing.expect(t, why == .None && selected && !sel.children && sel.parent == 4 && p.json)
	p, why = parse_board({"show", "4", "--store", "/a/b", "--topic", "topic:demo"})
	show, shown := p.request.(wp.Show_Req)
	testing.expect(t, why == .None && shown && show.task == 4 && !p.json)
}

@(test)
board_refuses_malformed_forms :: proc(t: ^testing.T) {
	Row :: struct {
		args: []string,
		why:  Usage,
	}
	link := []string{"link", "--store", "/a/b", "--topic", "topic:demo"}
	list := []string{"list", "--store", "/a/b"}
	rows := []Row {
		{{}, .Missing_Action},
		{{"create"}, .Wrong_Arguments},
		{args(link, "7"), .One_Target},
		{args(link, "7", "--drone", "a", "--note", "b"), .One_Target},
		{args(link, "7", "--drone", "a", "--drone", "b"), .Repeated_Option},
		{args(link, "7", "--drone"), .Missing_Value},
		{args(link, "--drone", "a"), .Wrong_Arguments},
		{args(link, "7", "8", "--drone", "a"), .Wrong_Arguments},
		{args(link, "07", "--drone", "a"), .Invalid_Number},
		{args(link, "7", "--drone", ""), .Invalid_Text},
		{args(link, "7", "--drone", "a\x1bb"), .Invalid_Text},
		{args(link, "7", "--drone", "a", "--output", "json"), .Unknown_Option},
		{args(list), .One_Selector},
		{args(list, "--topic", "topic:a", "--scope", "topic:a"), .One_Selector},
		{args(list, "--topic", "topic:a", "--parent", "1"), .One_Selector},
		{args(list, "--topic", "demo"), .Invalid_Topic},
		{args(list, "--topic", "topic:a", "--status", "nope"), .Invalid_Status},
		{args(list, "--topic", "topic:a", "--output", "yaml"), .Invalid_Output},
		{args(list, "--topic", "topic:a", "--json"), .Unknown_Option},
		{args(list, "--topic", "topic:a", "--write"), .Write_Option_On_Read},
		{args(list, "--topic", "topic:a", "extra"), .Wrong_Arguments},
		{{"list", "--scope", "topic:a"}, .Missing_Store},
		{{"unknown"}, .Unknown_Action},
		{{"link", "1", "--drone", "a"}, .Missing_Store},
		{{"create", "--title", "t"}, .Wrong_Arguments},
		{{"create", "--title", "t", "--topic", "a", "--parent", "b"}, .Wrong_Arguments},
		{{"create", "--title", "-t", "--topic", "a"}, .Missing_Value},
		{{"create", "--title", "t", "--topic", "a", "--kind", "topic"}, .Invalid_Kind},
		{{"create", "--title=t", "--topic", "a"}, .Unknown_Option},
		{{"move", "x"}, .Wrong_Arguments},
		{{"move", "x", "--root", "--parent", "y"}, .Wrong_Arguments},
		{{"move", "x", "--root", "--root"}, .Repeated_Option},
		{{"locate", "x"}, .Wrong_Arguments},
		{{"status", "x", "done"}, .Wrong_Arguments},
		{{"status", "x", "nope", "--expected-revision", "0"}, .Invalid_Status},
		{{"status", "x", "done", "--expected-revision", "18446744073709551616"}, .Invalid_Number},
		{{"comment", "x"}, .Wrong_Arguments},
		{{"promote", "x", "y"}, .Wrong_Arguments},
		{{"promote", "x", "--output", "json"}, .Unknown_Option},
		{{"list", "--", "x"}, .Unknown_Option},
		{{"list", "--topic", "a", "--parent", "b"}, .Wrong_Arguments},
		{{"show", "x", "--output", "yaml"}, .Invalid_Output},
		{{"view", "x", "--help"}, .Help_Not_Alone},
		{{"show", "--store", "/a/b", "1"}, .Missing_Topic},
		{{"show", "--store", "/a/b", "--scope", "topic:a", "1"}, .Unknown_Option},
	}
	for row in rows {
		p, why := parse_board(row.args)
		testing.expectf(t, why == row.why, "%v: %v != %v", row.args, why, row.why)
		parsed_release(&p)
	}
}

@(test)
board_default_forms_dispatch_in_any_argument_order :: proc(t: ^testing.T) {
	p, why := parse_board({"create", "--topic", "general", "--title", "alpha", "--status", "review", "--kind", "folder"})
	testing.expect(t, why == .None && p.local && p.public.action == .Create && p.public.kind == .Folder)
	testing.expect(t, p.public.has_topic && p.public.topic == "general" && p.public.text == "alpha")
	testing.expect_value(t, p.public.status.?, wb.Status.Pending_Review)
	p, why = parse_board({"status", "--expected-revision", "+7", "id", "InProgress"})
	testing.expect(t, why == .None && p.public.id == "id" && p.public.expected == 7)
	testing.expect_value(t, p.public.status.?, wb.Status.In_Progress)
	p, why = parse_board({"move", "--root", "id"})
	testing.expect(t, why == .None && p.public.root && !p.public.has_parent)
	p, why = parse_board({"list"})
	testing.expect(t, why == .None && p.local && !p.json && p.public.action == .List)
	p, why = parse_board({"list", "--topic", "topic:a", "--output", "json"})
	testing.expect(t, why == .None && p.local && p.json && p.public.topic == "topic:a")
}

@(test)
work_extensions_stay_strict :: proc(t: ^testing.T) {
	head := []string{"link", "--store", "/a/b", "--topic", "topic:demo"}
	p, why := parse(args(args(head, ..grant), "--note", "n", "5"))
	link, ok := p.request.(wp.External_Link_Req)
	testing.expect(t, why == .None && ok && link.task == 5 && link.kind == .Note && !p.board)
	p, why = parse(args(args(head, ..grant), "5", "6"))
	edge, internal := p.request.(wp.Link_Req)
	testing.expect(t, why == .None && internal && edge.from == 5 && edge.to == 6)
	p, why = parse({"list", "--store", "/a/b", "--topic", "topic:demo"})
	_, plain := p.request.(wp.List_Req)
	testing.expect(t, why == .None && plain)
	p, why = parse({"list", "--store", "/a/b", "--topic", "topic:demo", "--status", "in_progress"})
	sel, selected := p.request.(wp.Select_Req)
	testing.expect(t, why == .None && selected && !sel.children && sel.status.? == .In_Progress)

	Row :: struct {
		args: []string,
		why:  Usage,
	}
	rows := []Row {
		{args(head, "--drone", "a", "--note", "b", "5"), .One_Target},
		{args(head, "--drone", "a", "5", "6"), .Wrong_Arguments},
		{{"show", "--store", "/a/b", "--topic", "topic:demo", "--note", "n", "5"}, .Unknown_Option},
		{{"show", "--store", "/a/b", "--topic", "topic:demo", "--status", "done", "5"}, .Unknown_Option},
		{{"list", "--store", "/a/b", "--topic", "topic:demo", "--scope", "topic:demo"}, .Unknown_Option},
		{{"list", "--store", "/a/b", "--topic", "topic:demo", "--output", "json"}, .Unknown_Option},
		{{"list", "--store", "/a/b", "--topic", "topic:demo", "--parent", "0"}, .Invalid_Number},
	}
	for row in rows {
		got, refused := parse(row.args)
		testing.expectf(t, refused == row.why, "%v: %v != %v", row.args, refused, row.why)
		parsed_release(&got)
	}
	status, known := status_filter("approved_for_merge")
	testing.expect(t, known && status == .Approved_For_Merge)
}
