#+test
#+build darwin
package runhost

// A busy cancellation with a release that does not close. A failed probe places
// no marker and waits for nobody. A failed family handoff keeps the marker and
// reopens nothing. Another owner is held by the test itself.

import fr "../flowrun"
import st "../runstore"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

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
	path := strings.clone_to_cstring(fmt.tprintf("%s/owner.lock", c.lose), context.temp_allocator)
	_ = posix.unlink(path)
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd >= 0 {posix.close(fd)}
}

@(private = "file")
bc_release :: proc(c: ^Bc_Ctx) {
	if !c.held {return}
	c.held = false
	_ = st.close(&c.owner, c.token)
	close_fd(c.root_fd)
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
	if !testing.expect_value(t, status.reason, st.Reason.None) {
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

// One nonterminal run, run id 5. A grant makes it a version three run that
// binds one launch profile; no child is ever started.
@(private = "file")
bc_create :: proc(t: ^testing.T, c: ^Bc_Ctx, root: string, profile: bool) -> bool {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "--store", root, "--run-id", "5")
	c.text = BC_PLAN
	if profile {
		c.text = BC_AGENT_PLAN
		buf: [posix.PATH_MAX + 1]u8
		base := fixture_store(t, &buf, "/rh-bc-grant-XXXXXX")
		work := fmt.aprintf("%s/work", base, allocator = context.temp_allocator)
		home := fmt.aprintf("%s/home", base, allocator = context.temp_allocator)
		agent := fmt.aprintf("%s/agent", base, allocator = context.temp_allocator)
		for dir in ([2]string{work, home}) {
			path := strings.clone_to_cstring(dir, context.temp_allocator)
			if !testing.expect(t, posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK) {return false}
		}
		fd := posix.open(strings.clone_to_cstring(agent, context.temp_allocator), {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o700))
		if !testing.expect(t, fd >= 0) {return false}
		script := "#!/bin/sh\nexit 1\n"
		testing.expect(t, write_all_fd(i32(fd), transmute([]u8)script))
		posix.close(fd)
		append(&argv, "--authorize-launch", "--workdir", work, "--default-profile", "claude",
			"--profile", "claude", agent, home, "--grant-model", "fake-claude-1")
	}
	append(&argv, "wf.json")
	req, kind := parse_request("run", argv[:])
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return false}
	bc_reset(c, 0, false)
	c.lose = root
	out := new(Report, context.temp_allocator)
	_ = execute(req, bc_platform(c), context.allocator, out)
	c.lose = ""
	receipt, reason := session_read(root, 5)
	return testing.expect(t, reason == .None && receipt.terminal.cause == .None)
}

@(test)
a_failed_probe_of_a_busy_cancel_places_no_marker :: proc(t: ^testing.T) {
	for profile in ([2]bool{false, true}) {
		c := new(Bc_Ctx)
		defer free(c)
		defer bc_release(c)
		tmpl: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &tmpl, "/rh-bc-run-XXXXXX")
		if !bc_create(t, c, root, profile) {continue}
		req, kind := parse_request("cancel", {"--store", root, "--run-id", "5"})
		if !testing.expect_value(t, kind, Parse_Kind.Ok) || !bc_hold(t, c, root) {continue}
		out := new(Report, context.temp_allocator)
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
	c := new(Bc_Ctx)
	defer free(c)
	defer bc_release(c)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-bc-fam-XXXXXX")
	c.text, c.lose = BC_PARENT, root
	_ = bc_family(c, "run-child", {"--store", root, "--run-id", "5", "parent", "child"})
	c.lose = ""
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
	c.lose = held
	_ = bc_family(c, "run-child", {"--store", held, "--run-id", "5", "parent", "child"})
	c.lose = ""
	if !bc_hold(t, c, held) {return}
	bc_reset(c, 0, false)
	testing.expect_value(t, bc_family(c, "cancel-child", {"--store", held, "--run-id", "5"}), 1)
	testing.expect_value(t, string(c.cap.out_buf[:c.cap.out_n]), "{\"cancel\":\"requested\"}\n")
	testing.expect(t, c.waits == 50 && bc_marker(t, held, 5))
}
