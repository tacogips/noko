#+build darwin
package owner

import "core:encoding/endian"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import app "../../../../odin/appservice"
import approot "../../../../odin/approot"
import link "../../transport/link"

@(private)
Test_Service :: struct {
	owner: ^app.Desktop_Owner,
	stop: app.Signal,
	error_name: string,
}

@(private)
run_test_service :: proc(test: ^Test_Service) {
	service := app.desktop_owner_service(test.owner)
	test.error_name = service.run(service.data, &test.stop)
}

@(test)
deskproof_owner_public_mailbox :: proc(t: ^testing.T) {
	s := Site{"deskproof_owner_public_mailbox", 0}
	home_buf: [posix.PATH_MAX]u8
	home, made := private_home(s, &home_buf)
	if !testing.expect(t, made) {return}
	f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1}
	defer testing.expect(t, cleanup(s, &f))
	path: [approot.MAX_PATH]u8
	if !testing.expect(t, setup_profiles(s, &f, &path)) {return}
	elected, ok := elect(s, &f, 1)
	if !testing.expect(t, ok && elected == .Elected) {return}
	o := f.owner
	initial := app.desktop_owner_observe(o)
	if !testing.expect(t, initial.selection_generation == 1 && profile_id(initial) == 1) {return}
	_, absent := read_image(f.run, "app.ready")
	testing.expect_value(t, absent, File_Status.Missing)
	app.desktop_owner_attached(o, true)
	service := Test_Service{owner = o}
	// lifetime: this test owns service and f.owner until the worker joins.
	worker := thread.create_and_start_with_poly_data(&service, run_test_service)
	if !testing.expect(t, worker != nil) {return}
	defer {
		app.signal_stop(&service.stop)
		thread.destroy(worker)
		testing.expect_value(t, service.error_name, "")
	}

	// Observe normal activation and mailbox admission at their durable
	// boundaries. No test-controlled subturn is inferred from the wakeup.
	wait_until := time.tick_add(time.tick_now(), 2 * time.Second)
	ready: Image
	seen := File_Status.Missing
	for time.tick_now()._nsec < wait_until._nsec {
		sync.mutex_lock(&o.selection)
		ready, seen = read_image(f.run, "app.ready")
		sync.mutex_unlock(&o.selection)
		if seen != .Missing {break}
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, seen == .Present && valid_record(ready, 1)) {return}
	published := packet_record(ready)
	if !testing.expect(t, published.stamp == initial && published.incarnation == o.incarnation) {return}
	wire := open_image(ready, 0, time.tick_add(time.tick_now(), 5 * time.Second)._nsec)
	sync.mutex_lock(&o.selection)
	wrote := write_image(f.run, "app.open", wire)
	queued, queued_status := read_image(f.run, "app.open")
	sync.mutex_unlock(&o.selection)
	if !testing.expect(t, wrote && queued_status == .Present && queued == wire) {return}

	wait_until = time.tick_add(time.tick_now(), 2 * time.Second)
	pending: Native_Record
	for time.tick_now()._nsec < wait_until._nsec {
		sync.mutex_lock(&o.state)
		pending = o.pending
		sync.mutex_unlock(&o.state)
		if pending.nonce != {} {break}
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, pending == packet_record(wire)) {return}
	sync.mutex_lock(&o.selection)
	rotated, rotated_status := read_image(f.run, "app.ready")
	_, open_status := read_image(f.run, "app.open")
	_, process_status := read_image(f.run, "app.processing")
	sync.mutex_unlock(&o.selection)
	rotated_record := packet_record(rotated)
	testing.expect(t, rotated_status == .Present && valid_record(rotated, 1))
	testing.expect(t, rotated_record.stamp == initial && rotated_record.incarnation == published.incarnation &&
		rotated_record.challenge != published.challenge)
	testing.expect_value(t, open_status, File_Status.Missing)
	testing.expect_value(t, process_status, File_Status.Missing)
	rejected := Delivery{}
	app.desktop_owner_deliver(o, &rejected, accept_open)
	testing.expect_value(t, rejected.calls, 1)
	second := Delivery{accept = true}
	app.desktop_owner_deliver(o, &second, accept_open)
	testing.expect_value(t, second.calls, 0)
	sync.mutex_lock(&o.state)
	empty := o.pending == {} && o.accepted == {}
	sync.mutex_unlock(&o.state)
	testing.expect(t, empty)
	_, reply_status := read_image(f.run, "app.reply")
	testing.expect_value(t, reply_status, File_Status.Missing)
}

// A record fixture built from the actual owner and persisted selection. Used
// only as a predecessor image for the next public election or shutdown.
@(private)
prior_ready_image :: proc(o: ^app.Desktop_Owner) -> Image {
	stamp := app.desktop_owner_observe(o)
	image: Image
	copy(image[:8], "NOKOAP\x01\x01")
	copy(image[8:40], o.incarnation[:])
	copy(image[40:72], stamp.owner[:])
	image[72] = 1
	endian.unchecked_put_u64le(image[136:144], stamp.root.device)
	endian.unchecked_put_u64le(image[144:152], stamp.root.inode)
	endian.unchecked_put_u64le(image[152:160], u64(stamp.catalog_revision))
	endian.unchecked_put_u64le(image[160:168], stamp.member_generation)
	endian.unchecked_put_u64le(image[168:176], stamp.selection_generation)
	image[184] = stamp.profile_n
	copy(image[185:217], stamp.profile[:])
	endian.unchecked_put_u64le(image[217:225], o.lock_pin.device)
	endian.unchecked_put_u64le(image[225:233], o.lock_pin.inode)
	endian.unchecked_put_u64le(image[233:241], o.profiles.device)
	endian.unchecked_put_u64le(image[241:249], o.profiles.inode)
	if o.materialized {image[249] = 1}
	return image
}

@(test)
deskproof_owner_prior_pins_and_retirement :: proc(t: ^testing.T) {
	for mismatch in 0 ..< 3 {
		s := Site{"deskproof_owner_prior_pins_and_retirement", mismatch}
		home_buf: [posix.PATH_MAX]u8
		home, made := private_home(s, &home_buf)
		if !testing.expect(t, made) {return}
		f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1, physical = true}
		defer testing.expect(t, cleanup(s, &f))
		path: [approot.MAX_PATH]u8
		if !testing.expect(t, setup_profiles(s, &f, &path)) {return}
		probe, probed := advance(s, &f, {.probeLock, 1}, Projection{})
		if !testing.expect(t, probed && probe.result == .Acquired && f.epoch == 0) {return}
		first, ok := elect(s, &f, 1)
		if !testing.expect(t, ok && first == .Elected) {return}
		probe, probed = advance(s, &f, {.probeLock, 2}, Projection{})
		if !testing.expect(t, probed && probe.result == .Contended && f.epoch == 1) {return}
		next, changed := select_profile(s, &f, 2)
		if !testing.expect(t, changed && next == .Selected) {return}
		ready := prior_ready_image(f.owner)
		// Vary only the READY root pin, or later replace the lock inode.
		if mismatch == 1 {ready[136] ~= 1}
		wire := open_image(ready, 0, time.tick_add(time.tick_now(), 5 * time.Second)._nsec)
		reply := wire
		reply[7] = 3
		for name, i in ([4]cstring{"app.ready", "app.processing", "app.reply", "app.open"}) {
			images := [4]Image{ready, wire, reply, wire}
			if !testing.expect(t, write_image(f.run, name, images[i])) {return}
		}
		before, read := snapshot_names(s, f.run)
		if !testing.expect(t, read && close_owner(s, &f)) {return}
		if mismatch == 2 && !testing.expect(t, replace_lock(s, &f)) {return}
		got, acted := elect(s, &f, 2)
		if !testing.expect(t, acted) {return}
		after, reread := snapshot_names(s, f.run)
		if !testing.expect(t, reread) {return}
		if mismatch == 0 {
			testing.expect_value(t, got, Result.Elected)
			testing.expect_value(t, f.epoch, 2)
			testing.expect_value(t, profile_id(app.desktop_owner_observe(f.owner)), 2)
			for i in 0 ..< 3 {testing.expect_value(t, after[i].status, File_Status.Missing)}
			testing.expect(t, after[3] == before[3])
			testing.expect(t, close_owner(s, &f))
			limit, checked := elect(s, &f, 1)
			testing.expect(t, checked && limit == .HistoryLimit)
		} else {
			testing.expect_value(t, got, Result.Refused)
			testing.expect_value(t, f.epoch, 1)
			testing.expect(t, after == before)
			retry, checked := elect(s, &f, 2)
			testing.expect(t, checked && retry == .Refused)
		}
		held, free_probe := contender_held(s, &f)
		testing.expect(t, free_probe && !held)
	}
}

@(test)
deskproof_owner_stop_and_retirement :: proc(t: ^testing.T) {
	for allow in ([2]bool{true, false}) {
		s := Site{"deskproof_owner_stop_and_retirement", 0 if allow else 1}
		home_buf: [posix.PATH_MAX]u8
		home, made := private_home(s, &home_buf)
		if !testing.expect(t, made) {return}
		f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1, physical = true}
		defer testing.expect(t, cleanup(s, &f))
		path: [approot.MAX_PATH]u8
		if !testing.expect(t, setup_profiles(s, &f, &path)) {return}
		elected, ok := elect(s, &f, 1)
		if !testing.expect(t, ok && elected == .Elected) {return}
		before, observed := observe(s, &f)
		if !testing.expect(t, observed) {return}
		maxed, seeded := advance(s, &f, {.generationBoundary, 0}, before)
		if !testing.expect(t, seeded && maxed.result == .Max) {return}

		ready := prior_ready_image(f.owner)
		wire := open_image(ready, 0, time.tick_add(time.tick_now(), 5 * time.Second)._nsec)
		if !testing.expect(t, write_image(f.run, "app.ready", ready) && write_image(f.run, "app.open", wire)) {return}
		queued := read_snapshot(f.run, "app.open")
		app.desktop_owner_stop(f.owner)
		before_shutdown := read_snapshot(f.run, "app.ready")
		testing.expect(t, before_shutdown.status == .Present && before_shutdown.image == ready)
		if allow {
			result, checked := shutdown(s, &f, true)
			if !testing.expect(t, checked && result == .Retired) {return}
			testing.expect_value(t, read_snapshot(f.run, "app.ready").status, File_Status.Missing)
		} else {
			// A separate native unsafe-name control. This guard cannot certify
			// failure against an intact private READY in an ITF history.
			if !testing.expect(t, posix.renameat(f.run, "app.ready", f.run, "fixture.saved-ready") == .OK) {return}
			mode := transmute(posix.mode_t)u16(0o700)
			unsafe_made := posix.mkdirat(f.run, "app.ready", mode) == .OK
			if !unsafe_made {
				testing.expect_value(t, posix.renameat(f.run, "fixture.saved-ready", f.run, "app.ready"), posix.result.OK)
				testing.expect(t, unsafe_made)
				return
			}
			saved_before := read_snapshot(f.run, "fixture.saved-ready")
			error_name := run_owner_exit(f.owner)
			saved_after := read_snapshot(f.run, "fixture.saved-ready")
			unsafe := read_snapshot(f.run, "app.ready").status
			removed := posix.unlinkat(f.run, "app.ready", {.REMOVEDIR})
			restored := posix.renameat(f.run, "fixture.saved-ready", f.run, "app.ready")
			testing.expect_value(t, removed, posix.result.OK)
			testing.expect_value(t, restored, posix.result.OK)
			testing.expect(t, sync_file(f.run))
			testing.expect_value(t, error_name, "desktop-owner")
			testing.expect_value(t, unsafe, File_Status.Unsafe)
			testing.expect(t, saved_before == before_shutdown && saved_after == saved_before)
			testing.expect(t, read_snapshot(f.run, "app.ready") == before_shutdown)
			held, probed := contender_held(s, &f)
			testing.expect(t, probed && held)
		}
		hit, probed := advance(s, &f, {.generationBoundary, 0}, Projection{})
		testing.expect(t, probed && hit.result == .Refused)
		testing.expect_value(t, f.owner.generation, max(u64))
		testing.expect(t, app.desktop_owner_observe(f.owner) == {})
		testing.expect(t, read_snapshot(f.run, "app.open") == queued)
	}
}

@(test)
deskproof_owner_aba_queued_open :: proc(t: ^testing.T) {
	s := Site{"deskproof_owner_aba_queued_open", 0}
	home_buf: [posix.PATH_MAX]u8
	home, made := private_home(s, &home_buf)
	if !testing.expect(t, made) {return}
	f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1, physical = true}
	defer testing.expect(t, cleanup(s, &f))
	path: [approot.MAX_PATH]u8
	if !testing.expect(t, setup_profiles(s, &f, &path)) {return}
	elected, ok := elect(s, &f, 1)
	if !testing.expect(t, ok && elected == .Elected) {return}
	o := f.owner
	a := app.desktop_owner_observe(o)
	// Start from a private predecessor packet for the real initial selection.
	// No activation loop runs while the original OPEN is queued and A/B/A runs.
	initial := prior_ready_image(o)
	wire := open_image(initial, 0, time.tick_add(time.tick_now(), 5 * time.Second)._nsec)
	if !testing.expect(t, write_image(f.run, "app.open", wire)) {return}
	queued := read_snapshot(f.run, "app.open")
	if !testing.expect(t, queued.status == .Present && queued.image == wire) {return}
	b, switched := select_profile(s, &f, 2)
	binding_b := app.desktop_owner_observe(o)
	if !testing.expect(t, switched && b == .Selected && profile_id(binding_b) == 2 &&
		binding_b.selection_generation == a.selection_generation + 1) {return}
	testing.expect(t, read_snapshot(f.run, "app.open") == queued)
	again, returned := select_profile(s, &f, 1)
	binding_a := app.desktop_owner_observe(o)
	if !testing.expect(t, returned && again == .Selected && profile_id(binding_a) == 1 &&
		binding_a.selection_generation == binding_b.selection_generation + 1 &&
		binding_a.owner == a.owner && binding_a.root == a.root) {return}
	testing.expect(t, read_snapshot(f.run, "app.open") == queued)

	app.desktop_owner_attached(o, true)
	service := Test_Service{owner = o}
	// lifetime: this test owns service and f.owner until the worker joins.
	worker := thread.create_and_start_with_poly_data(&service, run_test_service)
	if !testing.expect(t, worker != nil) {return}
	defer {
		app.signal_stop(&service.stop)
		thread.destroy(worker)
		testing.expect_value(t, service.error_name, "")
	}
	wait_until := time.tick_add(time.tick_now(), 2 * time.Second)
	remaining := queued
	for time.tick_now()._nsec < wait_until._nsec {
		sync.mutex_lock(&o.selection)
		remaining = read_snapshot(f.run, "app.open")
		sync.mutex_unlock(&o.selection)
		if remaining.status != .Present {break}
		if !testing.expect(t, remaining == queued) {return}
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, remaining.status == .Missing) {return}
	sync.mutex_lock(&o.selection)
	ready, ready_status := read_image(f.run, "app.ready")
	_, process_status := read_image(f.run, "app.processing")
	_, reply_status := read_image(f.run, "app.reply")
	sync.mutex_unlock(&o.selection)
	testing.expect(t, ready_status == .Present && valid_record(ready, 1) &&
		packet_record(ready).stamp == binding_a)
	testing.expect_value(t, process_status, File_Status.Missing)
	testing.expect_value(t, reply_status, File_Status.Missing)
	d := Delivery{accept = true}
	app.desktop_owner_deliver(o, &d, accept_open)
	testing.expect_value(t, d.calls, 0)
	sync.mutex_lock(&o.state)
	empty := o.pending == {} && o.accepted == {}
	sync.mutex_unlock(&o.state)
	testing.expect(t, empty)
}

@(private)
Test_Client :: struct {
	home: string,
	result: app.Desktop_Election,
	closed, transferred_owner: bool,
	finished_at: i64,
}

@(private)
run_test_client :: proc(client: ^Test_Client) {
	o, result := app.desktop_owner_open(client.home, context.allocator)
	client.result, client.transferred_owner = result, o != nil
	client.closed = app.desktop_owner_close(o)
	client.finished_at = time.tick_now()._nsec
}

@(test)
deskproof_owner_public_client_exact_reply :: proc(t: ^testing.T) {
	s := Site{"deskproof_owner_public_client_exact_reply", 0}
	home_buf: [posix.PATH_MAX]u8
	home, made := private_home(s, &home_buf)
	if !testing.expect(t, made) {return}
	f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1}
	defer testing.expect(t, cleanup(s, &f))
	path: [approot.MAX_PATH]u8
	if !testing.expect(t, setup_profiles(s, &f, &path)) {return}
	elected, ok := elect(s, &f, 1)
	if !testing.expect(t, ok && elected == .Elected) {return}
	o := f.owner
	app.desktop_owner_attached(o, true)
	service := Test_Service{owner = o}
	// lifetime: this test owns service and f.owner until the worker joins.
	worker := thread.create_and_start_with_poly_data(&service, run_test_service)
	if !testing.expect(t, worker != nil) {return}
	defer {
		app.signal_stop(&service.stop)
		thread.destroy(worker)
		testing.expect_value(t, service.error_name, "")
	}
	client := Test_Client{home = home}
	// lifetime: this test owns client and home until the client returns.
	caller := thread.create_and_start_with_poly_data(&client, run_test_client)
	if !testing.expect(t, caller != nil) {return}
	defer if caller != nil {thread.destroy(caller)}

	pending: Native_Record
	wait_until := time.tick_add(time.tick_now(), 2 * time.Second)
	for time.tick_now()._nsec < wait_until._nsec {
		sync.mutex_lock(&o.state)
		pending = o.pending
		sync.mutex_unlock(&o.state)
		if pending.nonce != {} {break}
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, pending.nonce != {} && pending.incarnation == o.incarnation &&
		pending.stamp == app.desktop_owner_observe(o)) {return}
	sync.mutex_lock(&o.selection)
	ready, ready_status := read_image(f.run, "app.ready")
	_, reply_before := read_image(f.run, "app.reply")
	sync.mutex_unlock(&o.selection)
	if !testing.expect(t, ready_status == .Present && valid_record(ready, 1) &&
		packet_record(ready).stamp == pending.stamp &&
		packet_record(ready).challenge != pending.challenge && reply_before == .Missing) {return}
	delivery := Delivery{accept = true}
	app.desktop_owner_deliver(o, &delivery, accept_open)
	testing.expect_value(t, delivery.calls, 1)
	thread.destroy(caller)
	caller = nil
	testing.expect_value(t, client.result, app.Desktop_Election.Attached)
	testing.expect(t, client.closed && !client.transferred_owner)
	sync.mutex_lock(&o.selection)
	reply := read_snapshot(f.run, "app.reply")
	sync.mutex_unlock(&o.selection)
	testing.expect(t, reply.status == .Present && valid_record(reply.image, 3) &&
		packet_record(reply.image) == pending)
	held, probed := contender_held(s, &f)
	testing.expect(t, probed && held)
}

@(test)
deskproof_owner_public_client_refusals :: proc(t: ^testing.T) {
	for change in 0 ..< 3 {
		s := Site{"deskproof_owner_public_client_refusals", change}
		home_buf: [posix.PATH_MAX]u8
		home, made := private_home(s, &home_buf)
		if !testing.expect(t, made) {return}
		f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1}
		defer testing.expect(t, cleanup(s, &f))
		path: [approot.MAX_PATH]u8
		if !testing.expect(t, setup_profiles(s, &f, &path)) {return}
		elected, ok := elect(s, &f, 1)
		if !testing.expect(t, ok && elected == .Elected) {return}
		initial := prior_ready_image(f.owner)
		if !testing.expect(t, write_image(f.run, "app.ready", initial)) {return}
		client := Test_Client{home = home}
		// lifetime: this test owns client and home until the client returns.
		caller := thread.create_and_start_with_poly_data(&client, run_test_client)
		if !testing.expect(t, caller != nil) {return}
		defer if caller != nil {thread.destroy(caller)}

		deadline := time.tick_add(time.tick_now(), 2 * time.Second)
		request: Snapshot
		for time.tick_now()._nsec < deadline._nsec {
			request = read_snapshot(f.run, "app.open")
			if request.status != .Missing {break}
			time.sleep(time.Millisecond)
		}
		if !testing.expect(t, request.status == .Present && valid_record(request.image, 2)) {return}
		probe := packet_record(request.image)
		original := packet_record(initial)
		if !testing.expect(t, original.stamp == probe.stamp &&
			original.incarnation == probe.incarnation && original.challenge == probe.challenge) {return}
		reply := request.image
		reply[7] = 3
		if change == 2 {
			reply[104] ~= 1
			if packet_record(reply).nonce == {} {reply[105] = 1}
		} else {
			replacement := initial
			if change == 0 {
				endian.unchecked_put_u64le(replacement[168:176], original.stamp.selection_generation + 1)
			} else {
				replacement[8] ~= 1
				if packet_record(replacement).incarnation == {} {replacement[9] = 1}
			}
			// This public-call control cannot schedule replacement between the
			// exact echo and the final reread.
			if !testing.expect(t, write_image(f.run, "fixture.next-ready", replacement) &&
				posix.renameat(f.run, "fixture.next-ready", f.run, "app.ready") == .OK && sync_file(f.run)) {return}
		}
		if !testing.expect(t, write_image(f.run, "app.reply", reply)) {return}

		thread.destroy(caller)
		caller = nil
		testing.expect_value(t, client.result, app.Desktop_Election.Refused)
		testing.expect(t, client.closed && !client.transferred_owner)
		if change == 2 {
			testing.expect(t, client.finished_at >= probe.expiry)
			testing.expect(t, read_snapshot(f.run, "app.ready").image == initial)
		} else {
			testing.expect(t, client.finished_at < probe.expiry)
		}
		testing.expect(t, read_snapshot(f.run, "app.open") == request)
		retained := read_snapshot(f.run, "app.reply")
		testing.expect(t, retained.status == .Present && retained.image == reply)
	}
}

@(test)
deskproof_owner_public_client_takeover_boundary :: proc(t: ^testing.T) {
	for submit in ([2]bool{false, true}) {
		s := Site{"deskproof_owner_public_client_takeover_boundary", int(submit)}
		home_buf: [posix.PATH_MAX]u8
		home, made := private_home(s, &home_buf)
		if !testing.expect(t, made) {return}
		f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1}
		defer testing.expect(t, cleanup(s, &f))
		path: [approot.MAX_PATH]u8
		if !testing.expect(t, setup_profiles(s, &f, &path)) {return}
		first, elected := elect(s, &f, 1)
		if !testing.expect(t, elected && first == .Elected) {return}
		// The service is deliberately absent. A real public client can
		// submit only when an eligible persisted READY is available.
		if submit && !testing.expect(t, write_image(f.run, "app.ready", prior_ready_image(f.owner))) {return}
		client := Test_Client{home = home}
		// lifetime: this test owns both client and home until the caller joins.
		caller := thread.create_and_start_with_poly_data(&client, run_test_client)
		if !testing.expect(t, caller != nil) {return}
		defer if caller != nil {thread.destroy(caller)}

		limit := time.tick_add(time.tick_now(), 2 * time.Second)
		observation := false
		wire: Snapshot
		for time.tick_now()._nsec < limit._nsec {
			wire = read_snapshot(f.run, "app.open")
			if submit {
				observation = wire.status == .Present && valid_record(wire.image, 2)
			} else {
				// A separate description proves the client owns open.lock
				// even though there is no submitted request.
				fd := posix.openat(f.run, "open.lock", {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
				if fd >= 0 {
					pin, pinned := lock_stat(f.run, "open.lock")
					meta: posix.stat_t
					pinned = pinned && posix.fstat(fd, &meta) == .OK &&
						private_record_meta(&meta) && pin == (app.Desktop_Pin{u64(meta.st_dev), u64(meta.st_ino)})
					got := fixture_flock(i32(fd), 2 | 4)
					busy := got != 0 && (posix.errno() == .EAGAIN || posix.errno() == .EWOULDBLOCK)
					if !testing.expect_value(t, posix.close(fd), posix.result.OK) {return}
					observation = pinned && busy && wire.status == .Missing
				}
			}
			if observation {break}
			time.sleep(time.Millisecond)
		}
		if !testing.expect(t, observation && close_owner(s, &f)) {return}
		thread.destroy(caller)
		caller = nil
		testing.expect_value(t, client.result, app.Desktop_Election.Refused if submit else .Elected)
		testing.expect(t, client.closed && client.transferred_owner == !submit)
		testing.expect(t, read_snapshot(f.run, "app.open") == wire)
		held, probed := contender_held(s, &f)
		testing.expect(t, probed && !held)
	}
}

@(test)
deskproof_owner_public_failed_poll_cleanup :: proc(t: ^testing.T) {
	s := Site{"deskproof_owner_public_failed_poll_cleanup", 0}
	home_buf: [posix.PATH_MAX]u8
	home, made := private_home(s, &home_buf)
	if !testing.expect(t, made) {return}
	f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1}
	defer testing.expect(t, cleanup(s, &f))
	path: [approot.MAX_PATH]u8
	if !testing.expect(t, setup_profiles(s, &f, &path)) {return}
	first, elected := elect(s, &f, 1)
	if !testing.expect(t, elected && first == .Elected) {return}
	o := f.owner
	app.desktop_owner_attached(o, true)
	mode := transmute(posix.mode_t)u16(0o700)
	if !testing.expect_value(t, posix.mkdirat(f.run, "app.open", mode), posix.result.OK) {return}
	// The first service turn publishes READY before encountering unsafe
	// OPEN. Its real failure path stops this very signal and retires READY.
	stop: app.Signal
	service := app.desktop_owner_service(o)
	testing.expect_value(t, service.run(service.data, &stop), "desktop-owner")
	testing.expect(t, app.signal_stopped(&stop) && app.desktop_owner_observe(o) == {})
	testing.expect_value(t, read_snapshot(f.run, "app.ready").status, File_Status.Missing)
	testing.expect_value(t, read_snapshot(f.run, "app.open").status, File_Status.Unsafe)
	testing.expect_value(t, read_snapshot(f.run, "app.processing").status, File_Status.Missing)
	held, probed := contender_held(s, &f)
	testing.expect(t, probed && held)
}

@(test)
deskproof_owner_wire_codes_and_cut_fields :: proc(t: ^testing.T) {
	testing.expect(t, control_owner_wire())
}

@(test)
deskproof_owner_independent_read_table :: proc(t: ^testing.T) {
	selected := Stamp{owner = 1, epoch = 1, lock = 1, profile = 1, generation = 1, challenge = 1}
	request := Request{stamp = selected, nonce = 1, chain = true, materialized = true, live = true}
	image := Projection{stamp = selected, ready_bytes = selected, frozen = request, reply = request, physical = true}
	for nonce in 1 ..= 2 {
		for scenario in 0 ..< 6 {
			state := image
			want := Result.Attached if nonce == 1 else .Waiting
			switch scenario {
			case 0: state.ready_bytes.challenge = 2
			case 1: state.ready_bytes = {}; want = .Waiting
			case 2: state.ready_bytes.generation = 3; want = .Refused
			case 3: state.stamp.owner = 0; want = .Refused
			case 4: state.stamp.lock = 2; want = .Refused
			case 5: state.expired = true; want = .Refused
			}
			for result in ([3]Result{.Attached, .Waiting, .Refused}) {
				e := Effect{result = result, input = request}
				testing.expect_value(t, safe_physical_read({.read, nonce}, e, state), result == want)
			}
		}
	}
}

@(test)
deskproof_owner_private_snapshot_rejects_aliases :: proc(t: ^testing.T) {
	s := Site{"deskproof_owner_private_snapshot_rejects_aliases", 0}
	home_buf: [posix.PATH_MAX]u8
	home, made := private_home(s, &home_buf)
	if !testing.expect(t, made) {return}
	f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1, physical = true}
	defer testing.expect(t, cleanup(s, &f))
	path: [approot.MAX_PATH]u8
	if !testing.expect(t, setup_profiles(s, &f, &path) && prepare_initial_probe(s, &f)) {return}
	testing.expect_value(t, read_snapshot(-1, "app.ready").status, File_Status.IO)
	testing.expect_value(t, read_snapshot(f.run, "app.ready").status, File_Status.Missing)
	intact: Image
	intact[0], intact[249] = 9, 1
	if !testing.expect(t, write_image(f.run, "fixture.witness", intact)) {return}
	before := read_snapshot(f.run, "fixture.witness")
	if !testing.expect(t, before.status == .Present && before.image == intact) {return}
	if !testing.expect(t, posix.symlinkat("fixture.witness", f.run, "app.ready") == .OK) {return}
	alias := read_snapshot(f.run, "app.ready")
	testing.expect(t, alias.status == .Unsafe && alias.pin != before.pin)
	testing.expect(t, read_snapshot(f.run, "fixture.witness") == before)
	if !testing.expect(t, posix.unlinkat(f.run, "app.ready", {}) == .OK &&
		posix.linkat(f.run, "fixture.witness", f.run, "app.ready", {}) == .OK) {return}
	alias = read_snapshot(f.run, "app.ready")
	testing.expect(t, alias.status == .Unsafe && alias.pin == before.pin)
	testing.expect_value(t, read_snapshot(f.run, "fixture.witness").status, File_Status.Unsafe)
	if !testing.expect(t, posix.unlinkat(f.run, "app.ready", {}) == .OK) {return}
	testing.expect(t, read_snapshot(f.run, "fixture.witness") == before)
}

@(private)
missing_retirement_packet :: proc(c: ^link.Cursor, dir: posix.FD) {
	link.put_be(c, u16(210))
	link.put_be(c, u32(1))
	link.put_be(c, u32(4))
	link.put_i64(c, i64(dir))
	name: [42]u8
	copy(name[:], "app.ready")
	link.put_bytes(c, name[:])
	link.put_be(c, u16(211))
	link.put_be(c, u32(2))
	link.put_be(c, u32(3))
	link.put_i64(c, 0)
	link.put_bool(c, true)
	link.put_i64(c, i64(posix.Errno.ENOENT))
	link.put_i64(c, 1)
	metadata: [36]u8
	link.put_bytes(c, metadata[:])
	link.put_be(c, u16(212))
	link.put_be(c, u32(0))
	link.put_be(c, u32(0))
	link.put_be(c, u16(213))
	link.put_be(c, u32(0))
	link.put_be(c, u32(0))
	link.put_be(c, u32(0))
	link.put_bool(c, true)
}

@(test)
deskproof_owner_missing_retirement_packet_is_strict :: proc(t: ^testing.T) {
	s := Site{"deskproof_owner_missing_retirement_packet_is_strict", 0}
	home_buf: [posix.PATH_MAX]u8
	home, made := private_home(s, &home_buf)
	if !testing.expect(t, made) {return}
	f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1, physical = true}
	defer testing.expect(t, cleanup(s, &f))
	path: [approot.MAX_PATH]u8
	if !testing.expect(t, setup_profiles(s, &f, &path) && prepare_initial_probe(s, &f)) {return}
	before := read_snapshot(f.run, "app.ready")
	if !testing.expect(t, before.status == .Missing) {return}
	after := read_snapshot(f.run, "app.ready")
	packet: [160]u8
	writer := link.Cursor{data = packet[:]}
	missing_retirement_packet(&writer, f.run)
	if !testing.expect(t, !writer.bad) {return}
	for change in ([?]int{-1, 0, 5, 9, 17, 21, 59, 63, 72, 80, 89, 95, 114, writer.offset-1}) {
		bytes := packet
		if change >= 0 {bytes[change] ~= 1}
		reader := link.Cursor{data = bytes[:writer.offset]}
		order := Native_Order{limit = 4}
		retirement := native_removal(&reader, &order, 210, "app.ready")
		valid := link.exact(&reader) && native_complete(&order) &&
			removal_effect(retirement, before, after, i64(f.run))
		testing.expect_value(t, valid, change < 0)
	}
}
