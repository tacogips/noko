#+build darwin
#+test
package runhost

import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

@(private = "file")
NAMED_ENTRY_TOKEN :: "01010101010101010101010101010101/reply/1"

@(private = "file")
NAMED_ENTRY_LITERAL :: `{"format":"noko-plan-1","id":"reply","entryStepId":"s",
	"nodes":[{"id":"n","kind":"literal","text":"雪\n"}],
	"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
NAMED_ENTRY_PASS :: `{"format":"noko-plan-1","id":"reply","entryStepId":"s",
	"nodes":[{"id":"n","kind":"literal","text":"{\"z\":0,\"a\":1}"},{"id":"end","kind":"pass"}],
	"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"end"}],
	"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`

@(private = "file")
NAMED_ENTRY_FAIL :: `{"format":"noko-plan-1","id":"reply","entryStepId":"s",
	"nodes":[{"id":"n","kind":"literal","text":"private seed"},{"id":"end","kind":"fail"}],
	"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"end"}],
	"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`

@(private = "file")
Named_Entry_Fixture :: struct {
	selected: Catalog_Selected,
	begin_status: Catalog_Status,
	begins, revalidations, releases, creates, writes: int,
	cap: Cap2,
	deadline: u64,
	stop: rs.Cause,
	disarmed, write_after_release, fail_cleanup, drop_receipt, dropped, refuse_write: bool,
	receipt_path: cstring,
	close_probe: st.Release_Count,
	id: u64,
	status: Named_Status,
	kind: Named_Value,
	value: [fr.MAX_TEXT_BYTES]u8,
	n: int,
}

@(private = "file")
named_entry_fixture :: proc(t: ^testing.T, root, source: string, f: ^Named_Entry_Fixture) -> (Request, Catalog_Host, bool) {
	req, parsed := parse_request("run", {"--store", root, "--run-id", "77", "--catalog-snapshot", NAMED_ENTRY_TOKEN})
	if !testing.expect_value(t, parsed, Parse_Kind.Ok) {return {}, {}, false}
	bytes := transmute([]u8)source
	ad, code := admit_catalog_source(bytes, {}, false, false, context.allocator)
	if !testing.expect_value(t, code, "") {return {}, {}, false}
	defer admitted_release(&ad)
	f.selected = {req.snapshot, bytes, ad.revision, ad.instance}
	f.deadline = 1000 + req.deadline_ms
	// lifetime: the synchronous entry borrows f through catalog release and write.
	host := Catalog_Host{
		ctx = f,
		begin = proc(ctx: rawptr, selected: ^Catalog_Selected) -> Catalog_Status {
			f := (^Named_Entry_Fixture)(ctx)
			f.begins += 1
			if f.begin_status == .Ok {selected^ = f.selected}
			return f.begin_status
		},
		revalidate = proc(ctx: rawptr) -> Catalog_Status {
			(^Named_Entry_Fixture)(ctx).revalidations += 1
			return .Ok
		},
		release = proc(ctx: rawptr) -> bool {
			(^Named_Entry_Fixture)(ctx).releases += 1
			return true
		},
	}
	return req, host, true
}

@(private = "file")
named_entry_platform :: proc(f: ^Named_Entry_Fixture) -> Platform {
	// lifetime: these synchronous callbacks borrow f through cleanup.
	return {
		ctx = f, arm = fake_arm, wait_ms = fake_wait, boot_uuid = fake_boot,
		release_probe = {count = &f.close_probe},
		write = proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
			return cap2_write(&(^Named_Entry_Fixture)(ctx).cap, stream, data)
		},
		disarm = proc(ctx: rawptr) {
			f := (^Named_Entry_Fixture)(ctx)
			f.disarmed = true
			// Fail a checked release after the owner has closed, or remove
			// the acknowledged receipt before the post-cleanup confirmation.
			if f.fail_cleanup {f.close_probe.fail_at = f.close_probe.calls + 1}
			if f.drop_receipt {f.dropped = posix.unlink(f.receipt_path) == .OK}
		},
		now_ms = proc(ctx: rawptr) -> (u64, bool) {
			f := (^Named_Entry_Fixture)(ctx)
			return f.deadline if f.creates > 0 && f.stop == .Timeout else 1000, true
		},
		signalled = proc(ctx: rawptr) -> bool {
			f := (^Named_Entry_Fixture)(ctx)
			return f.creates > 0 && f.stop == .Cancelled
		},
		barrier = proc(ctx: rawptr, point: Barrier_Point) {
			if point == .After_Create {(^Named_Entry_Fixture)(ctx).creates += 1}
		},
	}
}

@(private = "file")
named_entry_write :: proc(ctx: rawptr, id: u64, status: Named_Status, kind: Named_Value, value: []u8) -> bool {
	f := (^Named_Entry_Fixture)(ctx)
	f.writes += 1
	f.write_after_release = f.disarmed && f.close_probe.calls > 0 && f.releases == 1
	f.id, f.status, f.kind, f.n = id, status, kind, len(value)
	copy(f.value[:], value)
	return !f.refuse_write
}

@(private = "file")
named_entry_journal :: proc(t: ^testing.T, root: string, id: u64, cause: rs.Cause) {
	root_fd, _, _, opened := walk_root(root)
	if !testing.expect_value(t, opened, st.Reason.None) {return}
	defer close_fd(root_fd)
	_, summary, read := st.committed(root_fd, id)
	testing.expect_value(t, read.reason, st.Reason.None)
	testing.expect_value(t, summary.identity.run_id, id)
	testing.expect_value(t, summary.terminal.cause, cause)
}

@(test)
named_entry_delivers_only_confirmed_catalog_terminal :: proc(t: ^testing.T) {
	Case :: struct {
		source: string,
		cause: rs.Cause,
		status: Named_Status,
		kind: Named_Value,
		value: string,
		exit: int,
		keep: bool,
		limit: u32,
	}
	for c in ([?]Case{
		{NAMED_ENTRY_LITERAL, .Succeeded, .Completed, .Text, "雪\n", 0, true, 0},
		{NAMED_ENTRY_PASS, .Succeeded, .Completed, .Object, `{"z":0,"a":1}`, 0, true, 0},
		{NAMED_ENTRY_FAIL, .Failed, .Failed, .Absent, "", 1, true, 0},
		{NAMED_ENTRY_PASS, .Step_Limit, .Failed, .Absent, "", 1, false, 1},
		{NAMED_ENTRY_LITERAL, .Cancelled, .Cancelled, .Absent, "", 130, false, 0},
		{NAMED_ENTRY_LITERAL, .Timeout, .Timed_Out, .Absent, "", 124, false, 0},
	}) {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &buf, "/rh-named-entry-XXXXXX")
		defer testing.expect(t, os.remove_all(root) == nil)
		f := Named_Entry_Fixture{stop = c.cause}
		req, host, ready := named_entry_fixture(t, root, c.source, &f)
		if !ready {return}
		if c.limit != 0 {req.max_steps = c.limit}
		keep := false
		code := named_json_run(req, &host, named_entry_write, &f, &keep, named_entry_platform(&f))
		testing.expect_value(t, code, c.exit)
		testing.expect(t, f.begins == 1 && f.revalidations == 1 && f.releases == 1 && f.creates == 1)
		testing.expect(t, f.writes == 1 && f.write_after_release)
		testing.expect(t, f.id == req.run_id && f.status == c.status && f.kind == c.kind && f.n == len(c.value))
		testing.expect_value(t, string(f.value[:len(c.value)]), c.value)
		testing.expect(t, f.cap.out_n == 0 && f.cap.err_n == 0)
		testing.expect_value(t, keep, c.keep)
		named_entry_journal(t, root, req.run_id, c.cause)
	}
}

@(test)
named_entry_rejects_invalid_host_mode_and_grant_before_selection :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-named-entry-invalid-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	f: Named_Entry_Fixture
	req, host, ready := named_entry_fixture(t, root, NAMED_ENTRY_LITERAL, &f)
	if !ready {return}
	p := named_entry_platform(&f)
	keep := false
	incomplete := host
	incomplete.release = nil
	testing.expect_value(t, named_json_run(req, nil, named_entry_write, &f, &keep, p), 2)
	testing.expect_value(t, named_json_run(req, &incomplete, named_entry_write, &f, &keep, p), 2)
	testing.expect_value(t, named_json_run(req, &host, nil, &f, &keep, p), 2)
	bad := req
	bad.has_snapshot = false
	testing.expect_value(t, named_json_run(bad, &host, named_entry_write, &f, &keep, p), 2)
	bad = req
	bad.native.page = "example.org"
	testing.expect_value(t, named_json_run(bad, &host, named_entry_write, &f, &keep, p), 2)
	bad = req
	bad.profile_mode = true
	testing.expect_value(t, named_json_run(bad, &host, named_entry_write, &f, &keep, p), 2)
	bad = req
	bad.has_grant, bad.grant.executable = true, root
	testing.expect_value(t, named_json_run(bad, &host, named_entry_write, &f, &keep, p), 2)
	bad.grant.working_dir, bad.grant.home = root, root
	// An absolute path that names a directory fails actual executable preflight.
	f.cap.err_n = 0
	testing.expect_value(t, named_json_run(bad, &host, named_entry_write, &f, &keep, p), 1)
	testing.expect_value(t, string(f.cap.err_buf[:f.cap.err_n]), "noko: workflow run: denied\n")
	f.cap.err_n = 0
	f.begin_status = .Conflict
	testing.expect_value(t, named_json_run(req, &host, named_entry_write, &f, &keep, p), 1)
	testing.expect_value(t, string(f.cap.err_buf[:f.cap.err_n]), "noko: workflow run: conflict\n")
	testing.expect(t, f.begins == 1 && f.revalidations == 0 && f.releases == 0 && f.creates == 0)
	testing.expect(t, f.writes == 0 && f.cap.out_n == 0 && !keep)
}

@(test)
named_entry_withholds_on_release_or_receipt_failure :: proc(t: ^testing.T) {
	Case :: struct {drop: bool, stop, terminal: rs.Cause, exit: int}
	for c in ([?]Case{
		{false, .None, .Succeeded, 1},
		{false, .Cancelled, .Cancelled, 130},
		{true, .None, .Succeeded, 1},
	}) {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &buf, "/rh-named-entry-unavailable-XXXXXX")
		defer testing.expect(t, os.remove_all(root) == nil)
		path: [posix.PATH_MAX + 1]u8
		receipt := fmt.bprintf(path[:len(path)-1], "%s/h-000000000000004d/receipt", root)
		if !testing.expect(t, len(receipt) == len(root) + len("/h-000000000000004d/receipt")) {return}
		f := Named_Entry_Fixture{
			drop_receipt = c.drop, fail_cleanup = !c.drop, receipt_path = cstring(raw_data(path[:])),
			stop = c.stop,
		}
		req, host, ready := named_entry_fixture(t, root, NAMED_ENTRY_LITERAL, &f)
		if !ready {return}
		keep := false
		code := named_json_run(req, &host, named_entry_write, &f, &keep, named_entry_platform(&f))
		testing.expect_value(t, code, c.exit)
		testing.expect(t, f.begins == 1 && f.creates == 1 && f.releases == 1 && f.disarmed)
		testing.expect_value(t, f.dropped, c.drop)
		testing.expect(t, f.writes == 0 && f.cap.out_n == 0)
		testing.expect_value(t, keep, c.drop)
		testing.expect_value(t, string(f.cap.err_buf[:f.cap.err_n]),
			"noko: run: result unavailable\n" if c.drop else "noko: workflow run: cleanup_failed\n")
		named_entry_journal(t, root, req.run_id, c.terminal)
	}
}

@(test)
named_entry_reports_unavailable_and_safe_errors_on_stderr :: proc(t: ^testing.T) {
	f: Named_Entry_Fixture
	p := named_entry_platform(&f)
	out := Report{kind = .Structural_Report, verb = "run", op = .Run}
	out.code_len = copy(out.code[:], "corrupt_validate")
	capture: Named_Commit
	testing.expect_value(t, named_json_deliver({}, &out, &capture, 1, p, named_entry_write, &f), 1)
	testing.expect_value(t, string(f.cap.err_buf[:f.cap.err_n]), "noko: workflow run: corrupt_validate\n")
	f.cap.err_n = 0
	report_error(&out, "unknown_commit")
	out.has_unknown, out.unknown_id, out.unknown_prop_rev = true, 77, 3
	testing.expect_value(t, named_json_deliver({}, &out, &capture, 1, p, named_entry_write, &f), 1)
	testing.expect_value(t, string(f.cap.err_buf[:f.cap.err_n]), "noko: workflow run: unknown_commit id=77 previous=none proposed=3:" +
		"0000000000000000000000000000000000000000000000000000000000000000\n")
	for cause in ([?]rs.Cause{.None, .Ambiguous, .Internal}) {
		f.cap.err_n = 0
		out = {kind = .View_Report, verb = "run", op = .Run}
		out.view.has_terminal = cause != .None
		out.view.terminal.cause = cause
		testing.expect_value(t, named_json_deliver({}, &out, &capture, exit_for_report(&out), p, named_entry_write, &f), 1)
		testing.expect_value(t, string(f.cap.err_buf[:f.cap.err_n]), "noko: run: result unavailable\n")
	}
	testing.expect(t, f.writes == 0 && f.cap.out_n == 0)
}

@(test)
named_entry_writer_false_does_not_retry_or_replace_outcome :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-named-entry-writer-false-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	f := Named_Entry_Fixture{stop = .Timeout, refuse_write = true}
	req, host, ready := named_entry_fixture(t, root, NAMED_ENTRY_LITERAL, &f)
	if !ready {return}
	keep := false
	testing.expect_value(t, named_json_run(req, &host, named_entry_write, &f, &keep, named_entry_platform(&f)), 1)
	testing.expect(t, f.begins == 1 && f.creates == 1 && f.releases == 1)
	testing.expect(t, f.writes == 1 && f.write_after_release && f.status == .Timed_Out && f.kind == .Absent)
	testing.expect(t, f.cap.out_n == 0 && f.cap.err_n == 0 && !keep)
	named_entry_journal(t, root, req.run_id, .Timeout)
}

@(private = "file")
Named_Entry_Pipe :: struct {
	fd: posix.FD,
	calls: int,
	exact, broken: bool,
}

@(test)
named_entry_public_closed_pipe_leaves_completed_run :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-named-entry-closed-pipe-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	f: Named_Entry_Fixture
	req, host, ready := named_entry_fixture(t, root, NAMED_ENTRY_LITERAL, &f)
	if !ready {return}
	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK) {return}
	defer testing.expect(t, posix.close(ends[1]) == .OK)
	if !testing.expect(t, posix.close(ends[0]) == .OK) {return}
	// A private destination with its reader closed exercises the same SIGPIPE
	// boundary as a closed stdout without changing the test runner's stdout.
	pipe := Named_Entry_Pipe{fd = ends[1]}
	write: Named_Write = proc(ctx: rawptr, id: u64, status: Named_Status, kind: Named_Value, value: []u8) -> bool {
		p := (^Named_Entry_Pipe)(ctx)
		p.calls += 1
		p.exact = id == 77 && status == .Completed && kind == .Text && string(value) == "雪\n"
		n := posix.write(p.fd, raw_data(value), len(value))
		p.broken = n < 0 && posix.errno() == .EPIPE
		return n == len(value)
	}
	keep := false
	testing.expect_value(t, named_json_main(req, &host, write, &pipe, &keep), 1)
	testing.expect(t, pipe.calls == 1 && pipe.exact && pipe.broken && keep)
	testing.expect(t, f.begins == 1 && f.revalidations == 1 && f.releases == 1)
	named_entry_journal(t, root, req.run_id, .Succeeded)
}
