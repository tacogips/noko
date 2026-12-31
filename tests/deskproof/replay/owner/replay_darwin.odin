#+build darwin
package owner

import "core:mem"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:time"
import app "../../../../odin/appservice"
import approot "../../../../odin/approot"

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
project_ready :: proc(f: ^Fixture, r: Native_Record) -> Stamp {
	if r.stamp.owner == {} {return {}}
	return {f.who, f.epoch, f.lock, r.stamp.selection_generation, profile_id(r.stamp), f.challenge}
}

@(private)
project_request :: proc(f: ^Fixture, r: Native_Record) -> Request {
	if r.nonce == {} {return {}}
	origin := packet_record(f.frozen_image)
	nonce: [32]u8
	nonce[0] = 1
	exact_stamp := r.stamp == origin.stamp && r.incarnation == origin.incarnation && r.challenge == origin.challenge
	return {
		stamp = f.frozen.stamp if exact_stamp else Stamp{},
		nonce = 1 if r.nonce == nonce else 0,
		chain = r.lock == origin.lock,
		materialized = r.profiles == origin.profiles && r.materialized == origin.materialized,
		live = r.expiry != 1 && r.expiry == f.request_deadline,
	}
}

@(private)
observe :: proc(s: Site, f: ^Fixture) -> (Projection, bool) {
	p := Projection{
		stamp = f.stamp, frozen = f.frozen, submitted_at = f.submitted_at,
		expired = f.expire_at != 0 && time.tick_now()._nsec >= f.expire_at,
		accepting = f.epoch == 0,
	}
	if f.owner != nil {
		o := f.owner
		live_stamp := app.desktop_owner_observe(o)
		sync.mutex_lock(&o.state)
		p.host_attached = o.attached
		p.accepting = !o.stopping && !o.fault
		p.pending, p.accepted = project_request(f, o.pending), project_request(f, o.accepted)
		sync.mutex_unlock(&o.state)
		if live_stamp != {} {
			if !same(s, "owner.observed_identity", o.owner_id, live_stamp.owner) ||
			   !same(s, "owner.observed_root", o.pin, live_stamp.root) {return {}, false}
			p.stamp = {f.who, f.epoch, f.lock, live_stamp.selection_generation, profile_id(live_stamp), f.challenge}
		} else if p.accepting {
			// The exhausted production stamp is zero; the catalog still
			// reports which profile the request selected.
			p.stamp = {f.who, f.epoch, f.lock, 0, f.stamp.profile, f.challenge}
		}
		image, status := read_image(f.run, "app.ready")
		if status == .Present {
			if !same(s, "ready.record.kind", true, matches_kind(&image, 1)) {return {}, false}
			r := packet_record(image)
			if r.stamp == live_stamp {
				if !same(s, "ready.record", o.ready, r) {return {}, false}
				_, verified := app.desktop_owner_launch(o, live_stamp)
				if !same(s, "ready.launch_pin", true, verified) {return {}, false}
				p.ready = project_ready(f, r)
			}
		} else if status == .Invalid {
			return {}, fail(s, "ready.record.status", "missing or private complete record", status)
		}
	}
	image, status := read_image(f.run, "app.open")
	if status == .Present {
		if !same(s, "wire.kind", true, matches_kind(&image, 2)) ||
		   !same(s, "wire.exact_bytes", f.submitted_image, image) {return {}, false}
		p.wire = project_request(f, packet_record(image))
	} else if status == .Invalid {
		return {}, fail(s, "wire.status", "missing or private complete record", status)
	}
	_, processing := read_image(f.run, "app.processing")
	if !same(s, "processing.retired", File_Status.Missing, processing) {return {}, false}
	image, status = read_image(f.run, "app.reply")
	if status == .Present {
		if !same(s, "reply.kind", true, matches_kind(&image, 3)) {return {}, false}
		if !f.reply_read {p.reply = project_request(f, packet_record(image))}
	} else if status == .Invalid {
		return {}, fail(s, "reply.status", "missing or private complete record", status)
	}
	return p, true
}

@(private)
publish :: proc(s: Site, f: ^Fixture, arg: int) -> (result: Result, success: bool) {
	who := u64(abs(arg))
	if f.owner == nil || app.signal_stopped(&f.turn) {return .Refused, true}
	if who != f.who {
		held := contender_held(s, f) or_return
		return .Refused, same(s, "ready.rival.lock_held", true, held)
	}
	block := arg < 0
	if block {
		// Unsafe target forces the actual publication to refuse without
		// manufacturing an owner or a ready image in the fixture.
		if !same(s, "publication.fault.install", posix.result.OK,
		   posix.mkdirat(f.run, "app.ready", transmute(posix.mode_t)u16(0o700))) {return .Refused, false}
	}
	polled := pulse(s, f)
	if block {
		join_worker(f)
		if !same(s, "publication.fault.remove", posix.result.OK, posix.unlinkat(f.run, "app.ready", {.REMOVEDIR})) {
			return .Refused, false
		}
	}
	if !polled {return .Refused, false}
	_, status := read_image(f.run, "app.ready")
	return .Ready if status == .Present else .Refused, true
}

@(private)
consume :: proc(s: Site, f: ^Fixture, follow: Input, before: Projection) -> (effect_out: Effect, success: bool) {
	effect := Effect{result = .Refused, input = before.wire}
	if f.owner == nil {return {}, fail(s, "consume.owner", "live native owner", nil)}
	fail_write := follow == Input{.rotate, 0}
	fd: posix.FD = -1
	if fail_write {
		// Keep the original READY readable and force the replacement rename to
		// fail after the production service consumes the OPEN.
		fd = posix.openat(f.run, "app.ready", {.CLOEXEC, .NOFOLLOW})
		if fd < 0 {return {}, fail(s, "rotation.fault.open", "existing READY", posix.errno())}
		if fixture_fchflags(i32(fd), 2) != 0 {
			closed := posix.close(fd)
			return {}, fail(s, "rotation.fault.install", "user immutable READY", closed)
		}
	}
	previous := f.owner.ready
	polled := pulse(s, f)
	if fd >= 0 {
		unflagged := fixture_fchflags(i32(fd), 0) == 0
		closed := posix.close(fd)
		if !same(s, "rotation.fault.clear", true, unflagged) ||
		   !same(s, "rotation.fault.close", posix.result.OK, closed) {return {}, false}
	}
	if !polled {return {}, false}
	if fail_write && app.signal_stopped(&f.turn) {join_worker(f)}

	now := f.owner.ready
	if now.challenge == previous.challenge || now.challenge == {} || before.ready == {} {
		return effect, true
	}
	image, status := read_image(f.run, "app.ready")
	written := status == .Present && packet_record(image) == now
	// A changed private challenge is a native witness that poll_owner
	// entered its validated claim branch, even when publication failed.
	effect.result = .Claimed
	wire := packet_record(f.submitted_image)
	sync.mutex_lock(&f.owner.state)
	pending := f.owner.pending
	sync.mutex_unlock(&f.owner.state)
	if pending != {} && !same(s, "pending.exact_request", wire, pending) {return {}, false}
	if written {f.challenge = 2}
	if follow.op != .rotate {
		return effect, true
	}
	f.rotation = {
		input = before.wire, before = before.stamp, ready_before = before.ready,
		ready_after = project_ready(f, now) if written else Stamp{},
		pending = project_request(f, pending), valid = true,
	}
	return effect, true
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
advance :: proc(s: Site, f: ^Fixture, input, follow: Input, before: Projection) -> (effect_out: Effect, success: bool) {
	e: Effect
	arg := input.arg
	switch input.op {
	case .init:
	case .lock:
		e.result = elect(s, f, u64(arg)) or_return
	case .hostAttach:
		app.desktop_owner_attached(f.owner, arg == 1)
		e.result = .HostAttached if arg == 1 else .Detached
	case .ready:
		e.result = publish(s, f, arg) or_return
	case .freeze:
		image, status := read_image(f.run, "app.ready")
		if !same(s, "freeze.status", File_Status.Present, status) ||
		   !same(s, "freeze.kind", true, matches_kind(&image, 1)) {return {}, false}
		f.frozen_image, f.frozen_present = image, true
		f.frozen = {project_ready(f, packet_record(image)), 1, true, true, true}
		e.result = .Frozen
	case .submit:
		if !same(s, "submit.frozen", true, f.frozen_present) {return {}, false}
		if f.request_deadline == 0 {
			f.request_deadline = time.tick_add(time.tick_now(), 5 * time.Second)._nsec
			if f.expire_at != 0 {f.request_deadline = f.expire_at}
		}
		f.submitted_image = open_image(f.frozen_image, arg, f.request_deadline)
		if !same(s, "submit.write", true, write_open(f.run, f.submitted_image)) {return {}, false}
		f.submitted_at = f.epoch
		e.input = project_request(f, packet_record(f.submitted_image))
		e.result = .Submitted
	case .consume:
		if !same(s, "consume.submittedAt", u64(arg), f.submitted_at) {return {}, false}
		return consume(s, f, follow, before)
	case .rotate:
		if !f.rotation.valid {
			return {}, fail(s, "rotate.native_cut", "observed claim awaiting rotation", "claim and rotation share one poll")
		}
		e.input = f.rotation.input
		e.result = .Pending if f.rotation.pending != {} else .Refused
	case .deliver:
		d := Delivery{accept = arg == 1}
		app.desktop_owner_deliver(f.owner, &d, accept_open)
		if d.calls > 1 {return {}, fail(s, "deliver.callback.count", "0 or 1", d.calls)}
		e.input, e.called = before.pending, d.calls == 1
		e.result = .Delivered if d.calls == 1 && d.accept else .Refused
	case .reply:
		e.input = before.accepted
		if !pulse(s, f) {return {}, false}
		image, status := read_image(f.run, "app.reply")
		e.result = .Refused
		if status == .Present {
			exact := f.submitted_image
			exact[7] = 3
			if !same(s, "reply.exact_bytes", exact, image) {return {}, false}
			f.reply_read = false
			e.echoed = project_request(f, packet_record(image))
			e.result = .Replied
		}
	case .read:
		e.input = before.reply
		image, status := read_image(f.run, "app.reply")
		request := f.submitted_image
		request[7], request[104] = 3, u8(arg)
		e.result = .Refused
		if f.owner != nil && status == .Present && request == image {
			reply := packet_record(image)
			_, current := app.desktop_owner_launch(f.owner, reply.stamp)
			if current && reply.expiry > time.tick_now()._nsec {e.result = .Attached}
		}
		f.reply_read = true
	case .select:
		e.result = select_profile(s, f, arg) or_return
		if e.result == .Invalidated {f.stamp.profile = u64(arg)}
	case .generationBoundary:
		if f.owner == nil || app.signal_stopped(&f.turn) {
			return {}, fail(s, "generationBoundary.owner", "live native owner", "unavailable")
		}
		// The separate private witness checks set_stamp and exhaustion. This
		// fixture moves only the counter to the model's explicit start boundary.
		f.owner.generation = max(u64)
		sync.mutex_lock(&f.owner.state)
		f.owner.stamp.selection_generation = max(u64)
		sync.mutex_unlock(&f.owner.state)
		e.result = .Max
	case .expire:
		f.expire_at = max(time.tick_now()._nsec, f.request_deadline)
		for time.tick_now()._nsec < f.expire_at {time.sleep(time.Millisecond)}
		e.result = .Cut
	case .stop:
		app.desktop_owner_stop(f.owner)
		join_worker(f)
		e.result = .Cut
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
replay :: proc(path: string, rows: []State, allocator: mem.Allocator) -> bool {
	s := Site{path, 0}
	home_buf: [posix.PATH_MAX]u8
	home := private_home(s, &home_buf) or_return
	profiles_buf: [approot.MAX_PATH]u8
	f := Fixture{home = home, allocator = allocator, run = -1, lock = 1, stamp = {lock = 1}}
	ok := setup_profiles(s, &f, &profiles_buf)
	before: Projection
	for row, index in rows {
		if !ok {break}
		s.step = index
		follow: Input
		if index + 1 < len(rows) {follow = rows[index+1].input}
		e, acted := advance(s, &f, row.input, follow, before)
		if !acted {ok = false; break}
		physical, observed := observe(s, &f)
		if !observed {ok = false; break}
		f.stamp = physical.stamp
		if row.input.op == .consume && f.rotation.valid {
			// The native backend linearizes both operations in this poll.
			// Net effects come from the observed physical turn, and the next
			// row checks its committed readiness and mailbox independently.
			physical.stamp, physical.ready = f.rotation.before, f.rotation.ready_before
			physical.claimed, physical.pending = f.rotation.input, before.pending
			physical.accepting = before.accepting
		} else if row.input.op == .rotate {
			ok = same(s, "rotation.ready.committed", f.rotation.ready_after, physical.ready) &&
			     same(s, "rotation.pending.committed", f.rotation.pending, physical.pending)
			f.rotation = {}
		}
		if ok {ok = compare(s, row, e, physical)}
		before = physical
	}
	closed := close_owner(s, &f)
	run_closed := f.run < 0 || same(s, "fixture.run.close", posix.result.OK, posix.close(f.run))
	removed := same(s, "fixture.home.remove", nil, os.remove_all(home))
	return ok && closed && run_closed && removed
}
