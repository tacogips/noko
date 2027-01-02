#+build darwin
#+test
package runhost

import rs "../runstate"
import st "../runstore"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"

@(private = "file")
NAMED_TEXT :: "雪  \n"
@(private = "file")
NAMED_OBJECT :: "{\"z\":[false,null,{\"y\":2,\"a\":1}],\"value\":42}"

@(private = "file")
NAMED_LITERAL_SOURCE :: `{"format":"noko-plan-1","id":"fixture","entryStepId":"a",
"nodes":[{"id":"seed","kind":"literal","text":"雪  \n"}],
"steps":[{"id":"a","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
NAMED_PASS_SOURCE :: `{"format":"noko-plan-1","id":"fixture","entryStepId":"a",
"nodes":[{"id":"seed","kind":"literal","text":"{\"z\":[false,null,{\"y\":2,\"a\":1}],\"value\":42}"},{"id":"copy","kind":"pass"}],
"steps":[{"id":"a","nodeId":"seed"},{"id":"b","nodeId":"copy"}],
"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

@(private = "file")
NAMED_INPUT_SOURCE :: `{"format":"noko-plan-1","id":"fixture","entryStepId":"a",
"parameters":[{"name":"p","type":"text"}],"requires":["db"],
"nodes":[{"id":"seed","kind":"literal","text":{"param":"p"}},{"id":"end","kind":"literal","text":"雪  \n"}],
"steps":[{"id":"a","nodeId":"seed"},{"id":"b","nodeId":"end"}],
"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

@(private = "file")
NAMED_PARAMETER_SINK :: `{"format":"noko-plan-1","id":"fixture","entryStepId":"a",
"parameters":[{"name":"p","type":"text"}],"requires":["db"],
"nodes":[{"id":"seed","kind":"literal","text":{"param":"p"}}],
"steps":[{"id":"a","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
NAMED_FAILURE_SOURCE :: `{"format":"noko-local-v1","id":"fixture","entryStepId":"a",
"nodes":[{"id":"seed","kind":"literal","text":"private seed"},{"id":"end","kind":"fail"}],
"steps":[{"id":"a","nodeId":"seed"},{"id":"b","nodeId":"end"}],
"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

@(private = "file")
Named_Test_Host :: struct {
	selection: Catalog_Selected,
	cause: rs.Cause,
	deadline: u64,
	created: bool,
	released: int,
}

// Uses the real execute_catalog create, release and receipt paths. The fake
// clock and signal only select the terminal outcome. Nothing dispatches a child.
@(private = "file")
named_test_run :: proc(t: ^testing.T, root, source: string, cause: rs.Cause, exit: int,
	input := false, limit := "", acknowledged := true) -> (req: Request, report: Report, capture: Named_Commit, ok: bool) {
	args: [12]string
	n := copy(args[:], []string{"--store", root, "--run-id", "77", "--catalog-snapshot",
		"01010101010101010101010101010101/fixture/1"})
	if input {
		n += copy(args[n:], []string{"--param", "p=" + NAMED_TEXT, "--allow-dependency", "db"})
	}
	if limit != "" {n += copy(args[n:], []string{"--max-steps", limit})}
	parsed_req, parsed := parse_request("run", args[:n])
	if !testing.expect_value(t, parsed, Parse_Kind.Ok) {return}
	req = parsed_req
	bytes := transmute([]u8)source
	ad, code := admit_catalog_source(bytes, input_view(&req.inputs), false, false, context.allocator)
	defer admitted_release(&ad)
	if !testing.expect_value(t, code, "") {return}
	// lifetime: execute_catalog borrows fixture, the admitted inputs and the
	// selection through synchronous release and return.
	fixture := Named_Test_Host{selection = {req.snapshot, bytes, ad.revision, ad.instance},
		cause = cause, deadline = 1000 + req.deadline_ms}
	host := Catalog_Host{
		ctx = &fixture,
		begin = proc(ctx: rawptr, out: ^Catalog_Selected) -> Catalog_Status {
			out^ = (^Named_Test_Host)(ctx).selection
			return .Ok
		},
		revalidate = proc(_: rawptr) -> Catalog_Status {return .Ok},
		release = proc(ctx: rawptr) -> bool {
			(^Named_Test_Host)(ctx).released += 1
			return true
		},
	}
	platform := Platform{
		ctx = &fixture, arm = fake_arm, disarm = fake_disarm, wait_ms = fake_wait, boot_uuid = fake_boot,
		now_ms = proc(ctx: rawptr) -> (u64, bool) {
			f := (^Named_Test_Host)(ctx)
			return f.deadline if f.created && f.cause == .Timeout else 1000, true
		},
		signalled = proc(ctx: rawptr) -> bool {
			f := (^Named_Test_Host)(ctx)
			return f.created && f.cause == .Cancelled
		},
		barrier = proc(ctx: rawptr, point: Barrier_Point) {
			if point == .After_Create {(^Named_Test_Host)(ctx).created = true}
		},
	}
	got := execute_catalog(req, &host, platform, context.allocator, &report, &capture if acknowledged else nil)
	ok = testing.expect(t, got == exit && fixture.released == 1 && report.kind == .View_Report &&
		!report.cleanup_failed && !report.has_unknown && report.view.terminal.cause == cause &&
		capture.valid == acknowledged)
	return
}

@(test)
named_confirmation_replays_authored_text_and_raw_pass :: proc(t: ^testing.T) {
	Case :: struct {source, text: string, kind: Named_Value, input: bool}
	for row in ([?]Case{
		{NAMED_LITERAL_SOURCE, NAMED_TEXT, .Text, false},
		{NAMED_PASS_SOURCE, NAMED_OBJECT, .Object, false},
		{NAMED_INPUT_SOURCE, NAMED_TEXT, .Text, true},
	}) {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &buf, "/rh-named-confirm-XXXXXX")
		defer testing.expect(t, os.remove_all(root) == nil)
		req, report, capture, ready := named_test_run(t, root, row.source, .Succeeded, 0, input = row.input)
		if !ready {return}
		value: Named_Confirmed
		defer mem.zero_explicit(&value, size_of(Named_Confirmed))
		if !testing.expect(t, named_confirm(req, &report, &capture, context.allocator, &value)) {return}
		testing.expect(t, value.kind == row.kind && string(value.bytes[:value.n]) == row.text &&
			ref_of(value.bytes[:value.n]) == capture.expected.terminal.sink)
		if row.input {
			changed := req
			changed.inputs.pairs[0].value = "other"
			testing.expect(t, !named_confirm(changed, &report, &capture, context.allocator, &value) && value == {})
			changed.inputs = {}
			testing.expect(t, !named_confirm(changed, &report, &capture, context.allocator, &value) && value == {})
		}
	}
}

@(test)
named_confirmation_only_returns_absent_for_confirmed_non_success :: proc(t: ^testing.T) {
	for cause in ([?]rs.Cause{.Failed, .Step_Limit, .Cancelled, .Timeout}) {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &buf, "/rh-named-absent-XXXXXX")
		defer testing.expect(t, os.remove_all(root) == nil)
		exit := 1
		if cause == .Cancelled {exit = 130}
		if cause == .Timeout {exit = 124}
		limit := "1" if cause == .Step_Limit else ""
		req, report, capture, ready := named_test_run(t, root, NAMED_FAILURE_SOURCE, cause, exit, limit = limit)
		if !ready {return}
		value := Named_Confirmed{kind = .Text, n = 1, bytes = {0 = 'x'}}
		testing.expect(t, named_confirm(req, &report, &capture, context.allocator, &value) &&
			value.kind == .Absent && value.n == 0 && value.bytes == {})
	}
}

@(test)
named_confirmation_denies_mismatches_and_public_export_controls :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-named-control-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	req, report, capture, ready := named_test_run(t, root, NAMED_LITERAL_SOURCE, .Succeeded, 0)
	if !ready {return}
	value: Named_Confirmed
	writes := 0
	write := proc(ctx: rawptr, _: []u8) -> bool {
		(^int)(ctx)^ += 1
		return true
	}
	a := context.allocator
	testing.expect_value(t, root_result_export(req.root, req.run_id, write, &writes, a), Result_Outcome.Unavailable)
	testing.expect_value(t, root_result_export_confirmed(req.root, req.run_id, capture.expected, write, &writes, a), Result_Outcome.Unavailable)
	testing.expect_value(t, root_result_emit(req.root, req.run_id, &capture.expected, write, &writes, a,
		allow_native_literal = true), Result_Outcome.Unavailable)
	testing.expect_value(t, writes, 0)

	for row in 0 ..< 10 {
		q, r, c := req, report, capture
		switch row {
		case 0: c.valid = false
		case 1: q.run_id += 1
		case 2: q.snapshot.sequence += 1
		case 3: r.view.plan_instance[0] ~= 1
		case 4: r.cleanup_failed = true
		case 5: r.has_unknown = true
		case 6:
			c.expected.chain[0] ~= 1
			r.view.digest = c.expected.chain
		case 7: copy(c.expected.binding[:8], BINDING_MAGIC_CATALOG_NATIVE)
		case 8:
			c.expected.terminal.decisive.attempt += 1
			r.view.terminal = c.expected.terminal
		case 9: q.deadline_ms -= 1
		}
		value = {kind = .Text, n = 1, bytes = {0 = 'x'}}
		testing.expectf(t, !named_confirm(q, &r, &c, a, &value) && value == {}, "mismatch %d", row)
	}
}

@(test)
named_confirmation_refuses_uncaptured_and_parameter_results :: proc(t: ^testing.T) {
	for acknowledged in ([?]bool{false, true}) {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &buf, "/rh-named-no-value-XXXXXX")
		defer testing.expect(t, os.remove_all(root) == nil)
		source := NAMED_PARAMETER_SINK if acknowledged else NAMED_LITERAL_SOURCE
		req, report, capture, ready := named_test_run(t, root, source, .Succeeded, 0,
			input = acknowledged, acknowledged = acknowledged)
		if !ready {return}
		value: Named_Confirmed
		testing.expect(t, !named_confirm(req, &report, &capture, context.allocator, &value) && value == {})
	}
}

@(private = "file")
Named_Test_Edit :: struct {
	from, to: cstring,
	changed: bool,
}

@(test)
named_confirmation_denies_same_byte_replacements_between_replays :: proc(t: ^testing.T) {
	for name in ([?]string{"snapshot", "source", "instance", "binding", "receipt", "journal"}) {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &buf, "/rh-named-swap-XXXXXX")
		defer testing.expect(t, os.remove_all(root) == nil)
		req, report, capture, ready := named_test_run(t, root, NAMED_PASS_SOURCE, .Succeeded, 0)
		if !ready {return}
		dir := "000000000000004d" if name == "journal" else "h-000000000000004d"
		edit := Named_Test_Edit{from = fmt.ctprintf("%s/replacement", root),
			to = fmt.ctprintf("%s/%s/%s", root, dir, name)}
		if !testing.expect(t, edit.from != nil && edit.to != nil) {return}
		data, err := os.read_entire_file(string(edit.to), context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(data)
		if !testing.expect(t, os.write_entire_file(string(edit.from), data, {.Read_User, .Write_User}) == nil) {return}
		// lifetime: the hook borrows the edit until the read returns.
		hooks := Result_Hooks{ctx = &edit, after_stage = proc(ctx: rawptr) {
			e := (^Named_Test_Edit)(ctx)
			e.changed = posix.rename(e.from, e.to) == 0
		}}
		value: Named_Confirmed
		testing.expectf(t, !named_confirm_read(req, &report, &capture, context.allocator, &value, hooks, {}) &&
			edit.changed && value == {}, "replacement of %s", name)
	}
}

@(test)
named_confirmation_checks_releases_and_allocation_failures :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-named-resource-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	req, report, capture, ready := named_test_run(t, root, NAMED_LITERAL_SOURCE, .Succeeded, 0)
	if !ready {return}
	fault: Fail_Alloc_RH
	value: Named_Confirmed
	defer mem.zero_explicit(&value, size_of(Named_Confirmed))
	a := mem.Allocator{procedure = fail_alloc_rh, data = &fault}
	if !testing.expect(t, named_confirm(req, &report, &capture, a, &value) && fault.live == 0) {return}
	allocations := fault.count
	for i in 1 ..= allocations {
		fault = {fail_at = i}
		testing.expectf(t, !named_confirm(req, &report, &capture, a, &value) &&
			fault.live == 0 && value == {}, "allocation %d", i)
	}

	releases: st.Release_Count
	// lifetime: the hook and release probe borrow the counter through return.
	hooks := Result_Hooks{ctx = &releases, after_stage = proc(ctx: rawptr) {
		counter := (^st.Release_Count)(ctx)
		counter.fail_at = counter.calls + 1
	}}
	testing.expect(t, !named_confirm_read(req, &report, &capture, context.allocator,
		&value, hooks, {count = &releases}) && value == {} && releases.calls >= releases.fail_at && releases.fail_at > 0)
	testing.expect(t, named_confirm(req, &report, &capture, context.allocator, &value))
}
