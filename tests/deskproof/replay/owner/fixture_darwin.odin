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

@(private)
Client_Custody :: struct {
	root, run, serial: app.Desktop_Pin,
	dir: i64,
}

@(private)
Native_History :: struct {
	files: [4]Snapshot,
	service: Native_Service,
	selected, captured: app.Desktop_Stamp,
	claim, ack, decoded: Native_Record,
	generation: u64,
	frozen, submission, submitted: Native_Record,
	frozen_image: Image,
	client: Client_Custody,
	projection: Projection,
	frozen_stamp, named_stamp: Stamp,
	lock_pins: [2]app.Desktop_Pin,
	identities: [2]Identity,
	epoch, who, lock, challenge, submitted_at: u64,
	deadline, expired_at: i64,
	service_fd: i64,
	profiles: app.Desktop_Pin,
	incarnation: [32]u8,
	stage: u8,
	decode: Native_File,
	expired, retired, exited, fault, logical_read, logical_terminal, materialized, stopped: bool,
}

@(private)
wire_pin :: proc(st: ^posix.stat_t) -> app.Desktop_Pin {
	return {u64(st.st_dev), u64(st.st_ino)}
}

@(private)
verify_stop_files :: proc(n: ^Native_Row, run: posix.FD) -> string {
	st: posix.stat_t
	if posix.fstat(run, &st) != .OK || wire_pin(&st) != n.run {return "owner.run.pin"}
	parent := posix.openat(run, "..", {.CLOEXEC, .NOFOLLOW, .DIRECTORY})
	if parent < 0 {return "owner.root.open"}
	pinned := posix.fstat(parent, &st) == .OK && wire_pin(&st) == n.root
	closed := posix.close(parent) == .OK
	if !pinned || !closed {return "owner.root.pin"}
	kinds := [4]u8{1, 2, 3, 2}
	for name, i in ([4]cstring{"app.ready", "app.processing", "app.reply", "app.open"}) {
		if read_snapshot(run, name) != n.files[i] {return string(name)}
		if n.files[i].status == .Present && !valid_record(n.files[i].image, kinds[i]) {
			return string(name)
		}
	}
	for write in ([?]Native_Write{n.ready_write, n.rotation_write, n.ack_write, n.fixture_submit, n.client.write}) {
		if write.site == {} {continue}
		temp := write.temp
		if posix.fstatat(run, cstring(raw_data(temp[:])), &st, {.SYMLINK_NOFOLLOW}) == .OK ||
		   posix.errno() != .ENOENT {return "owner.publication.temp_cleanup"}
	}
	if !verify_lock_witness(run, "app.lock", n.lock, n.lock_result) {return "owner.app.lock.custody"}
	if !verify_lock_witness(run, "open.lock", n.serial, n.serial_result) {return "owner.open.lock.custody"}
	if n.frozen != {} && n.frozen.lock != n.lock {
		old, old_pinned := lock_stat(run, "deskproof-old.lock")
		if !old_pinned || old != n.frozen.lock {return "owner.app.lock.prior_pin"}
	}
	if n.witness_fd < 0 || n.witness_fd > i64(max(i32)) || n.service_fd < -1 || n.service_fd > i64(max(i32)) ||
	   n.client_fd < -1 || n.client_fd > i64(max(i32)) || n.witness_fd == n.service_fd ||
	   n.witness_fd == n.client_fd || (n.client_fd >= 0 && n.client_fd == n.service_fd) ||
	   (n.service_fd >= 0) != (n.lock_result == .Contended) {return "owner.run.descriptions"}
	return ""
}

@(private)
verify_selected_catalog :: proc(n: ^Native_Row, home: string) -> bool {
	if n.service_fd < 0 {return true}
	fd, status := approot.open(home, .Profiles, false)
	if status != .Ready {return false}
	st: posix.stat_t
	pinned := posix.fstat(posix.FD(fd), &st) == .OK && wire_pin(&st) == n.profiles &&
		u32(transmute(posix._mode_t)st.st_mode) == 0o40700 && st.st_uid == posix.geteuid()
	path_buf: [approot.MAX_PATH]u8
	path, located := approot.locate(home, .Profiles, path_buf[:])
	catalog: lc.Catalog
	observed := located && lc.catalog_observe(path, &catalog) == .None
	closed := posix.close(posix.FD(fd)) == .OK
	if !pinned || !closed || !observed || !n.materialized || n.selected.catalog_revision != catalog.revision ||
	   n.selected.profile != catalog.active.buf || n.selected.profile_n != catalog.active.n {return false}
	member, found := lc.catalog_find(&catalog, lc.name_string(&catalog.active))
	return found && n.selected.member_generation == catalog.members[member].generation
}

@(private)
verify_lock_witness :: proc(run: posix.FD, name: cstring, pin: app.Desktop_Pin, result: Result) -> bool {
	fd := posix.openat(run, name, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 {return posix.errno() == .ENOENT && pin == {} && result == .None && name == "open.lock"}
	actual, pinned := lock_stat(run, name)
	st: posix.stat_t
	pinned = pinned && posix.fstat(fd, &st) == .OK && private_record_meta(&st) && wire_pin(&st) == actual && actual == pin
	got: i32 = -1
	busy := false
	if pinned {
		got = fixture_flock(i32(fd), 2 | 4)
		busy = got != 0 && (posix.errno() == .EAGAIN || posix.errno() == .EWOULDBLOCK)
	}
	closed := posix.close(fd) == .OK
	return closed && pinned && (got == 0 || busy) && result == (.Contended if busy else .Acquired)
}

@(private)
removal_effect :: proc(r: Native_Removal, before, after: Snapshot, dir: i64) -> bool {
	if r.site == {} {return before == after}
	if r.arg.dir != dir {return false}
	switch before.status {
	case .Missing: return r.found.number == 1 && r.result && before == after
	case .Present, .Short, .Oversized:
		return r.found.number == 2 && r.pin == before.pin &&
			(after.status == .Missing if r.unlink.flag else after == before)
	case .Unsafe: return r.found.number == 0 && !r.result && before == after
	case .Changed, .IO: return false
	}
	return false
}

@(private)
wire_read_call :: proc(call: Native_Call, read: Native_Read, dir: i64) -> bool {
	if call.site == {} {return read.site == {}}
	return read.site != {} && read.arg.dir == dir && native_within(call.site, read.site) &&
		call.status == read.result && call.record == read.value
}

@(private)
wire_write_call :: proc(call: Native_Call, write: Native_Write, dir: i64) -> bool {
	if call.site == {} {return write.site == {}}
	return write.site != {} && write.arg.dir == dir && native_within(call.site, write.site) && call.flag == write.result
}

@(private)
wire_remove_call :: proc(call: Native_Call, retire: Native_Removal, dir: i64) -> bool {
	if call.site == {} {return retire.site == {}}
	return retire.site != {} && retire.arg.dir == dir && native_within(call.site, retire.site) && call.flag == retire.result
}

@(private)
verify_election_wire :: proc(n: ^Native_Row, h: ^Native_History, input: Input, result: Result, physical: bool) -> string {
	a := &n.election
	free := h.who == 0 && h.epoch < 2
	if input.op != .lock || !free {
		if n.election_order.limit != 0 {return "owner.election.unreached"}
		if input.op == .lock {
			want := Result.Held if h.who != 0 || !physical else .HistoryLimit
			if result != want || h.files != n.files {return "owner.election.probe_only"}
		}
		return ""
	}
	if a[.Allocation].site.entry != 1 || !a[.Allocation].flag || a[.App_Open].number != 0 ||
	   !a[.App_Meta].flag || a[.Run_Open].number < 0 || !a[.Run_Meta].flag ||
	   a[.Lock_Open].number < 0 || !a[.Lock_Meta].flag || !a[.First_Chain].flag ||
	   a[.Flock].number != 0 || a[.Flock].operand != a[.Lock_Open].number || n.busy ||
	   !a[.Second_Chain].flag || n.files[3] != h.files[3] {
		return "owner.election.exclusive_prefix"
	}
	prefix := [?]Election_Site{.Allocation, .App_Open, .App_Meta, .Run_Open, .Run_Meta, .Lock_Open,
		.Lock_Meta, .First_Chain, .Flock, .Second_Chain, .Prior}
	previous: u32
	for site in prefix {
		if a[site].site.entry <= previous {return "owner.election.prefix_order"}
		previous = a[site].site.done
	}
	dir := a[.Run_Open].number
	if !wire_read_call(a[.Prior], n.prior, dir) {return "owner.election.prior_read"}
	old := h.files[0]
	if old.status == .Present && (n.prior.raw != .Private || n.prior.pin != old.pin ||
	   n.prior.image != old.image || n.prior.total != len(Image)) ||
	   old.status == .Missing && n.prior.result != .Missing {return "owner.election.prior_bytes"}
	private := n.prior.result == .Private
	root_matches := n.prior.value.stamp.root == n.root
	lock_matches := n.prior.value.lock == n.lock
	if (a[.Root_Match].site != {}) != private ||
	   (a[.Lock_Match].site != {}) != (private && root_matches) ||
	   (private && (a[.Root_Match].site.entry <= previous || a[.Root_Match].flag != root_matches ||
	    n.root_pins != ([2]app.Desktop_Pin{n.prior.value.stamp.root, n.root}))) ||
	   (private && root_matches && (a[.Lock_Match].site.entry <= a[.Root_Match].site.done ||
	    a[.Lock_Match].flag != lock_matches || n.lock_pins != ([2]app.Desktop_Pin{n.prior.value.lock, n.lock}))) {
		return "owner.election.prior_pins"
	}
	if a[.Lock_Match].site != {} {previous = a[.Lock_Match].site.done}
	next := !private || root_matches && lock_matches
	for retirement, i in n.retirements {
		if (retirement.site != {}) != next ||
		   (next && retirement.site.entry <= previous) ||
		   !removal_effect(retirement, h.files[i], n.files[i], dir) {return "owner.election.retirement_attempts"}
		next = next && retirement.result
		if retirement.site != {} {previous = retirement.site.done}
	}
	if (n.open_check[0].site != {}) != next {return "owner.election.open_check"}
	for call, i in n.open_check {
		if (call.site != {}) != next {return "owner.election.open_check"}
		if !next {continue}
		state := n.files[3].status if i == 0 else (.Missing if n.serial == {} else .Present)
		want := i64(1) if state == .Missing else i64(2) if state == .Present else i64(0)
		name := "app.open" if i == 0 else "open.lock"
		if call.site.entry <= previous || call.number != want ||
		   n.open_operands[i].dir != dir || !operand_named(n.open_operands[i], name) {
			return "owner.election.open_check"
		}
		next = call.number != 0
		previous = call.site.done
	}
	if (n.draw_owner != 0) != next || (n.draw_incarnation != 0) != next ||
	   (next && !(previous < n.draw_owner && n.draw_owner < n.draw_incarnation)) {return "owner.election.draw"}
	selected := next && n.drawn_owner != {} && n.drawn_incarnation != {}
	if (a[.Selection].site != {}) != selected ||
	   (selected && a[.Selection].site.entry <= n.draw_incarnation) {return "owner.election.selection"}
	elected := selected && a[.Selection].flag
	if elected {
		if result != .Elected || n.lock_result != .Contended || n.service_fd != dir ||
		   n.generation != 1 || n.selected.owner != n.drawn_owner || n.incarnation != n.drawn_incarnation ||
		   n.selected.root != n.root || n.selected != n.service.stamp || n.service.cache != {} ||
		   n.transferred <= a[.Selection].site.done || n.election_close.site != {} {
			return "owner.election.transfer"
		}
	} else {
		close := n.election_close
		if result != .Refused || n.lock_result != .Acquired || n.transferred != 0 ||
		   !close.freed || !close.result ||
		   close.fds[0].operand != dir || close.fds[1].operand != a[.App_Open].operand ||
		   close.fds[2].operand != a[.Lock_Open].number {
			return "owner.election.cleanup"
		}
	}
	return ""
}

@(private)
verify_poll_wire :: proc(n: ^Native_Row, h: ^Native_History, input: Input, effect: Effect) -> string {
	p := &n.poll
	dir := n.service_fd
	if !wire_read_call(p[.Ready_Reread], n.ready_read, dir) ||
	   !wire_read_call(p[.Process_Read], n.process_read, dir) ||
	   !wire_write_call(p[.Ready_Publish], n.ready_write, dir) ||
	   !wire_write_call(p[.Rotation_Publish], n.rotation_write, dir) ||
	   !wire_write_call(p[.Ack_Publish], n.ack_write, dir) ||
	   !wire_remove_call(p[.Ready_Retire], n.ready_remove, dir) ||
	   !wire_remove_call(p[.Process_Pre_Retire], n.process_pre_remove, dir) ||
	   !wire_remove_call(p[.Process_Retire], n.process_remove, dir) {return "owner.poll.record_binding"}
	if n.ready_read.site != {} && n.ready_read.result == .Private && n.rotation_write.site == {} &&
	   (n.ready_read.pin != n.files[0].pin || n.ready_read.image != n.files[0].image ||
	    n.ready_read.value != n.service.cache) {return "ready.reread"}
	if n.ready_write.moved.flag && n.rotation_write.site == {} && n.ready_write.image != n.files[0].image ||
	   n.rotation_write.moved.flag && n.rotation_write.image != n.files[0].image ||
	   n.ack_write.moved.flag && n.ack_write.image != n.files[2].image {return "owner.poll.published_bytes"}
	if p[.Process_Rename].site != {} {
		if !operand_named(n.from, "app.open") || !operand_named(n.to, "app.processing") ||
		   n.from.dir != dir || n.to.dir != dir ||
		   (p[.Process_Sync].site != {}) != (p[.Process_Rename].number == 0) ||
		   (n.rename_sync.site != {} && n.rename_sync.operand != dir) ||
		   !native_within(p[.Process_Sync].site, n.rename_sync.site) ||
		   n.rename_sync.flag != p[.Process_Sync].flag {
			return "claim.rename"
		}
	} else if p[.Process_Sync].site != {} || n.rename_sync.site != {} || n.rename_attempts != 0 {
		return "claim.rename.skipped"
	}
	if n.rename_sync.site != {} && (n.rename_attempts == 0 || n.rename_attempts > 32) {return "claim.sync"}
	if p[.Chain].site != {} {
		if (p[.Stopping].site != {}) != p[.Chain].flag ||
		   (p[.Selection].site != {}) != (p[.Chain].flag && !p[.Stopping].flag) ||
		   (p[.Stopping].site != {} && p[.Stopping].site.entry <= p[.Chain].site.done) ||
		   (p[.Selection].site != {} && p[.Selection].site.entry <= p[.Stopping].site.done) {
			return "owner.poll.prefix"
		}
	}
	if n.poll_failed {
		bad := !n.failure_after.fault || n.failure_after.stamp != {} ||
			n.failure_after.stopping != n.failure_before.stopping ||
			n.failure_after.cache != n.failure_before.cache || !n.signal_after || !n.stopped
		if bad || n.failure_after != n.service || p[.Exit_Chain].site != {} {return "owner.poll.failure"}
	} else if n.failure_after != {} || n.signal_after || n.signal_before {
		return "owner.poll.failure.skipped"
	}
	#partial switch input.op {
	case .ready:
		for i in 1 ..< len(n.files) {
			if n.files[i] != h.files[i] {return "ready.neighbors"}
		}
		if !removal_effect(n.ready_remove, h.files[0], n.files[0], dir) && !n.ready_write.moved.flag {
			return "ready.retirement"
		}
		active := h.who != 0 && h.who == u64(abs(input.arg)) && !h.service.stopping && !h.service.fault
		if (p[.Chain].site != {}) != active {return "ready.admission"}
		if !active {
			if effect.result != .Refused || n.ready_write.site != {} || n.ready_read.site != {} ||
			   n.ready_remove.site != {} || n.service != h.service {return "ready.admission.skipped"}
		} else if p[.Selection].site != {} {
			if n.ready_before != h.service.cache ||
			   n.captured_stamp != (n.failure_before.stamp if n.poll_failed else n.service.stamp if n.captured_attached else {}) ||
			   n.captured_attached != n.service.attached ||
			   (n.ready_remove.site != {}) != (n.captured_stamp == {} && n.ready_before.stamp != {}) ||
			   (n.ready_write.site != {} && (input.arg < 0 || n.ready_drawn != n.ready_write.value ||
			    n.captured_stamp == {} || n.ready_before.stamp == n.captured_stamp)) ||
			   effect.result != (.Ready if n.ready_read.result == .Private && n.ready_read.site != {} && !n.poll_failed else .Refused) {
				return "ready.refresh"
			}
		}
	case .shutdown:
		if input.arg != 1 || h.exited || !n.exited || !n.stopped || n.exit_before != h.service ||
		   p[.Exit_Chain].site == {} || n.exit_after != n.service || n.exit_after.stamp != {} ||
		   n.exit_fault_before != n.exit_before.fault || n.exit_fault_after != n.service.fault ||
		   n.exit_fault_after != (n.exit_fault_before || !n.exit_retired) ||
		   n.exit_retired != (p[.Exit_Chain].flag && n.exit_remove.result) ||
		   (n.exit_remove.site != {}) != p[.Exit_Chain].flag ||
		   (n.exit_remove.site != {} && n.exit_remove.site.entry <= p[.Exit_Chain].site.done) ||
		   !removal_effect(n.exit_remove, h.files[0], n.files[0], dir) ||
		   n.files[1] != h.files[1] || n.files[2] != h.files[2] || n.files[3] != h.files[3] ||
		   effect.result != (.Retired if n.exit_retired else .Fault) {return "shutdown.retirement"}
	case:
		if p[.Exit_Chain].site != {} || n.exit_remove.site != {} || n.exit_before != {} || n.exit_after != {} {
			return "shutdown.skipped"
		}
	}
	return ""
}

@(private)
verify_native_event :: proc(n: ^Native_Row, h: ^Native_History, input: Input, effect: Effect) -> string {
	record, echo: Native_Record
	result := Result.None
	called := false
	switch input.op {
	case .init: return "owner.event.init"
	case .lock:
		if n.transferred != 0 {result = .Elected}
		else if h.who != 0 {result = .Held}
		else if h.epoch < 2 {result = .Refused}
		else {result = effect.result} // The independently checked start selects the history-limit word.
	case .probeLock: result = n.lock_result
	case .hostAttach:
		result = .HostAttached if n.service.attached else .Detached
		if n.service.attached != (input.arg == 1) || (!n.service.attached && (n.service.pending != {} || n.service.accepted != {})) {
			return "owner.attach.state"
		}
	case .ready:
		result = .Ready if n.ready_read.site != {} && n.ready_read.result == .Private && !n.poll_failed else .Refused
	case .freeze: result = .Frozen
	case .submit:
		record, result = n.submitted, .Submitted
	case .renameOpen:
		if n.poll[.Process_Rename].site == {} || !n.rename_sync.flag || n.files[1] != h.files[3] ||
		   n.files[3].status != .Missing || n.stage != 4 {return "claim.rename.result"}
		record, result = n.submitted, .Renamed
	case .readProcess:
		if n.process_read.site == {} || n.process_read.result != .Private ||
		   n.process_read.image != h.files[1].image || n.process_read.pin != h.files[1].pin ||
		   n.decoded != n.process_read.value || n.stage != 5 {return "claim.read.result"}
		record, result = n.decoded, .Read
	case .consume:
		if !n.process_remove.result || n.files[1].status != .Missing {return "claim.retirement.result"}
		record = n.process_read.value if n.process_read.site != {} else h.decoded
		claimed := n.poll[.Claim_Live].flag
		if (n.claim != {}) != claimed || (claimed && (n.claim != record ||
		    n.poll[.Claim_Live].operand != record.expiry || n.stage != 6)) {return "claim.admission.result"}
		result = .Claimed if claimed else .Refused
	case .rotate:
		if n.rotation_before != h.service.cache || n.stage != 1 ||
		   (n.rotation_write.site != {} && n.rotation_write.value != n.rotation_drawn) {return "rotation.result"}
		record = h.claim
		result = .Pending if n.rotation_write.result && n.pending_after == record && record != {} else .Refused
	case .deliver:
		record = h.service.pending
		called = n.delivery_calls == 1
		if (called && (n.delivery_input != record || n.delivery_return != (input.arg == 1))) ||
		   (!called && (n.delivery_input != {} || n.delivery_return)) {return "owner.callback.input"}
		result = .Delivered if called && n.delivery_return else .Refused
	case .takeAck:
		if n.captured_ack == {} || n.ack != n.captured_ack || n.accepted_before != n.captured_ack ||
		   n.accepted_after != {} || n.service.accepted != {} || n.stage != 2 {return "ack.take.result"}
		record, result = n.captured_ack, .InFlight
	case .publishAck, .reply:
		record = h.ack if input.op == .publishAck else n.captured_ack
		if n.ack != {} || n.ack_write.site != {} && n.ack_write.value != record {return "ack.publication.result"}
		result = .Fault if n.poll_failed else .Replied if n.ack_write.result else .Refused
		if result == .Replied {echo = n.ack_write.value}
	case .read:
		if n.files[2].status != .Present || n.files[2] != h.files[2] {return "owner.client.reply_witness"}
		record, result = packet_record(n.files[2].image), n.client_terminal
	case .select:
		if profile_id(n.selected) != u64(input.arg) {return "owner.selection.profile"}
		result = .Invalidated if n.service.stamp == {} else .Selected
	case .generationBoundary:
		if n.stopped {
			if n.service != h.service || n.generation != h.generation {return "owner.generation.refusal"}
			result = .Refused
		} else {
			if n.generation != max(u64) || n.service.stamp.selection_generation != max(u64) ||
			   h.service.stamp.selection_generation != 1 || h.frozen != {} {return "owner.generation.boundary"}
			result = .Max
		}
	case .expire:
		if !n.expired || n.deadline <= 0 {return "owner.expiry"}
		result = .Cut
	case .stop:
		if !n.stopped || !n.service.stopping || n.service.pending != {} || n.service.accepted != {} ||
		   n.files != h.files {return "owner.stop"}
		result = .Cut
	case .crash, .replaceLock: result = .Cut
	case .shutdown: result = .Retired if n.exit_retired else .Fault
	}
	observed, known := wire_request(h, record)
	echoed, echo_known := wire_request(h, echo)
	if input.op == .read {
		if !known || observed != effect.input {return "last.input"}
		if result != effect.result {return "last.result"}
		if !echo_known || echoed != effect.echoed {return "last.echoed"}
		if called != effect.called {return "last.called"}
	}
	if !known || !echo_known || observed != effect.input || echoed != effect.echoed ||
	   result != effect.result || called != effect.called {return "owner.event.native"}
	return ""
}

@(private)
wire_request :: proc(h: ^Native_History, r: Native_Record) -> (Request, bool) {
	if r == {} {return {}, true}
	frozen := h.frozen
	if frozen == {} || r.stamp != frozen.stamp || r.incarnation != frozen.incarnation ||
	   r.challenge != frozen.challenge || r.nonce == {} || r.nonce != h.submission.nonce ||
	   (r.expiry != 1 && r.expiry != h.deadline) {return {}, false}
	return {h.frozen_stamp, 1, r.lock == frozen.lock,
		r.profiles == frozen.profiles && r.materialized == frozen.materialized,
		r.expiry != 1 && r.expiry == h.deadline}, true
}

@(private)
wire_stamp :: proc(h: ^Native_History, r: Native_Record) -> (Stamp, bool) {
	lock: u64
	for known, i in h.lock_pins {
		if known != {} && known == r.lock {lock = u64(i+1)}
	}
	profile := profile_id(r.stamp)
	for identity, i in h.identities {
		if identity.who != 0 && lock != 0 && profile != 0 && identity.owner == r.stamp.owner &&
		   identity.incarnation == r.incarnation && identity.root == r.stamp.root {
			return {identity.who, u64(i+1), lock, r.stamp.selection_generation, profile, h.challenge}, true
		}
	}
	return {}, false
}

@(private)
verify_native_submit :: proc(n: ^Native_Row, h: ^Native_History, fault: int) -> string {
	image := open_image(h.frozen_image, 0, n.deadline)
	original := packet_record(image)
	if h.submission != {} && original != h.submission || n.submission != original {
		return "owner.submit.continuity"
	}
	queued := open_image(h.frozen_image, fault, n.deadline)
	w := n.fixture_submit
	if h.frozen == {} || n.deadline <= 0 || !w.result || w.arg.dir != n.witness_fd ||
	   h.files[3].status != .Missing || n.files[3].status != .Present ||
	   w.image != queued || n.files[3].image != queued {
		return "owner.submit.image"
	}
	expected := packet_record(queued)
	if n.submitted != expected || w.value != expected || n.submitted_at != h.epoch {
		return "owner.submit.fault_operand"
	}
	return ""
}

@(private)
verify_client_custody :: proc(n: ^Native_Row, h: ^Native_History) -> string {
	if n.client_fd < 0 || n.client_fd != h.client.dir || n.root != h.client.root || n.run != h.client.run {
		return "owner.client.directory"
	}
	if n.serial != h.client.serial || n.serial_result != .Contended {return "owner.client.serial"}
	return ""
}

@(private)
verify_physical_read :: proc(n: ^Native_Row, h: ^Native_History, nonce: int) -> string {
	if n.files != h.files {return "owner.client.files"}
	if n.frozen != h.frozen || n.submission != h.submission || n.submitted != h.submitted ||
	   n.submitted_at != h.submitted_at || h.submission == {} {
		return "owner.client.submission"
	}
	if n.expired != h.expired || n.expired_at != h.expired_at || n.deadline != h.deadline ||
	   h.deadline <= 0 || h.submission.expiry != h.deadline {return "owner.client.deadline"}
	if n.service != h.service || n.service_fd != h.service_fd || n.selected != h.selected ||
	   n.captured != h.captured || n.generation != h.generation || n.stopped != h.stopped ||
	   n.incarnation != h.incarnation || n.profiles != h.profiles || n.materialized != h.materialized ||
	   n.claim != h.claim || n.ack != h.ack || n.decoded != h.decoded ||
	   n.stage != h.stage || n.decode != h.decode ||
	   n.retired != h.retired || n.exited != h.exited || n.last_fault != h.fault {
		return "owner.client.state"
	}
	held := h.who != 0
	if n.lock_result != (.Contended if held else .Acquired) {return "owner.client.app_lock.custody"}
	reply := h.files[2]
	original := open_image(h.frozen_image, 0, h.deadline)
	original[7] = 3
	if reply.status != .Present || reply.image != original {return "owner.client.reply_witness"}

	// Use the independently sampled files and custody to prescribe the entire
	// path. A different short circuit can produce the same terminal word.
	trial := &n.client
	live := !h.expired
	chain := live && h.frozen.lock == n.lock
	read_ready := chain && held
	ready := h.files[0]
	record := packet_record(ready.image) if ready.status == .Present else Native_Record{}
	eligible := read_ready && ready.status == .Present &&
		record.stamp.root == h.client.root && record.lock == h.frozen.lock
	bound := eligible && record.stamp == h.submission.stamp && record.incarnation == h.submission.incarnation
	request := h.submission
	request.nonce[0] = u8(nonce)
	exact := bound && packet_record(reply.image) == request
	result := Result.Refused
	if exact {result = .Attached}
	else if read_ready && (!eligible || bound) {result = .Waiting}
	expected := [Client_Site]bool{
		.Deadline = true, .Chain = live, .App_Lock = chain, .Serial_Lock = false, .Pin = read_ready, .Submit = false,
		.Ready = read_ready, .Reply = bound, .Echo_Live = exact,
		.Confirm_Ready = exact, .Confirm_Chain = exact, .Confirm_Live = exact,
	}
	fields := CLIENT_FIELD
	for call, site in trial.calls {
		if (call.site != {}) != expected[site] || call.has_error {return fields[site]}
		if site == .App_Lock && trial.app_contended != read_ready {return fields[site]}
		if !expected[site] {continue}
		valid := false
		switch site {
		case .Deadline: valid = call.flag == live && call.operand == h.deadline
		case .Chain: valid = call.flag == chain
		case .App_Lock: valid = call.number == (-1 if held else 0)
		case .Pin, .Confirm_Chain: valid = call.flag
		case .Ready: valid = client_named_read(trial.ready, ready, 1)
		case .Reply: valid = client_named_read(trial.reply, reply, 3)
		case .Confirm_Ready: valid = client_named_read(trial.confirm, ready, 1)
		case .Echo_Live, .Confirm_Live: valid = call.flag && call.operand == h.deadline
		case .Submit, .Serial_Lock:
		}
		if !valid {return fields[site]}
	}
	if n.client_head != result || n.client_terminal != result {return "owner.client.decision"}
	return ""
}

@(private)
verify_native_projection :: proc(s: Site, n: ^Native_Row, h: ^Native_History, op: Input, effect: Effect, physical: bool,
	projected: Projection, first: ^string) -> bool {
	saved_files := h.files
	if h.frozen != {} {
		if field := verify_client_custody(n, h); field != "" {first^ = field; return false}
	}
	if op.op == .read {
		if physical {
			if field := verify_physical_read(n, h, op.arg); field != "" {first^ = field; return false}
		} else if h.logical_terminal {
			first^ = "owner.client.logical_terminal"
			return false
		}
	}
	if op.op == .replaceLock {
		if h.lock != 1 || n.lock == h.lock_pins[0] || n.lock_result != .Acquired || !n.drop.freed {
			first^ = "owner.lock.replacement"
			return false
		}
		h.lock, h.lock_pins[1] = 2, n.lock
	}
	if n.lock != h.lock_pins[h.lock-1] {first^ = "owner.lock.pin"; return false}
	if op.op == .lock && effect.result == .Elected {
		if h.epoch >= len(h.identities) || (h.epoch > 0 &&
		   (n.drawn_owner == h.identities[h.epoch-1].owner || n.drawn_incarnation == h.identities[h.epoch-1].incarnation)) {
			first^ = "owner.election.identity"
			return false
		}
		h.identities[h.epoch] = {n.drawn_owner, n.drawn_incarnation, n.root, u64(op.arg)}
		h.epoch += 1
		h.who, h.challenge = u64(op.arg), 1
		h.retired, h.exited, h.fault, h.logical_read = false, false, false, false
	} else if op.op == .crash || op.op == .replaceLock {
		if !n.drop.freed || n.drop.site == {} || n.drop.fault != h.service.fault ||
		   n.service != {} || n.lock_result != .Acquired || saved_files != n.files {
			first^ = "owner.drop.custody"
			return false
		}
		for fd in n.drop.fds {
			if fd.site == {} || !fd.flag {first^ = "owner.drop.close"; return false}
		}
		h.who, h.fault = 0, n.drop.fault
	} else if n.drop.site != {} {
		first^ = "owner.drop.skipped"
		return false
	}
	if n.rotation_write.result {h.challenge = 2}
	if n.files[0].status == .Present && n.files[0] != saved_files[0] {
		new_image := n.files[0].image
		if !(n.ready_write.moved.flag && n.ready_write.image == new_image ||
		     n.rotation_write.moved.flag && n.rotation_write.image == new_image) {
			first^ = "ready.publication.identity"
			return false
		}
		stamp, bound := wire_stamp(h, packet_record(new_image))
		if !bound {first^ = "ready.identity"; return false}
		h.named_stamp = stamp
	}
	if n.files[0].status == .Missing {h.named_stamp = {}}
	if op.op == .freeze {
		if h.frozen != {} || n.frozen == {} || n.files[0].status != .Present ||
		   n.files[0] != saved_files[0] || n.frozen != packet_record(n.files[0].image) ||
		   n.frozen.stamp.root != n.root || n.frozen.lock != n.lock || n.client_fd < 0 ||
		   n.serial == {} || n.serial_result != .Contended {
			first^ = "owner.freeze.image"
			return false
		}
		h.frozen, h.frozen_stamp = n.frozen, h.named_stamp
		h.frozen_image = n.files[0].image
		h.client = {n.root, n.run, n.serial, n.client_fd}
	}
	if h.frozen != n.frozen {first^ = "owner.freeze.continuity"; return false}
	if op.op == .submit {
		if field := verify_native_submit(n, h, op.arg); field != "" {first^ = field; return false}
		h.submission, h.submitted, h.submitted_at = n.submission, n.submitted, h.epoch
	} else if n.fixture_submit.site != {} || h.submission != n.submission || h.submitted != n.submitted {
		first^ = "owner.submit.continuity"
		return false
	}
	if h.deadline != 0 && h.deadline != n.deadline ||
	   (h.deadline == 0 && n.deadline != 0 && op.op != .expire && op.op != .submit) ||
	   n.expired != (h.expired || op.op == .expire) || n.submitted_at != h.submitted_at ||
	   (op.op != .expire && n.expired_at != h.expired_at) ||
	   (n.expired && (n.expired_at < n.deadline || n.expired_at < h.expired_at)) {
		first^ = "owner.deadline.continuity"
		return false
	}
	h.deadline, h.expired, h.expired_at = n.deadline, n.expired, n.expired_at
	if op.op == .shutdown {
		h.retired, h.exited = n.exit_retired, true
	}
	if n.retired != h.retired || n.exited != h.exited || n.last_fault != h.fault {
		first^ = "owner.lifetime.continuity"
		return false
	}
	if n.service_fd >= 0 {
		if h.epoch == 0 || h.who == 0 {first^ = "owner.selection.custody"; return false}
		identity := h.identities[h.epoch-1]
		if n.incarnation != identity.incarnation || n.selected.owner != identity.owner ||
		   n.selected.root != identity.root || (n.service.stamp != {} &&
		    (n.service.stamp != n.selected || n.generation != n.selected.selection_generation)) ||
		   (n.service.fault || n.service.stopping) != n.stopped {
			first^ = "owner.selection.identity"
			return false
		}
	} else if n.selected != h.selected || n.service != {} || n.incarnation != {} || n.stopped {
		first^ = "owner.selection.retained"
		return false
	}
	if op.op == .read && !physical {h.logical_read, h.logical_terminal = true, true}
	p := Projection{
		stamp = {h.who, h.epoch, h.lock, n.selected.selection_generation, profile_id(n.selected), h.challenge},
		accepting = h.epoch == 0 || h.who != 0 && !n.stopped, physical = physical,
		host_attached = n.service.attached, submitted_at = h.submitted_at, expired = h.expired,
		fault = n.service.fault if h.who != 0 else h.fault, retired = h.retired,
		ready_bytes = h.named_stamp if physical else {}, decoded = n.stage == 5 && n.decode == .Private,
	}
	if n.stage < 1 || n.stage > 6 {first^ = "owner.poll.stage"; return false}
	if n.frozen != {} {p.frozen = {h.frozen_stamp, 1, true, n.frozen.materialized, true}}
	if n.files[0].status == .Present && p.accepting && n.service.stamp != {} &&
	   n.service.cache == packet_record(n.files[0].image) && n.service.cache.stamp == n.service.stamp {
		p.ready = h.named_stamp
	}
	if n.files[3].status == .Present {
		if packet_record(n.files[3].image) != h.submitted {first^ = "wire.exact_bytes"; return false}
		if saved_files[3].status == .Present && saved_files[3] != n.files[3] {first^ = "wire.pin"; return false}
	}
	if n.files[1].status == .Present && saved_files[3].status == .Present && saved_files[3] != n.files[1] {
		first^ = "process.rename.pin"
		return false
	}
	for file, i in n.files {
		if file.status != .Present || i == 0 {continue}
		r := packet_record(file.image)
		if i == 2 && r != h.submission {first^ = "reply.exact_bytes"; return false}
		request, valid := wire_request(h, r)
		if !valid {first^ = "owner.named_request.identity"; return false}
		switch i {
		case 1: p.process_bytes = request
		case 2: if !h.logical_read {p.reply = request}
		case 3: p.wire = request
		}
	}
	local := [?]Native_Record{n.claim, n.service.pending, n.service.accepted, n.ack}
	output := [?]^Request{&p.claimed, &p.pending, &p.accepted, &p.ack}
	for r, i in local {
		request, valid := wire_request(h, r)
		if !valid {first^ = "owner.mailbox.identity"; return false}
		output[i]^ = request
	}
	if field := verify_native_event(n, h, op, effect); field != "" {
		first^ = field
		return false
	}
	if physical && op.op == .read && !compare_projection(s, first, "s.read", h.projection, p) {return false}
	if !compare_projection(s, first, "s.native", p, projected) {return false}
	h.projection = p
	h.files, h.service, h.selected = n.files, n.service, n.selected
	h.claim, h.ack, h.decoded, h.generation = n.claim, n.ack, n.decoded, n.generation
	h.captured, h.stage, h.decode, h.service_fd = n.captured, n.stage, n.decode, n.service_fd
	h.incarnation, h.profiles, h.materialized, h.stopped = n.incarnation, n.profiles, n.materialized, n.stopped
	return true
}
