#+build darwin
package owner

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import app "../../../../odin/appservice"
import approot "../../../../odin/approot"
import lc "../../../../odin/localconfig"
import link "../../transport/link"

@(private)
profile_id :: proc(stamp: app.Desktop_Stamp) -> u64 {
	stamp := stamp
	if int(stamp.profile_n) <= len(stamp.profile) {
		switch string(stamp.profile[:stamp.profile_n]) {
		case "default": return 1
		case "other": return 2
		}
	}
	return 0
}

@(private)
project_ready :: proc(s: Site, f: ^Fixture, r: Native_Record) -> (Stamp, bool) {
	lock: u64
	for pin, i in f.lock_pins {
		if pin.inode != 0 && r.lock == pin {lock = u64(i + 1)}
	}
	for identity, i in f.identities[:f.epoch] {
		if r.stamp.owner == identity.owner && r.incarnation == identity.incarnation &&
		   r.stamp.root == identity.root && lock != 0 && profile_id(r.stamp) != 0 {
			return {identity.who, u64(i + 1), lock, r.stamp.selection_generation,
				profile_id(r.stamp), f.challenge}, true
		}
	}
	return {}, fail(s, "ready.identity", "known owner, incarnation, root, lock and profile", "unrecognized")
}

@(private)
project_request :: proc(s: Site, f: ^Fixture, r: Native_Record) -> (request: Request, success: bool) {
	if r == {} {return {}, true}
	frozen := packet_record(f.frozen_image)
	nonce: [32]u8
	nonce[0] = 1
	if !same(s, "request.frozen_identity", true, f.frozen_image != {} &&
		r.nonce == nonce && r.stamp == frozen.stamp &&
		r.incarnation == frozen.incarnation && r.challenge == frozen.challenge &&
		(r.expiry == 1 || r.expiry == f.request_deadline)) {
		return {}, false
	}
	stamp := project_ready(s, f, frozen) or_return
	return {stamp, 1, r.lock == frozen.lock,
		r.profiles == frozen.profiles && r.materialized == frozen.materialized,
		r.expiry != 1 && r.expiry == f.request_deadline}, true
}

@(private)
observe :: proc(s: Site, f: ^Fixture) -> (projection: Projection, success: bool) {
	p := Projection{
		stamp = f.stamp, physical = f.physical, submitted_at = f.submitted_at,
		expired = f.expired, fault = f.fault, retired = f.retired, accepting = f.epoch == 0,
	}
	if f.frozen_image != {} {
		stamp := project_ready(s, f, packet_record(f.frozen_image)) or_return
		p.frozen = {stamp, 1, true, true, true}
	}
	images := snapshot_names(s, f.run) or_return
	if f.physical && images[0].status == .Present {
		p.ready_bytes = project_ready(s, f, packet_record(images[0].image)) or_return
	}
	if f.owner != nil {
		o := f.owner
		sync.mutex_lock(&o.selection)
		defer sync.mutex_unlock(&o.selection)
		live_stamp := app.desktop_owner_observe(o)
		sync.mutex_lock(&o.state)
		p.host_attached, p.accepting = o.attached, !o.stopping && !o.fault
		pending, accepted := o.pending, o.accepted
		sync.mutex_unlock(&o.state)
		p.fault = o.fault
		p.pending = project_request(s, f, pending) or_return
		p.accepted = project_request(s, f, accepted) or_return
		if live_stamp != {} {
			if !same(s, "owner.observed_identity", true, o.owner_id == live_stamp.owner && o.pin == live_stamp.root) ||
			   !same(s, "owner.generation", o.generation, live_stamp.selection_generation) {return {}, false}
			p.stamp = {f.who, f.epoch, f.lock, live_stamp.selection_generation, profile_id(live_stamp), f.challenge}
		} else if p.accepting {
			catalog: lc.Catalog
			if !same(s, "selection.exhausted", max(u64), o.generation) ||
			   !same(s, "selection.catalog", lc.Catalog_Reason.None, lc.catalog_observe(f.profiles, &catalog)) {return {}, false}
			name := lc.name_string(&catalog.active)
			if !same(s, "selection.profile", true, name == "default" || name == "other") {return {}, false}
			p.stamp = {f.who, f.epoch, f.lock, 0, 1 if name == "default" else 2, f.challenge}
		}
		if p.accepting && p.host_attached && live_stamp != {} && images[0].status == .Present {
			r := packet_record(images[0].image)
			if r.stamp == live_stamp {
				if !same(s, "ready.record", true, o.ready == r) {return {}, false}
				_, verified := app.desktop_owner_launch(o, live_stamp)
				if !same(s, "ready.launch_pin", true, verified) {return {}, false}
				p.ready = project_ready(s, f, r) or_return
			}
		}
	}
	if images[1].status == .Present {
		p.process_bytes = project_request(s, f, packet_record(images[1].image)) or_return
	}
	if images[2].status == .Present {
		r := packet_record(images[2].image)
		p.reply = project_request(s, f, r) or_return
		original := open_image(f.frozen_image, 0, f.request_deadline)
		original[7] = 3
		if !same(s, "reply.exact_bytes", true, images[2].image == original) {return {}, false}
	}
	if images[3].status == .Present {
		if !same(s, "wire.exact_bytes", true, images[3].image == f.submitted_image) {return {}, false}
		p.wire = project_request(s, f, packet_record(images[3].image)) or_return
	}
	return p, true
}

@(private)
Delivery :: struct {accept: bool, calls: int}

@(private)
accept_open :: proc(user: rawptr) -> bool {
	d := (^Delivery)(user)
	d.calls += 1
	return d.accept
}

@(private)
shutdown :: proc(s: Site, f: ^Fixture, allow_retire: bool) -> (result: Result, success: bool) {
	o := f.owner
	if o == nil {return {}, fail(s, "shutdown.owner", "elected owner", "absent")}
	if !allow_retire {
		return {}, fail(s, "shutdown.retirement_attempt", "failure before unlink of intact private READY",
			"unavailable through the public service")
	}
	before := snapshot_names(s, f.run) or_return
	error_name := run_owner_exit(o)
	after := snapshot_names(s, f.run) or_return
	sync.mutex_lock(&o.selection)
	fault := o.fault
	sync.mutex_unlock(&o.selection)
	if !same(s, "shutdown.status", "desktop-owner" if fault else "", error_name) {return {}, false}
	for i in 1 ..< len(before) {
		if !same(s, "shutdown.mailbox_files_preserved", true, before[i] == after[i]) {return {}, false}
	}
	held := contender_held(s, f) or_return
	if !same(s, "shutdown.lock_contended", true, held) {return {}, false}
	if after[0].status == .Missing && !fault {
		f.retired = true
		return .Retired, true
	}
	return {}, fail(s, "shutdown.retirement", "observed unlink and sync verdict",
		"the service's combined fault result does not establish retirement")
}

@(private)
run_owner_exit :: proc(o: ^app.Desktop_Owner) -> string {
	stop: app.Signal
	app.signal_stop(&stop)
	service := app.desktop_owner_service(o)
	return service.run(service.data, &stop)
}

@(private)
advance :: proc(s: Site, f: ^Fixture, input: Input, before: Projection) -> (e: Effect, success: bool) {
	arg := input.arg
	switch input.op {
	case .init:
	case .lock:
		e.result = elect(s, f, u64(arg)) or_return
	case .probeLock:
		if !prepare_initial_probe(s, f) {return {}, false}
		held := contender_held(s, f) or_return
		e.result = .Contended if held else .Acquired
	case .hostAttach:
		app.desktop_owner_attached(f.owner, arg == 1)
		e.result = .HostAttached if arg == 1 else .Detached
	case .ready:
		if f.owner != nil && u64(abs(arg)) != f.who {
			held := contender_held(s, f) or_return
			if !same(s, "ready.contender.held", true, held) {return {}, false}
		} else if f.owner != nil && before.accepting {
			return {}, fail(s, "ready.native_cut", "refresh READY alone under selection lock",
				"public service also drains ack and claims OPEN")
		}
		e.result = .Refused
	case .freeze:
		image, status := read_image(f.run, "app.ready")
		if !same(s, "freeze.status", File_Status.Present, status) ||
		   !same(s, "freeze.ready", true, valid_record(image, 1) && before.ready != {} && f.frozen_image == {}) {
			return {}, false
		}
		f.frozen_image = image
		e.result = .Frozen
	case .submit:
		if !same(s, "submit.frozen", true, f.frozen_image != {}) {return {}, false}
		if f.request_deadline == 0 {
			f.request_deadline = time.tick_add(time.tick_now(), 5 * time.Second)._nsec
			if f.expired {f.request_deadline = time.tick_now()._nsec}
		}
		f.submitted_image = open_image(f.frozen_image, arg, f.request_deadline)
		if !same(s, "submit.write", true, write_image(f.run, "app.open", f.submitted_image)) {return {}, false}
		f.submitted_at = f.epoch
		e.input = project_request(s, f, packet_record(f.submitted_image)) or_return
		e.result = .Submitted
	case .renameOpen, .readProcess, .consume:
		if !same(s, "claim.submittedAt", u64(arg), f.submitted_at) {return {}, false}
		return {}, fail(s, "claim.native_cut", "separate native rename, read and retire/validate observations",
			"poll_owner keeps PROCESS and decoded request inside one private turn")
	case .rotate:
		return {}, fail(s, "rotate.native_cut", "native challenge publication and pending admission after claim",
			"poll_owner keeps a validated request in a local variable")
	case .deliver:
		d := Delivery{accept = arg == 1}
		app.desktop_owner_deliver(f.owner, &d, accept_open)
		if d.calls > 1 {return {}, fail(s, "deliver.callback.count", "0 or 1", d.calls)}
		e.input, e.called = before.pending, d.calls == 1
		e.result = .Delivered if d.calls == 1 && d.accept else .Refused
	case .takeAck, .publishAck, .reply:
		return {}, fail(s, "ack.native_cut", "accepted transfer and reply publication before OPEN inspection",
			"poll_owner takes ack into local storage and can claim OPEN before returning")
	case .read:
		return {}, fail(s, "read.native_cut", "one submitted iteration with lookup and final checks",
			"public Open owns nonce generation, first submission, retries and the deadline")
	case .select:
		e.result = select_profile(s, f, arg) or_return
	case .generationBoundary:
		o := f.owner
		if o == nil {return {}, fail(s, "generationBoundary.owner", "elected owner", "absent")}
		if !before.accepting {
			d: Delivery
			changed := app.desktop_owner_change(o, &d, accept_open)
			if !same(s, "generationBoundary.change", false, changed) ||
			   !same(s, "generationBoundary.callback.count", 0, d.calls) {return {}, false}
			e.result = .Refused
			break
		}
		sync.mutex_lock(&o.selection)
		sync.mutex_lock(&o.state)
		if o.generation != 1 || o.stamp.selection_generation != 1 || f.frozen_image != {} {
			sync.mutex_unlock(&o.state)
			sync.mutex_unlock(&o.selection)
			return {}, fail(s, "generationBoundary.preimage", "live generation 1 before freeze", "invalid")
		}
		o.generation = max(u64)
		o.stamp.selection_generation = max(u64)
		sync.mutex_unlock(&o.state)
		sync.mutex_unlock(&o.selection)
		e.result = .Max
	case .expire:
		for time.tick_now()._nsec < f.request_deadline {time.sleep(time.Millisecond)}
		f.expired = true
		e.result = .Cut
	case .stop:
		app.desktop_owner_stop(f.owner)
		e.result = .Cut
	case .shutdown:
		e.result = shutdown(s, f, arg == 1) or_return
	case .crash, .replaceLock:
		if !close_owner(s, f) {return {}, false}
		f.stamp.owner = 0
		if input.op == .replaceLock {
			if !replace_lock(s, f) {return {}, false}
			f.stamp.lock = f.lock
		}
		e.result = .Cut
	}
	return e, true
}

@(private)
cleanup :: proc(s: Site, f: ^Fixture) -> bool {
	closed := close_owner(s, f)
	run_closed := f.run < 0 || same(s, "fixture.run.close", posix.result.OK, posix.close(f.run))
	removed := same(s, "fixture.home.remove", nil, os.remove_all(f.home))
	return closed && run_closed && removed
}

@(private)
replay :: proc(path: string, rows: []State, physical: bool, allocator: mem.Allocator, scratch := "") -> bool {
	s := Site{path, 0}
	home_buf: [posix.PATH_MAX]u8
	home := private_home(s, &home_buf, scratch) or_return
	profiles_buf: [approot.MAX_PATH]u8
	f := Fixture{home = home, allocator = allocator, run = -1, lock = 1, stamp = {lock = 1}, physical = physical}
	ok := setup_profiles(s, &f, &profiles_buf) && prepare_initial_probe(s, &f)
	before: Projection
	for row, index in rows {
		if !ok {break}
		s.step = index
		e, acted := advance(s, &f, row.input, before)
		if !acted {ok = false; break}
		observed, measured := observe(s, &f)
		if !measured {ok = false; break}
		ok = compare(s, row, e, observed)
		f.stamp = observed.stamp
		before = observed
	}
	clean := cleanup(s, &f)
	return ok && clean
}

@(private)
OP_CODE :: [Op]u16 {
	.init = 1, .lock = 2, .probeLock = 3, .hostAttach = 4, .ready = 5,
	.freeze = 6, .submit = 7, .renameOpen = 8, .readProcess = 9,
	.consume = 10, .rotate = 11, .deliver = 12, .takeAck = 13, .publishAck = 14,
	.reply = 15, .read = 16, .select = 17, .generationBoundary = 18, .expire = 19,
	.stop = 20, .crash = 21, .replaceLock = 22, .shutdown = 23,
}

@(private)
RESULT_CODE :: [27]Result {
	.None, .Elected, .Held, .HostAttached, .Detached, .Ready, .Refused,
	.Frozen, .Submitted, .Claimed, .Pending, .Delivered, .Replied, .Attached,
	.Invalidated, .Selected, .Max, .Cut, .HistoryLimit, .Acquired, .Contended,
	.Renamed, .Read, .InFlight, .Fault, .Waiting, .Retired,
}

@(private)
request_body :: proc(input: Input, buf: []u8) -> []u8 {
	cur := link.Cursor{data = buf}
	if input.op == .init {
		link.put_be(&cur, u8(1))
		link.put_be(&cur, u16(0))
	} else {
		link.put_be(&cur, u8(2))
		codes := OP_CODE
		link.put_be(&cur, codes[input.op])
	}
	switch input.op {
	case .lock, .probeLock, .read, .select:
		link.put_be(&cur, u16(input.arg))
	case .ready:
		link.put_i64(&cur, i64(input.arg))
	case .hostAttach, .rotate, .deliver, .publishAck, .shutdown:
		link.put_bool(&cur, input.arg == 1)
	case .submit:
		link.put_be(&cur, u16(input.arg + 1))
	case .init, .freeze, .renameOpen, .readProcess, .consume, .takeAck, .reply,
	     .generationBoundary, .expire, .stop, .crash, .replaceLock:
		// These have no explicit operand. last.arg on claim comes from the
		// actual retained submission and is checked in the returned event.
	}
	return nil if cur.bad else buf[:cur.offset]
}

@(private)
get_stamp :: proc(c: ^link.Cursor) -> (r: Stamp) {
	r.owner = link.get_be(c, u64)
	r.epoch = link.get_be(c, u64)
	r.lock = link.get_be(c, u64)
	r.generation = link.get_be(c, u64)
	r.profile = link.get_be(c, u64)
	r.challenge = link.get_be(c, u64)
	if r.owner > 2 || r.epoch > 2 || r.lock > 2 || r.profile > 2 || r.challenge > 2 ||
	   (r.generation > 3 && r.generation != max(u64)) {c.bad = true}
	return
}

@(private)
get_request :: proc(c: ^link.Cursor) -> (r: Request) {
	r.stamp = get_stamp(c)
	r.nonce = link.get_be(c, u64)
	r.chain = link.get_bool(c)
	r.materialized = link.get_bool(c)
	r.live = link.get_bool(c)
	if r.nonce > 1 {c.bad = true}
	return
}

@(private)
get_projection :: proc(c: ^link.Cursor) -> (r: Projection) {
	r.stamp = get_stamp(c)
	r.ready = get_stamp(c)
	r.frozen = get_request(c)
	r.wire = get_request(c)
	r.claimed = get_request(c)
	r.pending = get_request(c)
	r.accepted = get_request(c)
	r.reply = get_request(c)
	r.host_attached = link.get_bool(c)
	r.submitted_at = link.get_be(c, u64)
	r.expired = link.get_bool(c)
	r.accepting = link.get_bool(c)
	r.physical = link.get_bool(c)
	r.ready_bytes = get_stamp(c)
	r.ack = get_request(c)
	r.fault = link.get_bool(c)
	r.retired = link.get_bool(c)
	r.process_bytes = get_request(c)
	r.decoded = link.get_bool(c)
	if r.submitted_at > 2 {c.bad = true}
	return
}

@(private)
get_result :: proc(c: ^link.Cursor) -> Result {
	code := link.get_be(c, u16)
	if code == 0 || int(code) > len(RESULT_CODE) {c.bad = true; return .None}
	codes := RESULT_CODE
	return codes[code - 1]
}

@(private)
get_effect :: proc(c: ^link.Cursor, input: Input) -> Effect {
	codes := OP_CODE
	if link.get_be(c, u16) != codes[input.op] || link.get_i64(c) != i64(input.arg) {c.bad = true}
	r := Effect{}
	r.input = get_request(c)
	r.result = get_result(c)
	r.echoed = get_request(c)
	r.called = link.get_bool(c)
	return r
}

@(private)
row_cut :: proc(c: ^link.Cursor, expected: u16) -> bool {
	id := link.get_be(c, u16)
	occurrence := link.get_be(c, u32)
	attempted := link.get_be(c, u32)
	completed := link.get_be(c, u32)
	native := link.get_i64(c)
	return !c.bad && id == expected && occurrence == 1 && attempted == 1 && completed == 1 && native == 0
}

@(private)
get_pin :: proc(c: ^link.Cursor) -> link.Pin {
	return {link.get_be(c, u64), link.get_be(c, u64), link.get_be(c, u32), link.get_be(c, u32)}
}

@(private)
posix_pin :: proc(st: ^posix.stat_t) -> link.Pin {
	return {u64(st.st_dev), u64(st.st_ino), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}
}

@(private)
initial_run :: proc(root: ^link.Path, pin: link.Pin) -> (posix.FD, bool) {
	fd := posix.open(cstring(raw_data(root[:])), {.CLOEXEC, .NOFOLLOW, .DIRECTORY})
	if fd < 0 {return -1, false}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || posix_pin(&st) != pin {
		_ = posix.close(fd)
		return -1, false
	}
	for part in ([?]cstring{"home", ".noko", "nokoapp", "run"}) {
		child := posix.openat(fd, part, {.CLOEXEC, .NOFOLLOW, .DIRECTORY})
		named: posix.stat_t
		ok := child >= 0 && posix.fstat(child, &st) == .OK &&
			posix.fstatat(fd, part, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
			posix_pin(&st) == posix_pin(&named) && st.st_uid == posix.geteuid() &&
			u32(transmute(posix._mode_t)st.st_mode) == 0o40700
		closed := posix.close(fd) == .OK
		if !ok || !closed {
			if child >= 0 {_ = posix.close(child)}
			return -1, false
		}
		fd = child
	}
	return fd, true
}

@(private)
verify_init_cuts :: proc(c: ^link.Cursor, run: posix.FD, prior: ^link.Pin) -> (string, bool) {
	if link.get_be(c, u32) != 5 || !row_cut(c, 1) || get_result(c) != .Acquired {return "init.app.lock", false}
	lock_pin := get_pin(c)
	if prior^ != {} && prior^ != lock_pin {return "init.app.lock.continuity", false}
	lock := posix.openat(run, "app.lock", {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if lock < 0 {return "init.app.lock.open", false}
	fd_meta, named: posix.stat_t
	pinned := posix.fstat(lock, &fd_meta) == .OK &&
		posix.fstatat(run, "app.lock", &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		private_record_meta(&fd_meta) && private_record_meta(&named) &&
		posix_pin(&fd_meta) == posix_pin(&named) && posix_pin(&fd_meta) == lock_pin
	free := pinned && fixture_flock(i32(lock), 2 | 4) == 0
	closed := posix.close(lock) == .OK
	if !free || !closed {return "init.app.lock.custody", false}
	prior^ = lock_pin
	for name, index in ([4]cstring{"app.ready", "app.processing", "app.reply", "app.open"}) {
		if !row_cut(c, u16(index + 2)) || link.get_be(c, u16) != 1 ||
		   link.get_be(c, u32) != 0 || read_snapshot(run, name).status != .Missing {
			return string(name), false
		}
	}
	return "init.end", link.get_be(c, u32) == 0 && link.exact(c)
}

@(private)
REMOTE_FIELDS :: [12]string {
	"", "schedule", "owner.chain", "owner.election.retirement_attempts", "fixture.setup",
	"ready.publication", "claim.native_cut", "rotation.publication", "ack.publication",
	"client.native_cut", "shutdown.retirement", "fixture.cleanup",
}

@(private)
read_remote_failure :: proc(cur: ^link.Cursor, cut: ^link.First_Cut) -> bool {
	status := link.get_be(cur, u8)
	field := link.get_be(cur, u16)
	cut.remoteError = link.get_i64(cur)
	cleanup := link.get_be(cur, u32)
	if !link.exact(cur) || (status != 2 && status != 3) || field == 0 || int(field) >= len(REMOTE_FIELDS) {
		return false
	}
	fields := REMOTE_FIELDS
	cut.field = fields[field]
	if cleanup != 0 {fmt.eprintln("owner peer cleanup errors", cleanup)}
	return true
}

@(private)
bound_rows :: proc(path: string, rows: []State, client: ^link.Client, root: ^link.Path,
	pin: link.Pin, id: link.Identity, cut: ^link.First_Cut) -> link.Error {
	actual: Projection
	lock_pin: link.Pin
	history := Native_History{lock = 1}
	home := fmt.tprintf("%s/home", string(cstring(raw_data(root[:]))))
	for row, i in rows {
		cut^ = {row = u32(i), occurrence = 1, field = "reply.frame"}
		s := Site{path, i}
		buffer: [11]u8
		request := request_body(row.input, buffer[:])
		body, err := link.exchange(client, u32(i), request, max(u64))
		cur := link.Cursor{data = body}
		// Link checks the reply's request digest, action and op against the
		// actual frame before returning the borrowed body.
		_ = link.take(&cur, 35)
		if err != .None {
			if err == .Remote && !read_remote_failure(&cur, cut) {return .Frame}
			return err
		}
		if link.get_be(&cur, u8) != 1 {return .Frame}
		has_before := link.get_bool(&cur)
		if has_before != (i != 0) {return .Frame}
		if has_before {
			cut.field = "s.before.continuity"
			before := get_projection(&cur)
			if cur.bad || !compare_projection(s, &cut.field, "s.before", actual, before) {return .State}
		}
		cut.field = "last.operation"
		event := get_effect(&cur, row.input)
		if cur.bad {return .Frame}
		actual = get_projection(&cur)
		cut.field = "owner.projection"
		if cur.bad {return .Frame}
		run, opened := initial_run(root, pin)
		if !opened {cut.field = "owner.run.custody"; return .Path}
		field: string
		legacy := row.input.op == .init || (row.input.op == .probeLock && history.epoch == 0)
		if legacy {
			measured: bool
			field, measured = verify_init_cuts(&cur, run, &lock_pin)
			if !measured {cut.field = field}
			if measured {
				history.lock_pins[0] = {lock_pin.device, lock_pin.inode}
				for &file in history.files {file.status = .Missing}
				if actual != (Projection{stamp = {lock = 1}, accepting = true, physical = id.start == .Physical}) ||
				   event != (Effect{result = .None if i == 0 else .Acquired}) {cut.field = "init.state"}
				else {cut.field = ""}
			}
		} else {
			native: Native_Row
			field = native_row(&cur, &native, row.input, event.result, id.start == .Physical)
			input := row.input
			if field == "" {field = verify_stop_files(&native, run)}
			if field == "" && !verify_selected_catalog(&native, home) {field = "owner.selection.catalog"}
			if field == "" {field = verify_election_wire(&native, &history, input, event.result, id.start == .Physical)}
			if field == "" {field = verify_poll_wire(&native, &history, input, event)}
			cut.field = field
			if field == "" && !verify_native_projection(s, &native, &history, input, event, id.start == .Physical, actual, &cut.field) {
				if cut.field == "" {cut.field = "owner.native.projection"}
			}
		}
		closed := posix.close(run) == .OK
		if cut.field != "" {return .State}
		if !closed {cut.field = "owner.run.close"; return .Close}
		if !compare(s, row, event, actual, &cut.field) ||
		   !safe_owner_observation(s, row.input, event, actual, &cut.field) {return .State}
		if err = link.checkpoint(client); err != .None {return err}
	}
	cut.field = "close"
	return link.finish(client)
}

@(private)
replay_private :: proc(path: string, rows: []State, plan: ^link.Plan, id: link.Identity,
	root: ^link.Path, pin: link.Pin, allocator: mem.Allocator, projection_owned: ^bool) -> bool {
	s := Site{path, 0}
	slash := strings.last_index_byte(path, '/')
	if slash <= 0 {return fail(s, "launch.output", "private absolute directory", path)}
	output := path[:slash]
	logs: link.Diagnostic_Logs
	client: link.Client
	cut := link.First_Cut{field = "diagnostics"}
	now, clock_error := link.now_ms()
	if clock_error != .None {return fail(s, "launch.clock", link.Error.None, clock_error)}
	parent, err := link.create_diagnostics(&logs, output, now+link.STEP_MS)
	if err == .None {
		cut.field = "launch.open"
		err = link.open(&client, plan, parent, allocator)
		if client.projection_consumed {projection_owned^ = false}
	}
	if err == .None {err = bound_rows(path, rows, &client, root, pin, id, &cut)}
	_ = link.abort(&client)
	cleanup: [1]link.Error
	count := 0
	if projection_owned^ {
		projection_owned^ = false
		if posix.close(link.PROJECTION_FD) != .OK {
			cleanup[count] = .Close
			count += 1
		}
	}
	ended, end_error := link.now_ms()
	if end_error != .None {ended = now}
	report := link.finish_diagnostics(&logs, &client, id, output, ended+link.STEP_MS, err,
		&cut if err != .None else nil, cleanup[:count])
	if err != .None {
		s.step = int(cut.row)
		return fail(s, cut.field, link.Error.None, err)
	}
	return same(s, "companion.report", link.Error.None, report)
}

@(private)
same_client :: proc(r: Request, stamp: Stamp) -> bool {
	captured := r.stamp
	return r.nonce != 0 && r.chain && r.materialized && r.live &&
		captured.owner == stamp.owner && captured.epoch == stamp.epoch && captured.lock == stamp.lock &&
		captured.profile == stamp.profile && captured.generation == stamp.generation && stamp.generation != 0
}

@(private)
safe_physical_read :: proc(input: Input, event: Effect, p: Projection) -> bool {
	reading := p.physical && input.op == .read
	if !reading {return event.result != .Waiting}
	live_lock := !p.expired && p.stamp.owner != 0 && p.frozen.stamp.lock == p.stamp.lock
	eligible := p.ready_bytes != {} && p.ready_bytes.lock == p.frozen.stamp.lock
	bound_client := same_client(p.frozen, p.ready_bytes)
	exact := p.reply == p.frozen && p.frozen.nonce == u64(input.arg)
	return p.reply != {} && p.reply == event.input &&
		(event.result == .Waiting) == (live_lock && (!eligible || (bound_client && p.frozen.nonce != u64(input.arg)))) &&
		(event.result == .Refused) == (!live_lock || (eligible && !bound_client)) &&
		(event.result == .Attached) == (live_lock && eligible && bound_client && exact)
}

@(private)
safe_owner_observation :: proc(s: Site, input: Input, event: Effect, p: Projection, first: ^string = nil) -> bool {
	return measure(s, first, "safe.physicalRead", true, safe_physical_read(input, event, p)) &&
		measure(s, first, "safe.namedReady", true, !p.physical || p.ready == {} || p.ready == p.ready_bytes) &&
		measure(s, first, "safe.namedReply", true, !p.physical || p.reply == {} || p.reply == p.frozen) &&
		measure(s, first, "safe.election", true, !p.physical || input.op != .lock || event.result != .Elected ||
			(p.ready == {} && p.ready_bytes == {} && p.process_bytes == {} && !p.decoded && p.reply == {})) &&
		measure(s, first, "safe.priorPins", true, !p.physical || input.op != .lock || event.result != .Refused ||
			(p.stamp.owner == 0 && p.stamp.epoch < 2 && p.ready_bytes != {} && p.ready_bytes.lock != p.stamp.lock)) &&
		measure(s, first, "safe.decoded", true, !p.decoded || (p.physical && p.process_bytes != {})) &&
		measure(s, first, "safe.processing", true, p.process_bytes == {} || (p.physical && p.wire == {} && p.claimed == {})) &&
		measure(s, first, "safe.ack", true, p.ack == {} || (p.physical && same_client(p.ack, p.stamp))) &&
		measure(s, first, "safe.retired", true, !p.retired || (p.ready == {} && !p.accepting)) &&
		measure(s, first, "safe.ready", true, p.ready == {} ||
			(p.ready == p.stamp && p.stamp.owner != 0 && p.accepting && p.stamp.generation != 0)) &&
		measure(s, first, "safe.claimed", true, p.claimed == {} ||
			(same_client(p.claimed, p.stamp) && p.claimed.stamp.challenge == p.stamp.challenge)) &&
		measure(s, first, "safe.pending", true, p.pending == {} ||
			(p.host_attached && p.accepting && same_client(p.pending, p.stamp) &&
			 p.pending.stamp.challenge == 1 && p.stamp.challenge == 2)) &&
		measure(s, first, "safe.accepted", true, p.accepted == {} ||
			(p.host_attached && p.accepting && same_client(p.accepted, p.stamp))) &&
		measure(s, first, "safe.replied", true, event.result != .Replied ||
			(p.accepted == {} && p.reply == event.input && event.echoed == event.input)) &&
		measure(s, first, "safe.attached", true, event.result != .Attached ||
			(input.op == .read && event.input == p.frozen && event.input.nonce == u64(input.arg))) &&
		measure(s, first, "safe.logicalAttached", true, p.physical || event.result != .Attached ||
			(p.ready == p.stamp && !p.expired && same_client(event.input, p.ready))) &&
		measure(s, first, "safe.physicalAttached", true, !p.physical || event.result != .Attached ||
			(p.reply == event.input && p.stamp.owner != 0 && !p.expired && p.ready_bytes != {} &&
			 p.ready_bytes.lock == p.stamp.lock && same_client(event.input, p.ready_bytes) &&
			 p.ready_bytes.owner == p.stamp.owner && p.ready_bytes.epoch == p.stamp.epoch)) &&
		measure(s, first, "safe.called", true, !event.called ||
			(input.op == .deliver && p.host_attached && p.accepting && p.pending == {} &&
			 !p.expired && same_client(event.input, p.stamp))) &&
		measure(s, first, "safe.delivered", true, event.result != .Delivered ||
			(event.called && input.arg == 1 && p.accepted == event.input)) &&
		measure(s, first, "safe.exhausted", true, p.stamp.generation != 0 ||
			(p.ready == {} && p.pending == {} && p.accepted == {}))
}

@(private)
control_owner_wire :: proc() -> bool {
	buffer: [11]u8
	golden := [?]struct{input: Input, packet: string}{
		{{.init, 0}, "\x01\x00\x00"},
		{{.lock, 2}, "\x02\x00\x02\x00\x02"},
		{{.ready, -1}, "\x02\x00\x05\xff\xff\xff\xff\xff\xff\xff\xff"},
		{{.submit, 0}, "\x02\x00\x07\x00\x01"},
		{{.submit, 3}, "\x02\x00\x07\x00\x04"},
		{{.renameOpen, 2}, "\x02\x00\x08"},
		{{.readProcess, 2}, "\x02\x00\x09"},
		{{.consume, 2}, "\x02\x00\x0a"},
		{{.deliver, 0}, "\x02\x00\x0c\x00"},
		{{.publishAck, 1}, "\x02\x00\x0e\x01"},
		{{.generationBoundary, 0}, "\x02\x00\x12"},
	}
	for c in golden {
		if string(request_body(c.input, buffer[:])) != c.packet {return false}
	}
	// Independently fixed cut header. Every byte of site, occurrence,
	// attempted, completed and native error matters.
	header := "\x00\x01\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00"
	cut: [22]u8
	copy(cut[:], header)
	baseline := link.Cursor{data = cut[:]}
	if !row_cut(&baseline, 1) || !link.exact(&baseline) {return false}
	for _, i in cut {
		cut[i] ~= 1
		cur := link.Cursor{data = cut[:]}
		if row_cut(&cur, 1) {return false}
		cut[i] ~= 1
	}
	for n in 0 ..< len(cut) {
		cur := link.Cursor{data = cut[:n]}
		if row_cut(&cur, 1) {return false}
	}
	return true
}
