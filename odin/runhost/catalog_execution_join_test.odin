#+build darwin
#+test
package runhost

// Cases where the catalog route meets the window route and the confirmed
// receipt repair (docs/migration/noko-catalog-execution-join.md). Admission,
// runstore, coordinator and receipt code are the production code. Only the
// catalog adapter and the platform are fakes.

import "core:sys/posix"
import "core:testing"
import rs "../runstate"

@(private = "file")
JOIN_SOURCE :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"go"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
JOIN_TOKEN :: "01010101010101010101010101010101/t/3"

@(private = "file")
Join_Cat :: struct {
	selected:   Catalog_Selected,
	release_ok: bool,
	begins:     int,
	releases:   int,
}

@(private = "file")
join_begin :: proc(ctx: rawptr, out: ^Catalog_Selected) -> Catalog_Status {
	f := cast(^Join_Cat)ctx
	f.begins += 1
	out^ = f.selected
	return .Ok
}

@(private = "file")
join_revalidate :: proc(ctx: rawptr) -> Catalog_Status {
	return .Ok
}

@(private = "file")
join_release :: proc(ctx: rawptr) -> bool {
	f := cast(^Join_Cat)ctx
	f.releases += 1
	return f.release_ok
}

// The original file is never readable through this platform.
@(private = "file")
join_platform :: proc(bp: ^Bar_Ctx) -> Platform {
	return {
		ctx = bp, write = bar_write, snapshot = fake_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = bar_hit,
	}
}

@(private = "file")
join_start :: proc(t: ^testing.T, root, run_id: string, release_ok: bool) -> (out: Report, ok: bool) {
	source := transmute([]u8)string(JOIN_SOURCE)
	ad, code := admit_source_inputs(source, {}, false, context.allocator)
	if !testing.expect_value(t, code, "") {return}
	defer admitted_release(&ad)
	f := Join_Cat{release_ok = release_ok}
	f.selected = {source = source, revision = ad.revision, instance = ad.instance}
	for i in 0 ..< 16 {f.selected.coord.authority[i] = 1}
	f.selected.coord.id = "t"
	f.selected.coord.sequence = 3
	req, kind := parse_request("run", {"--store", root, "--run-id", run_id, "--catalog-snapshot", JOIN_TOKEN})
	if !testing.expect(t, kind == .Ok) {return}
	host := Catalog_Host{ctx = &f, begin = join_begin, revalidate = join_revalidate, release = join_release}
	bp: Bar_Ctx
	_ = execute_catalog(req, &host, join_platform(&bp), context.allocator, &out)
	return out, testing.expect(t, f.begins == 1 && f.releases == 1)
}

// No adapter exists on this path, so the catalog is unavailable by construction.
@(private = "file")
join_reopen :: proc(t: ^testing.T, verb, root, run_id: string, bp: ^Bar_Ctx) -> (out: Report) {
	req, kind := parse_request(verb, {"--store", root, "--run-id", run_id})
	if !testing.expect(t, kind == .Ok) {return}
	_ = execute(req, join_platform(bp), context.allocator, &out)
	return
}

@(private = "file")
Join_Dir :: struct {
	root_fd, host_fd: i32,
	device:           u64,
}

@(private = "file")
join_open :: proc(t: ^testing.T, root: string, run_id: u64) -> (d: Join_Dir, ok: bool) {
	root_fd, device, _, wr := walk_root(root)
	if !testing.expect(t, wr == .None) {return}
	idname := id_hex(run_id)
	name: [18]u8
	copy(name[:2], "h-")
	copy(name[2:], idname[:])
	host_fd, hr := open_named_dir(root_fd, string(name[:]))
	if !testing.expect(t, hr == .None) {
		close_fd(root_fd)
		return
	}
	return {root_fd = root_fd, host_fd = host_fd, device = device}, true
}

@(private = "file")
join_close :: proc(d: Join_Dir) {
	close_fd(d.host_fd)
	close_fd(d.root_fd)
}

@(private = "file")
join_read :: proc(t: ^testing.T, d: Join_Dir, name: string, buf: []u8) -> int {
	n, r := read_private_file(d.host_fd, name, buf, 0, d.device)
	testing.expect(t, r == .None)
	return n
}

@(private = "file")
join_replace :: proc(t: ^testing.T, d: Join_Dir, name: cstring, bytes: []u8) {
	testing.expect(t, posix.unlinkat(posix.FD(d.host_fd), name, {}) == .OK)
	testing.expect(t, write_immutable(d.host_fd, string(name), bytes, d.device) == .None)
}

@(test)
catalog_join_resume_uses_the_committed_snapshot_once :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-join-XXXXXX")
	// A failed release leaves a committed run with no receipt and no launch.
	started, ok := join_start(t, root, "91", false)
	if !ok {return}
	testing.expect(t, started.kind == .Error && report_code(&started) == "catalog_release")

	bp: Bar_Ctx
	first := join_reopen(t, "resume", root, "91", &bp)
	if !testing.expect(t, first.kind == .View_Report && first.view.has_terminal && first.view.terminal.cause == .Succeeded) {return}
	testing.expect(t, first.view.has_snapshot)

	d, opened := join_open(t, root, 91)
	if !opened {return}
	defer join_close(d)
	binding: [BINDING_BYTES]u8
	testing.expect_value(t, join_read(t, d, "binding", binding[:]), BINDING_BYTES)
	receipt: [RECEIPT_BYTES]u8
	testing.expect_value(t, join_read(t, d, "receipt", receipt[:]), RECEIPT_BYTES)
	data, decoded := decode_receipt(receipt[:])
	testing.expect(t, decoded && data.run_id == 91 && data.binding == binding)
	testing.expect(t, data.revision == first.view.revision && data.chain == first.view.digest && data.terminal == first.view.terminal)

	again_bp: Bar_Ctx
	again := join_reopen(t, "resume", root, "91", &again_bp)
	testing.expect(t, again.kind == .View_Report && again.view.revision == first.view.revision && again.view.digest == first.view.digest)
	testing.expect(t, bar_index(&again_bp, .After_Dispatch) < 0)
	after: [RECEIPT_BYTES]u8
	join_read(t, d, "receipt", after[:])
	testing.expect(t, after == receipt)
}

@(test)
catalog_join_substitutions_are_refused_without_effects :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-join-XXXXXX")
	one, ok1 := join_start(t, root, "92", true)
	two, ok2 := join_start(t, root, "93", true)
	if !ok1 || !ok2 {return}
	testing.expect(t, one.kind == .View_Report && two.kind == .View_Report)
	d, opened := join_open(t, root, 92)
	if !opened {return}
	defer join_close(d)
	other, other_opened := join_open(t, root, 93)
	if !other_opened {return}
	defer join_close(other)

	receipt, stranger, seen: [RECEIPT_BYTES]u8
	join_read(t, d, "receipt", receipt[:])
	join_read(t, other, "receipt", stranger[:])
	bp: Bar_Ctx

	// Identical source at another sequence is still another workflow.
	snap, moved: [CATALOG_SNAPSHOT_MAX]u8
	sn := join_read(t, d, SNAPSHOT_FILE_NAME, snap[:])
	coord, cok := catalog_snapshot_decode(snap[:sn])
	if !testing.expect(t, cok) {return}
	coord.sequence += 1
	mn, mok := catalog_snapshot_encode(coord, &moved)
	testing.expect(t, mok)
	join_replace(t, d, SNAPSHOT_FILE_NAME, moved[:mn])
	out := join_reopen(t, "resume", root, "92", &bp)
	testing.expect(t, out.kind == .Error && report_code(&out) == "policy_validate")
	join_read(t, d, "receipt", seen[:])
	testing.expect(t, seen == receipt)
	join_replace(t, d, SNAPSHOT_FILE_NAME, snap[:sn])

	// Changed frozen source. No summary is disclosed.
	source := string(JOIN_SOURCE)
	changed := `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"no"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	join_replace(t, d, "source", transmute([]u8)changed)
	out = join_reopen(t, "resume", root, "92", &bp)
	testing.expect(t, out.kind == .Error && report_code(&out) == "corrupt_validate")
	join_read(t, d, "receipt", seen[:])
	testing.expect(t, seen == receipt)
	join_replace(t, d, "source", transmute([]u8)source)

	// Another run's valid receipt is neither accepted nor overwritten.
	join_replace(t, d, "receipt", stranger[:])
	out = join_reopen(t, "resume", root, "92", &bp)
	testing.expect(t, out.kind == .Error)
	join_read(t, d, "receipt", seen[:])
	testing.expect(t, seen == stranger)
	join_replace(t, d, "receipt", receipt[:])

	// The window route cannot take over a catalog run.
	req, kind := parse_request("resume", {"--store", root, "--run-id", "92", "--durable-window"})
	testing.expect(t, kind == .Ok && req.durable_window)
	out = {}
	_ = execute(req, join_platform(&bp), context.allocator, &out)
	testing.expect(t, out.kind == .Error && report_code(&out) == "policy_validate")
	join_read(t, d, "receipt", seen[:])
	testing.expect(t, seen == receipt)

	testing.expect(t, bar_index(&bp, .After_Dispatch) < 0)
	status := join_reopen(t, "status", root, "92", &bp)
	testing.expect(t, status.kind == .View_Report && status.view.revision == one.view.revision && status.view.digest == one.view.digest)
}

@(test)
catalog_join_window_and_catalog_are_exclusive :: proc(t: ^testing.T) {
	refused := [?]struct {verb: string, tail: []string}{
		{"run", {"--store", "/tmp/store-x", "--run-id", "9", "--durable-window", "--catalog-snapshot", JOIN_TOKEN}},
		{"resume", {"--store", "/tmp/store-x", "--run-id", "9", "--durable-window", "--param", "p=v"}},
		{"resume", {"--store", "/tmp/store-x", "--run-id", "9", "--durable-window", "--allow-dependency", "db"}},
	}
	for c in refused {
		_, kind := parse_request(c.verb, c.tail)
		testing.expect_value(t, kind, Parse_Kind.Usage)
	}
	req, kind := parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--catalog-snapshot", JOIN_TOKEN})
	testing.expect(t, kind == .Ok && validate_request(req))
	req.durable_window = true
	testing.expect(t, !validate_request(req))
	f: Join_Cat
	host := Catalog_Host{ctx = &f, begin = join_begin, revalidate = join_revalidate, release = join_release}
	bp: Bar_Ctx
	out: Report
	testing.expect_value(t, execute_catalog(req, &host, join_platform(&bp), context.allocator, &out), 2)
	testing.expect(t, f.begins == 0 && f.releases == 0 && bp.n == 0)
	resumed, rkind := parse_request("resume", {"--store", "/tmp/store-x", "--run-id", "9", "--param", "p=v"})
	testing.expect(t, rkind == .Ok && validate_request(resumed))
	resumed.durable_window = true
	testing.expect(t, !validate_request(resumed))
}

@(test)
catalog_join_receipt_codec_accepts_each_mode_only :: proc(t: ^testing.T) {
	plain := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 10, start_ms = 100, deadline_ms = 1000}
	watched := plain
	watched.stall_ms = 50
	watched.monitored = true
	boot := [16]u8{0 = 1}
	fp := [32]u8{0 = 4}

	// The builders return (bytes, ok). Only the magic and header differ.
	accepted :: proc(t: ^testing.T, binding: [BINDING_BYTES]u8, built: bool, want: bool, loc := #caller_location) {
		testing.expect(t, built, loc = loc)
		v := Receipt_Data{binding = binding, revision = 1, run_id = 7, chain = {0 = 3}}
		bytes, ok := encode_receipt(v)
		testing.expect_value(t, ok, want, loc = loc)
		if !ok {return}
		got, dok := decode_receipt(bytes[:])
		testing.expect(t, dok && got == v, loc = loc)
		_, short := decode_receipt(bytes[:len(bytes) - 1])
		long: [RECEIPT_BYTES + 1]u8
		copy(long[:], bytes[:])
		_, trailing := decode_receipt(long[:])
		testing.expect(t, !short && !trailing, loc = loc)
	}

	b, ok := build_binding(plain, boot, fp)
	accepted(t, b, ok, true)
	b, ok = build_window_binding(plain, boot, fp)
	accepted(t, b, ok, true)
	b, ok = build_binding_review(plain, boot, fp)
	accepted(t, b, ok, true)
	b, ok = build_binding_v4(watched, boot, fp)
	accepted(t, b, ok, true)
	for kind in ([]Binding_Kind{.Ordinary, .Model, .Profile}) {
		b, ok = build_binding_catalog(kind, plain, boot, fp)
		accepted(t, b, ok, true)
		_, _, _, catalog := decode_binding_catalog(b[:])
		_, _, _, legacy := decode_binding(b[:])
		testing.expect(t, catalog && !legacy)
		padded: [BINDING_BYTES + 1]u8
		copy(padded[:], b[:])
		_, _, _, oversize := decode_binding_catalog(padded[:])
		testing.expect(t, !oversize)
		bad := b
		bad[BINDING_BYTES - 1] ~= 1
		accepted(t, bad, true, false)
		b, ok = build_binding_catalog(kind, watched, boot, fp)
		accepted(t, b, ok, false)
	}

	// Monitored header and magic must agree.
	b, ok = build_binding(watched, boot, fp)
	accepted(t, b, ok, false)
	b, ok = build_window_binding(watched, boot, fp)
	accepted(t, b, ok, false)
	b, ok = build_binding_review(watched, boot, fp)
	accepted(t, b, ok, false)
	b, ok = build_binding_v4(plain, boot, fp)
	accepted(t, b, ok, false)

	b, ok = build_binding(plain, boot, fp)
	_, _, _, crossed := decode_binding_catalog(b[:])
	_, _, _, short := decode_binding_catalog(b[:BINDING_BYTES - 1])
	testing.expect(t, ok && !crossed && !short)
	unknown, built := build_binding_magic("NOKOCAT9", plain, boot, fp)
	accepted(t, unknown, built, false)
}
