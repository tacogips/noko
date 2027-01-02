#+test
#+build darwin
package runhost

import fr "../flowrun"
import sg "../stepgrant"
import rs "../runstate"
import wc "../workflowcall"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
the_workflows_pair_is_removed_once_and_whole :: proc(t: ^testing.T) {
	buf: [32]string
	plain := []string{"--store", "/s", "plan.json"}
	out, dir, found, ok := strip_workflows(plain, &buf)
	testing.expect(t, ok && !found && dir == "" && len(out) == 3 && raw_data(out) == raw_data(plain))

	out, dir, found, ok = strip_workflows({"--store", "/s", "--workflows", "/defs", "plan.json"}, &buf)
	testing.expect(t, ok && found && dir == "/defs" && len(out) == 3 && out[0] == "--store" && out[1] == "/s" && out[2] == "plan.json")

	bad := [?][]string{
		{"--workflows"},
		{"plan.json", "--workflows"},
		{"--workflows", "defs"},
		{"--workflows", ""},
		{"--workflows", "/a/../b"},
		{"--workflows", "/defs/"},
		{"--workflows", "/a", "--workflows", "/a"},
	}
	for rest in bad {
		_, _, _, accepted := strip_workflows(rest, &buf)
		testing.expectf(t, !accepted, "accepted %v", rest)
	}
}

@(test)
other_run_modes_refuse_calls :: proc(t: ^testing.T) {
	SOURCE :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"x"},{"id":"w","kind":"workflow","workflow":{"id":"c"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"w"}}]}`
	// Only the profiles that carry the kind admit it.
	_, refused := admit_source(transmute([]u8)string(SOURCE), false, context.allocator)
	testing.expect(t, refused != "")
	ad, code := admit_source(transmute([]u8)string(SOURCE), false, context.allocator, workflow = true)
	if !testing.expect_value(t, code, "") {return}
	defer admitted_release(&ad)
	plan := admitted_plan(&ad)
	// Versioned, so execute refuses every other run mode before anything durable.
	testing.expect(t, fr.plan_versioned(plan) && plan.calls == 1)
	testing.expect(t, versioned_request_ok({}, false))
	testing.expect(t, !versioned_request_ok({}, true))
	testing.expect(t, !versioned_request_ok({pause_uncertain = true}, false))
	testing.expect(t, !versioned_request_ok({progress = {enabled = true}}, false))
	testing.expect(t, !versioned_request_ok({durable_window = true}, false))
	testing.expect(t, !versioned_request_ok({has_snapshot = true}, false))

	// The typed form of --workflows takes an ordinary run and nothing else.
	base := Request{op = .Run, workflows = true, workflow_dir = "/defs"}
	testing.expect(t, workflows_request_ok(base))
	testing.expect(t, workflows_request_ok({}))
	testing.expect(t, !workflows_request_ok({workflow_dir = "/defs"}))
	rows: [8]Request
	for &row in rows {row = base}
	rows[0].op = .Resume
	rows[1].pause_uncertain = true
	rows[2].profile_mode = true
	rows[3].progress.enabled = true
	rows[4].has_snapshot = true
	rows[5].durable_window = true
	rows[6].allow_model = "m"
	rows[7].workflow_dir = "defs"
	for row, i in rows {
		testing.expectf(t, !workflows_request_ok(row), "row %d", i)
	}
}

@(test)
a_child_gets_only_the_grants_it_needs :: proc(t: ^testing.T) {
	catalog_route := 0
	root := Request{has_grant = true, grant = {model = "m"}, commands = true, command_dir = "/work",
		state = true, state_grant = {dir = "/st"}, links = {ctx = &catalog_route}, plugins = true, plugin_dir = "/p", containers = true,
		git = {on = true, push = true, repo = "/r"}}
	// A route that is only compared and never called.
	never := proc() {}
	root.links.with = cast(type_of(root.links.with))never
	for mask in 0 ..< 128 {
		given: sg.Needs
		for a, i in ([7]sg.Authority{.Agent, .Command, .Records, .Plugin, .Container, .Git, .Git_Push}) {
			if mask & (1 << uint(i)) != 0 {given += {a}}
		}
		if .Git_Push in given && .Git not_in given {continue}
		child: Request
		child_grants(&child, &root, given)
		testing.expect_value(t, child.has_grant, .Agent in given)
		testing.expect_value(t, child.grant.model, "m" if .Agent in given else "")
		testing.expect_value(t, child.commands, .Command in given)
		testing.expect_value(t, child.command_dir, "/work" if .Command in given else "")
		testing.expect_value(t, child.state_grant.dir, "/st" if .Records in given else "")
		// The catalog route, with its nested reads, goes with Records only.
		testing.expect(t, (child.links.with != nil) == (.Records in given))
		testing.expect(t, child.links.ctx == (rawptr(&catalog_route) if .Records in given else nil))
		testing.expect_value(t, child.plugin_dir, "/p" if .Plugin in given else "")
		testing.expect_value(t, child.containers, .Container in given)
		testing.expect_value(t, child.git.repo, "/r" if .Git in given else "")
		testing.expect_value(t, child.git.push, .Git_Push in given)
		testing.expect_value(t, request_given(&child, false), given)
	}
}

@(test)
the_child_deadline_is_not_before_the_parents :: proc(t: ^testing.T) {
	// The parent started at 1000 with 5000 ms; the child is created at 1700.
	left, live := child_deadline_ms(1000 + 5000, 1700)
	testing.expect(t, live && left >= 4300)
	testing.expect_value(t, left, u64(4300))
	_, at_end := child_deadline_ms(6000, 6000)
	_, after := child_deadline_ms(6000, 6001)
	testing.expect(t, !at_end && !after)
	longest, ok := child_deadline_ms(max(u64), 1)
	testing.expect(t, ok && longest == u64(fr.MAX_DEADLINE_MS))
}

@(private = "file")
refuse_all :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// Lists one record and then fails, as a directory read can.
@(private = "file")
one_row_then_failure :: proc(calls_fd: i32, ctx: rawptr, visit: proc(ctx: rawptr, leaf: string)) -> bool {
	name, _ := wc.call_name({}, 1, 0)
	leaf: [34]u8
	visit(ctx, wc.entry_name('r', name, &leaf))
	return false
}

@(private = "file")
Calls_Fixture :: struct {
	s:    ^Session,
	tree: ^Call_Tree,
	head: ^rs.Workspace,
	out:  ^Report,
}

@(private = "file")
calls_fixture_free :: proc(f: ^Calls_Fixture, a: mem.Allocator) {
	free(f.s, a)
	free(f.tree, a)
	free(f.head, a)
	free(f.out, a)
	f^ = {}
}

// All four owners or none.
@(private = "file")
calls_fixture :: proc(a: mem.Allocator) -> (Calls_Fixture, bool) {
	f: Calls_Fixture
	err: mem.Allocator_Error
	f.s, err = new(Session, a)
	if err == nil {f.tree, err = new(Call_Tree, a)}
	if err == nil {f.head, err = new(rs.Workspace, a)}
	if err == nil {f.out, err = new(Report, a)}
	if err != nil {
		calls_fixture_free(&f, a)
		return {}, false
	}
	return f, true
}

@(test)
a_call_report_fixture_is_whole_or_absent :: proc(t: ^testing.T) {
	for at in 1 ..= 4 {
		fa := Fail_Alloc_RH{fail_at = at}
		f, ok := calls_fixture({procedure = fail_alloc_rh, data = &fa})
		testing.expectf(t, !ok && f == {}, "allocation %d: a partial fixture", at)
		testing.expectf(t, fa.live == 0 && fa.count == at, "allocation %d: %d live", at, fa.live)
	}
	fa := Fail_Alloc_RH{}
	a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
	f, ok := calls_fixture(a)
	if !testing.expect(t, ok && fa.live == 4) {return}
	calls_fixture_free(&f, a)
	testing.expect_value(t, fa.live, 0)
}

@(test)
a_call_report_is_whole_or_an_error :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-callview-XXXXXX")
	root_fd, device, _, walked := walk_root(root)
	if !testing.expect_value(t, walked, st_none()) {return}
	defer close_fd(root_fd)
	calls, made := make_host_dir(root_fd, "calls")
	if !testing.expect_value(t, made, st_none()) {return}
	defer close_fd(calls)

	f, built := calls_fixture(context.allocator)
	if !testing.expect(t, built, "fixture allocation") {return}
	defer calls_fixture_free(&f, context.allocator)
	s, tree, head, out := f.s, f.tree, f.head, f.out
	s.a = context.allocator
	s.head = head
	tree.calls_fd, tree.device = calls, device
	tree.callees.n = 1
	tree.callees.rows[0].id = "child"

	// A plan without calls has no member at all.
	fill_view(s, out)
	testing.expect(t, out.kind == .View_Report && out.view.calls_n == 0)
	// A root that has tried no call shows a zero total.
	s.calls.tree = tree
	out^ = {}
	fill_view(s, out)
	testing.expect_value(t, out.kind, Report_Kind.View_Report)
	testing.expect_value(t, string(out.view.calls[:out.view.calls_n]), `{"total":"0","shown":[]}`)

	name, run_id := wc.call_name({}, 1, 0)
	record := wc.Record{run_id = run_id, serial = 1, depth = 1, step_n = 1}
	record.step[0] = 'w'
	data := wc.record_encode(name, record)
	leaf: [34]u8
	if !testing.expect_value(t, write_immutable(calls, wc.entry_name('r', name, &leaf), data[:], device), st_none()) {return}
	before, snapped := pe_tree(root)
	if !testing.expect(t, snapped) {return}

	s.a = mem.Allocator{procedure = refuse_all}
	out^ = {}
	fill_view(s, out)
	testing.expect(t, out.kind == .Error && out.view.calls_n == 0)
	testing.expect_value(t, report_code(out), "out_of_memory")

	s.a = context.allocator
	tree.entries = one_row_then_failure
	out^ = {}
	fill_view(s, out)
	testing.expect(t, out.kind == .Error && out.view.calls_n == 0, "a partial call list was reported")
	testing.expect_value(t, report_code(out), "io_read")

	tree.entries = nil
	out^ = {}
	fill_view(s, out)
	testing.expect_value(t, out.kind, Report_Kind.View_Report)
	text := string(out.view.calls[:out.view.calls_n])
	testing.expect(t, strings.has_prefix(text, `{"total":"1","shown":[{"call":"c-`) && strings.contains(text, `"status":"not_started"`), text)
	// Reporting changed nothing.
	pe_expect_tree(t, before, root)
}
