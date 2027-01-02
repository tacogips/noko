#+build darwin
#+test
package runhost

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import fp "../flowplan"

@(private = "file")
NATIVE_LITERAL_TEST_SOURCE :: `{"format":"noko-plan-2","id":"literal-test","entryStepId":"s",
"nodes":[{"id":"seed","kind":"literal","text":"ready"},{"id":"read","kind":"native","native":{"op":"public.page","url":"https://example.org/"}},{"id":"end","kind":"literal","text":"雪  \n"}],
"steps":[{"id":"s","nodeId":"seed"},{"id":"r","nodeId":"read"},{"id":"e","nodeId":"end"}],
"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"r"}},{"fromStepId":"r","target":{"kind":"local","toStepId":"e"}}]}`

@(private = "file")
NATIVE_LITERAL_TEST_TEXT :: "雪  \n"
@(private = "file")
NATIVE_LITERAL_TEST_RUN :: 21

// Produce the real private native binding, receipt, journal and intermediate
// result by running the public catalog entry with a local adapter.
@(private = "file")
native_result_fixture :: proc(t: ^testing.T, root: string, receipt: ^Receipt_Data, intermediate: ^[66]u8) -> bool {
	req, parsed := parse_request("run", {"--store", root, "--run-id", "21",
		"--catalog-snapshot", "01010101010101010101010101010101/literal-test/1",
		"--public-page", "example.org", "--authorize-launch"})
	if !testing.expect_value(t, parsed, Parse_Kind.Ok) {return false}
	source := transmute([]u8)string(NATIVE_LITERAL_TEST_SOURCE)
	ad, code := admit_catalog_source(source, {}, false, true, context.allocator)
	defer admitted_release(&ad)
	if !testing.expect_value(t, code, "") {return false}
	selected := Catalog_Selected{coord = req.snapshot, source = source, revision = ad.revision, instance = ad.instance}
	// lifetime: execute_catalog releases the local selection and joins its worker before returning.
	host := Catalog_Host{
		ctx = &selected,
		begin = proc(ctx: rawptr, out: ^Catalog_Selected) -> Catalog_Status {
			out^ = (^Catalog_Selected)(ctx)^
			return .Ok
		},
		revalidate = proc(_: rawptr) -> Catalog_Status {return .Ok},
		release = proc(_: rawptr) -> bool {return true},
	}
	bar: Bar_Ctx
	platform := Platform{ctx = &bar, write = bar_write, snapshot = fake_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		public_native = {
			version = fp.PUBLIC_NATIVE_VERSION,
			identity = proc(_: rawptr, _: fp.Native_Op, _: fp.Native_View) -> ([32]u8, bool) {return [32]u8{0 = 1}, true},
			run = proc(_: rawptr, d: ^Native_Dispatch, out: []u8, _: mem.Allocator) -> (int, Native_Result) {
				if d.op != .Public_Page || !d.live(d.live_ctx) {return 0, .Refused}
				return copy(out, "offline intermediate"), .Ok
			},
			cancel = proc(_: rawptr, _: ^Native_Cancel) {},
		},
	}
	out: Report
	exit := execute_catalog(req, &host, platform, context.allocator, &out)
	if !testing.expectf(t, exit == 0 && out.kind == .View_Report && out.view.terminal.cause == .Succeeded &&
		out.view.receipt_count == 3, "fixture exit %d, code %s", exit, report_code(&out)) {return false}
	got, reason := session_read_observed(root, NATIVE_LITERAL_TEST_RUN, nil, nil, allow_catalog = true)
	if !testing.expect(t, reason == .None && catalog_native_binding(got.binding[:])) {return false}
	receipt^ = got
	middle := out.view.receipts[1]
	intermediate^ = result_name({identity = out.view.identity, ticket = middle.ticket, attempt = middle.attempt}, middle.output)
	return true
}

@(private = "file")
Native_Result_Capture :: struct {
	calls: int,
	exact: bool,
}

@(private = "file")
capture_native_result :: proc(ctx: rawptr, bytes: []u8) -> bool {
	c := (^Native_Result_Capture)(ctx)
	c.calls += 1
	c.exact = string(bytes) == NATIVE_LITERAL_TEST_TEXT
	return true
}

@(private = "file")
Native_Result_Entry :: struct {
	path, content: [32]u8,
	inode: u128,
	mode: os.Permissions,
	kind: os.File_Type,
}

// A bounded snapshot of fixture names, file identities, permissions and bytes.
@(private = "file")
native_result_inventory :: proc(root: string) -> (entries: [16]Native_Result_Entry, ok: bool) {
	tree := os.walker_create(root)
	defer os.walker_destroy(&tree)
	n := 0
	for info in os.walker_walk(&tree) {
		if n == len(entries) {return {}, false}
		entry := Native_Result_Entry{path = sha256(transmute([]u8)info.fullpath),
			inode = info.inode, mode = info.mode, kind = info.type}
		if info.type == .Regular {
			data, err := os.read_entire_file(info.fullpath, context.allocator)
			if err != nil {return {}, false}
			entry.content = sha256(data)
			delete(data)
		}
		entries[n] = entry
		n += 1
	}
	if _, err := os.walker_error(&tree); err != nil {return {}, false}
	slice.sort_by(entries[:n], proc(a, b: Native_Result_Entry) -> bool {
		left, right := a.path, b.path
		return mem.compare(left[:], right[:]) < 0
	})
	return entries, n > 0
}

@(test)
native_catalog_literal_requires_cli_and_balances_failures :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-result-catalog-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	confirmed: Receipt_Data
	intermediate: [66]u8
	if !native_result_fixture(t, root, &confirmed, &intermediate) {return}
	before, captured := native_result_inventory(root)
	if !testing.expect(t, captured) {return}
	id := u64(NATIVE_LITERAL_TEST_RUN)
	w: Native_Result_Capture
	testing.expect_value(t, root_result_export(root, id, capture_native_result, &w, context.allocator), Result_Outcome.Unavailable)
	testing.expect_value(t, root_result_export_confirmed(root, id, confirmed, capture_native_result, &w, context.allocator), Result_Outcome.Unavailable)
	testing.expect_value(t, w.calls, 0)

	fault: Fail_Alloc_RH
	probe: Result_Probe
	// lifetime: the synchronous export borrows the capture, allocator and probe.
	a := mem.Allocator{procedure = fail_alloc_rh, data = &fault}
	out := root_result_emit(root, id, nil, capture_native_result, &w, a, {probe = &probe}, true)
	if !testing.expect(t, out == .Written && w.calls == 1 && w.exact) {return}
	testing.expect(t, probe.reads == 2 && probe.pinned == 2 && probe.peak == 2 && probe.released == 2)
	testing.expect_value(t, fault.live, 0)
	allocations := fault.count
	for i in 1 ..= allocations {
		w, probe, fault = {}, {}, {fail_at = i}
		out = root_result_emit(root, id, nil, capture_native_result, &w, a, {probe = &probe}, true)
		testing.expectf(t, out == .Unavailable && w.calls == 0 && fault.live == 0 && probe.pinned == probe.released,
			"allocation %d: outcome %v, writes %d, live allocations %d, pins %v", i, out, w.calls, fault.live, probe)
	}
	for pin in 1 ..= 2 {
		w, probe = {}, {deny_at = pin}
		out = root_result_emit(root, id, nil, capture_native_result, &w, context.allocator, {probe = &probe}, true)
		testing.expect(t, out == .Unavailable && w.calls == 0 && probe.pinned == pin - 1 && probe.released == probe.pinned)
	}
	w = {}
	testing.expect_value(t, root_result_emit(root, id, nil, capture_native_result, &w, context.allocator,
		allow_native_literal = true), Result_Outcome.Written)
	testing.expect(t, w.calls == 1 && w.exact)
	after, unchanged := native_result_inventory(root)
	testing.expect(t, unchanged && before == after, "exports kept the fixture inventory intact")
}

@(private = "file")
Native_Result_Edit :: struct {
	from, to: cstring,
	root: string,
	mode: Native_Result_Edit_Mode,
	probe: ^Result_Probe,
	changed, inventoried: bool,
	damaged: [16]Native_Result_Entry,
	live, calls: int,
}

@(private = "file")
Native_Result_Edit_Mode :: enum {Replace, Unlink, Rewrite}

@(private = "file")
edit_native_result :: proc(ctx: rawptr) {
	edit := (^Native_Result_Edit)(ctx)
	edit.calls += 1
	edit.live = edit.probe.pinned - edit.probe.released
	switch edit.mode {
	case .Replace: edit.changed = posix.rename(edit.from, edit.to) == 0
	case .Unlink: edit.changed = posix.unlink(edit.to) == .OK
	case .Rewrite:
		fd := posix.open(edit.to, {.WRONLY})
		if fd < 0 {return}
		byte := u8('!')
		written := posix.write(fd, &byte, 1)
		closed := posix.close(fd)
		edit.changed = written == 1 && closed == .OK
	}
	edit.damaged, edit.inventoried = native_result_inventory(edit.root)
}

@(test)
native_catalog_literal_denies_after_stage_edits :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-result-edit-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	confirmed: Receipt_Data
	blob: [66]u8
	if !native_result_fixture(t, root, &confirmed, &blob) {return}
	for row in ([?]struct{name: string, mode: Native_Result_Edit_Mode}{
		{"snapshot", .Replace}, {"source", .Replace}, {"instance", .Replace},
		{"binding", .Replace}, {"receipt", .Replace}, {string(blob[:]), .Replace},
		{"journal", .Unlink}, {"snapshot", .Rewrite}, {string(blob[:]), .Rewrite},
	}) {
		dir := "0000000000000015" if row.name == "journal" else "h-0000000000000015"
		to := fmt.ctprintf("%s/%s/%s", root, dir, row.name)
		from := fmt.ctprintf("%s/replacement", root)
		if !testing.expect(t, to != nil && from != nil) {return}
		data, err := os.read_entire_file(string(to), context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(data)
		private := os.Permissions{.Read_User, .Write_User}
		if !testing.expect(t, os.write_entire_file(string(from), data, private) == nil) {return}
		before, replacement, landed: posix.stat_t
		if !testing.expect(t, posix.stat(to, &before) == .OK && posix.stat(from, &replacement) == .OK &&
			before.st_ino != replacement.st_ino) {return}
		probe: Result_Probe
		// lifetime: the hook borrows paths and counters until the export returns.
		edit := Native_Result_Edit{from = from, to = to, root = root, probe = &probe, mode = row.mode}
		w: Native_Result_Capture
		out := root_result_emit(root, NATIVE_LITERAL_TEST_RUN, nil, capture_native_result, &w,
			context.allocator, {after_stage = edit_native_result, ctx = &edit, probe = &probe}, true)
		testing.expectf(t, edit.changed && edit.calls == 1 && edit.live == 2 &&
			probe.pinned == probe.released && out == .Unavailable && w.calls == 0, "late %v of %s", row.mode, row.name)
		after, captured := native_result_inventory(root)
		testing.expect(t, edit.inventoried && captured && after == edit.damaged, "refusal preserved the edited inventory")
		if edit.mode == .Replace {
			testing.expect(t, posix.stat(to, &landed) == .OK && landed.st_ino == replacement.st_ino)
		} else {
			testing.expect(t, os.remove(string(from)) == nil)
		}
		if !testing.expect(t, os.write_entire_file(string(to), data, private) == nil) {return}
		w = {}
		testing.expect_value(t, root_result_emit(root, NATIVE_LITERAL_TEST_RUN, nil, capture_native_result, &w,
			context.allocator, allow_native_literal = true), Result_Outcome.Written)
		testing.expect(t, w.calls == 1 && w.exact)
	}
}
