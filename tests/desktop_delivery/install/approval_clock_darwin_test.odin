#+build darwin
package delivery_install_test

import "core:os"
import "core:sys/posix"
import "core:testing"
import "core:time"
import dd "../../../odin/desktopdelivery"
import local "../../../odin/desktopdelivery/local"

foreign import clock_test_libc "system:c"
@(default_calling_convention = "c")
foreign clock_test_libc {
	@(link_name = "clock_gettime_nsec_np")
	approval_raw_clock :: proc(clock: i32) -> u64 ---
	@(link_name = "flock")
	approval_fixture_flock :: proc(fd, operation: i32) -> i32 ---
}

Clock_Node :: struct {
	id: dd.Root_ID,
	mode: u16,
	size: posix.off_t,
}

Clock_Record :: struct {
	node: Clock_Node,
	bytes: [4096]u8,
}

Clock_Image :: struct {
	root, control: Clock_Node,
	state, pending: Clock_Record,
	slots: [dd.Slot]Clock_Node,
}

Clock_Control :: struct {
	user: ^Fixture,
	grant: dd.Grant,
	before: Clock_Image,
	first_effect: Clock_Image,
	veto: local.Install_Clock_Cut,
	cuts: [3]local.Install_Clock_Cut,
	samples: [3]u64,
	start, consume_at, consume_returned: u64,
	count, acquires, releases, consumes, created: int,
	consume_error, release_error: dd.Error,
	expire, substitute, substituted, watch_effect, stop_after_effect: bool,
}

clock_node :: proc(t: ^testing.T, fd: posix.FD, name: cstring) -> Clock_Node {
	st: posix.stat_t
	if posix.fstatat(fd, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		reason := posix.errno()
		testing.expect_value(t, reason, .ENOENT)
		return {}
	}
	return {{u64(u32(st.st_dev)), u64(st.st_ino)}, transmute(u16)st.st_mode, st.st_size}
}

clock_record :: proc(t: ^testing.T, fd: posix.FD, name: cstring) -> Clock_Record {
	record := Clock_Record{node = clock_node(t, fd, name)}
	if record.node == {} do return record
	if !testing.expect(t, record.node.size > 0 && record.node.size <= len(record.bytes)) do return {}
	file := posix.openat(fd, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(t, file >= 0) do return {}
	defer testing.expect(t, posix.close(file) == .OK)
	if !testing.expect(t, id(file) == record.node.id) do return {}
	for at := 0; at < int(record.node.size); {
		n := posix.pread(file, &record.bytes[at], uint(int(record.node.size) - at), posix.off_t(at))
		if n < 0 && posix.errno() == .EINTR do continue
		if !testing.expect(t, n > 0) do return {}
		at += int(n)
	}
	testing.expect(t, clock_node(t, fd, name) == record.node)
	return record
}

clock_image :: proc(t: ^testing.T, fd: posix.FD) -> Clock_Image {
	image := Clock_Image{
		root = clock_node(t, fd, "."),
		control = clock_node(t, fd, ".delivery-control"),
		state = clock_record(t, fd, ".delivery-control/state"),
		pending = clock_record(t, fd, ".delivery-control/.pending"),
	}
	for slot in dd.Slot {
		if slot != .None do image.slots[slot] = clock_node(t, fd, local.slot_leaf(slot))
	}
	return image
}

clock_acquire :: proc(user: rawptr, root: dd.Root_ID) -> dd.Error {
	f := (^Fixture)(user)
	c := f.clock_control
	testing.expect(f.t, c.user == f && root == id(f.watch_fd))
	c.acquires += 1
	return fixture_acquire(user, root)
}

clock_release :: proc(user: rawptr) -> dd.Error {
	f := (^Fixture)(user)
	c := f.clock_control
	c.releases += 1
	err := fixture_release(user)
	return c.release_error if err == .None else err
}

// A fresh description must contend while the callback is running.
clock_check_lock :: proc(f: ^Fixture, held: bool) {
	fd := posix.openat(f.watch_fd, ".", {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if !testing.expect(f.t, fd >= 0) do return
	defer testing.expect(f.t, posix.close(fd) == .OK)
	rc := approval_fixture_flock(i32(fd), 2 | 4)
	reason := posix.errno()
	if held {
		testing.expect(f.t, rc != 0 && (reason == .EAGAIN || reason == .EWOULDBLOCK))
	} else {
		testing.expect_value(f.t, rc, 0)
	}
}

clock_consume :: proc(user: rawptr, grant: dd.Grant) -> dd.Error {
	f := (^Fixture)(user)
	c := f.clock_control
	c.consumes += 1
	c.consume_at = approval_raw_clock(4)
	testing.expect(f.t, c.user == f && f.leased && c.grant == grant)
	testing.expect(f.t, c.consume_at > 0 && c.consume_at < grant.deadline)
	if c.count != 0 {
		testing.expect_value(f.t, c.count, 2)
		testing.expect(f.t, c.samples[1] <= c.consume_at)
	}
	testing.expect(f.t, clock_image(f.t, f.watch_fd) == c.before)
	clock_check_lock(f, true)
	if c.consume_error != .None do return c.consume_error
	if c.expire {
		// Wait for the real deadline while inside the synchronous consumer.
		// The loop bound makes a stopped or regressing clock a test failure.
		for _ in 0..<3 {
			now := approval_raw_clock(4)
			if now >= grant.deadline do break
			if !testing.expect(f.t, now >= c.consume_at && grant.deadline - now <= u64(time.Second)) do return .IO
			time.sleep(time.Duration(grant.deadline - now))
		}
		if !testing.expect(f.t, approval_raw_clock(4) >= grant.deadline) do return .IO
	}
	err := fixture_consume(user, grant)
	c.consume_returned = approval_raw_clock(4)
	return err
}

clock_observe :: proc(user: rawptr, cut: local.Install_Clock_Cut, grant: dd.Grant, sample: u64) -> bool {
	after := approval_raw_clock(4)
	f := (^Fixture)(user)
	c := f.clock_control
	if !testing.expect(f.t, c.count < len(c.cuts)) do return false
	index := c.count
	testing.expect(f.t, c.user == f && f.leased && c.grant == grant)
	testing.expect(f.t, c.start > 0 && c.start <= sample && sample <= after && sample < grant.deadline)
	if index > 0 do testing.expect(f.t, c.samples[index-1] <= sample)
	testing.expect_value(f.t, cut, local.Install_Clock_Cut(index + 1))
	testing.expect(f.t, clock_image(f.t, f.watch_fd) == c.before)
	clock_check_lock(f, true)
	c.cuts[index], c.samples[index] = cut, sample
	c.count += 1
	if cut == .First_Enactment {
		testing.expect(f.t, c.consumes == 1 && c.consume_returned > 0 && c.consume_returned <= sample)
		if c.substitute {
			if !testing.expect(f.t, posix.renameat(f.watch_fd, "Noko.app", f.watch_fd, "held-clock-app") == .OK) do return false
			c.substituted = true
			fd := directory(f.watch_fd, "Noko.app", 0o755)
			if !testing.expect(f.t, fd >= 0) do return false
			testing.expect(f.t, posix.close(fd) == .OK)
		}
	} else {
		testing.expect_value(f.t, c.consumes, 0)
	}
	return cut != c.veto
}

clock_created :: proc(user: rawptr, kind: local.Install_Creation, fd: posix.FD) {
	f := (^Fixture)(user)
	f.clock_control.created += 1
	fixture_created(user, kind, fd)
}

clock_cancelled :: proc(user: rawptr) -> bool {
	f := (^Fixture)(user)
	c := f.clock_control
	if c.watch_effect && c.count == 3 && c.first_effect == {} {
		c.first_effect = clock_image(f.t, f.watch_fd)
		if c.stop_after_effect do return true
	}
	return fixture_cancel(user)
}

with_clock_fixture :: proc(t: ^testing.T, test: proc(^testing.T, ^local.Root, ^local.Workspace, ^Fixture), observer := true, stage := false) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return
	path: [1024]u8
	prefix := string(tmp)
	suffix :: "/delivery clock.XXXXXXXX"
	if !testing.expect(t, len(prefix) + len(suffix) < len(path)) do return
	copy(path[:], prefix)
	copy(path[len(prefix):], suffix)
	made := posix.mkdtemp(raw_data(path[:]))
	if !testing.expect(t, made != nil) do return
	defer testing.expect(t, os.remove_all(string(made)) == nil)
	run := posix.open(made, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, run >= 0) do return
	defer testing.expect(t, posix.close(run) == .OK)
	wsfd := directory(run, "workspace", 0o700)
	if !testing.expect(t, wsfd >= 0) do return
	defer testing.expect(t, posix.close(wsfd) == .OK)
	dst := directory(run, "install", 0o700)
	if !testing.expect(t, dst >= 0) do return
	defer testing.expect(t, posix.close(dst) == .OK)
	ws, err := local.workspace_open(wsfd, id(wsfd))
	if !testing.expect_value(t, err, .None) do return
	defer testing.expect_value(t, local.workspace_close(&ws), .None)
	store, store_error := local.workspace_open(run, id(run))
	if !testing.expect_value(t, store_error, .None) do return
	defer testing.expect_value(t, local.workspace_close(&store), .None)
	if !testing.expect_value(t, local.workspace_bind_stage_metadata(&ws, &store), .None) do return

	control: Clock_Control
	f := Fixture{t = t, watch_fd = dst, compatible = true, clock_control = &control}
	control.user = &f
	if stage do fixture_stage(t, &ws, wsfd, PIN_A, "gen a", &f.staged[0])
	root, root_error := local.root_open(dst, id(dst), &ws)
	if !testing.expect_value(t, root_error, .None) do return
	defer testing.expect_value(t, local.root_close(&root), .None)
	// lifetime: the original fixture and control remain live through root_close.
	bound := local.installer_bind(&root, {
		user = &f, caller = CALLER, run = RUN, decide = dd.decide, inspect = fixture_inspect,
		source = fixture_source, acquire = clock_acquire, release = clock_release, consume = clock_consume,
		profile_compatible = fixture_profile, cancelled = clock_cancelled, created = clock_created,
		clock_veto = clock_observe if observer else nil,
	})
	if !testing.expect_value(t, bound, .None) do return
	test(t, &root, &ws, &f)
}

clock_prepare :: proc(f: ^Fixture, grant: dd.Grant) {
	f.clock_control^ = {user = f, grant = grant, before = clock_image(f.t, f.watch_fd)}
}

clock_balanced :: proc(f: ^Fixture) {
	c := f.clock_control
	testing.expect(f.t, !f.leased && c.acquires == 1 && c.releases == 1)
	clock_check_lock(f, false)
}

clock_cut_refusals :: proc(t: ^testing.T, root: ^local.Root, ws: ^local.Workspace, f: ^Fixture) {
	empty := dd.State{root = id(f.watch_fd)}
	request := dd.Request{verb = .Install, expect = empty, bundle = PIN_A}
	g := request_grant(t, root, ws, &request, 1)
	testing.expect_value(t, f.clock_control.count, 0)
	testing.expect_value(t, f.clock_control.consumes, 0)
	cuts := [?]local.Install_Clock_Cut{.Snapshot, .Grant, .First_Enactment}
	for cut in cuts {
		clock_prepare(f, g)
		c := f.clock_control
		c.veto = cut
		c.start = approval_raw_clock(4)
		out := local.apply(root, ws, request, &g)
		expected := dd.Outcome{decision = .Unauthorized, primary = .Authority, state = empty, publication = .Unchanged}
		if cut == .First_Enactment {
			expected.publication = .Recovery_Required
			expected.transaction = g.transaction
		}
		testing.expect_value(t, out, expected)
		testing.expect_value(t, c.count, int(cut))
		testing.expect_value(t, c.consumes, 1 if cut == .First_Enactment else 0)
		testing.expect_value(t, c.created, 0)
		testing.expect(t, f.seen[1] == (cut == .First_Enactment))
		testing.expect(t, clock_image(t, f.watch_fd) == c.before)
		clock_balanced(f)
	}
	clock_prepare(f, g)
	c := f.clock_control
	c.consume_error = .IO
	c.start = approval_raw_clock(4)
	out := local.apply(root, ws, request, &g)
	testing.expect_value(t, out, dd.Outcome{decision = .Unauthorized, primary = .IO, state = empty, publication = .Unchanged})
	testing.expect(t, c.count == 2 && c.consumes == 1 && c.consume_returned == 0 && c.created == 0)
	testing.expect(t, clock_image(t, f.watch_fd) == c.before)
	clock_balanced(f)
}

@(test)
native_install_approval_veto_each_cut_and_refused_consume :: proc(t: ^testing.T) {
	with_clock_fixture(t, clock_cut_refusals)
}

clock_expired_consume :: proc(t: ^testing.T, root: ^local.Root, ws: ^local.Workspace, f: ^Fixture) {
	empty := dd.State{root = id(f.watch_fd)}
	request := dd.Request{verb = .Install, expect = empty, bundle = PIN_A}
	g := request_grant(t, root, ws, &request, 1)
	start := approval_raw_clock(4)
	if !testing.expect(t, start > 0 && start <= max(u64) - u64(time.Second)) do return
	g.deadline = start + u64(time.Second)
	clock_prepare(f, g)
	c := f.clock_control
	c.expire, c.start = true, start
	out := local.apply(root, ws, request, &g)
	testing.expect_value(t, out, dd.Outcome{
		decision = .Unauthorized, primary = .Authority, state = empty,
		publication = .Recovery_Required, transaction = g.transaction,
	})
	testing.expect(t, c.consumes == 1 && c.consume_at < g.deadline && c.consume_returned >= g.deadline && f.seen[1])
	testing.expect_value(t, c.created, 0)
	testing.expect(t, clock_image(t, f.watch_fd) == c.before)
	clock_balanced(f)
}

@(test)
native_install_approval_expires_after_successful_consume_without_observer :: proc(t: ^testing.T) {
	with_clock_fixture(t, clock_expired_consume, observer = false)
}

clock_complete_and_substitution :: proc(t: ^testing.T, root: ^local.Root, ws: ^local.Workspace, f: ^Fixture) {
	empty := dd.State{root = id(f.watch_fd)}
	request := dd.Request{verb = .Install, expect = empty, bundle = PIN_A}
	g := request_grant(t, root, ws, &request, 1)
	clock_prepare(f, g)
	c := f.clock_control
	c.watch_effect = true
	c.start = approval_raw_clock(4)
	out := local.apply(root, ws, request, &g)
	installed := dd.State{root = empty.root, current = PIN_A, sequence = 1}
	expected := dd.Outcome{
		decision = .Allow, publication = .Committed, transaction = g.transaction, state = installed, remaining = {.Current},
	}
	if !testing.expect_value(t, out, expected) do return
	testing.expect(t, c.count == 3 && c.consumes == 1 && c.created > 0 && f.seen[1])
	testing.expect(t, c.first_effect.control != {} && c.first_effect.state != {} &&
		c.first_effect.pending == {} && c.first_effect.slots == c.before.slots)
	clock_balanced(f)

	clock_prepare(f, g)
	c.start = approval_raw_clock(4)
	testing.expect_value(t, local.apply(root, ws, request, &g), out)
	testing.expect(t, c.count == 2 && c.consumes == 0 && c.created == 0)
	testing.expect(t, clock_image(t, f.watch_fd) == c.before)
	clock_balanced(f)

	clock_prepare(f, {})
	testing.expect_value(t, local.apply(root, ws, {verb = .Status}, nil), out)
	testing.expect(t, c.count == 0 && c.consumes == 0 && c.created == 0)
	testing.expect(t, clock_image(t, f.watch_fd) == c.before)
	clock_balanced(f)

	remove := dd.Request{verb = .Uninstall, expect = installed}
	removal := request_grant(t, root, ws, &remove, 2)
	clock_prepare(f, removal)
	c.release_error, c.substitute = .IO, true
	c.start = approval_raw_clock(4)
	refused := local.apply(root, ws, remove, &removal)
	if c.substituted {
		substitute := clock_node(t, f.watch_fd, "Noko.app")
		held := clock_node(t, f.watch_fd, "held-clock-app")
		testing.expect(t, substitute != {} && substitute.id != held.id && held == c.before.slots[.Current])
		if substitute != {} do testing.expect(t, posix.unlinkat(f.watch_fd, "Noko.app", {.REMOVEDIR}) == .OK)
		testing.expect(t, posix.renameat(f.watch_fd, "held-clock-app", f.watch_fd, "Noko.app") == .OK)
	}
	testing.expect_value(t, refused, dd.Outcome{
		decision = .Recovery_Required, primary = .Identity, cleanup = .IO, state = installed,
		publication = .Recovery_Required, transaction = removal.transaction, remaining = {.Current},
	})
	testing.expect(t, c.substituted && c.count == 3 && c.consumes == 1 && c.created == 0 && f.seen[2])
	after := clock_image(t, f.watch_fd)
	testing.expect(t, after.control == c.before.control && after.state == c.before.state &&
		after.pending == c.before.pending && after.slots == c.before.slots)
	clock_balanced(f)

	// Stop a fresh uninstall after its durable intent. The recovery veto
	// must preserve that exact record and the installed tree under custody.
	removal.nonce, removal.transaction = {0 = 3}, {0 = 3}
	clock_prepare(f, removal)
	c.watch_effect, c.stop_after_effect = true, true
	c.start = approval_raw_clock(4)
	stopped := local.apply(root, ws, remove, &removal)
	if !testing.expect_value(t, stopped, dd.Outcome{
		decision = .Unauthorized, primary = .Cancelled, state = installed,
		publication = .Recovery_Required, transaction = removal.transaction, remaining = {.Current},
	}) {
		return
	}
	testing.expect(t, c.first_effect.state != after.state && c.first_effect.slots == after.slots)
	clock_balanced(f)
	recover := dd.Request{verb = .Recover, expect = installed, transaction = removal.transaction}
	recovery := request_grant(t, root, ws, &recover, 4)
	clock_prepare(f, recovery)
	c.veto = .First_Enactment
	c.start = approval_raw_clock(4)
	recovered := local.apply(root, ws, recover, &recovery)
	testing.expect_value(t, recovered, dd.Outcome{
		decision = .Unauthorized, primary = .Authority, state = installed,
		publication = .Recovery_Required, transaction = removal.transaction, remaining = {.Current},
	})
	testing.expect(t, c.count == 3 && c.consumes == 1 && c.created == 0 && f.seen[4])
	testing.expect(t, clock_image(t, f.watch_fd) == c.before)
	clock_balanced(f)
}

@(test)
native_install_approval_continuation_complete_identity_and_recovery :: proc(t: ^testing.T) {
	with_clock_fixture(t, clock_complete_and_substitution, stage = true)
}
