#+build darwin
package owner

import "core:mem"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:time"
import app "../../../../odin/appservice"
import approot "../../../../odin/approot"
import lc "../../../../odin/localconfig"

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
	before := snapshot_names(s, f.run) or_return
	fd: posix.FD = -1
	if !allow_retire {
		if before[0].status != .Present {
			return {}, fail(s, "shutdown.failure_cut", "injected retirement failure before unlink",
				"missing READY succeeds without unlink")
		}
		fd = posix.openat(f.run, "app.ready", {.CLOEXEC, .NOFOLLOW})
		if fd < 0 {return {}, fail(s, "shutdown.immutable.open", "private READY", posix.errno())}
		if fixture_fchflags(i32(fd), 2) != 0 {
			closed := posix.close(fd)
			return {}, fail(s, "shutdown.immutable.set", "UF_IMMUTABLE installed", closed)
		}
	}
	// A pre-stopped service signal runs the real exit path without polling.
	stop: app.Signal
	app.signal_stop(&stop)
	service := app.desktop_owner_service(o)
	error_name := service.run(service.data, &stop)
	if fd >= 0 {
		cleared := fixture_fchflags(i32(fd), 0) == 0
		closed := posix.close(fd)
		if !same(s, "shutdown.immutable.clear", true, cleared) ||
		   !same(s, "shutdown.immutable.close", posix.result.OK, closed) {return {}, false}
	}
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
	if after[0].status == .Present && fault &&
	   same(s, "shutdown.ready_retained", true, before[0] == after[0]) {
		return .Fault, true
	}
	return {}, fail(s, "shutdown.retirement", "observed unlink and sync verdict",
		"the service's combined fault result does not establish retirement")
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
replay :: proc(path: string, rows: []State, physical: bool, allocator: mem.Allocator) -> bool {
	s := Site{path, 0}
	home_buf: [posix.PATH_MAX]u8
	home := private_home(s, &home_buf) or_return
	profiles_buf: [approot.MAX_PATH]u8
	f := Fixture{home = home, allocator = allocator, run = -1, lock = 1, stamp = {lock = 1}, physical = physical}
	ok := setup_profiles(s, &f, &profiles_buf)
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
