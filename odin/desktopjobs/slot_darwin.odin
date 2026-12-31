#+build darwin
package desktopjobs

import "core:sys/posix"
import app "../appmodel"
import wh "../workerhost"

@(private)
show :: proc(j: ^Jobs, i: int) {
	s := &j.slots[i]
	publish_visible(j, i, s.last, s.saved.binding)
}

@(private)
owner_bound :: proc(j: ^Jobs) -> bool {
	_, bound := wh.desktop_file_at(j.dir, "app.lock", j.owner)
	return bound
}

@(private)
slot_write :: proc(j: ^Jobs, i: int, next: wh.Desktop_Slot_Record) -> bool {
	s := &j.slots[i]
	if !owner_bound(j) {s.failed = true; return false}
	actual, ok := wh.desktop_slot_write(j.dir, s.saved, next, j.hooks.sync, j.hooks.user)
	if !ok {s.failed = true; return false}
	s.saved = actual
	return true
}

@(private)
idle_record :: proc(i: int, generation: u64, lifetime: wh.Desktop_File) -> wh.Desktop_Slot_Record {
	return {magic = wh.DESKTOP_MAGIC, version = wh.DESKTOP_VERSION, slot = u8(i), phase = .Idle, generation = generation, lifetime = lifetime}
}

@(private)
slot_block :: proc(j: ^Jobs, i: int) {
	s := &j.slots[i]
	s.last.blocked, s.last.busy = true, false
	s.last.outcome.state = .Indeterminate
	show(j, i)
}

@(private)
slot_recover :: proc(j: ^Jobs, i: int, initial: bool) {
	s := &j.slots[i]
	if s.pid != 0 || s.failed || s.uncertain {return}
	fd, created := wh.desktop_slot_open(j.dir, u8(i), initial)
	if fd < 0 {s.failed = true; slot_block(j, i); return}
	released := true
	defer {
		released = posix.close(posix.FD(fd)) == .OK
		if !released {s.failed = true; j.close_failed = true; slot_block(j, i)}
	}
	saved, status := wh.desktop_slot_read(j.dir, u8(i))
	if status == .Valid {
		s.saved = saved
		if s.last.ticket == 0 && saved.phase != .Idle {
			s.last.mode = app.Desktop_Mode(saved.binding.mode)
			s.last.target, _ = app.desktop_text(wire_text(saved.binding.id[:]))
			s.last.profile, _ = app.desktop_text(wire_text(saved.binding.profile[:]))
			s.last.member_generation = saved.binding.member_generation
			// The high display range is disjoint from live job action keys.
			if saved.generation < u64(1)<<53 {
				s.last.recovered_key = (u64(1)<<55) | (saved.generation<<2) | u64(i)
			}
		}
	} else if !created || status != .Missing {
		s.failed = true
		slot_block(j, i)
		return
	}
	if !wh.desktop_lock(fd) {
		slot_block(j, i)
		return
	}
	buf: [40]u8
	pin, bound := wh.desktop_file_at(j.dir, wh.desktop_slot_name(u8(i), "lock", &buf), fd)
	if !bound || (!created && pin != saved.lifetime) {
		s.failed = true
		slot_block(j, i)
		return
	}
	if created {
		if !slot_write(j, i, idle_record(i, 0, pin)) {slot_block(j, i)}
		return
	}
	reopened, rechecked := wh.desktop_slot_read(j.dir, u8(i), true)
	if rechecked != .Valid || reopened != s.saved {s.failed = true; slot_block(j, i); return}
	if saved.phase == .Idle {
		if s.last.blocked {
			s.last = {}
			show(j, i)
		}
		return
	}
	if saved.binding.app != j.app_pin {
		s.failed = true
		slot_block(j, i)
		return
	}
	if !s.last.reaped {
		if !wh.desktop_gone(saved.child, saved.child_birth) {slot_block(j, i); return}
		s.last.orphan_exited = true
	}
	outcome, retired := recover_record(j.home, &saved, s.refused)
	if !retired {
		if saved.binding.mode == u8(app.Desktop_Mode.Catalog_Run) {
			s.last.outcome.run = observe_run(j.home, &saved)
		}
		slot_block(j, i)
		return
	}
	if !slot_write(j, i, idle_record(i, saved.generation, pin)) {slot_block(j, i); return}
	s.last.outcome.state, s.last.outcome.run = outcome.state, outcome.run
	s.last.blocked, s.last.busy = false, false
	managed_forget_slot(j, s)
	show(j, i)
}

@(private)
same_target :: proc(a, b: wh.Desktop_Binding) -> bool {
	if a.mode == u8(app.Desktop_Mode.Catalog_Run) || b.mode == u8(app.Desktop_Mode.Catalog_Run) {
		return a.mode == b.mode && a.number == b.number && a.store == b.store
	}
	return a.app == b.app && a.store == b.store && a.profile == b.profile && a.scope == b.scope && a.id == b.id
}

@(private)
slot_spawn :: proc(j: ^Jobs, i: int, p: ^Pending, stamp: app.Desktop_Stamp) -> app.Desktop_State {
	s := &j.slots[i]
	ad := &p.admission
	if stamp != ad.key.stamp || !owner_bound(j) || j.app_pin != (wh.Desktop_File{stamp.root.device, stamp.root.inode}) {
		return .Stale
	}
	reviewed, verified := j.authority.verify(j.authority.user, ad^)
	if !verified {return .Stale}
	b, duration, valid := binding_of(ad, j.home, reviewed)
	if !valid || duration == 0 || duration > MAX_LIFETIME_MS - 2000 {return .Refused}
	for &other, n in j.slots {
		if n == i || other.saved.phase == .Idle || other.saved.phase == .Invalid {continue}
		if !same_target(b, other.saved.binding) {continue}
		if other.last.blocked || other.saved.phase != .Confirmed || other.ack != .Empty {return .Busy}
		// Confirmed sessions have immutable bindings. A newly reviewed
		// concurrent admission or a reload can proceed independently.
		if ad.choice.mode != .Instance_Concurrent && ad.choice.mode != .Instance_Reload {return .Busy}
	}
	if j.managed_mode {
		if !managed_binding_valid(j.managed) {return .Refused}
		observed := managed_full(j.managed)
		bound := owner_bound(j)
		current := j.authority.observe(j.authority.user)
		result := generation_job_check_full(j.managed.guard, s.request, .Before_Slot, &observed,
			current, 0, 0, !bound || is_stopping(j, i))
		if result.decision != .Accepted {return .Refused}
	}
	fd, _ := wh.desktop_slot_open(j.dir, u8(i), false)
	if fd < 0 {s.failed = true; slot_block(j, i); return .Indeterminate}
	defer if posix.close(posix.FD(fd)) != .OK {j.close_failed = true; s.failed = true}
	if !wh.desktop_lock(fd) || s.saved.phase != .Idle || s.saved.generation == max(u64) {
		slot_block(j, i)
		return .Indeterminate
	}
	buf: [40]u8
	b.lifetime, valid = wh.desktop_file_at(j.dir, wh.desktop_slot_name(u8(i), "lock", &buf), fd)
	if !valid || b.lifetime != s.saved.lifetime {s.failed = true; slot_block(j, i); return .Indeterminate}
	pair, socket_ok := wh.desktop_socket_pair()
	if !socket_ok {return .Failed}
	defer if posix.close(posix.FD(pair[1])) != .OK {j.close_failed = true; s.failed = true}
	ch := wh.Desktop_Channel{fd = pair[0]}
	defer if !wh.desktop_channel_close(&ch) {j.close_failed = true; s.failed = true}
	fds := [4]i32{wh.desktop_dup(pair[1]), wh.desktop_dup(fd), ad.catalog_config_fd, ad.catalog_store_fd}
	defer {
		for owned_fd in fds[:2] {
			if owned_fd >= 0 && posix.close(posix.FD(owned_fd)) != .OK {j.close_failed = true; s.failed = true}
		}
	}
	argc := 2 + len(ad.args)
	argv: [323]cstring
	argv[0], argv[1] = wh.image_cpath(&j.image), wh.DESKTOP_VERB
	at := 0
	for arg, n in ad.args {
		argv[n+2] = cstring(raw_data(p.arguments.bytes[at:]))
		at += len(arg) + 1
	}
	env_home, made := home_env(j.home, context.allocator)
	if !made {return .Failed}
	defer delete(env_home)
	env := [4]cstring{env_home, nil, nil, nil}
	fd_count, env_count := 2, 2
	if ad.choice.mode == .Catalog_Run {
		fd_count, env_count = 4, 4
		env[1], env[2] = "NOKO_CATALOG_CONFIG_FD=5", "NOKO_CATALOG_STORE_FD=6"
	}
	parent := wh.desktop_pid()
	birth := wh.desktop_birth(parent)
	observed: Generation_Observation
	bound := true
	if j.managed_mode {
		observed = managed_full(j.managed)
		bound = owner_bound(j)
	}
	current := j.authority.observe(j.authority.user)
	stopping := !bound || is_stopping(j, i)
	now := wh.now_ms()
	deadline: u64
	if now != 0 && now <= max(u64) - duration - 2000 {deadline = now + duration + 2000}
	if j.managed_mode {
		result := generation_job_check_full(j.managed.guard, s.request, .Before_Spawn, &observed,
			current, now, deadline, stopping)
		if result.decision != .Accepted {return .Refused}
	}
	if birth == 0 || deadline == 0 || current != stamp || stopping {return .Stale}
	pid, spawned := wh.desktop_spawn(&j.image, argv[:argc+1], env[:env_count], fds[:fd_count])
	if !spawned {return .Failed}
	s.pid, s.channel, s.last.pid = pid, ch, pid
	ch.fd = -1
	r := wh.Desktop_Record{
		magic = wh.DESKTOP_MAGIC, version = wh.DESKTOP_WIRE_VERSION, slot = u8(i), parent = parent, child = pid,
		parent_birth = birth, child_birth = wh.desktop_birth(pid),
		generation = s.saved.generation + 1, ticket = ad.ticket, deadline = deadline,
		incarnation = j.authority.incarnation, owner = stamp.owner, image = j.image.sha, preview = ad.choice.preview,
		grant = ad.choice.grant, binding = b,
	}
	wh.random_bytes(r.nonce[:])
	s.record = r
	// Persist the intent before sending any authority to the child.
	if r.child_birth == 0 || r.nonce == {} || !slot_write(j, i, wh.desktop_slot_record(r, .Intent)) {
		request_stop(j, s)
		return .Indeterminate
	}
	// Persistence can consume the remaining authority window. Record a
	// definite denial only while no authority frame could have reached the child.
	if slot_queue(j, i, .Intent) != .Accepted {
		s.refused = true // No Intent byte was sent.
		request_stop(j, s)
		return .Requested
	}
	return .Pending
}

@(private)
request_stop :: proc(j: ^Jobs, s: ^Slot) {
	if s.stop_at == 0 {s.stop_at = wh.now_ms()}
	if !wh.desktop_channel_close(&s.channel) {j.close_failed = true; s.failed = true}
	if s.last.outcome.state != .Indeterminate {s.last.outcome.state = .Requested}
}

@(private)
slot_messages :: proc(j: ^Jobs, i: int, stopping: bool, reaped: bool = false) {
	s := &j.slots[i]
	if s.channel.fd < 0 {return}
	if s.channel.sending {
		switch slot_flush(j, i, stopping, reaped) {
		case .Partial, .Would_Block:
			return
		case .Refused:
			if j.managed_mode {
				if s.channel.outgoing.phase == .Intent && s.channel.write_at == 0 {
					s.refused = true
				} else {
					s.last.outcome.state = .Indeterminate
				}
			}
			request_stop(j, s)
			return
		case .Indeterminate:
			s.last.outcome.state = .Indeterminate
			request_stop(j, s)
			return
		case .Accepted:
			if s.ack != .Empty {
				if s.ack == .Start_Ack {
					s.last.outcome.state = .Committed
				}
				if j.hooks.ack != nil {j.hooks.ack(j.hooks.user, u8(i), s.ack, true)}
				s.ack = .Empty
			}
		case .None, .Approved, .Attached, .Fenced, .Stopping, .Started, .Not_Stopped,
		     .Joined, .Reconcile_Required, .Reconciled:
			request_stop(j, s)
			return
		}
	}
	frame, got := wh.desktop_receive(&s.channel)
	switch got {
	case .Waiting:
		if stopping {request_stop(j, s)}
		return
	case .Closed:
		if s.finished || s.refused {
			if !wh.desktop_channel_close(&s.channel) {s.failed, j.close_failed = true, true}
		} else {request_stop(j, s)}
		return
	case .Ready:
	}
	if frame.record != s.record || s.finished || s.refused || wh.now_ms() >= s.record.deadline {
		request_stop(j, s)
		return
	}
	instance_run := instance_run_mode(s.last.mode)
	ack: wh.Desktop_Phase
	#partial switch frame.phase {
	case .Prepare:
		if !instance_run || s.saved.phase != .Intent || stopping {request_stop(j, s); return}
		if !slot_write(j, i, wh.desktop_slot_record(s.record, .Prepared)) {request_stop(j, s); return}
		ack = .Prepared_Ack
	case .Reserved:
		if !instance_run || s.saved.phase != .Prepared {request_stop(j, s); return}
		if !slot_write(j, i, wh.desktop_slot_record(s.record, .Confirmed)) {request_stop(j, s); return}
		ack = .Start_Ack
	case .Admitted:
		if instance_run || s.saved.phase != .Intent {request_stop(j, s); return}
		if !slot_start_observed(j, s, &frame) {request_stop(j, s); return}
		if !slot_write(j, i, wh.desktop_slot_record(s.record, .Acknowledged)) {request_stop(j, s); return}
		s.last.outcome.state = .Committed
	case .Finished:
		if s.saved.phase != (.Confirmed if instance_run else .Acknowledged) {request_stop(j, s); return}
		if instance_run && !slot_start_observed(j, s) {request_stop(j, s); return}
		s.finished = true
	case .Refused:
		if s.saved.phase != .Intent {request_stop(j, s); return}
		s.refused = true
	case:
		request_stop(j, s)
		return
	}
	if ack != .Empty {
		if j.hooks.ack != nil {j.hooks.ack(j.hooks.user, u8(i), ack, false)}
		if (stopping && !j.managed_mode) || reaped {
			request_stop(j, s)
			return
		}
		queued := slot_queue(j, i, ack)
		if queued != .Accepted {
			if j.managed_mode {s.last.outcome.state = .Indeterminate}
			request_stop(j, s)
			return
		}
		s.ack = ack
	}
	if stopping {request_stop(j, s)}
}

@(private)
slot_wait :: proc(j: ^Jobs, i: int) {
	s := &j.slots[i]
	state, wait := wh.desktop_wait(s.pid)
	switch state {
	case .Running:
		if s.stop_at != 0 {
			elapsed := wh.now_ms() - s.stop_at
			if elapsed >= STOP_KILL_MS && !s.kill_sent {
				s.kill_sent = true
				_ = wh.desktop_signal(s.pid, true)
			} else if elapsed >= STOP_TERM_MS && !s.term_sent {
				s.term_sent = true
				_ = wh.desktop_signal(s.pid, false)
			}
		}
	case .Uncertain:
		// No further signalling is allowed after wait ownership is uncertain.
		s.uncertain = true
		request_stop(j, s)
		slot_block(j, i)
	case .Exited:
		// A child can leave its admission frame between poll and waitpid.
		// Accept buffered evidence without releasing any further ack.
		slot_messages(j, i, true, true)
		if !wh.desktop_channel_close(&s.channel) {j.close_failed = true; s.failed = true}
		s.pid, s.last.pid, s.last.reaped, s.last.wait_status = 0, 0, true, wait
		s.last.busy = false
		if s.failed {slot_block(j, i)}
		else {slot_recover(j, i, false)}
		if s.saved.phase == .Idle && !s.failed {
			managed_forget_slot(j, s)
			if s.last.outcome.state == .Pending || s.last.outcome.state == .Requested {
				s.last.outcome.state = .Failed
			}
			show(j, i)
		}
	}
}

@(private)
slot_turn :: proc(j: ^Jobs, i: int) {
	s := &j.slots[i]
	if s.pid != 0 {
		if s.uncertain {return}
		stopping := is_stopping(j, i) || j.authority.observe(j.authority.user) != s.key.stamp ||
			wh.now_ms() >= s.record.deadline || !owner_bound(j) || s.failed
		slot_messages(j, i, stopping)
		slot_wait(j, i)
		if s.pid != 0 && s.last.outcome.run == {} && s.last.outcome.state == .Committed &&
		   wh.now_ms() >= s.retry_at {
			s.retry_at = wh.now_ms() + 100
			run := observe_run(j.home, &s.saved)
			if run != {} && slot_start_observed(j, s) {s.last.outcome.run = run}
		}
		show(j, i)
		return
	}
	p, view, closing := take_pending(j, i)
	if !p.present {
		now := wh.now_ms()
		if !closing && s.last.blocked && !s.failed && now >= s.retry_at {
			s.retry_at = now + 250
			slot_recover(j, i, false)
		}
		return
	}
	saved := s.saved
	s^ = {saved = saved, key = p.admission.key, request = p.request, last = view, channel = {fd = -1}}
	state := app.Desktop_State.Cancelled
	if !closing && !p.stop {state = slot_spawn(j, i, &p, j.authority.observe(j.authority.user))}
	if !release_pending(j, &p) {
		j.close_failed, s.failed = true, true
		if s.pid != 0 {request_stop(j, s)}
		else {slot_block(j, i)}
	}
	if s.failed {
		state = .Indeterminate
		if s.pid == 0 {s.last.blocked = true}
	}
	if s.pid == 0 {managed_forget_slot(j, s)}
	s.last.outcome.state = state
	s.last.busy = s.pid != 0
	show(j, i)
}
