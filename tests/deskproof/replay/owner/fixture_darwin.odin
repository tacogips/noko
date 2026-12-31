#+build darwin
package owner

import "core:mem"
import "core:sync"
import "core:sys/posix"
import app "../../../../odin/appservice"
import approot "../../../../odin/approot"
import lc "../../../../odin/localconfig"

foreign import libc "system:c"
@(private)
foreign libc {
	@(link_name = "flock") fixture_flock :: proc "c" (fd, operation: i32) -> i32 ---
}

@(private)
Fixture :: struct {
	home, profiles: string,
	allocator: mem.Allocator,
	run: posix.FD,
	owner: ^app.Desktop_Owner,
	physical: bool,
	lock, epoch, who, challenge: u64,
	lock_pins: [2]app.Desktop_Pin,
	identities: [2]Identity,
	stamp: Stamp, // last selection, retained across stop and crash
	frozen_image, submitted_image: Image,
	request_deadline: i64,
	submitted_at: u64,
	expired, fault, retired: bool,
}

@(private)
Identity :: struct {
	owner, incarnation: [32]u8,
	root: app.Desktop_Pin,
	who: u64,
}

@(private)
private_home :: proc(s: Site, buf: ^[posix.PATH_MAX]u8, scratch := "") -> (string, bool) {
	explicit: [posix.PATH_MAX]u8
	base := posix.getenv("TMPDIR")
	if scratch != "" {
		if len(scratch) >= len(explicit) {return "", fail(s, "fixture.path", "bounded scratch", len(scratch))}
		copy(explicit[:], scratch)
		base = cstring(raw_data(explicit[:]))
	}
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
close_owner :: proc(s: Site, f: ^Fixture) -> bool {
	if f.owner == nil {return true}
	sync.mutex_lock(&f.owner.selection)
	f.fault = f.owner.fault
	sync.mutex_unlock(&f.owner.selection)
	app.desktop_owner_stop(f.owner)
	fds := [3]posix.FD{f.owner.app, f.owner.dir, f.owner.lock}
	bound: [3]posix.stat_t
	ok := true
	for fd, i in fds {
		if fd >= 0 && !same(s, "owner.descriptor_bound", posix.result.OK, posix.fstat(fd, &bound[i])) {ok = false}
	}
	closed := app.desktop_owner_close(f.owner)
	f.owner = nil
	ok = same(s, "owner.close", !f.fault, closed) && ok
	for fd, i in fds {
		if fd < 0 {continue}
		st: posix.stat_t
		status := posix.fstat(fd, &st)
		// A concurrent, unrelated test can reuse a descriptor number.
		released := posix.errno() == .EBADF if status != .OK else
			st.st_dev != bound[i].st_dev || st.st_ino != bound[i].st_ino
		if !same(s, "owner.descriptor_released", true, released) {ok = false}
	}
	return ok
}

@(private)
lock_stat :: proc(dir: posix.FD, name: cstring) -> (app.Desktop_Pin, bool) {
	st: posix.stat_t
	if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !private_record_meta(&st) {
		return {}, false
	}
	return {u64(st.st_dev), u64(st.st_ino)}, true
}

@(private)
prepare_initial_probe :: proc(s: Site, f: ^Fixture) -> bool {
	if f.run >= 0 {return true}
	app_fd, status := approot.open(f.home, .App, true)
	if !same(s, "probe.app", approot.Status.Ready, status) {return false}
	mode := transmute(posix.mode_t)u16(0o700)
	made := posix.mkdirat(posix.FD(app_fd), "run", mode) == .OK
	run: posix.FD = -1
	if made && posix.fchmodat(posix.FD(app_fd), "run", mode, {.SYMLINK_NOFOLLOW}) == .OK {
		run = posix.openat(posix.FD(app_fd), "run", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	}
	app_closed := posix.close(posix.FD(app_fd))
	f.run = run
	if !same(s, "probe.app.close", posix.result.OK, app_closed) ||
	   !same(s, "probe.run", true, run >= 0) {return false}
	fd := posix.openat(run, "app.lock", {.RDWR, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW},
		transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return fail(s, "probe.lock.create", "private lock", posix.errno())}
	mode_set := posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK
	closed := posix.close(fd)
	pin, pinned := lock_stat(run, "app.lock")
	if !same(s, "probe.lock.mode", true, mode_set && pinned) ||
	   !same(s, "probe.lock.close", posix.result.OK, closed) ||
	   !same(s, "probe.run.sync", true, sync_file(run)) {return false}
	f.lock_pins[0] = pin
	return true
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
		held := contender_held(s, f) or_return
		return .Held, same(s, "lock.contender.held", true, held)
	}
	if f.epoch == u64(len(f.identities)) {
		if !f.physical {
			return .Held, true // The abstract history's separate finite bound.
		}
		return .HistoryLimit, true
	}
	before: [4]Snapshot
	if f.run >= 0 {before = snapshot_names(s, f.run) or_return}
	o, election := app.desktop_owner_open(f.home, f.allocator)
	f.owner = o
	if election != .Elected || o == nil {
		if !same(s, "owner.refusal", app.Desktop_Election.Refused, election) ||
		   !same(s, "owner.refusal.no_owner", true, o == nil) {return {}, false}
		after := snapshot_names(s, f.run) or_return
		if !same(s, "owner.refusal.names_preserved", true, before == after) {return {}, false}
		pin, pinned := lock_stat(f.run, "app.lock")
		record := packet_record(before[0].image)
		bad_pin := f.epoch > 0 && before[0].status == .Present &&
			(record.lock != pin || record.stamp.root != f.identities[f.epoch - 1].root)
		if !same(s, "owner.refusal.prior_pin", true, pinned && bad_pin) {return {}, false}
		held := contender_held(s, f) or_return
		if !same(s, "owner.refusal.lock_released", false, held) {return {}, false}
		if !f.physical {
			return {}, fail(s, "owner.abstract_election", "original abstract acquisition",
				"native election refuses a prior READY with mismatched pins")
		}
		return .Refused, true
	}
	resources, ok := app.desktop_owner_resources(o)
	if !same(s, "owner.resources", true, ok) {return {}, false}
	if f.run < 0 {
		f.run = posix.dup(posix.FD(resources.run_fd))
		if f.run < 0 {return {}, fail(s, "run.dup", "private run descriptor", posix.errno())}
	}
	pin, pinned := lock_stat(f.run, "app.lock")
	slot := &f.lock_pins[f.lock - 1]
	if !same(s, "lock.stat", true, pinned) ||
	   !same(s, "lock.owner_pin", true, pin == o.lock_pin) ||
	   !same(s, "owner.incarnation", true, resources.incarnation == o.incarnation && o.incarnation != {}) ||
	   !same(s, "owner.identity", true, o.owner_id != {}) ||
	   !same(s, "lock.identity", true, slot^ == {} || slot^ == pin) {return {}, false}
	after := snapshot_names(s, f.run) or_return
	for i in 0 ..< 3 {
		if !same(s, "owner.election.retired", File_Status.Missing, after[i].status) {return {}, false}
	}
	if !same(s, "owner.election.open_preserved", true, after[3] == before[3]) {return {}, false}
	for i in 0 ..< int(f.epoch) {
		prior := f.identities[i]
		if !same(s, "owner.election.fresh_identity", true,
			o.owner_id != prior.owner && o.incarnation != prior.incarnation) {return {}, false}
	}
	slot^ = pin
	f.identities[f.epoch] = {o.owner_id, o.incarnation, o.pin, who}
	f.who = who
	f.epoch += 1
	f.challenge = 1
	f.fault, f.retired = false, false
	return .Elected, true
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
	if !pinned || pin == f.lock_pins[0] {return fail(s, "lock.replace.inode", "new lock identity", pin)}
	f.lock_pins[1] = pin
	f.lock = 2
	return same(s, "lock.replace.sync", true, sync_file(f.run))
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
	validated := app.desktop_owner_select(f.owner, stamp, nil, selection_callback)
	changed := validated && app.desktop_owner_change(f.owner, &change, switch_profile)
	if !changed {return .Refused, true}
	if !same(s, "select.callback.count", 1, change.calls) ||
	   !same(s, "select.catalog", lc.Catalog_Reason.None, change.reason) {return .Refused, false}
	return .Invalidated if app.desktop_owner_observe(f.owner) == {} else .Selected, true
}

@(private)
selection_callback :: proc(_: rawptr) -> bool {return true}
