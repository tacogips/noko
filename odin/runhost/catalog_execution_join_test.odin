#+build darwin
#+test
package runhost

// Cases where the catalog route meets the window route and the confirmed
// receipt repair (docs/migration/noko-catalog-execution-join.md). Admission,
// runstore, coordinator and receipt code are the production code. Only the
// catalog adapter and the platform are fakes.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "core:sys/posix"
import "core:testing"

@(private = "file")
JOIN_SOURCE :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"go"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
JOIN_OTHER_SOURCE :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"no"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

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
join_start :: proc(t: ^testing.T, root, run_id: string, release_ok: bool, text: string = JOIN_SOURCE) -> (out: Report, ok: bool) {
	source := transmute([]u8)text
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
	device, inode:    u64,
}

@(private = "file")
join_open :: proc(t: ^testing.T, root: string, run_id: u64) -> (d: Join_Dir, ok: bool) {
	root_fd, device, inode, wr := walk_root(root)
	if !testing.expect(t, wr == .None) {return}
	idname := id_hex(run_id)
	name: [18]u8
	copy(name[:2], "h-")
	copy(name[2:], idname[:])
	host_fd, hr := open_named_dir(root_fd, string(name[:]))
	if !testing.expect(t, hr == .None) {
		testing.expect(t, posix.close(posix.FD(root_fd)) == .OK)
		return
	}
	return {root_fd = root_fd, host_fd = host_fd, device = device, inode = inode}, true
}

@(private = "file")
join_close :: proc(t: ^testing.T, d: Join_Dir) {
	testing.expect(t, posix.close(posix.FD(d.host_fd)) == .OK)
	testing.expect(t, posix.close(posix.FD(d.root_fd)) == .OK)
}

@(private = "file")
join_read :: proc(t: ^testing.T, d: Join_Dir, name: string, buf: []u8) -> int {
	fd, n, r := open_private_file(d.host_fd, name, buf, 0, d.device)
	if !testing.expect_value(t, r, st.Reason.None) {return 0}
	testing.expect(t, release_fd({}, fd))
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
	defer join_close(t, d)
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
	defer join_close(t, d)
	other, other_opened := join_open(t, root, 93)
	if !other_opened {return}
	defer join_close(t, other)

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
	join_replace(t, d, "source", transmute([]u8)string(JOIN_OTHER_SOURCE))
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
catalog_busy_cancel_marks_once_and_reopens_fresh :: proc(t: ^testing.T) {
	for handoff in ([]Join_Handoff{.Held, .Release, .Damage}) {
		defer free_all(context.temp_allocator)
		buf: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &buf, "/rh-join-stop-XXXXXX")
		d, opened := join_cancel_open(t, root)
		if !opened {return}
		defer join_close(t, d)
		c := Join_Cancel{t = t, dir = d, handoff = handoff}
		if !join_cancel_hold(&c) {return}
		defer join_cancel_release(&c)
		names := pe_names()
		defer pe_names_release(&names)
		journal := pe_name(&names, root, "/000000000000005b")
		before, snapped := pe_tree(journal)
		if !testing.expect(t, names.ok && snapped) {return}

		req := Request{op = .Cancel, verb = "cancel", root = root, run_id = 91}
		out: Report
		_ = execute(req, join_cancel_platform(&c), context.allocator, &out)
		first_inode := join_cancel_marker_inode(t, d)
		testing.expect(t, bar_index(&c.bar, .After_Dispatch) < 0)
		switch handoff {
		case .Held:
			testing.expect(t, out.kind == .Pending_Cancel && c.waits == 50 && c.token != 0 && !out.cleanup_failed)
			pe_expect_tree(t, before, journal)
			c.waits = 0
			_ = execute(req, join_cancel_platform(&c), context.allocator, &out)
			testing.expect(t, out.kind == .Pending_Cancel && c.waits == 50 && c.token != 0 && !out.cleanup_failed)
			testing.expect_value(t, join_cancel_marker_inode(t, d), first_inode)
			testing.expect(t, bar_index(&c.bar, .After_Dispatch) < 0)
			pe_expect_tree(t, before, journal)
			join_cancel_release(&c)
			out = join_reopen(t, "resume", root, "91", &c.bar)
		case .Release:
			testing.expect(t, c.waits == 1 && c.token == 0)
		case .Damage:
			testing.expect(t, c.waits == 1 && c.token == 0)
			testing.expect(t, out.kind == .Error && report_code(&out) == "corrupt_validate" && !out.cleanup_failed)
			pe_expect_tree(t, before, journal)
			testing.expect_value(t, pe_lookup(posix.FD(d.host_fd), "receipt"), Pe_Lookup.Absent)
			continue
		}
		if !testing.expect(t, out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == .Cancelled && !out.cleanup_failed) {return}
		testing.expect(t, bar_index(&c.bar, .After_Dispatch) < 0)
		receipt: [RECEIPT_BYTES]u8
		testing.expect_value(t, join_read(t, d, "receipt", receipt[:]), RECEIPT_BYTES)
		data, decoded := decode_receipt(receipt[:])
		status := join_reopen(t, "status", root, "91", &c.bar)
		testing.expect(t, decoded && data.run_id == 91 && data.terminal == out.view.terminal)
		testing.expect(t, status.kind == .View_Report && status.view.has_terminal && status.view.terminal == data.terminal)
		testing.expect(t, status.view.revision == data.revision && out.view.revision == data.revision &&
			status.view.digest == data.chain && out.view.digest == data.chain)
	}
}

@(private = "file")
Join_Handoff :: enum {Held, Release, Damage}

@(private = "file")
Join_Cancel :: struct {
	// First member, as required by join_platform's bar_write and bar_hit.
	bar:     Bar_Ctx,
	t:       ^testing.T,
	dir:     Join_Dir,
	owner:   st.Owner,
	token:   u64,
	handoff: Join_Handoff,
	waits:   int,
	probe:   st.Release_Count,
}

@(private = "file")
join_cancel_open :: proc(t: ^testing.T, root: string, text: string = JOIN_SOURCE) -> (Join_Dir, bool) {
	started, ok := join_start(t, root, "91", false, text)
	if !testing.expect(t, ok && started.kind == .Error && report_code(&started) == "catalog_release") {
		return {}, false
	}
	return join_open(t, root, 91)
}

@(private = "file")
join_cancel_hold :: proc(c: ^Join_Cancel) -> bool {
	d := c.dir
	h, summary, read := st.committed(d.root_fd, 91)
	if !testing.expect(c.t, read.reason == .None && h.identity == summary.identity &&
		h.identity.run_id == 91 && summary.terminal.cause == .None) {
		return false
	}
	token, status := st.acquire_existing(&c.owner, d.root_fd, d.device, d.inode)
	if !testing.expect_value(c.t, status.reason, st.Reason.None) {return false}
	c.token = token
	return true
}

@(private = "file")
join_cancel_release :: proc(c: ^Join_Cancel) {
	if c.token != 0 {
		testing.expect_value(c.t, st.close(&c.owner, c.token).reason, st.Reason.None)
		c.token = 0
	}
}

@(private = "file")
join_cancel_platform :: proc(c: ^Join_Cancel) -> Platform {
	p := join_platform(&c.bar)
	p.ctx = c
	p.release_probe = {count = &c.probe}
	p.wait_ms = proc(ctx: rawptr, ms: u64) {
		c := (^Join_Cancel)(ctx)
		testing.expect_value(c.t, ms, 20)
		c.waits += 1
		if c.handoff == .Held || c.token == 0 {return}
		if c.handoff == .Damage {
			binding: [BINDING_BYTES]u8
			testing.expect_value(c.t, join_read(c.t, c.dir, "binding", binding[:]), BINDING_BYTES)
			binding[BINDING_BYTES - 1] ~= 1
			join_replace(c.t, c.dir, "binding", binding[:])
		}
		join_cancel_release(c)
	}
	return p
}

@(private = "file")
join_cancel_marker_inode :: proc(t: ^testing.T, d: Join_Dir) -> u64 {
	fd, n, r := open_private_file(d.host_fd, "cancel", nil, 0, d.device)
	if !testing.expect(t, r == .None && fd >= 0) {return 0}
	_, inode, _, _, _, _, meta_ok := fd_meta(fd)
	testing.expect(t, meta_ok && n == 0 && inode != 0)
	testing.expect(t, posix.close(posix.FD(fd)) == .OK)
	return inode
}

@(private = "file")
Join_Cancel_Damage :: enum {
	Run_ID, Revision, Pin, Missing_Binding, Short_Binding, Binding_Checksum,
	Sequence, Authority, Missing_Instance, Changed_Instance, Source, Foreign_Host,
	Missing_Journal, Source_Close, Binding_Close, Pin_Close, Snapshot_Close, Journal_Close,
	Source_Allocation, Model_Mode, Profile_Mode, Matching_Plan_Pin,
}

@(test)
catalog_busy_cancel_refuses_unverified_targets :: proc(t: ^testing.T) {
	for damage in Join_Cancel_Damage {
		defer free_all(context.temp_allocator)
		buf, foreign_buf: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &buf, "/rh-join-stop-refuse-XXXXXX")
		d, opened := join_cancel_open(t, root)
		if !opened {return}
		defer join_close(t, d)
		c := Join_Cancel{t = t, dir = d}
		if !join_cancel_hold(&c) {return}
		defer join_cancel_release(&c)
		req := Request{op = .Cancel, verb = "cancel", root = root, run_id = 91}

		binding, bad_binding: [BINDING_BYTES]u8
		snapshot, bad_snapshot: [CATALOG_SNAPSHOT_MAX]u8
		testing.expect_value(t, join_read(t, d, "binding", binding[:]), BINDING_BYTES)
		sn := join_read(t, d, SNAPSHOT_FILE_NAME, snapshot[:])
		instance, pr := read_instance_pin(d.host_fd, d.device)
		info, _, _, vr := read_catalog_binding(d.host_fd, d.device, binding[:], &snapshot)
		if !testing.expect(t, pr == .None && vr == .None && info.kind == .Ordinary) {return}

		changed_instance := instance
		expected := "corrupt_validate"
		name: cstring
		original, replacement: []u8
		fault: Fail_Alloc_RH
		a := context.allocator
		other_dir: Join_Dir
		journal :: "000000000000005b"
		host :: "h-000000000000005b"
		switch damage {
		case .Run_ID, .Model_Mode, .Profile_Mode:
			kind := info.kind
			h := info.header
			if damage == .Run_ID {
				h.identity.run_id += 1
			} else {
				kind = .Model if damage == .Model_Mode else .Profile
				coord, decoded := catalog_snapshot_decode(snapshot[:sn])
				if !testing.expect(t, decoded) {return}
				base := policy_digest(info.fingerprint, info.boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms, info.rule)
				policy, built := catalog_policy_digest(kind, coord, h.identity.definition, instance, base)
				if !testing.expect(t, built) {return}
				h.identity.policy = policy
			}
			built: bool
			bad_binding, built = build_binding_catalog(kind, h, info.boot, info.fingerprint)
			if !testing.expect(t, built) {return}
			name, original, replacement = "binding", binding[:], bad_binding[:]
		case .Revision, .Pin, .Matching_Plan_Pin:
			pin := Plan_Pin{info.header.identity.definition, instance}
			if damage == .Revision {pin.revision[0] ~= 1}
			if damage == .Pin {pin.instance[0] ~= 1}
			req.selected = pin
			expected = "identity_mismatch_validate"
		case .Missing_Binding:
			name, original, expected = "binding", binding[:], "missing_read"
		case .Short_Binding:
			name, original, replacement = "binding", binding[:], binding[:BINDING_BYTES - 1]
			expected = "bad_result_read"
		case .Binding_Checksum:
			bad_binding = binding
			bad_binding[BINDING_BYTES - 1] ~= 1
			name, original, replacement = "binding", binding[:], bad_binding[:]
		case .Sequence, .Authority:
			coord, decoded := catalog_snapshot_decode(snapshot[:sn])
			if !testing.expect(t, decoded) {return}
			if damage == .Sequence {coord.sequence += 1} else {coord.authority[0] ~= 1}
			n, encoded := catalog_snapshot_encode(coord, &bad_snapshot)
			if !testing.expect(t, encoded) {return}
			name, original, replacement = "snapshot", snapshot[:sn], bad_snapshot[:n]
			expected = "policy_validate"
		case .Missing_Instance:
			name, original = "instance", instance[:]
		case .Changed_Instance:
			changed_instance[0] ~= 1
			name, original, replacement = "instance", instance[:], changed_instance[:]
			expected = "policy_validate"
		case .Source:
			name, original, replacement = "source", transmute([]u8)string(JOIN_SOURCE), transmute([]u8)string(JOIN_OTHER_SOURCE)
		case .Foreign_Host:
			foreign_root := fixture_store(t, &foreign_buf, "/rh-join-foreign-XXXXXX")
			other_dir, opened = join_cancel_open(t, foreign_root, JOIN_OTHER_SOURCE)
			if !opened {return}
			expected = "identity_mismatch_validate"
		case .Missing_Journal:
			expected = "missing_read"
		case .Source_Close, .Binding_Close, .Pin_Close, .Snapshot_Close, .Journal_Close:
			c.probe.fail_at = int(damage) - int(Join_Cancel_Damage.Source_Close) + 1
			expected = "io_read" if damage == .Journal_Close else "io_validate"
		case .Source_Allocation:
			a = {join_refuse_source_alloc, &fault}
			expected = "limit_validate"
		}

		if name != nil {
			if !testing.expect(t, posix.unlinkat(posix.FD(d.host_fd), name, {}) == .OK) {return}
			if replacement != nil && !testing.expect_value(t, write_immutable(d.host_fd, string(name), replacement, d.device), st.Reason.None) {return}
		}
		root_fd := posix.FD(d.root_fd)
		defer if damage == .Foreign_Host {join_close(t, other_dir)}
		if damage == .Foreign_Host {
			if !testing.expect(t, posix.renameat(root_fd, host, root_fd, "h-original") == .OK &&
				posix.renameat(posix.FD(other_dir.root_fd), host, root_fd, host) == .OK) {return}
		}
		if damage == .Missing_Journal && !testing.expect(t, posix.renameat(root_fd, journal, root_fd, "journal-aside") == .OK) {return}

		before, snapped := pe_tree(root)
		if !testing.expect(t, snapped) {return}
		out: Report
		exit := execute(req, join_cancel_platform(&c), a, &out)
		testing.expectf(t, exit == 1 && out.kind == .Error && report_code(&out) == expected && !out.cleanup_failed,
			"%v: exit %d, report %v %q, cleanup_failed %v", damage, exit, out.kind, report_code(&out), out.cleanup_failed)
		testing.expect(t, c.waits == 0 && c.token != 0 && bar_index(&c.bar, .After_Dispatch) < 0)
		pe_expect_tree(t, before, root)
		if damage == .Source_Allocation {testing.expect(t, fault.fail_at > 0 && fault.live == 0)}
		if c.probe.fail_at != 0 {
			// The failed close consumes its descriptor. Only host and root remain.
			testing.expect_value(t, c.probe.calls, c.probe.fail_at + 2)
		}

		if name != nil {
			if replacement != nil && !testing.expect(t, posix.unlinkat(posix.FD(d.host_fd), name, {}) == .OK) {return}
			if !testing.expect_value(t, write_immutable(d.host_fd, string(name), original, d.device), st.Reason.None) {return}
		}
		if damage == .Foreign_Host {
			if !testing.expect(t, posix.renameat(root_fd, host, posix.FD(other_dir.root_fd), host) == .OK &&
				posix.renameat(root_fd, "h-original", root_fd, host) == .OK) {return}
		}
		if damage == .Missing_Journal && !testing.expect(t, posix.renameat(root_fd, "journal-aside", root_fd, journal) == .OK) {return}
		req.selected = nil
		c.probe = {}
		_ = execute(req, join_cancel_platform(&c), context.allocator, &out)
		testing.expect(t, out.kind == .Pending_Cancel && c.waits == 50 && !out.cleanup_failed)
		_ = join_cancel_marker_inode(t, d)
	}
}

@(private = "file")
join_refuse_source_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	fault := (^Fail_Alloc_RH)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == fr.MAX_INPUT_BYTES {
		fault.fail_at = fault.count + 1
	}
	return fail_alloc_rh(data, mode, size, alignment, old_memory, old_size, loc)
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
