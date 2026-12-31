#+build darwin
package main

import "core:mem"
import "core:sync"
import px "core:sys/posix"
import service "../../appservice"
import jobs "../../desktopjobs"

GENERATION_WORKSPACE :: px.FD(3)
GENERATION_INSTALL :: px.FD(4)
GENERATION_CHANNEL :: px.FD(5)
GENERATION_RUN :: px.FD(6)

Generation_Launch :: enum {Refused, Loose, Managed}
Generation_Control :: enum {Lost, Live, Stop}
Generation_Terminal :: enum {None, Joined, Attached}

// lifetime: the composition retains this allocation, its guard and all its
// descriptors until services and callbacks have physically joined. Only the
// composition frees it. The mutex serializes observation and channel reads;
// callers must finish IO here before entering owner, job or selection locks.
Generation_Host :: struct {
	mutex: sync.Mutex,
	guard: jobs.Generation_Guard,
	profile_owner: ^service.Desktop_Owner, // lifetime: the elected app holds it through shell exit and physical join
	allocator: mem.Allocator,
	wire: Generation_Launch_Frame,
	run_path: Generation_Path,
	home: px.FD,
	nodes: [5]px.FD,
	directories: [3]jobs.Generation_File,
	spawned: jobs.Generation_Process,
	inherited: bit_set[3..=6],
	last_now, startup_deadline, stop_deadline: u64,
	control: Generation_Control,
	acknowledged, bad, stop_received, terminal: bool,
	binding: [80]u8,
	stop_frame: [91]u8,
	stop_at: int,
}

// Call on the ordinary no-argument path before any profile or app effects.
generation_open :: proc(a: mem.Allocator) -> (^Generation_Host, Generation_Launch, jobs.Generation_Fault) {
	present: bit_set[3..=6]
	protected := true
	// FD 5 is reserved even if it has the wrong type or is already hung up.
	// Mark all possible handoff descriptors before doing any managed IO.
	for i in 3..=6 {
		flags := px.fcntl(px.FD(i), .GETFD)
		if flags < 0 {
			if px.errno() != .EBADF {protected = false}
			continue
		}
		present += {i}
	}
	managed := 5 in present || generation_inherited_shape(present)
	if managed {
		for i in 3..=6 {
			if i in present && px.fcntl(px.FD(i), .SETFD, i32(1)) < 0 {protected = false}
		}
	}
	raw, actual, resolved := generation_executable()
	if resolved && !managed &&
	   !generation_managed_path(generation_path_text(&raw)) &&
	   !generation_managed_path(generation_path_text(&actual)) &&
	   generation_loose_spelling(&raw, &actual) && protected &&
	   jobs.generation_entry(.Loose, false).decision == .Accepted {
		return nil, .Loose, .None
	}
	if !managed {return nil, .Refused, .Classification}
	if !protected || !resolved || raw != actual || present != (bit_set[3..=6]{3, 4, 5, 6}) {
		fault := .Handoff if generation_close_inherited(present) else jobs.Generation_Fault.Cleanup
		return nil, .Refused, fault
	}
	host, err := new(Generation_Host, a)
	if err != nil {
		fault := .Handoff if generation_close_inherited(present) else jobs.Generation_Fault.Cleanup
		return nil, .Refused, fault
	}
	host.allocator, host.inherited = a, present
	host.home, host.nodes = -1, {-1, -1, -1, -1, -1}
	fault := generation_handshake(host, &actual)
	if fault != .None {
		if !generation_close(&host) {fault = .Cleanup}
		return nil, .Refused, fault
	}
	return host, .Managed, .None
}

generation_handshake :: proc(h: ^Generation_Host, actual: ^Generation_Path) -> jobs.Generation_Fault {
	issued := generation_now(h)
	if issued == 0 {return .Clock}
	h.startup_deadline = issued + GENERATION_START_NS
	if !generation_socket_prepare() {return .Channel}
	parent := generation_peer()
	child := generation_process(i32(px.getpid()), parent.pid, true)
	if parent.pid <= 1 || child.pid <= 1 {return .Parent}

	message: Generation_Record
	if !generation_read_record(h, .Launch, &message, h.startup_deadline) {return .Frame}
	wire, ok := generation_decode_launch(&message)
	if !ok {return .Frame}
	if wire.owner.parent != parent || wire.owner.uid != u32(px.geteuid()) {return .Parent}
	if wire.child != child {return .Child}
	now := generation_now(h)
	if now == 0 || wire.deadline <= now || wire.deadline > h.startup_deadline {return .Deadline}
	h.wire, h.spawned, h.startup_deadline = wire, child, wire.deadline
	copy(h.binding[:16], wire.nonce[:])
	digest := generation_frame_digest(&message)
	copy(h.binding[16:48], digest[:])
	if !generation_bind_names(h, actual) {return .Original_App}
	before, seen := generation_full_locked(h, false)
	if !seen {return .Status}
	pin, matched := generation_launch_pin(h, &before)
	if !matched {return .Receipt}
	if !generation_channel_idle() {return .Channel}

	challenge: [80]u8
	copy(challenge[:48], h.binding[:48])
	generation_random(raw_data(challenge[48:]), 32)
	if generation_all_zero(challenge[48:]) {return .Nonce}
	if !generation_send_record(h, .Challenge, challenge[:], h.startup_deadline) ||
	   !generation_read_record(h, .Ack, &message, h.startup_deadline) {return .Channel}
	ack := message.bytes[GENERATION_HEADER:message.used]
	if string(ack[:80]) != string(challenge[:]) || generation_all_zero(ack[80:]) ||
	   !generation_channel_idle() {return .Nonce}
	copy(h.binding[48:], ack[80:])

	after := before
	names, current := generation_names_locked(h, false)
	if !current {return .Channel}
	after.names = names
	now = generation_now(h)
	if now == 0 || now >= h.startup_deadline || !generation_channel_idle() {return .Deadline}
	peer := generation_peer()
	spawned := generation_process(h.wire.child.pid, peer.pid, true)
	self := generation_process(i32(px.getpid()), i32(px.getppid()), true)
	handoff := jobs.Generation_Handoff{pin, wire.owner, digest, issued, wire.deadline}
	proof := jobs.Generation_Challenge{
		entry = .Managed, handoff = true, exact_frame = true,
		frame_session = digest, reply_session = digest,
		frame_owner = wire.owner, peer = {peer, wire.owner.caller, wire.owner.run_id, u32(px.geteuid())},
		frame_child = wire.child, spawned = spawned, self = self,
		frame_issued = issued, frame_deadline = wire.deadline, now = now,
		resolved_app = after.app, names = after.names, full = &after,
	}
	result := jobs.generation_accept_handoff(&h.guard, &handoff, &after, &proof)
	if result.decision != .Accepted {return result.fault if result.fault != .None else .Handoff}
	h.acknowledged = true
	h.control = .Live
	return .None
}

// The worker receives the same guard and immutable session as the composition.
generation_handle :: proc(h: ^Generation_Host) -> (^jobs.Generation_Guard, jobs.Generation_Session) {
	if h == nil {return nil, {}}
	return &h.guard, jobs.generation_view(&h.guard).session
}

// Use a full observation before election/sibling and at the guard's full job
// cuts. Partial Stop, loss or drift revokes admission before returning.
generation_observe :: proc(h: ^Generation_Host) -> (jobs.Generation_Observation, bool) {
	if h == nil {return {}, false}
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if !h.acknowledged || h.terminal || h.bad {return {}, false}
	observation, ok := generation_full_locked(h, false)
	if !ok && h.control != .Stop {generation_fence(h)}
	return observation, ok
}

// Use at the guard's fast queue and flush cuts. Stop makes the guard stop
// even when the returned name evidence still matches the frozen pin.
generation_observe_names :: proc(h: ^Generation_Host) -> (jobs.Generation_Names, bool) {
	if h == nil {return {}, false}
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if !h.acknowledged || h.terminal || h.bad {return {}, false}
	names, ok := generation_names_locked(h, false)
	if !ok && h.control != .Stop {generation_fence(h)}
	return names, ok
}

// Poll from the existing app/service stop path without starting a new owner.
generation_control :: proc(h: ^Generation_Host) -> Generation_Control {
	if h == nil {return .Lost}
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if !h.acknowledged || h.terminal || h.bad {return .Lost}
	if _, ok := generation_names_locked(h, true); !ok {generation_fence(h)}
	return h.control
}

generation_fence :: proc(h: ^Generation_Host) {
	h.bad, h.control = true, .Lost
	if h.acknowledged {
		_ = jobs.generation_lose_owner(&h.guard, jobs.generation_view(&h.guard).session)
	}
}

// Joined requires the caller to have already physically joined the supervisor
// and released the profile owner cleanly. Attached follows an actual Attached
// election. A false result requires a failure exit. The caller closes next.
generation_finish :: proc(h: ^Generation_Host, kind: Generation_Terminal) -> bool {
	return generation_finish_on(h, kind, generation_full_locked, GENERATION_CHANNEL)
}

@(private)
generation_finish_on :: proc(h: ^Generation_Host, kind: Generation_Terminal,
	observe: proc(^Generation_Host, bool) -> (jobs.Generation_Observation, bool), channel: px.FD) -> bool {
	if h == nil {return false}
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if !h.acknowledged || h.terminal || h.bad || kind == .None {return false}
	view := jobs.generation_view(&h.guard)
	if kind == .Attached {
		if !view.attached || view.life != .Stopping {return false}
	} else {
		if view.attached || view.fenced || view.lost ||
		   (view.startup != .Sibling && view.startup != .Ready) {return false}
		if view.life == .Held && jobs.generation_drain(&h.guard, view.session).decision != .Stopping {return false}
	}
	now := generation_now(h)
	if now == 0 {return false}
	deadline := now + GENERATION_STOP_NS
	h.stop_deadline = min(deadline, h.stop_deadline) if h.stop_deadline != 0 else deadline
	observed, ok := observe(h, true)
	if !ok || !generation_complete_stop(h, channel) {generation_fence(h); return false}
	if kind == .Joined && jobs.generation_join(&h.guard, view.session, .Clean, &observed).decision != .Joined {return false}
	h.terminal = true
	sent := generation_send_record(h, .Joined if kind == .Joined else .Attached, h.binding[:], h.stop_deadline, channel)
	clean := sent && generation_complete_stop(h, channel)
	if !clean {generation_fence(h)}
	return clean
}

// Also used on startup failure. A NOT_STOPPED supervisor retains the whole
// owner and skips this call. Closing the channel supplies the terminal EOF.
generation_close :: proc(host: ^^Generation_Host) -> bool {
	if host == nil || host^ == nil {return true}
	h := host^
	ok := true
	for i := len(h.nodes) - 1; i >= 0; i -= 1 {
		if h.nodes[i] >= 0 && px.close(h.nodes[i]) != .OK {ok = false}
	}
	if h.home >= 0 && px.close(h.home) != .OK {ok = false}
	if !generation_close_inherited(h.inherited) {ok = false}
	free(h, h.allocator)
	host^ = nil
	return ok
}

generation_close_inherited :: proc(present: bit_set[3..=6]) -> bool {
	ok := true
	for i in ([?]int{4, 3, 6, 5}) {
		if i in present && px.close(px.FD(i)) != .OK {ok = false}
	}
	return ok
}
