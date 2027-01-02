#+test
#+build darwin
package runhost

// A busy cancellation with a release that does not close. A failed probe places
// no marker and waits for nobody. A failed family handoff keeps the marker and
// reopens nothing. Another owner is held by the test itself.

import fr "../flowrun"
import st "../runstore"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
BC_SCRIPT :: "#!/bin/sh\nexit 1\n"

@(private = "file")
BC_PLAN :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
BC_AGENT_PLAN :: `{"format":"noko-local-v1","id":"agent","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

@(private = "file")
BC_PARENT :: `{"format":"noko-local-v1","id":"parent","entryStepId":"a","nodes":[{"id":"lit","kind":"literal","text":"seed"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"lit"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}}]}`
@(private = "file")
BC_CHILD :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"lit","kind":"literal","text":"child-sink"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"lit"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

@(private = "file")
Bc_Ctx :: struct {
	cap:   Cap2,
	text:  string, // the plan every snapshot returns, or the parent of a family
	lose:  string, // store whose lock is replaced right after creation
	barrier_failed, release_failed: bool,
	count: st.Release_Count,
	// The other owner of the store. lifetime: this context; held says whether
	// it is still open.
	owner:     st.Owner,
	token:     u64,
	root_fd:   i32,
	held:      bool,
	let_go:    bool, // the first wait releases it
	waits:     int,
}

@(private = "file")
bc_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	return cap2_write(&(^Bc_Ctx)(ctx).cap, stream, data)
}

@(private = "file")
bc_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	c := (^Bc_Ctx)(ctx)
	text := BC_CHILD if path == "child" else c.text
	buf, err := make([]u8, len(text), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, text)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private = "file")
bc_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
	c := (^Bc_Ctx)(ctx)
	if point != .After_Create || c.lose == "" {return}
	buf: [posix.PATH_MAX+1]u8
	_, path, valid := fixture_path(buf[:], c.lose, "/owner.lock")
	if !valid || posix.unlink(path) != .OK {
		c.barrier_failed = true
		return
	}
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	c.barrier_failed = fd < 0
	if fd >= 0 {c.barrier_failed = posix.close(fd) != .OK}
}

@(private = "file")
bc_release :: proc(c: ^Bc_Ctx) {
	if !c.held {return}
	c.held = false
	closed := st.close(&c.owner, c.token)
	root_closed := posix.close(posix.FD(c.root_fd))
	c.release_failed = c.release_failed || closed.reason != .None || root_closed != .OK
	c.root_fd, c.token = -1, 0
}

@(private = "file")
bc_wait :: proc(ctx: rawptr, ms: u64) {
	c := (^Bc_Ctx)(ctx)
	c.waits += 1
	if c.let_go {bc_release(c)}
}

@(private = "file")
bc_platform :: proc(c: ^Bc_Ctx) -> Platform {
	return {
		ctx = c, write = bc_write, snapshot = bc_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = bc_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = bc_barrier, release_probe = {count = &c.count},
	}
}

@(private = "file")
bc_hold :: proc(t: ^testing.T, c: ^Bc_Ctx, root: string) -> bool {
	root_fd, device, inode, walked := walk_root(root)
	if !testing.expect_value(t, walked, st.Reason.None) {return false}
	c.owner = {}
	token, status := st.acquire_existing(&c.owner, root_fd, device, inode)
	if !testing.expect(t, token != 0 && status.reason == .None) {
		close_fd(root_fd)
		return false
	}
	c.token, c.root_fd, c.held = token, root_fd, true
	return true
}

@(private = "file")
bc_marker :: proc(t: ^testing.T, root: string, id: u64) -> bool {
	root_fd, device, _, walked := walk_root(root)
	if !testing.expect_value(t, walked, st.Reason.None) {return false}
	defer close_fd(root_fd)
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host, hr := open_named_dir(root_fd, string(name[:]))
	if !testing.expect_value(t, hr, st.Reason.None) {return false}
	defer close_fd(host)
	return marker_present(host, device)
}

@(private = "file")
bc_reset :: proc(c: ^Bc_Ctx, fail_at: int, let_go: bool) {
	c.cap.out_n, c.cap.err_n, c.count, c.waits, c.let_go = 0, 0, {fail_at = fail_at}, 0, let_go
}

@(private)
Fixture_Write_Fault :: enum {None, Write, Partial, Close}

@(private)
Fixture_Write_Audit :: struct {
	fault: Fixture_Write_Fault,
	fd: posix.FD,
	writes, written, closes, parses, executes: int,
}

@(private)
fixture_write_and_close :: proc(fd: posix.FD, data: []u8, audit: ^Fixture_Write_Audit = nil) -> bool {
	fault := Fixture_Write_Fault.None
	if audit != nil {
		fault = audit.fault
		audit.fd = fd
		audit.writes += 1
	}
	wrote := false
	switch fault {
	case .Write:
	case .Partial:
		if len(data) > 1 && write_all_fd(i32(fd), data[:1]) {audit.written = 1}
	case .None, .Close:
		wrote = write_all_fd(i32(fd), data)
		if wrote && audit != nil {audit.written = len(data)}
	}
	closed := posix.close(fd) == .OK
	if audit != nil {audit.closes += 1}
	return wrote && closed && fault != .Close
}

@(private)
fixture_written :: proc(fault: Fixture_Write_Fault, size: int) -> int {
	switch fault {
	case .Write: return 0
	case .Partial: return 1
	case .None, .Close: return size
	}
	return 0
}

@(private)
fixture_write_refusals :: proc(t: ^testing.T, base: string, suffix: string, data: string) {
	buf: [posix.PATH_MAX+1]u8
	_, path, valid := fixture_path(buf[:], base, suffix)
	if !testing.expect(t, valid) {return}
	for fault in ([3]Fixture_Write_Fault{.Write, .Partial, .Close}) {
		fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o700))
		if !testing.expect(t, fd >= 0) {return}
		audit := Fixture_Write_Audit{fault = fault}
		testing.expect(t, !fixture_write_and_close(fd, transmute([]u8)data, &audit))
		testing.expect(t, audit.writes == 1 && audit.closes == 1)
		testing.expect_value(t, audit.written, fixture_written(fault, len(data)))
		testing.expect(t, posix.fcntl(audit.fd, .GETFL) < 0 && posix.errno() == .EBADF)
		testing.expect_value(t, posix.unlink(path), posix.result.OK)
	}
}

// One nonterminal run, run id 5. A grant makes it a version three run that
// binds one launch profile. The lock replacement interrupts it before launch.
@(private = "file")
bc_create :: proc(t: ^testing.T, c: ^Bc_Ctx, root: string, profile: bool, audit: ^Fixture_Write_Audit = nil) -> bool {
	c.text = BC_PLAN
	req: Request
	kind: Parse_Kind
	if profile {
		c.text = BC_AGENT_PLAN
		buf, work_buf, home_buf, agent_buf: [posix.PATH_MAX+1]u8
		base := fixture_store(t, &buf, "/rh-bc-grant-XXXXXX")
		ready := false
		defer if !ready {testing.expect(t, os.remove_all(base) == nil)}
		work, work_c, work_ok := fixture_path(work_buf[:], base, "/work")
		home, home_c, home_ok := fixture_path(home_buf[:], base, "/home")
		agent, agent_c, agent_ok := fixture_path(agent_buf[:], base, "/agent")
		if !testing.expect(t, work_ok && home_ok && agent_ok) {return false}
		for dir in ([2]cstring{work_c, home_c}) {
			if !testing.expect(t, posix.mkdir(dir, transmute(posix.mode_t)u16(0o700)) == .OK) {return false}
		}
		model, configured := fixture_model(t, base)
		if !configured {return false}
		fd := posix.open(agent_c, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o700))
		if !testing.expect(t, fd >= 0) {return false}
		written := fixture_write_and_close(fd, transmute([]u8)string(BC_SCRIPT), audit)
		if !written {
			if audit == nil {testing.expect(t, false, "agent script setup")}
			return false
		}
		argv := [16]string{"--store", root, "--run-id", "5", "--authorize-launch", "--workdir", work,
			"--default-profile", "claude", "--profile", "claude", agent, home, "--grant-model", model, "wf.json"}
		if audit != nil {audit.parses += 1}
		req, kind = parse_request("run", argv[:])
		if !testing.expect_value(t, kind, Parse_Kind.Ok) {return false}
		// Keep the backing paths alive through execute and the receipt check.
		if audit != nil {audit.executes += 1}
		ready = bc_create_receipt(t, c, root, req)
		return ready
	}
	argv := [5]string{"--store", root, "--run-id", "5", "wf.json"}
	req, kind = parse_request("run", argv[:])
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return false}
	return bc_create_receipt(t, c, root, req)
}

@(private = "file")
bc_create_receipt :: proc(t: ^testing.T, c: ^Bc_Ctx, root: string, req: Request) -> bool {
	out, err := new(Report)
	if !testing.expect(t, err == nil && out != nil) {return false}
	defer free(out)
	bc_reset(c, 0, false)
	c.lose, c.barrier_failed = root, false
	defer c.lose = ""
	_ = execute(req, bc_platform(c), context.allocator, out)
	if !testing.expect(t, !c.barrier_failed) {return false}
	receipt, reason := session_read(root, 5)
	return testing.expect(t, reason == .None && receipt.terminal.cause == .None)
}

@(private = "file")
bc_cancel_report :: proc(t: ^testing.T, c: ^Bc_Ctx, root: string, a: mem.Allocator) -> (^Report, bool) {
	if !bc_hold(t, c, root) {return nil, false}
	out, err := new(Report, a)
	if err != nil || out == nil {
		bc_release(c)
		return nil, false
	}
	return out, true
}

@(test)
a_failed_probe_of_a_busy_cancel_places_no_marker :: proc(t: ^testing.T) {
	short_path: [4]u8
	_, _, too_long := fixture_path(short_path[:], "/tmp", "/agent")
	_, _, embedded_nul := fixture_path(short_path[:], "/t", "\x00")
	testing.expect(t, !too_long && !embedded_nul)
	for fault in ([3]Fixture_Write_Fault{.Write, .Partial, .Close}) {
		ctx, err := new(Bc_Ctx)
		if !testing.expect(t, err == nil && ctx != nil) {return}
		defer free(ctx)
		defer {
			bc_release(ctx)
			testing.expect(t, !ctx.release_failed)
		}
		path: [posix.PATH_MAX+1]u8
		root := fixture_store(t, &path, "/rh-bc-write-XXXXXX")
		defer testing.expect(t, os.remove_all(root) == nil)
		audit := Fixture_Write_Audit{fault = fault}
		testing.expect(t, !bc_create(t, ctx, root, true, &audit))
		testing.expect(t, audit.writes == 1 && audit.closes == 1 && audit.parses == 0 && audit.executes == 0)
		testing.expect_value(t, audit.written, fixture_written(fault, len(BC_SCRIPT)))
		testing.expect(t, ctx.lose == "" && !ctx.held && ctx.count.calls == 0)
		testing.expect(t, posix.fcntl(audit.fd, .GETFL) < 0 && posix.errno() == .EBADF)
	}

	for profile in ([2]bool{false, true}) {
		c, err := new(Bc_Ctx)
		if !testing.expect(t, err == nil && c != nil) {return}
		defer free(c)
		defer {
			bc_release(c)
			testing.expect(t, !c.release_failed)
		}
		tmpl: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &tmpl, "/rh-bc-run-XXXXXX")
		if !bc_create(t, c, root, profile) {continue}
		req, kind := parse_request("cancel", {"--store", root, "--run-id", "5"})
		if !testing.expect_value(t, kind, Parse_Kind.Ok) {continue}
		f := Fixture_Alloc{backing = context.allocator, fail_at = 1}
		c.count = {}
		denied, taken := bc_cancel_report(t, c, root, {fixture_allocate, &f})
		testing.expect(t, !taken && denied == nil && !c.held && !c.release_failed && c.count.calls == 0)
		if denied != nil {
			free(denied, {fixture_allocate, &f})
			bc_release(c)
		}
		testing.expect(t, f.calls == 1 && f.live == 0 && f.bad == 0)
		testing.expect_value(t, cr_open_under(root), 0)
		out, ready := bc_cancel_report(t, c, root, context.allocator)
		if !testing.expect(t, ready) {continue}
		defer free(out)
		// The profile lock, when there is one, then the journal probe.
		codes := [2]string{"io_read", ""} if !profile else [2]string{"io_validate", "io_read"}
		for code, i in codes {
			if code == "" {continue}
			bc_reset(c, i + 1, true)
			testing.expect_value(t, execute(req, bc_platform(c), context.allocator, out), 1)
			testing.expect_value(t, report_code(out), code)
			testing.expect_value(t, c.waits, 0)
			// The probe, then the host and the root of the session.
			testing.expect_value(t, c.count.calls, i + 3)
			testing.expect(t, c.held && !bc_marker(t, root, 5))
		}
		// An owner that stays leaves the request pending.
		bc_reset(c, 0, false)
		testing.expect_value(t, execute(req, bc_platform(c), context.allocator, out), 1)
		testing.expect(t, out.kind == .Pending_Cancel && c.waits == 50 && bc_marker(t, root, 5))
		// An owner that goes lets the cancellation settle.
		bc_reset(c, 0, true)
		testing.expect_value(t, execute(req, bc_platform(c), context.allocator, out), 0)
		testing.expect(t, out.kind == .View_Report && !out.cleanup_failed && c.waits == 1)
		receipt, reason := session_read(root, 5)
		testing.expect(t, reason == .None && receipt.terminal.cause == .Cancelled)
	}
}

@(private = "file")
bc_family :: proc(c: ^Bc_Ctx, verb: string, argv: []string) -> int {
	req, kind := parse_family_request(verb, argv)
	if kind != .Ok {return -1}
	return family_execute(req, bc_platform(c), context.allocator)
}

@(test)
a_failed_family_handoff_keeps_the_marker_and_reopens_nothing :: proc(t: ^testing.T) {
	c, err := new(Bc_Ctx)
	if !testing.expect(t, err == nil && c != nil) {return}
	defer free(c)
	defer {
		bc_release(c)
		testing.expect(t, !c.release_failed)
	}
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-bc-fam-XXXXXX")
	c.text, c.lose, c.barrier_failed = BC_PARENT, root, false
	_ = bc_family(c, "run-child", {"--store", root, "--run-id", "5", "parent", "child"})
	c.lose = ""
	if !testing.expect(t, !c.barrier_failed) {return}
	before, reason := family_read(root, 5)
	if !testing.expect(t, reason == .None && before.terminal == .None) || !bc_hold(t, c, root) {return}
	cancel := []string{"--store", root, "--run-id", "5"}

	// The journal probe: no marker and no wait.
	bc_reset(c, 1, true)
	testing.expect_value(t, bc_family(c, "cancel-child", cancel), 1)
	testing.expect(t, strings.contains(string(c.cap.err_buf[:c.cap.err_n]), "io_read"))
	testing.expect(t, c.waits == 0 && c.held && !bc_marker(t, root, 5))

	// The host handoff: the marker is placed and nothing moves.
	bc_reset(c, 2, true)
	testing.expect_value(t, bc_family(c, "cancel-child", cancel), 1)
	testing.expect(t, strings.contains(string(c.cap.err_buf[:c.cap.err_n]), "io_read"))
	testing.expect_value(t, c.cap.out_n, 0)
	testing.expect(t, c.waits == 1 && bc_marker(t, root, 5))
	// Probe, host once, lock and owner root, root.
	testing.expect_value(t, c.count.calls, 5)
	after, ar := family_read(root, 5)
	testing.expect(t, ar == .None && after == before)

	// The kept marker cancels the next clean attempt.
	bc_reset(c, 0, false)
	testing.expect_value(t, bc_family(c, "cancel-child", cancel), 0)
	after, ar = family_read(root, 5)
	testing.expect(t, ar == .None && after.terminal == .Cancelled)

	// An owner that stays leaves the request pending.
	other: [posix.PATH_MAX + 1]u8
	held := fixture_store(t, &other, "/rh-bc-held-XXXXXX")
	c.lose, c.barrier_failed = held, false
	_ = bc_family(c, "run-child", {"--store", held, "--run-id", "5", "parent", "child"})
	c.lose = ""
	if !testing.expect(t, !c.barrier_failed) {return}
	created, read := family_read(held, 5)
	if !testing.expect(t, read == .None && created.terminal == .None) {return}
	if !bc_hold(t, c, held) {return}
	bc_reset(c, 0, false)
	testing.expect_value(t, bc_family(c, "cancel-child", {"--store", held, "--run-id", "5"}), 1)
	testing.expect_value(t, string(c.cap.out_buf[:c.cap.out_n]), "{\"cancel\":\"requested\"}\n")
	testing.expect(t, c.waits == 50 && bc_marker(t, held, 5))
}
