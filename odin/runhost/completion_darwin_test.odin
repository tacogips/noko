#+build darwin
#+test
package runhost

import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

@(private = "file")
FAILURE_SOURCE :: `{"format":"noko-local-v1","id":"failure","entryStepId":"start",
		"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"reject","kind":"fail"}],
		"steps":[{"id":"start","nodeId":"seed"},{"id":"end","nodeId":"reject"}],
		"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"end"}}]}`

@(private = "file")
failure_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	bytes, err := make([]u8, len(FAILURE_SOURCE), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(bytes, transmute([]u8)string(FAILURE_SOURCE))
	return {status = .Ok, bytes = bytes, backing = bytes}
}

@(private = "file")
CAPTURE_LITERAL :: `{"format":"noko-local-v1","id":"literal","entryStepId":"s",
	"nodes":[{"id":"n","kind":"literal","text":"go"}],
	"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Capture_Fixture :: struct {
	selected: Catalog_Selected,
	cause: rs.Cause,
	deadline: u64,
	created: bool,
	catalog_releases: int,
	release_ok: bool,
	fail_cleanup: bool,
	close_probe: st.Release_Count,
}

// lifetime: host and platform borrow fixture through the synchronous execution.
@(private = "file")
capture_fixture :: proc(t: ^testing.T, root, id, source: string, f: ^Capture_Fixture) -> (Request, Catalog_Host, Platform, bool) {
	token := "01010101010101010101010101010101/failure/1" if id == "failure" else "01010101010101010101010101010101/literal/1"
	req, parsed := parse_request("run", {"--store", root, "--run-id", "77", "--catalog-snapshot", token})
	if !testing.expect_value(t, parsed, Parse_Kind.Ok) {return {}, {}, {}, false}
	bytes := transmute([]u8)source
	ad, code := admit_catalog_source(bytes, {}, false, false, context.allocator)
	if !testing.expect_value(t, code, "") {return {}, {}, {}, false}
	defer admitted_release(&ad)
	f.selected = {req.snapshot, bytes, ad.revision, ad.instance}
	f.deadline = 1000 + req.deadline_ms
	host := Catalog_Host{
		ctx = f,
		begin = proc(ctx: rawptr, out: ^Catalog_Selected) -> Catalog_Status {
			out^ = (^Capture_Fixture)(ctx).selected
			return .Ok
		},
		revalidate = proc(_: rawptr) -> Catalog_Status {return .Ok},
		release = proc(ctx: rawptr) -> bool {
			state := (^Capture_Fixture)(ctx)
			state.catalog_releases += 1
			return state.release_ok
		},
	}
	platform := Platform{
		ctx = f, arm = fake_arm, wait_ms = fake_wait, boot_uuid = fake_boot,
		release_probe = {count = &f.close_probe},
		disarm = proc(ctx: rawptr) {
			state := (^Capture_Fixture)(ctx)
			// The owner has closed. Fail the next checked descriptor release.
			if state.fail_cleanup {state.close_probe.fail_at = state.close_probe.calls + 1}
		},
		now_ms = proc(ctx: rawptr) -> (u64, bool) {
			state := (^Capture_Fixture)(ctx)
			return state.deadline if state.created && state.cause == .Timeout else 1000, true
		},
		signalled = proc(ctx: rawptr) -> bool {
			state := (^Capture_Fixture)(ctx)
			return state.created && state.cause == .Cancelled
		},
		barrier = proc(ctx: rawptr, point: Barrier_Point) {
			if point == .After_Create {(^Capture_Fixture)(ctx).created = true}
		},
	}
	return req, host, platform, true
}

@(private = "file")
capture_read_receipt :: proc(t: ^testing.T, root: string) -> (Receipt_Data, bool) {
	root_fd, device, _, opened := walk_root(root)
	if !testing.expect_value(t, opened, st.Reason.None) {return {}, false}
	defer close_fd(root_fd)
	host_fd, found := open_named_dir(root_fd, "h-000000000000004d")
	if !testing.expect_value(t, found, st.Reason.None) {return {}, false}
	defer close_fd(host_fd)
	wire: [RECEIPT_BYTES]u8
	_, read := read_private_file(host_fd, "receipt", wire[:], len(wire), device)
	if !testing.expect_value(t, read, st.Reason.None) {return {}, false}
	return decode_receipt(wire[:])
}

@(test)
named_commit_captures_exact_terminal_receipt :: proc(t: ^testing.T) {
	Case :: struct {cause: rs.Cause, exit: int, fresh: bool}
	for c in ([?]Case{{.Succeeded, 0, true}, {.Failed, 1, true}, {.Cancelled, 130, false}, {.Timeout, 124, false}}) {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &buf, "/rh-named-capture-XXXXXX")
		defer testing.expect(t, os.remove_all(root) == nil)
		fixture := Capture_Fixture{cause = c.cause, release_ok = true}
		failed := c.cause == .Failed
		req, host, platform, ready := capture_fixture(t, root, "failure" if failed else "literal",
			FAILURE_SOURCE if failed else CAPTURE_LITERAL, &fixture)
		if !ready {return}
		out: Report
		capture: Named_Commit
		testing.expect_value(t, execute_catalog(req, &host, platform, context.allocator, &out, &capture), c.exit)
		testing.expect_value(t, fixture.catalog_releases, 1)
		testing.expect(t, out.kind == .View_Report && out.view.has_terminal && !out.has_unknown && !out.cleanup_failed)
		testing.expect_value(t, out.fresh_terminal, c.fresh)
		testing.expect_value(t, out.view.terminal.cause, c.cause)
		receipt, read := capture_read_receipt(t, root)
		if !testing.expect(t, read && capture.valid) {return}
		testing.expect_value(t, capture.expected, receipt)
		testing.expect_value(t, receipt.run_id, req.run_id)
		testing.expect_value(t, receipt.revision, out.view.revision)
		testing.expect_value(t, receipt.chain, out.view.digest)
		testing.expect_value(t, receipt.terminal, out.view.terminal)
	}
}

@(test)
named_commit_stays_empty_on_refusal_and_failed_release :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-named-release-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	fixture := Capture_Fixture{release_ok = true, fail_cleanup = true}
	req, host, platform, ready := capture_fixture(t, root, "literal", CAPTURE_LITERAL, &fixture)
	if !ready {return}
	empty := Named_Commit{}
	stale := Named_Commit{valid = true, expected = {run_id = 5}}
	capture := stale
	out: Report
	incomplete := Catalog_Host{}
	testing.expect_value(t, execute_catalog(req, &incomplete, platform, context.allocator, &out, &capture), 2)
	testing.expect_value(t, capture, empty)
	capture = stale
	testing.expect_value(t, execute_with_host(req, platform, nil, context.allocator, &out, nil, capture = &capture), 2)
	testing.expect_value(t, capture, empty)
	testing.expect_value(t, fixture.catalog_releases, 0)

	capture = stale
	testing.expect_value(t, execute_catalog(req, &host, platform, context.allocator, &out, &capture), 1)
	testing.expect_value(t, capture, empty)
	testing.expect_value(t, fixture.catalog_releases, 1)
	testing.expect(t, out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == .Succeeded &&
		out.cleanup_failed && !out.fresh_terminal && !out.has_unknown)
	receipt, read := capture_read_receipt(t, root)
	testing.expect(t, read && receipt.terminal == out.view.terminal && receipt.chain == out.view.digest)

	other_buf: [posix.PATH_MAX + 1]u8
	other_root := fixture_store(t, &other_buf, "/rh-named-cat-release-XXXXXX")
	defer testing.expect(t, os.remove_all(other_root) == nil)
	req.root = other_root
	fixture = {selected = fixture.selected}
	capture = stale
	testing.expect_value(t, execute_catalog(req, &host, platform, context.allocator, &out, &capture), 1)
	testing.expect_value(t, capture, empty)
	testing.expect_value(t, fixture.catalog_releases, 1)
	testing.expect(t, !fixture.created && out.kind == .Error && report_code(&out) == "catalog_release")
}

@(test)
named_commit_requires_terminal_receipt_acknowledgement :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-named-receipt-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	fixture := Capture_Fixture{release_ok = true}
	req, host, _, ready := capture_fixture(t, root, "literal", CAPTURE_LITERAL, &fixture)
	if !ready {return}
	obstruction := Receipt_Failure_Ctx{root = root}
	platform := Platform{
		ctx = &obstruction, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = proc(ctx: rawptr, point: Barrier_Point) {
			if point != .After_Dispatch {return}
			state := (^Receipt_Failure_Ctx)(ctx)
			path: [posix.PATH_MAX + 1]u8
			if !receipt_obstruction_path(&path, state.root) || posix.unlink(cstring(raw_data(path[:]))) != .OK {
				state.refused = true
				return
			}
			// Dispatch was acknowledged. Obstruct publication of Complete.
			receipt_failure_barrier(ctx, .Before_Initial_Receipt)
		},
	}
	out: Report
	capture: Named_Commit
	testing.expect_value(t, execute_catalog(req, &host, platform, context.allocator, &out, &capture), 1)
	testing.expect(t, obstruction.obstructed && !obstruction.refused)
	testing.expect(t, out.kind == .Error && report_code(&out) == "io_acknowledge" && !out.fresh_terminal && !out.cleanup_failed)
	testing.expect_value(t, capture, Named_Commit{})
	testing.expect_value(t, fixture.catalog_releases, 1)

	root_fd, _, _, opened := walk_root(root)
	if !testing.expect_value(t, opened, st.Reason.None) {return}
	defer close_fd(root_fd)
	_, summary, read := st.committed(root_fd, req.run_id)
	testing.expect_value(t, read.reason, st.Reason.None)
	testing.expect_value(t, summary.terminal.cause, rs.Cause.Succeeded)
}

@(test)
durable_failure_publishes_completion_only_on_live_run :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-failure-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	p := Platform{
		snapshot = failure_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
	req, parsed := parse_request("run", {"--store", root, "--run-id", "1", "failure.json"})
	if !testing.expect_value(t, parsed, Parse_Kind.Ok) {return}
	out: Report
	testing.expect_value(t, execute(req, p, context.allocator, &out), 1)
	if !testing.expect(t, out.kind == .View_Report && out.view.has_terminal && out.view.receipt_count == 2) {return}
	terminal := out.view.terminal
	failure := out.view.receipts[1]
	testing.expect(t, out.fresh_terminal && !out.cleanup_failed)
	testing.expect(t, terminal.cause == .Failed && terminal.sink == {} && terminal.uncertain_count == 0)
	testing.expect(t, failure.disposition == .Failure && failure.failure == .Failed && failure.output == {})
	testing.expect(t, failure.ticket == terminal.decisive.ticket && failure.attempt == terminal.decisive.attempt)

	verbs := [?]string{"status", "resume"}
	for verb in verbs {
		reopen, kind := parse_request(verb, {"--store", root, "--run-id", "1"})
		if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
		again: Report
		testing.expect_value(t, execute(reopen, p, context.allocator, &again), 0 if verb == "status" else 1)
		testing.expect(t, again.kind == .View_Report && again.view.has_terminal && again.view.terminal == terminal)
		testing.expect(t, !again.fresh_terminal && !again.cleanup_failed)
	}
}
