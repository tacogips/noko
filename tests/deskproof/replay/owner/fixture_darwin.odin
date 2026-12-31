#+build darwin
package owner

import "core:mem"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import app "../../../../odin/appservice"
import approot "../../../../odin/approot"
import lc "../../../../odin/localconfig"

foreign import libc "system:c"
@(private)
foreign libc {
	@(link_name = "flock") fixture_flock :: proc "c" (fd, operation: i32) -> i32 ---
	@(link_name = "fchflags") fixture_fchflags :: proc "c" (fd: i32, flags: u32) -> i32 ---
}

@(private)
Fixture :: struct {
	home, profiles: string,
	allocator: mem.Allocator,
	run: posix.FD,
	owner: ^app.Desktop_Owner,
	worker: ^thread.Thread,
	turn: app.Signal,
	parked: bool,
	lock, epoch, who, challenge: u64,
	lock_pin: app.Desktop_Pin,
	stamp: Stamp, // last live selection, also retained across stop and crash
	frozen_image, submitted_image: Image,
	frozen: Request,
	frozen_present, reply_read: bool,
	expire_at, request_deadline: i64,
	submitted_at: u64,
	rotation: Rotation,
}

@(private)
Rotation :: struct {
	input: Request,
	before: Stamp,
	ready_before: Stamp,
	ready_after: Stamp,
	pending: Request,
	valid: bool,
}

@(private)
private_home :: proc(s: Site, buf: ^[posix.PATH_MAX]u8) -> (string, bool) {
	base := posix.getenv("TMPDIR")
	if base == nil || len(string(base)) == 0 || string(base)[0] != '/' {
		return "", fail(s, "fixture.TMPDIR", "absolute scratch directory", base)
	}
	resolved: [posix.PATH_MAX]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil {
		return "", fail(s, "fixture.realpath", "resolved TMPDIR", posix.errno())
	}
	root := string(cstring(raw_data(resolved[:])))
	suffix :: "/deskproof-owner-replay.XXXXXX"
	if len(root) + len(suffix) >= len(buf) {
		return "", fail(s, "fixture.path", "path with room for private suffix", root)
	}
	n := copy(buf[:], root)
	n += copy(buf[n:], suffix)
	if posix.mkdtemp(raw_data(buf[:])) == nil {
		return "", fail(s, "fixture.mkdtemp", "private directory", posix.errno())
	}
	return string(buf[:n]), true
}

@(private)
setup_profiles :: proc(s: Site, f: ^Fixture, buf: ^[approot.MAX_PATH]u8) -> bool {
	fd, status := approot.open(f.home, .Profiles, true)
	if !same(s, "fixture.profiles.open", approot.Status.Ready, status) {return false}
	if !same(s, "fixture.profiles.close", posix.result.OK, posix.close(posix.FD(fd))) {return false}
	path, located := approot.locate(f.home, .Profiles, buf[:])
	if !same(s, "fixture.profiles.locate", true, located) {return false}
	locator, resolved := lc.resolve(path, "default")
	if !same(s, "fixture.profiles.default", lc.Reason.None, resolved) {return false}
	_, initialized := lc.init(&locator)
	if !same(s, "fixture.profiles.init", lc.Reason.None, initialized) {return false}
	catalog: lc.Catalog
	created := lc.catalog_change(path, {op = .Create, expected_revision = 0, expected_profile = "default", name = "other"}, &catalog)
	if !same(s, "fixture.profiles.create", lc.Catalog_Reason.None, created) {return false}
	f.profiles = path
	return true
}

@(private)
worker_main :: proc(f: ^Fixture) {
	service := app.desktop_owner_service(f.owner)
	_ = service.run(service.data, &f.turn)
}

@(private)
start_worker :: proc(s: Site, f: ^Fixture) -> bool {
	f.turn = {}
	sync.mutex_lock(&f.owner.selection)
	f.parked = true
	// lifetime: replay owns f, its owner and the signal until close_owner joins.
	f.worker = thread.create_and_start_with_poly_data(f, worker_main)
	return f.worker != nil || fail(s, "service.start", "owned worker", nil)
}

@(private)
pulse :: proc(s: Site, f: ^Fixture) -> bool {
	if f.worker == nil || !f.parked || app.signal_stopped(&f.turn) {
		return fail(s, "service.turn", "live parked worker", "unavailable")
	}
	// The service consumes this notification only after its production poll.
	app.signal_notify(&f.turn)
	sync.mutex_unlock(&f.owner.selection)
	f.parked = false
	deadline := time.tick_add(time.tick_now(), 2 * time.Second)
	completed := false
	for time.tick_now()._nsec < deadline._nsec {
		{
			sync.mutex_lock(&f.turn.mutex)
			defer sync.mutex_unlock(&f.turn.mutex)
			completed = !f.turn.notified || f.turn.stopped
		}
		if completed {break}
		time.sleep(time.Millisecond)
	}
	sync.mutex_lock(&f.owner.selection)
	f.parked = true
	return completed || fail(s, "service.poll", "completed production poll", "timed out")
}

@(private)
join_worker :: proc(f: ^Fixture) {
	if f.worker != nil {app.signal_stop(&f.turn)}
	if f.parked {
		sync.mutex_unlock(&f.owner.selection)
		f.parked = false
	}
	if f.worker != nil {
		thread.destroy(f.worker)
		f.worker = nil
	}
}

@(private)
close_owner :: proc(s: Site, f: ^Fixture) -> bool {
	app.desktop_owner_stop(f.owner)
	join_worker(f)
	want_closed := f.owner == nil || !f.owner.fault
	ok := app.desktop_owner_close(f.owner)
	f.owner = nil
	return same(s, "owner.close", want_closed, ok)
}

@(private)
lock_stat :: proc(dir: posix.FD, name: cstring) -> (app.Desktop_Pin, bool) {
	st: posix.stat_t
	if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK ||
	   u32(transmute(posix._mode_t)st.st_mode) != 0o100600 {
		return {}, false
	}
	return {u64(st.st_dev), u64(st.st_ino)}, true
}

@(private)
contender_held :: proc(s: Site, f: ^Fixture) -> (bool, bool) {
	fd := posix.openat(f.run, "app.lock", {.RDWR, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false, fail(s, "lock.contender.open", "app.lock", posix.errno())}
	got := fixture_flock(i32(fd), 2 | 4)
	contended := got != 0 && (posix.errno() == .EAGAIN || posix.errno() == .EWOULDBLOCK)
	closed := posix.close(fd)
	if !same(s, "lock.contender.close", posix.result.OK, closed) {return false, false}
	if got != 0 && !contended {return false, fail(s, "lock.contender.flock", "acquired or contended", got)}
	return contended, true
}

@(private)
elect :: proc(s: Site, f: ^Fixture, who: u64) -> (result: Result, success: bool) {
	if f.owner != nil {
		// The model's Held is nonblocking lock contention. The full Open call
		// would instead wait for a client reply for up to five seconds.
		held := contender_held(s, f) or_return
		if !same(s, "lock.contender.held", true, held) {return .Refused, false}
		return .Held, true
	}
	owner, election := app.desktop_owner_open(f.home, f.allocator)
	f.owner = owner
	if election != .Elected || owner == nil {return .Refused, true}
	resources, ok := app.desktop_owner_resources(owner)
	if !same(s, "owner.resources", true, ok) {return .Refused, false}
	if f.run < 0 {
		f.run = posix.dup(posix.FD(resources.run_fd))
		if f.run < 0 {return .Refused, fail(s, "run.dup", "private run descriptor", posix.errno())}
	}
	pin, pinned := lock_stat(f.run, "app.lock")
	if !same(s, "lock.stat", true, pinned) || !same(s, "lock.owner_pin", pin, owner.lock_pin) ||
	   !same(s, "owner.incarnation", resources.incarnation, owner.incarnation) {return .Refused, false}
	if f.lock_pin != {} && !same(s, "lock.identity", f.lock_pin, pin) {return .Refused, false}
	f.lock_pin = pin
	f.who = who
	f.epoch += 1
	f.challenge = 1
	f.reply_read = false
	return .Elected, start_worker(s, f)
}

@(private)
replace_lock :: proc(s: Site, f: ^Fixture) -> bool {
	// The retained hard link keeps the old inode allocated through replacement.
	if posix.linkat(f.run, "app.lock", f.run, "fixture.old-lock", {}) != .OK ||
	   posix.unlinkat(f.run, "app.lock", {}) != .OK {
		return fail(s, "lock.replace.retire", posix.result.OK, posix.errno())
	}
	fd := posix.openat(f.run, "app.lock", {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW},
		transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return fail(s, "lock.replace.open", "new inode", posix.errno())}
	mode := posix.fchmod(fd, transmute(posix.mode_t)u16(0o600))
	closed := posix.close(fd)
	if !same(s, "lock.replace.mode", posix.result.OK, mode) ||
	   !same(s, "lock.replace.close", posix.result.OK, closed) {return false}
	pin, pinned := lock_stat(f.run, "app.lock")
	if !pinned || pin == f.lock_pin {return fail(s, "lock.replace.inode", "new lock identity", pin)}
	f.lock_pin = pin
	f.lock += 1
	return true
}

@(private)
Select :: struct {path, name: string, reason: lc.Catalog_Reason, calls: int}

@(private)
switch_profile :: proc(user: rawptr) -> bool {
	change := (^Select)(user)
	change.calls += 1
	catalog: lc.Catalog
	change.reason = lc.catalog_observe(change.path, &catalog)
	if change.reason != .None {return false}
	current := lc.name_string(&catalog.active)
	if current == change.name {return true}
	change.reason = lc.catalog_change(change.path, {
		op = .Switch, expected_revision = catalog.revision, expected_profile = current, name = change.name,
	}, &catalog)
	return change.reason == .None
}

@(private)
select_profile :: proc(s: Site, f: ^Fixture, arg: int) -> (result: Result, success: bool) {
	if f.owner == nil {return .Refused, true}
	stamp := app.desktop_owner_observe(f.owner)
	change := Select{path = f.profiles, name = "default" if arg == 1 else "other"}
	// Let the public selection APIs own their selection lock. The worker's
	// turn remains asynchronous, so park it before reading the new custody.
	sync.mutex_unlock(&f.owner.selection)
	f.parked = false
	validated := app.desktop_owner_select(f.owner, stamp, nil, selection_callback)
	changed := validated && app.desktop_owner_change(f.owner, &change, switch_profile)
	sync.mutex_lock(&f.owner.selection)
	f.parked = true
	if !changed {return .Refused, true}
	if !same(s, "select.callback.count", 1, change.calls) ||
	   !same(s, "select.catalog", lc.Catalog_Reason.None, change.reason) {return .Refused, false}
	return .Invalidated if app.desktop_owner_observe(f.owner) == {} else .Selected, true
}

@(private)
selection_callback :: proc(_: rawptr) -> bool {return true}
