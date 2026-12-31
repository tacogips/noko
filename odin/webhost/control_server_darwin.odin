#+build darwin
package webhost

// The serving side of live environment control. The serving thread handles one
// request from lookup through commit, beside HTTP, with bounded nonblocking
// slots and an absolute deadline per connection.

import "base:intrinsics"
import "core:mem"
import "core:sys/posix"
import "core:time"
import "../envlive"
import ins "../instances"

// The instance store fixed at launch. An empty root means unconfigured.
Store :: struct {
	root:  string,
	scope: ins.Scope,
}

@(private)
CONTROL_SLOTS :: 8
@(private)
CONTROL_DEADLINE :: 5 * time.Second

@(private)
Control_Slot :: struct {
	fd:      i32, // -1 when free
	used:    int,
	started: time.Tick,
	buf:     [CONTROL_MAX + 1]u8,
}

@(private)
Control :: struct {
	dir, lock, listener: i32,
	identity:            Socket_Identity,
	bound:               bool,
	slots:               [CONTROL_SLOTS]Control_Slot,
	// Borrowed for the serving lifetime.
	cache:               envlive.Cache,
	store:               Store,
	profile:             string,
	state:               i32,
	record:              []u8,
}

@(private)
control_reset :: proc(control: ^Control) {
	control.dir, control.lock, control.listener, control.state = -1, -1, -1, -1
	control.bound = false
	for &slot in control.slots {slot.fd = -1}
}

// Own the profile directory, then bind. Any preexisting socket entry is
// ambiguous and refused. state is ~/.noko opened privately.
@(private)
control_open :: proc(control: ^Control, state: i32, profile: string, isolated := false) -> (ok: bool) {
	defer if !ok {control_close(control)}
	parent := open_dir(state, CONTROL_PARENT, true)
	if parent < 0 {return false}
	defer close_fd(parent)
	if isolated && !account_no_acl(parent) {return false}
	control.dir = open_dir(parent, profile, true)
	if control.dir < 0 || (isolated && !account_no_acl(control.dir)) {return false}

	control.lock = i32(posix.openat(posix.FD(control.dir), CONTROL_LOCK, {.RDWR, .CREAT, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if control.lock < 0 {return false}
	if _, safe := entry_ok(control.lock, MODE_FILE_PRIVATE); !safe {return false}
	if isolated && !account_entry_matches(control.dir, CONTROL_LOCK, control.lock, MODE_FILE_PRIVATE) {return false}
	if wh_flock(control.lock, 2 | 4) != 0 {return false} // LOCK_EX | LOCK_NB

	if _, found, missing := socket_entry(control.dir); found || !missing {return false}
	control.listener = new_socket()
	if control.listener < 0 || !bind_in(control.dir, control.listener) {return false}
	identity, found, _ := socket_entry(control.dir)
	if !found {return false}
	control.identity, control.bound = identity, true
	if !restrict_in(control.dir) {return false}
	restricted, still_named, _ := socket_entry(control.dir)
	if !still_named || restricted.device != identity.device || restricted.inode != identity.inode ||
	   !private_socket(restricted) {return false}
	control.identity = restricted
	return posix.listen(posix.FD(control.listener), CONTROL_SLOTS) == .OK && set_nonblocking(control.listener)
}

@(private)
socket_is_ours :: proc(control: ^Control) -> bool {
	if !control.bound {return false}
	current, found, _ := socket_entry(control.dir)
	return found && current.device == control.identity.device && current.inode == control.identity.inode
}

// Cancel pending work, then remove only the socket this owner bound.
@(private)
control_close :: proc(control: ^Control) {
	for &slot in control.slots {
		if slot.fd < 0 {continue}
		control_answer(&slot, {code = .Stopping})
		control_release(&slot)
	}
	close_fd(control.listener)
	if socket_is_ours(control) {
		_ = posix.unlinkat(posix.FD(control.dir), CONTROL_SOCKET, {})
	}
	close_fd(control.lock)
	close_fd(control.dir)
	control.listener, control.lock, control.dir, control.bound = -1, -1, -1, false
}

@(private)
control_release :: proc(slot: ^Control_Slot) {
	close_fd(slot.fd)
	mem.zero_explicit(raw_data(slot.buf[:]), len(slot.buf))
	slot.fd, slot.used = -1, 0
}

// Replies are far below the socket buffer. A short send drops the connection.
@(private)
control_answer :: proc(slot: ^Control_Slot, reply: Control_Reply) {
	out: [CONTROL_MAX]u8
	if n, ok := encode_reply(out[:], reply); ok {
		_ = send_all(slot.fd, out[:n])
	}
}

// The owner still serves: not stopping, the same publication and the same socket.
@(private)
control_authority :: proc(control: ^Control) -> bool {
	if intrinsics.atomic_load(&stop_requested) != 0 || !socket_is_ours(control) {return false}
	current: [1024]u8
	defer mem.zero_explicit(raw_data(current[:]), len(current))
	n, state := read_private(control.state, STATE_NAME, current[:])
	return state == .Safe && string(current[:n]) == string(control.record)
}

@(private)
Visit :: struct {
	control: ^Control,
	verb:    envlive.Verb,
	name:    string,
	outcome: envlive.Outcome,
}

// Runs under the store writer lock, so the read is current through the commit.
@(private)
control_visit :: proc(user: rawptr, row: ^ins.Projection) {
	visit := (^Visit)(user)
	observation := envlive.Observation {
		live     = true,
		identity = ins.text_string(&row.identity),
		revision = row.revision,
	}
	workflow := ins.text_string(&row.binding.workflow)
	observation.binding[0] = u8(len(workflow))
	copy(observation.binding[1:129], workflow)
	copy(observation.binding[129:161], row.binding.revision[:])
	copy(observation.binding[161:193], row.binding.instance[:])
	for i in 0 ..< row.count {
		name := string(row.names[i].b[:row.names[i].n])
		if !envlive.names_add(&observation.names, name) {
			visit.outcome = {reason = .Invalid}
			return
		}
	}
	observation.authority = control_authority(visit.control)
	visit.outcome = envlive.apply(&visit.control.cache, visit.verb, visit.name, observation)
}

@(private)
store_code :: proc(why: ins.Error) -> Control_Code {
	#partial switch why {
	case .Not_Found: return .Not_Found
	case .Busy: return .Busy
	case .Unsafe: return .Unsafe_Store
	case .Corrupt: return .Corrupt_Store
	case .Unsupported: return .Unsupported
	case .Resource, .Limit: return .Resource
	case .Invalid_Input: return .Invalid_Data
	}
	return .Store_IO
}

@(private)
reason_code :: proc(reason: envlive.Reason) -> Control_Code {
	switch reason {
	case .None: return .Ok
	case .Invalid: return .Invalid_Data
	case .Revoked: return .Revoked
	case .Missing: return .Not_Found
	case .Stale: return .Stale
	case .Changed_Binding: return .Binding_Changed
	case .Conflict: return .Conflict
	case .Exhausted: return .Exhausted
	case .Capacity: return .Capacity
	case .Resource: return .Resource
	}
	return .Resource
}

// One complete request. A lost reply after commit is neither undone nor replayed.
@(private)
control_dispatch :: proc(control: ^Control, frame: []u8) -> Control_Reply {
	request, ok := decode_request(frame)
	if !ok {return {code = .Bad_Request}}
	if request.profile != control.profile {return {code = .Profile_Mismatch}}
	if !control_authority(control) {return {code = .Revoked}}
	if control.store.root == "" {return {code = .Unconfigured}}
	visit := Visit{control = control, verb = request.verb, name = request.identity}
	why := ins.project({control.store.root, control.profile, control.store.scope}, request.identity, control_visit, &visit)
	if why != .None {return {code = store_code(why)}}
	code := reason_code(visit.outcome.reason)
	if code != .Ok {return {code = code}}
	return {code = .Ok, generation = visit.outcome.generation, identity = request.identity, names = visit.outcome.names}
}

@(private)
control_expired :: proc(slot: ^Control_Slot) -> bool {
	return time.tick_diff(slot.started, deadline_now()) >= CONTROL_DEADLINE
}

// One readable event. True when the connection is finished. An expired request
// is dropped without an answer and never dispatched.
@(private)
control_advance :: proc(control: ^Control, slot: ^Control_Slot, account: ^Account_Host = nil) -> bool {
	if control_expired(slot) {return true}
	room: int = len(slot.buf) - slot.used
	got := posix.recv(posix.FD(slot.fd), raw_data(slot.buf[slot.used:]), uint(room), {})
	if got < 0 {
		code := posix.errno()
		return code != .EAGAIN && code != .EINTR
	}
	if got > 0 {
		slot.used += int(got)
		if slot.used <= CONTROL_MAX {return false}
		if account != nil {account_control_answer(account, slot, {code = .Bad_Request})}
		else {control_answer(slot, {code = .Bad_Request})}
		return true
	}
	// End of request. The read may itself have crossed the deadline.
	if control_expired(slot) {return true}
	if account != nil {
		request, ok := decode_request(slot.buf[:slot.used])
		reply := Control_Reply{code = .Bad_Request}
		if ok {reply.code = .Unconfigured if request.profile == control.profile else .Profile_Mismatch}
		account_control_answer(account, slot, reply)
	} else {
		control_answer(slot, control_dispatch(control, slot.buf[:slot.used]))
	}
	return true
}

@(private)
control_accept :: proc(control: ^Control) {
	fd := i32(posix.accept(posix.FD(control.listener), nil, nil))
	if fd < 0 {return}
	if posix.fcntl(posix.FD(fd), .SETFD, i32(1)) >= 0 && set_nonblocking(fd) && peer_is_owner(fd) {
		for &slot in control.slots {
			if slot.fd >= 0 {continue}
			slot.fd, slot.used, slot.started = fd, 0, time.tick_now()
			return
		}
	}
	close_fd(fd)
}

// Append the descriptors to poll. The listener is left out while slots are full.
@(private)
control_poll_set :: proc(control: ^Control, fds: []posix.pollfd) -> int {
	count := 0
	for &slot in control.slots {
		if slot.fd < 0 {continue}
		fds[count] = {fd = posix.FD(slot.fd), events = {.IN}}
		count += 1
	}
	if control.listener >= 0 && count < CONTROL_SLOTS {
		fds[count] = {fd = posix.FD(control.listener), events = {.IN}}
		count += 1
	}
	return count
}

@(private)
control_service :: proc(control: ^Control, polled: []posix.pollfd, account: ^Account_Host = nil) {
	accepting := false
	for entry in polled {
		if entry.revents != {} && i32(entry.fd) == control.listener {accepting = true}
	}
	for &slot in control.slots {
		if slot.fd < 0 {continue}
		ready := false
		for entry in polled {
			if entry.revents != {} && i32(entry.fd) == slot.fd {ready = true}
		}
		done := false
		if ready {
			if account != nil {done = account_control_advance(account, &slot)}
			else {done = control_advance(control, &slot)}
		}
		if done || control_expired(&slot) {control_release(&slot)}
		if account != nil && account.guard.phase != .live {return}
	}
	// Accept last, so a reused descriptor number cannot take an old event.
	if accepting {
		if account != nil {
			lock := account_try_lock(account)
			defer if lock == .checked {account_unlock(account)}
			if account_observe_cut(account, .control, lock) == .current {control_accept(control)}
		} else {
			control_accept(control)
		}
	}
}

@(private)
account_control_advance :: proc(host: ^Account_Host, slot: ^Control_Slot) -> bool {
	lock := account_try_lock(host)
	defer if lock == .checked {account_unlock(host)}
	if account_observe_cut(host, .control, lock) != .current {return true}
	return control_advance(&host.control, slot, host)
}

@(private)
account_control_answer :: proc(host: ^Account_Host, slot: ^Control_Slot, reply: Control_Reply) {
	out: [CONTROL_MAX]u8
	n, ok := encode_reply(out[:], reply)
	if !ok || account_observe_cut(host, .control, .checked) != .current || control_expired(slot) {return}
	_ = posix.send(posix.FD(slot.fd), raw_data(out[:n]), uint(n), {.NOSIGNAL})
}

// Account drain suppresses every queued control reply, even on normal stop.
@(private)
account_control_close :: proc(control: ^Control) -> bool {
	ok := true
	for &slot in control.slots {
		if slot.fd < 0 {continue}
		ok = account_close_fd(slot.fd) && ok
		mem.zero_explicit(raw_data(slot.buf[:]), len(slot.buf))
		slot.fd, slot.used = -1, 0
	}
	ok = account_close_fd(control.listener) && ok
	if socket_is_ours(control) {
		ok = (posix.unlinkat(posix.FD(control.dir), CONTROL_SOCKET, {}) == .OK) && ok
	}
	ok = account_close_fd(control.lock) && ok
	ok = account_close_fd(control.dir) && ok
	control.listener, control.lock, control.dir, control.bound = -1, -1, -1, false
	return ok
}
