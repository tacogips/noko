#+build darwin
package desktopjobs

import "core:os"
import "core:sys/posix"
import app "../appmodel"
import as "../appservice"
import root "../approot"
import wh "../workerhost"

// The CLI owns the child for its entire foreground invocation. Descriptors 5
// and 6 remain borrowed until the catalog adapter releases its checked owner.
Child :: struct {
	record: wh.Desktop_Record,
	channel: wh.Desktop_Channel,
	phase: wh.Desktop_Phase,
	home: string,
	app_dir, run_dir, owner_lock: i32,
	logical_stop: bool,
}

child_close :: proc(child: ^Child) -> bool {
	ok := wh.desktop_channel_close(&child.channel)
	for fd in ([3]i32{child.owner_lock, child.run_dir, child.app_dir}) {
		if fd >= 0 {ok = (posix.close(posix.FD(fd)) == .OK) && ok}
	}
	child.app_dir, child.run_dir, child.owner_lock = -1, -1, -1
	delete(child.home)
	child.home = ""
	return ok
}

child_open :: proc(args: []string, child: ^Child) -> bool {
	child^ = {channel = {fd = -1}, app_dir = -1, run_dir = -1, owner_lock = -1}
	safe := false
	defer if !safe {_ = child_close(child)}
	digest, valid := wh.desktop_arg_digest(args)
	parent := wh.desktop_parent()
	if !valid || !wh.desktop_peer(3, parent) || !wh.desktop_bind_channel(3) {return false}
	child.channel.fd = 3
	start := wh.now_ms()
	for wh.now_ms() - start < 2000 {
		frame, status := wh.desktop_receive(&child.channel)
		if status == .Closed {return false}
		if status == .Ready {
			r := frame.record
			now := wh.now_ms()
			if frame.phase != .Intent || r.magic != wh.DESKTOP_MAGIC || r.version != wh.DESKTOP_WIRE_VERSION ||
			   r.slot >= wh.DESKTOP_SLOTS || r.incarnation == {} || r.nonce == {} || r.ticket == 0 ||
			   r.generation == 0 || r.child != wh.desktop_pid() || r.parent != parent ||
			   r.child_birth == 0 || r.child_birth != wh.desktop_birth(r.child) ||
			   r.parent_birth == 0 || r.parent_birth != wh.desktop_birth(parent) ||
			   r.binding.operation != digest || r.deadline <= now || r.deadline - now > MAX_LIFETIME_MS {
				return false
			}
			child.record, child.phase = r, .Intent
			break
		}
		wh.desktop_sleep()
	}
	if child.phase != .Intent {return false}
	mode := app.Desktop_Mode(child.record.binding.mode)
	if mode != .Catalog_Run && mode != .Instance_Reload && !instance_run_mode(mode) {return false}
	if mode != .Catalog_Run {
		for fd in posix.FD(5)..=6 {
			if posix.fcntl(fd, .GETFD) >= 0 || posix.errno() != .EBADF {return false}
		}
	}
	self, trusted := wh.desktop_image_self()
	if !trusted || self.sha != child.record.image {return false}
	home, found := os.lookup_env_alloc("HOME", context.allocator)
	if !found || home == "" {delete(home); return false}
	child.home = home
	app_fd, open := root.open(home, .App, false)
	if open != .Ready {return false}
	child.app_dir = app_fd
	pin, pinned := wh.desktop_dir_pin(app_fd)
	if !pinned || pin != child.record.binding.app {return false}
	child.run_dir = wh.open_private_dir(app_fd, "run", false)
	if child.run_dir < 0 {return false}
	child.owner_lock = i32(posix.openat(posix.FD(child.run_dir), "app.lock", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if child.owner_lock < 0 || !child_owner_bound(child) {return false}
	lock, _ := wh.desktop_slot_open(child.run_dir, child.record.slot, false)
	if lock < 0 {return false}
	lock_held := wh.desktop_lock_held(lock)
	closed := posix.close(posix.FD(lock)) == .OK
	name: [40]u8
	lifetime, bound := wh.desktop_file_at(child.run_dir, wh.desktop_slot_name(child.record.slot, "lock", &name), 4)
	if !closed || !lock_held || !bound || lifetime != child.record.binding.lifetime ||
	   !wh.desktop_lock(4) || posix.fcntl(4, .SETFD, i32(1)) != 0 {return false}
	// The lifetime descriptor remains open through process exit, including
	// adapter cleanup and any late result frame.
	safe = child_admission_live(child)
	return safe
}

@(private)
child_owner_bound :: proc(child: ^Child) -> bool {
	_, bound := wh.desktop_file_at(child.run_dir, "app.lock", child.owner_lock)
	return bound && wh.desktop_lock_held(child.owner_lock)
}

@(private)
child_parent_live :: proc(child: ^Child) -> bool {
	r := &child.record
	return !child.logical_stop && wh.now_ms() < r.deadline &&
		wh.desktop_parent() == r.parent && wh.desktop_birth(r.parent) == r.parent_birth &&
		child_owner_bound(child)
}

// The child is the sole reader. During a synchronous exchange only the
// exchange consumes input and verifies the complete frame before returning.
child_live :: proc(data: rawptr) -> bool {
	child := (^Child)(data)
	if !child_parent_live(child) || !wh.desktop_quiet(&child.channel) {
		child.logical_stop = true
		return false
	}
	return true
}

child_stamp :: proc(child: ^Child) -> app.Desktop_Stamp {
	b := &child.record.binding
	stamp := app.Desktop_Stamp{
		owner = child.record.owner, root = {b.app.device, b.app.inode},
		selection_generation = b.selection_generation, catalog_revision = b.catalog_revision,
		member_generation = b.member_generation,
	}
	profile := wire_text(b.profile[:])
	if len(profile) > len(stamp.profile) {return {}}
	stamp.profile_n = u8(copy(stamp.profile[:], profile))
	return stamp
}

child_admission_live :: proc(data: rawptr) -> bool {
	child := (^Child)(data)
	return child_live(child) && as.desktop_child_owner_live(child.home, child_stamp(child), child.record.incarnation)
}

child_barrier :: proc(child: ^Child, send, expect: wh.Desktop_Phase) -> bool {
	if !instance_run_mode(app.Desktop_Mode(child.record.binding.mode)) || !child_admission_live(child) {
		return false
	}
	#partial switch send {
	case .Prepare:
		if child.phase != .Intent || expect != .Prepared_Ack {return false}
	case .Reserved:
		if child.phase != .Prepared_Ack || expect != .Start_Ack {return false}
	case:
		return false
	}
	if !wh.desktop_queue(&child.channel, {child.record, send}) {return false}
	for child_parent_live(child) {
		state := wh.desktop_flush(&child.channel)
		if state == .Closed {break}
		if state == .Ready {
			frame, got := wh.desktop_receive(&child.channel)
			if got == .Closed {break}
			if got == .Ready {
				if frame.phase != expect || frame.record != child.record {break}
				child.phase = expect
				return child_admission_live(child)
			}
		}
		wh.desktop_sleep()
	}
	child.logical_stop = true
	return false
}

// Both callbacks take the record proposed by the real locked visitor. The
// caller supplies revision and digests from that record, never from argv.
child_prepare :: proc(child: ^Child, session, revision: u64, digests: app.Desktop_Digests) -> bool {
	return child_matches_run(child, session, revision, digests) && child_barrier(child, .Prepare, .Prepared_Ack)
}

child_start :: proc(child: ^Child, session, revision: u64, digests: app.Desktop_Digests) -> bool {
	return child_matches_run(child, session, revision, digests) && child_barrier(child, .Reserved, .Start_Ack)
}

@(private)
child_matches_run :: proc(child: ^Child, session, revision: u64, digests: app.Desktop_Digests) -> bool {
	b := &child.record.binding
	return instance_run_mode(app.Desktop_Mode(b.mode)) &&
		session > 0 && session == b.number && revision == b.revision &&
		digests.revision == b.plan_revision && digests.instance == b.plan_instance
}

@(private)
instance_run_mode :: proc(mode: app.Desktop_Mode) -> bool {
	return mode == .Instance_Run || mode == .Instance_Concurrent
}

child_notice :: proc(child: ^Child, phase: wh.Desktop_Phase) -> bool {
	mode := app.Desktop_Mode(child.record.binding.mode)
	switch phase {
	case .Admitted:
		if child.phase != .Intent || (mode != .Catalog_Run && mode != .Instance_Reload) {return false}
	case .Finished:
		if instance_run_mode(mode) {
			if child.phase != .Start_Ack {return false}
		} else if (mode != .Catalog_Run && mode != .Instance_Reload) || child.phase != .Admitted {
			return false
		}
	case .Refused:
		if child.phase != .Intent {return false}
	case .Empty, .Intent, .Prepare, .Prepared_Ack, .Reserved, .Start_Ack:
		return false
	}
	if !child_live(child) || !wh.desktop_queue(&child.channel, {record = child.record, phase = phase}) {return false}
	for child_parent_live(child) {
		switch wh.desktop_flush(&child.channel) {
		case .Ready:
			child.phase = phase
			return true
		case .Closed:
			child.logical_stop = true
			return false
		case .Waiting:
			wh.desktop_sleep()
		}
	}
	child.logical_stop = true
	return false
}
