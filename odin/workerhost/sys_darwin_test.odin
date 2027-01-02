#+test
package workerhost

import "core:sys/posix"
import "core:testing"
import placement "../placement"
import store "../placementstore"

// Real descriptors, files and pipes below a private directory made from TMPDIR.
// The gate points TMPDIR at its own private run directory. A missing or unsafe
// TMPDIR fails these tests, nothing is skipped.

@(private = "file")
scratch :: proc(t: ^testing.T) -> i32 {
	tmp := c_getenv("TMPDIR")
	testing.expect(t, tmp != nil)
	if tmp == nil {return -1}
	real: [1024]u8
	testing.expect(t, c_realpath(tmp, raw_data(real[:])) != nil)
	root := open_root(string(cstring(raw_data(real[:]))))
	testing.expect(t, root >= 0)
	if root < 0 {return -1}
	defer c_close(root)
	name: [32]u8
	dir := make_dir_below(root, "wh-", name[:])
	testing.expect(t, dir >= 0)
	return dir
}

@(private = "file")
digest_of :: proc(s: string) -> (d: [32]u8) {
	return sha256(transmute([]u8)s)
}

@(test)
staging_is_exclusive_and_the_receiver_checks_the_opened_file :: proc(t: ^testing.T) {
	dir := scratch(t)
	if dir < 0 {return}
	defer c_close(dir)
	data := "x,y\n1,2\n"
	testing.expect_value(t, write_file_at(dir, "input", ".tmp-input", transmute([]u8)data), Xfer.Ok)
	// A second publication under the same name never replaces the first.
	testing.expect_value(t, write_file_at(dir, "input", ".tmp-input", transmute([]u8)string("other")), Xfer.Write_Failed)
	out: [64]u8
	testing.expect_value(t, read_file_at(dir, "input", len(data), digest_of(data), out[:]), Xfer.Ok)
	testing.expect_value(t, string(out[:len(data)]), data)
	// A shorter manifest sees extra bytes and a longer one sees a truncated file.
	testing.expect_value(t, read_file_at(dir, "input", len(data) - 1, digest_of(data), out[:]), Xfer.Extended)
	testing.expect_value(t, read_file_at(dir, "input", len(data) + 1, digest_of(data), out[:]), Xfer.Truncated)
	testing.expect_value(t, read_file_at(dir, "input", len(data), digest_of("different"), out[:]), Xfer.Digest)
	testing.expect_value(t, read_file_at(dir, "absent", 1, digest_of(data), out[:]), Xfer.Missing)
	testing.expect_value(t, read_file_at(dir, "input", len(out) + 1, digest_of(data), out[:]), Xfer.Extended)
}

@(test)
corrupted_extended_and_swapped_bytes_are_detected :: proc(t: ^testing.T) {
	dir := scratch(t)
	if dir < 0 {return}
	defer c_close(dir)
	data := "0123456789"
	testing.expect_value(t, write_file_at(dir, "result", ".tmp-result", transmute([]u8)data), Xfer.Ok)
	out: [64]u8
	want := digest_of(data)
	// Same length, different bytes.
	fd := i32(posix.openat(posix.FD(dir), "result", {.WRONLY, .NOFOLLOW, .CLOEXEC}, {}))
	testing.expect(t, fd >= 0)
	_ = write_all(fd, transmute([]u8)string("0123456780"))
	_ = c_close(fd)
	testing.expect_value(t, read_file_at(dir, "result", len(data), want, out[:]), Xfer.Digest)
	// Extended after the manifest was written.
	fd = i32(posix.openat(posix.FD(dir), "result", {.WRONLY, .APPEND, .NOFOLLOW, .CLOEXEC}, {}))
	testing.expect(t, fd >= 0)
	_ = write_all(fd, transmute([]u8)string("x"))
	_ = c_close(fd)
	testing.expect_value(t, read_file_at(dir, "result", len(data), want, out[:]), Xfer.Extended)
	// A file that is not owner-only is unsafe whatever it holds.
	fd = i32(posix.openat(posix.FD(dir), "result", {.WRONLY, .NOFOLLOW, .CLOEXEC}, {}))
	_ = c_fchmod(fd, 0o644)
	_ = c_close(fd)
	testing.expect_value(t, read_file_at(dir, "result", len(data) + 1, want, out[:]), Xfer.Unsafe)
}

@(test)
directories_must_be_private_and_roots_absolute_without_dots :: proc(t: ^testing.T) {
	dir := scratch(t)
	if dir < 0 {return}
	defer c_close(dir)
	testing.expect(t, root_is_empty(dir))
	sub := open_private_dir(dir, "slot-x", true)
	testing.expect(t, sub >= 0)
	testing.expect(t, !root_is_empty(dir))
	_ = c_fchmod(sub, 0o755)
	_ = c_close(sub)
	testing.expect(t, open_private_dir(dir, "slot-x", false) < 0)
	testing.expect(t, open_private_dir(dir, "missing", false) < 0)
	for bad in ([]string{"", "/", "relative/path", "/a/../b", "/a/./b", "//x"}) {
		testing.expectf(t, open_root(bad) < 0, "%q must be refused", bad)
	}
}

@(test)
the_lifetime_lock_survives_the_parents_copy :: proc(t: ^testing.T) {
	dir := scratch(t)
	if dir < 0 {return}
	defer c_close(dir)
	a := open_lifetime(dir, true)
	b := open_lifetime(dir, false)
	testing.expect(t, a >= 0 && b >= 0)
	testing.expect(t, try_lock(a))
	testing.expect(t, !try_lock(b))
	// The child keeps the same open file description after the parent drops its copy.
	inherited := c_dup(a)
	_ = c_close(a)
	testing.expect(t, !try_lock(b))
	_ = c_close(inherited)
	testing.expect(t, try_lock(b))
	_ = c_close(b)
}

@(test)
frames_cross_a_real_pipe_and_end_of_file_is_seen :: proc(t: ^testing.T) {
	fds: [2]i32
	testing.expect_value(t, c_pipe(&fds), 0)
	r := Reader {
		fd = fds[0],
	}
	testing.expect(t, send_frame(fds[1], transmute([]u8)string("HELLO a=1")))
	testing.expect_value(t, pump(&r, 1000), Read_Status.Frame)
	out: [64]u8
	n, st := reader_take(&r, out[:])
	testing.expect_value(t, st, Read_Status.Frame)
	testing.expect_value(t, string(out[:n]), "HELLO a=1")
	testing.expect_value(t, pump(&r, 10), Read_Status.More)
	_ = c_close(fds[1])
	testing.expect_value(t, pump(&r, 1000), Read_Status.Eof)
	_ = c_close(fds[0])
}

@(test)
the_running_image_is_pinned_by_identity_and_digest :: proc(t: ^testing.T) {
	a, ok := pin_image()
	testing.expect(t, ok)
	b, ok2 := pin_image()
	testing.expect(t, ok2)
	testing.expect(t, a.sha == b.sha && a.ino == b.ino && a.dev == b.dev && a.path_len > 0)
	var_zero: [32]u8
	testing.expect(t, a.sha != var_zero)
}

// A controller over a private root with two reservations committed and no child
// spawned. This is the state a kill leaves between the commit and the launch.
@(private = "file")
reserved :: proc(t: ^testing.T, c: ^Ctl, prepare: bool) -> bool {
	init_ctl(c)
	c.root = scratch(t)
	if c.root < 0 {return false}
	db, err := store.open(":memory:", .Create)
	testing.expect_value(t, err, store.Error.None)
	if err != .None {return false}
	c.db = db
	inputs := [2]store.Input{{name = "a.csv", head = transmute([]u8)string("x,y")}, {name = "b.pdf", head = transmute([]u8)string("%PDF-1")}}
	testing.expect_value(t, store.create(&c.db, "batch-1", {}, inputs[:], 1), store.Error.None)
	c.db.mode = .Write
	if prepare {testing.expect(t, prepare_slots(c))}
	for _ in 0 ..< placement.SLOTS {
		d, _, _, aerr := store.apply(&c.db, placement.Event{kind = .Schedule, now = now_ms()}, nil, -1)
		testing.expect_value(t, aerr, store.Error.None)
		testing.expect_value(t, d, placement.Decision.Reserved)
	}
	return true
}

@(test)
a_reservation_committed_before_its_spawn_is_recovered :: proc(t: ^testing.T) {
	c: Ctl
	defer close_ctl(&c)
	if !reserved(t, &c, true) {return}
	testing.expect(t, recover(&c))
	testing.expect_value(t, c.reason, "")
	snap, err := store.snapshot(&c.db)
	testing.expect_value(t, err, store.Error.None)
	testing.expect_value(t, snap.state.owner, [placement.SLOTS]i8{-1, -1})
	for i in 0 ..< int(snap.state.n) {
		testing.expect_value(t, snap.state.jobs[i].phase, placement.Phase.Queued)
	}
	testing.expect_value(t, snap.state.launches, 2)
	testing.expect_value(t, snap.state.charges, 0)
	testing.expect_value(t, snap.pending_stop, 0)
}

@(test)
missing_slot_evidence_blocks_replacement :: proc(t: ^testing.T) {
	c: Ctl
	defer close_ctl(&c)
	if !reserved(t, &c, false) {return}
	testing.expect(t, !recover(&c))
	testing.expect_value(t, c.reason, "slot evidence is missing")
	snap, err := store.snapshot(&c.db)
	testing.expect_value(t, err, store.Error.None)
	testing.expect_value(t, snap.state.owner, [placement.SLOTS]i8{0, 1})
}

@(test)
a_held_lifetime_lock_blocks_replacement_until_released :: proc(t: ^testing.T) {
	c: Ctl
	defer close_ctl(&c)
	if !reserved(t, &c, true) {return}
	// Another open file description stands for a worker that is still alive.
	held := open_lifetime(slot_dir(&c, 0), false)
	testing.expect(t, held >= 0 && try_lock(held))
	testing.expect(t, !recover(&c))
	testing.expect_value(t, c.reason, "slot lifetime lock is busy")
	snap, err := store.snapshot(&c.db)
	testing.expect_value(t, err, store.Error.None)
	testing.expect_value(t, snap.state.owner, [placement.SLOTS]i8{0, 1})
	_ = c_close(held)
	c.blocked, c.reason = false, ""
	testing.expect(t, recover(&c))
}

@(test)
bare_entry_is_not_private :: proc(t: ^testing.T) {
	// The test runner has no null standard streams and no pipes on 3 and 4.
	testing.expect(t, !entry_is_private())
}

@(private = "file")
lease_peer_for_lock_test :: proc(t: ^testing.T, peer: ^Lease_Peer_Host, dir: i32, dev, ino: i64) -> bool {
	peer.dir = dir
	db, err := store.lease_open(":memory:", .Create)
	testing.expect_value(t, err, store.Error.None)
	if err != .None {return false}
	peer.db = db
	peer.state = {identity = {{0 = 9}, 1, 2}, realm = {0 = 1}, boot = {0 = 2}, instance = {0 = 3}, id = {0 = 'a'}}
	if store.lease_begin(&peer.db, true) != .None ||
	   store.lease_init_peer(&peer.db, &peer.state) != .None ||
	   store.lease_end(&peer.db, true) != .None {
		testing.expect(t, false, "peer fixture initialization")
		_ = store.lease_close(&peer.db)
		return false
	}
	peer.state.epoch, peer.state.high_water = 1, 1
	a := &peer.state.attempts[0]
	a.phase, a.name, a.device, a.inode = .Ready, {0 = 'a'}, dev, ino
	a.tuple = {
		binding = {epoch = 1, attempt = 1, gen = 1, deadline = 5000},
		realm = peer.state.realm, peer = peer.state.id, instance = peer.state.instance,
		policy = 1, policy_digest = {0 = 5}, image = {0 = 6}, attempt_cap = 2, charge_cap = 2,
		input = {{0 = 4}, 1, 0, {0 = 5}, {0 = 6}},
	}
	return true
}

@(test)
lease_go_consumes_exactly_once_before_spawn :: proc(t: ^testing.T) {
	peer: Lease_Peer_Host
	if !lease_peer_for_lock_test(t, &peer, -1, 1, 9) {return}
	defer _ = store.lease_close(&peer.db)
	a := &peer.state.attempts[0]
	if !lease_consume_go(&peer, a, 2) {
		testing.expect(t, false, "consumption did not commit")
		return
	}
	testing.expect(t, a.phase == .Consumed, "Go bypassed its durable consumed marker")
	testing.expect(t, !lease_consume_go(&peer, a, 3), "consumed attempt was accepted twice")
	testing.expect_value(t, store.lease_begin(&peer.db, false), store.Error.None)
	saved: store.Lease_Peer_Store
	testing.expect_value(t, store.lease_load_peer(&peer.db, &saved), store.Error.None)
	testing.expect_value(t, saved.attempts[0].phase, store.Lease_Peer_Phase.Consumed)
	testing.expect_value(t, store.lease_end(&peer.db, true), store.Error.None)
}

@(test)
lease_stop_requires_exclusive_original_lifetime_lock :: proc(t: ^testing.T) {
	dir := scratch(t)
	if dir < 0 {return}
	defer _ = c_close(dir)
	held := open_lifetime(dir, true)
	if held < 0 {
		testing.expect(t, false, "fixture lifetime file unavailable")
		return
	}
	info: posix.stat_t
	if posix.fstat(posix.FD(held), &info) != .OK || !try_lock(held) {
		testing.expect(t, false, "fixture could not hold lifetime lock")
		_ = c_close(held)
		return
	}
	peer: Lease_Peer_Host
	if !lease_peer_for_lock_test(t, &peer, dir, i64(u32(info.st_dev)), i64(info.st_ino)) {
		_ = c_close(held)
		return
	}
	defer _ = store.lease_close(&peer.db)
	a := &peer.state.attempts[0]
	testing.expect(t, lease_consume_go(&peer, a, 2))
	stopped, stored := lease_peer_exclude(&peer, &a.tuple, 3)
	testing.expect(t, !stopped && stored, "stop ignored the held lifetime lock")
	testing.expect_value(t, a.phase, store.Lease_Peer_Phase.Consumed)
	testing.expect_value(t, c_close(held), i32(0))
	stopped, stored = lease_peer_exclude(&peer, &a.tuple, now_ms())
	testing.expect(t, stopped && stored)
	testing.expect_value(t, a.phase, store.Lease_Peer_Phase.Stopped)
}
