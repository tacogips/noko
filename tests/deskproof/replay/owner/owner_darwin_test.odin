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
deskproof_owner_public_prior_records_stay_named :: proc(t: ^testing.T) {
	s := Site{"deskproof_owner_public_prior_records_stay_named", 0}
	home_buf: [posix.PATH_MAX]u8
	home, made := private_home(s, &home_buf)
	if !testing.expect(t, made) {return}
	f := Fixture{home = home, allocator = context.allocator, run = -1, lock = 1, physical = true}
	defer testing.expect(t, cleanup(s, &f))
	path: [approot.MAX_PATH]u8
	if !testing.expect(t, setup_profiles(s, &f, &path)) {return}
	got, ok := elect(s, &f, 1)
	if !testing.expect(t, ok && got == .Elected) {return}
	frozen := prior_ready_image(f.owner)
	old := posix.openat(f.run, "app.lock", {.RDWR, .CLOEXEC, .NOFOLLOW})
	if !testing.expect(t, old >= 0) {return}
	defer testing.expect_value(t, posix.close(old), posix.result.OK)
	mode := transmute(posix.mode_t)u16(0o600)
	serial := posix.openat(f.run, "open.lock", {.RDWR, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}, mode)
	if !testing.expect(t, serial >= 0) {return}
	defer testing.expect_value(t, posix.close(serial), posix.result.OK)
	if !testing.expect_value(t, posix.fchmod(serial, mode), posix.result.OK) {return}
	serial_pin, pinned := lock_stat(f.run, "open.lock")
	if !testing.expect(t, pinned && fixture_flock(i32(serial), 2 | 4) == 0) {return}
	queued := open_image(frozen, 0, time.tick_add(time.tick_now(), 5 * time.Second)._nsec)
	reply, rotated := queued, frozen
	reply[7], rotated[72] = 3, 2
	if !testing.expect(t, write_image(f.run, "app.ready", rotated) &&
		write_image(f.run, "app.open", queued) && write_image(f.run, "app.reply", reply)) {return}
	before, measured := snapshot_names(s, f.run)
	if !testing.expect(t, measured && before[1].status == .Missing && close_owner(s, &f)) {return}
	if !testing.expect(t, posix.renameat(f.run, "app.lock", f.run, "deskproof-old.lock") == .OK) {return}
	replacement := posix.openat(f.run, "app.lock", {.RDWR, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}, mode)
	if !testing.expect(t, replacement >= 0) {return}
	chmod := posix.fchmod(replacement, mode)
	closed := posix.close(replacement)
	if !testing.expect(t, chmod == .OK && closed == .OK && sync_file(f.run)) {return}
	f.lock = 2
	new_pin, named := lock_stat(f.run, "app.lock")
	if !testing.expect(t, named && new_pin != f.lock_pins[0]) {return}
	for _ in 0 ..< 2 {
		result, acted := elect(s, &f, 2)
		if !testing.expect(t, acted && result == .Refused) {return}
		after, sampled := snapshot_names(s, f.run)
		testing.expect(t, sampled && after == before && f.epoch == 1 && f.owner == nil)
		st: posix.stat_t
		old_pin, old_named := lock_stat(f.run, "deskproof-old.lock")
		testing.expect(t, old_named && posix.fstat(old, &st) == .OK && wire_pin(&st) == old_pin &&
			old_pin == f.lock_pins[0])
		testing.expect(t, verify_lock_witness(f.run, "app.lock", new_pin, .Acquired))
		testing.expect(t, verify_lock_witness(f.run, "open.lock", serial_pin, .Contended))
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

// Fixed record images for the outer verifier's controls. These inputs exercise
// the acceptance predicates without treating a control packet as a captured run.
@(private)
owner_read_images :: proc() -> (frozen, rotated, reply: Image) {
	copy(frozen[:8], "NOKOAP\x01\x01")
	frozen[8], frozen[40], frozen[72] = 1, 2, 3
	endian.unchecked_put_u64le(frozen[136:144], 1)
	endian.unchecked_put_u64le(frozen[144:152], 2)
	endian.unchecked_put_u64le(frozen[152:160], 1)
	endian.unchecked_put_u64le(frozen[160:168], 1)
	endian.unchecked_put_u64le(frozen[168:176], 1)
	frozen[184] = 7
	copy(frozen[185:217], "default")
	endian.unchecked_put_u64le(frozen[217:225], 1)
	endian.unchecked_put_u64le(frozen[225:233], 3)
	endian.unchecked_put_u64le(frozen[233:241], 1)
	endian.unchecked_put_u64le(frozen[241:249], 4)
	frozen[249] = 1
	rotated = frozen
	rotated[72] = 4
	reply = frozen
	reply[7], reply[104] = 3, 1
	endian.unchecked_put_u64le(reply[176:184], 5_000_000_000)
	return
}

@(private)
owner_read_preimage :: proc() -> (h: Native_History, n: Native_Row) {
	frozen, rotated, reply := owner_read_images()
	request := packet_record(reply)
	open := reply
	open[7] = 2
	h = {
		files = {{rotated, .Present, {1, 7}}, {status = .Missing}, {reply, .Present, {1, 8}}, {open, .Present, {1, 9}}},
		frozen = packet_record(frozen), frozen_image = frozen, submission = request, submitted = request,
		client = {request.stamp.root, {1, 5}, {1, 6}, 12}, deadline = request.expiry, submitted_at = 1,
		who = 1, lock = 1, epoch = 1, challenge = 2, selected = request.stamp, lock_pins = {request.lock, {1, 10}},
		stage = 1, decode = .Unsafe,
	}
	n = {
		files = h.files, frozen = h.frozen, submission = request, submitted = request,
		client_fd = h.client.dir, root = h.client.root, run = h.client.run, serial = h.client.serial,
		serial_result = .Contended, lock = request.lock, lock_result = .Contended,
		deadline = h.deadline, submitted_at = 1, selected = h.selected, stage = 1, decode = .Unsafe,
	}
	return
}

@(private)
owner_read_sample :: proc(named: Snapshot, kind: u8) -> Native_Read {
	if named.status == .Missing {return {site = {1, 2}, kind = kind, result = .Missing}}
	return {site = {1, 2}, kind = kind, pin = named.pin, total = len(Image), image = named.image,
		raw = .Private, result = .Private, value = packet_record(named.image)}
}

@(test)
deskproof_owner_native_physical_read_table :: proc(t: ^testing.T) {
	Path :: enum {Expired_Replaced, Replaced, Dead, Missing, Ineligible, Switched, Returned, Bound}
	for path in Path {
		for nonce in ([4]int{2, 1, 1, 2}) {
			h, n := owner_read_preimage()
			c := &n.client.calls
			c[.Deadline] = {site = {1, 2}, flag = true, operand = h.deadline}
			n.client_head = .Refused
			if path >= .Replaced {c[.Chain] = {site = {3, 4}, flag = path >= .Dead}}
			if path <= .Dead {
				h.who, n.lock_result = 0, .Acquired
			}
			if path <= .Replaced {n.lock = h.lock_pins[1]}
			if path == .Expired_Replaced {
				h.expired, n.expired = true, true
				h.expired_at, n.expired_at = h.deadline, h.deadline
				c[.Deadline].flag = false
			}
			if path >= .Dead {c[.App_Lock] = {site = {5, 6}, number = 0 if path == .Dead else -1}}
			if path >= .Missing {
				n.client.app_contended = true
				c[.Pin] = {site = {7, 8}, flag = true}
				c[.Ready] = {site = {9, 24}}
				switch path {
				case .Missing: n.files[0] = {status = .Missing}
				case .Ineligible: n.files[0].image[225] = 10
				case .Switched:
					copy(n.files[0].image[185:217], "other\x00\x00")
					n.files[0].image[184], n.files[0].image[168] = 5, 2
				case .Returned: n.files[0].image[168] = 3
				case .Bound, .Expired_Replaced, .Replaced, .Dead:
				}
				h.files = n.files
				n.client.ready = owner_read_sample(h.files[0], 1)
				if path == .Missing || path == .Ineligible {n.client_head = .Waiting}
			}
			if path == .Bound {
				c[.Reply] = {site = {25, 40}}
				n.client.reply = owner_read_sample(h.files[2], 3)
				n.client_head = .Waiting
				if nonce == 1 {
					c[.Echo_Live] = {site = {41, 42}, flag = true, operand = h.deadline}
					c[.Confirm_Ready] = {site = {43, 58}}
					n.client.confirm = owner_read_sample(h.files[0], 1)
					c[.Confirm_Chain] = {site = {59, 60}, flag = true}
					c[.Confirm_Live] = {site = {61, 62}, flag = true, operand = h.deadline}
					n.client_head = .Attached
				}
			}
			n.client_terminal = n.client_head
			testing.expect_value(t, verify_physical_read(&n, &h, nonce), "")
			changed := n
			changed.client.calls[.Deadline].flag = !c[.Deadline].flag
			testing.expect_value(t, verify_physical_read(&changed, &h, nonce), "owner.client.deadline")
			if path == .Replaced {
				// Earlier expiry also returns Refused and leaves the same files.
				changed = n
				changed.client.calls[.Deadline].flag = false
				changed.client.calls[.Chain] = {}
				testing.expect_value(t, verify_physical_read(&changed, &h, nonce), "owner.client.deadline")
				changed = n
				changed.client.calls[.Chain].flag = true
				testing.expect_value(t, verify_physical_read(&changed, &h, nonce), "owner.client.chain")
			}
			if path == .Dead {
				changed = n
				changed.client.calls[.App_Lock].number = -1
				testing.expect_value(t, verify_physical_read(&changed, &h, nonce), "owner.client.app_lock")
			}
			if path == .Switched || path == .Returned {
				changed = n
				changed.client.calls[.Reply] = {site = {25, 40}}
				testing.expect_value(t, verify_physical_read(&changed, &h, nonce), "owner.client.reply")
			}
			if path != .Bound || nonce != 1 {continue}
			for mutation in 0 ..< 8 {
				changed = n
				field: string
				switch mutation {
				case 0: changed.client.calls[.Pin] = {}; field = "owner.client.pin"
				case 1: changed.client.ready.result = .Missing; field = "owner.client.ready"
				case 2: changed.client.reply.kind = 2; field = "owner.client.reply"
				case 3: changed.client.confirm.pin.inode += 1; field = "owner.client.confirm_ready"
				case 4: changed.client.confirm.image[72] ~= 1; field = "owner.client.confirm_ready"
				case 5: changed.client.calls[.Confirm_Live].operand += 1; field = "owner.client.confirm_live"
				case 6: changed.client.calls[.Confirm_Chain].flag = false; field = "owner.client.confirm_chain"
				case 7: changed.client.calls[.Echo_Live].flag = false; field = "owner.client.echo_live"
				}
				testing.expect_value(t, verify_physical_read(&changed, &h, nonce), field)
			}
		}
	}
}

@(test)
deskproof_owner_native_read_and_resubmit_continuity :: proc(t: ^testing.T) {
	h, n := owner_read_preimage()
	h.who, h.lock, h.service_fd = 0, 2, -1
	n.lock, n.lock_result, n.service_fd = h.lock_pins[1], .Acquired, -1
	h.frozen_stamp = {1, 1, 1, 1, 1, 1}
	h.named_stamp = {1, 1, 1, 1, 1, 2}
	request := Request{h.frozen_stamp, 1, true, true, true}
	h.projection = {
		stamp = {0, 1, 2, 1, 1, 2}, ready_bytes = h.named_stamp, frozen = request,
		reply = request, wire = request, submitted_at = 1, physical = true,
	}
	n.client.calls[.Deadline] = {site = {1, 2}, flag = true, operand = h.deadline}
	n.client.calls[.Chain] = {site = {3, 4}}
	n.client_head, n.client_terminal = .Refused, .Refused
	event := Effect{input = request, result = .Refused}
	for nonce in ([4]int{2, 1, 1, 2}) {
		s := Site{"deskproof_owner_native_read_and_resubmit_continuity", nonce}
		input := Input{.read, nonce}
		first: string
		testing.expect(t, verify_native_projection(s, &n, &h, input, event, true, h.projection, &first), first)
		for mutation in 0 ..< 10 {
			previous, altered, projected, effect := h, n, h.projection, event
			field: string
			switch mutation {
			case 0: altered.serial.inode += 1; field = "owner.client.serial"
			case 1: altered.client_fd += 1; field = "owner.client.directory"
			case 2: altered.submission.nonce[31] = 1; field = "owner.client.submission"
			case 3: altered.deadline += 1; field = "owner.client.deadline"
			case 4: altered.files[3].pin.inode += 1; field = "owner.client.files"
			case 5: effect.input.nonce = 0; field = "last.input"
			case 6: effect.called = true; field = "last.called"
			case 7: effect.echoed = request; field = "last.echoed"
			case 8: projected.reply = {}; field = "s.native.reply.stamp.owner"
			case 9: previous.projection.expired = true; field = "s.read.expired"
			}
			first = ""
			testing.expect(t, !verify_native_projection(s, &altered, &previous, input, effect, true, projected, &first))
			testing.expect_value(t, first, field)
		}
	}

	s := Site{"deskproof_owner_native_read_and_resubmit_continuity", 4}
	first: string
	logical, after := h, h.projection
	after.physical, after.ready_bytes, after.reply = false, {}, {}
	testing.expect(t, verify_native_projection(s, &n, &logical, {.read, 2}, event, false, after, &first), first)
	testing.expect(t, !verify_native_projection(s, &n, &logical, {.read, 1}, event, false, after, &first))
	testing.expect_value(t, first, "owner.client.logical_terminal")

	expired, after_expiry := h, h.projection
	expired_row := n
	expired_row.expired, expired_row.expired_at, after_expiry.expired = true, h.deadline, true
	testing.expect(t, verify_native_projection(s, &expired_row, &expired, {.expire, 0}, {result = .Cut}, true,
		after_expiry, &first), first)
	testing.expect(t, !verify_native_projection(s, &expired_row, &expired, {.read, 1}, event, true, after_expiry, &first))
	testing.expect_value(t, first, "owner.client.deadline")
	expired_row.client.calls[.Deadline].flag = false
	expired_row.client.calls[.Chain] = {}
	testing.expect(t, verify_native_projection(s, &expired_row, &expired, {.read, 1}, event, true, after_expiry, &first), first)

	h.files[3] = {status = .Missing}
	n.fixture_submit = {result = true, image = n.files[3].image, value = n.submitted}
	testing.expect_value(t, verify_native_submit(&n, &h, 0), "")
	n.submission.nonce[31], n.submitted.nonce[31] = 1, 1
	n.files[3].image[135], n.fixture_submit.image[135], n.fixture_submit.value.nonce[31] = 1, 1, 1
	testing.expect_value(t, verify_native_submit(&n, &h, 0), "owner.submit.continuity")
}

@(private)
owner_control_site :: proc(c: ^link.Cursor, code: u16, entry, done: u32) {
	link.put_be(c, code)
	link.put_be(c, entry)
	link.put_be(c, done)
}

@(private)
owner_control_flag :: proc(c: ^link.Cursor, code: u16, entry: u32, value: bool) {
	owner_control_site(c, code, entry, entry+1)
	link.put_i64(c, 0)
	link.put_bool(c, false)
	link.put_bool(c, value)
}

@(private)
owner_control_metadata :: proc(c: ^link.Cursor, file: Snapshot) {
	link.put_be(c, file.pin.device)
	link.put_be(c, file.pin.inode)
	link.put_be(c, u32(0o100600))
	link.put_be(c, u32(posix.geteuid()))
	link.put_be(c, u32(1))
	link.put_i64(c, len(Image))
	for _ in 0 ..< 4 {link.put_i64(c, 0)}
}

@(private)
owner_control_read :: proc(c: ^link.Cursor, code: u16, entry: u32, dir: i64, name: string, file: Snapshot) {
	owner_control_site(c, code, entry, entry+13)
	link.put_i64(c, dir)
	padded: [42]u8
	copy(padded[:], name)
	link.put_bytes(c, padded[:])
	link.put_be(c, file.image[7])
	link.put_i64(c, len(Image))
	link.put_i64(c, dir+1)
	link.put_i64(c, 0)
	owner_control_flag(c, code+1, entry+1, true)
	owner_control_metadata(c, file)
	owner_control_flag(c, code+2, entry+3, true)
	link.put_i64(c, len(Image))
	link.put_i64(c, 1)
	image := file.image
	link.put_bytes(c, image[:])
	owner_control_flag(c, code+3, entry+5, true)
	owner_control_metadata(c, file)
	owner_control_flag(c, code+4, entry+7, true)
	owner_control_flag(c, code+5, entry+9, true)
	link.put_be(c, u8(3))
	owner_control_flag(c, code+6, entry+11, true)
	link.put_be(c, u8(3))
	image[7] = 0
	link.put_bytes(c, image[:])
}

// Fixed indices follow the emitted group-5 layout, independently of the decoder.
@(private)
owner_control_trial :: proc(c: ^link.Cursor, n: ^Native_Row, live, exact: bool) -> [12]int {
	entries := [12]u32{1, 3, 5, 0, 7, 9, 0, 25, 41, 43, 59, 61}
	dones := [12]u32{2, 4, 6, 0, 8, 24, 0, 40, 42, 58, 60, 62}
	offsets: [12]int
	for entry, i in entries {
		offsets[i] = c.offset
		reached := entry != 0 && (i == 0 || live && (i <= 7 || exact))
		owner_control_site(c, 501+u16(i), entry if reached else 0, dones[i] if reached else 0)
		if !reached {continue}
		link.put_i64(c, n.deadline if i == 0 || i == 8 || i == 11 else 0)
		link.put_bool(c, false)
		switch i {
		case 2: link.put_i64(c, -1)
		case 5, 7, 9:
			link.put_be(c, u8(3))
			image := n.files[2 if i == 7 else 0].image
			image[7] = 0
			link.put_bytes(c, image[:])
		case: link.put_bool(c, live)
		}
	}
	link.put_bool(c, live)
	link.put_bool(c, false)
	if live {
		owner_control_read(c, 520, 10, n.client_fd, "app.ready", n.files[0])
		owner_control_read(c, 527, 26, n.client_fd, "app.reply", n.files[2])
	} else {
		owner_control_site(c, 520, 0, 0)
		owner_control_site(c, 527, 0, 0)
	}
	if live && exact {owner_control_read(c, 534, 44, n.client_fd, "app.ready", n.files[0])}
	else {owner_control_site(c, 534, 0, 0)}
	owner_control_site(c, 541, 0, 0)
	return offsets
}

@(test)
deskproof_owner_emitted_client_witness_controls :: proc(t: ^testing.T) {
	h, n := owner_read_preimage()
	packet: [8192]u8
	writer := link.Cursor{data = packet[:]}
	link.put_be(&writer, u16(14)) // Attached.
	slots := owner_control_trial(&writer, &n, true, true)
	owner_control_site(&writer, 553, 0, 0)
	retry_count := writer.offset
	link.put_be(&writer, u32(0))
	if !testing.expect(t, !writer.bad) {return}
	for mutation in 0 ..< 7 {
		altered := packet
		wanted := "owner.client.head"
		switch mutation {
		case 0: wanted = ""
		case 1: // Missing deadline slot with the remainder of its payload still present.
			altered[slots[0]+5], altered[slots[0]+9] = 0, 0
			wanted = "owner.witness.client"
		case 2: // Duplicate deadline index in the chain slot.
			altered[slots[1]+5] = 1
			wanted = "owner.witness.client"
		case 3: // Swap complete 511 and 512 intervals without duplicating indices.
			altered[slots[10]+5], altered[slots[11]+5] = 61, 59
			altered[slots[10]+9], altered[slots[11]+9] = 62, 60
		case 4: altered[slots[11]+17] ~= 1 // Wrong final deadline.
		case 5: altered[retry_count+3] = 1; wanted = "owner.client.retry_admission"
		case 6: altered[slots[0]+19] = 0 // Premature terminal with a live suffix.
		}
		reader := link.Cursor{data = altered[:writer.offset]}
		order := Native_Order{limit = 62}
		row := n
		testing.expect_value(t, native_client_witness(&reader, &row, &order, {.read, 1}, .Attached, true), wanted)
		if mutation == 0 {testing.expect(t, link.exact(&reader))}
	}

	writer = {data = packet[:]}
	link.put_be(&writer, u16(26)) // Waiting on the original REPLY for operand 2.
	owner_control_trial(&writer, &n, true, false)
	owner_control_site(&writer, 553, 0, 0)
	retry_count = writer.offset
	link.put_be(&writer, u32(1))
	retry := writer.offset
	link.put_be(&writer, u16(7)) // Refused after the original deadline.
	link.put_be(&writer, u32(2))
	retry_slots := owner_control_trial(&writer, &n, false, false)
	if !testing.expect(t, !writer.bad) {return}
	for mutation in 0 ..< 7 {
		altered := packet
		physical := false
		length := writer.offset
		wanted: string
		switch mutation {
		case 0:
		case 1: altered[retry_slots[0]+17] ~= 1; wanted = "owner.client.retry"
		case 2: altered[retry+1] = 14; wanted = "owner.client.retry"
		case 3: altered[1] = 7; wanted = "owner.client.retry_admission"
		case 4: physical = true; wanted = "owner.client.retry_admission"
		case 5: length = retry; wanted = "owner.witness.client"
		case 6: // Logical Waiting without a terminal continuation.
			altered[retry_count+3], length = 0, retry
			wanted = "owner.client.decision"
		}
		reader := link.Cursor{data = altered[:length]}
		order := Native_Order{limit = 40}
		row := n
		testing.expect_value(t, native_client_witness(&reader, &row, &order, {.read, 2}, .Refused, physical), wanted)
		if mutation == 0 {testing.expect(t, link.exact(&reader))}
	}

	h.who, n.lock, n.lock_result = 0, h.lock_pins[1], .Acquired
	for live in ([2]bool{true, false}) {
		writer = {data = packet[:]}
		link.put_be(&writer, u16(7))
		owner_control_site(&writer, 501, 1, 2)
		link.put_i64(&writer, n.deadline)
		link.put_bool(&writer, false)
		link.put_bool(&writer, live)
		if live {owner_control_flag(&writer, 502, 3, false)}
		else {owner_control_site(&writer, 502, 0, 0)}
		for code in u16(503) ..= 512 {owner_control_site(&writer, code, 0, 0)}
		link.put_bool(&writer, false)
		link.put_bool(&writer, false)
		for code in ([5]u16{520, 527, 534, 541, 553}) {owner_control_site(&writer, code, 0, 0)}
		link.put_be(&writer, u32(0))
		if !testing.expect(t, !writer.bad) {return}
		reader := link.Cursor{data = packet[:writer.offset]}
		order := Native_Order{limit = 4 if live else 2}
		row := n
		testing.expect_value(t, native_client_witness(&reader, &row, &order, {.read, 1}, .Refused, true), "")
		testing.expect(t, link.exact(&reader))
		testing.expect_value(t, verify_physical_read(&row, &h, 1), "" if live else "owner.client.deadline")
	}
}

@(test)
deskproof_owner_read_event_binds_operand :: proc(t: ^testing.T) {
	request: [11]u8
	testing.expect_value(t, string(request_body({.read, 2}, request[:])), "\x02\x00\x10\x00\x02")
	packet: [131]u8
	packet[1], packet[9], packet[70] = 16, 2, 7
	for changed in ([3]int{-1, 1, 9}) {
		event := packet
		if changed >= 0 {event[changed] ~= 1}
		cursor := link.Cursor{data = event[:]}
		effect := get_effect(&cursor, {.read, 2})
		testing.expect_value(t, link.exact(&cursor), changed < 0)
		if changed < 0 {testing.expect_value(t, effect.result, Result.Refused)}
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
