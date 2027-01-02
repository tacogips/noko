#+build darwin
package webhost

// Live bootstrap facts. The mounts come from the same state that dispatch
// uses. A granted configuration read waits for the owner lock, so it runs on
// one joined thread while the listener keeps serving. Decisions stay in
// localweb and the owner transaction stays in webconfig.

import "base:intrinsics"
import "core:mem"
import "core:thread"
import "core:time"
import lw "../localweb"
import wc "../webconfig"

// At most one owner read is in flight. Waiting connections queue behind it, so
// each one gets a read that starts after its own admission.
@(private)
Profile_Read :: struct {
	worker:  ^thread.Thread,
	source:  wc.Source,
	slot:    int, // the waiting connection
	waiting: bool, // false once that connection is gone
	done:    i32,
	desired: lw.Desired,
	ok:      bool,
}

@(private)
host_mounts :: proc(host: ^Host) -> lw.Mounts {
	editor := host.editor != nil
	workers := host.workers.config.enabled
	return {
		instance_writes = host.writes.handle != nil,
		editor = editor,
		editor_writable = editor && host.editor.grant.writable,
		workers = workers,
		workers_writable = workers && host.workers.config.writable,
	}
}

// The mounts that bootstrap may report. Worker routes stay claimed after the
// pool is lost so their refusal is unchanged, but support is not advertised.
// Checking authority here changes nothing.
@(private)
reported_mounts :: proc(host: ^Host) -> lw.Mounts {
	mounts := host_mounts(host)
	if mounts.workers && (host.workers.pool.state == nil || !control_authority(host.workers.control)) {
		mounts.workers, mounts.workers_writable = false, false
	}
	return mounts
}

// Encode and send one bootstrap document. desired is absent without a grant.
@(private)
bootstrap_reply :: proc(host: ^Host, c: ^Connection, desired: Maybe(lw.Desired)) {
	view, decided := lw.bootstrap_decide({
		requested_port = host.requested,
		bound_port = host.port,
		desired = desired,
		capabilities = lw.capabilities_of(reported_mounts(host)),
	})
	document: [lw.BOOTSTRAP_BUF]u8
	defer mem.zero_explicit(raw_data(document[:]), len(document))
	body, encoded := lw.bootstrap_body(document[:], string(host.csrf[:]), host.profile, view)
	if !decided || !encoded {
		respond(c, gate_reply(503, UNAVAILABLE))
		return
	}
	respond(c, lw.Reply{200, body, true})
}

@(private)
profile_read_run :: proc(worker: ^thread.Thread) {
	read := (^Profile_Read)(worker.data)
	read.desired, read.ok = wc.read(read.source)
	intrinsics.atomic_store(&read.done, 1)
}

// The owner lock wait is bounded, so this join is bounded too.
@(private)
profile_read_join :: proc(read: ^Profile_Read) {
	if read.worker == nil {return}
	thread.join(read.worker)
	thread.destroy(read.worker)
	read.worker = nil
}

// The oldest connection that still needs its own read.
@(private)
oldest_waiting :: proc(slots: ^[MAX_CONNECTIONS]^Connection) -> (found: int, ok: bool) {
	for slot, i in slots {
		if slot == nil || slot.phase != .Waiting {continue}
		if !ok || time.tick_diff(slot.started, slots[found].started) > 0 {found, ok = i, true}
	}
	return
}

// Deliver a finished read, expire waiting connections and start the next read.
@(private)
profile_progress :: proc(host: ^Host, slots: ^[MAX_CONNECTIONS]^Connection, allocator: mem.Allocator) {
	read := &host.profile_read
	if read.worker != nil && intrinsics.atomic_load(&read.done) == 1 {
		profile_read_join(read)
		if read.waiting {
			c := slots[read.slot]
			if read.ok {
				bootstrap_reply(host, c, read.desired)
			} else {
				respond(c, gate_reply(503, UNAVAILABLE))
			}
			release(c, allocator)
			slots[read.slot] = nil
			read.waiting = false
		}
	}
	for &slot, i in slots {
		if slot == nil || slot.phase != .Waiting || !connection_expired(slot) {continue}
		respond(slot, gate_reply(408, `{"error":"read_timeout"}`))
		if read.waiting && read.slot == i {read.waiting = false}
		release(slot, allocator)
		slot = nil
	}
	if read.worker != nil {return}
	source, granted := host.configuration.?
	if !granted {return}
	next, pending := oldest_waiting(slots)
	if !pending {return}
	read^ = {source = source, slot = next, waiting = true}
	read.worker = thread.create(profile_read_run)
	if read.worker == nil {
		respond(slots[next], gate_reply(503, UNAVAILABLE))
		release(slots[next], allocator)
		slots[next] = nil
		read.waiting = false
		return
	}
	read.worker.data = read
	thread.start(read.worker)
}
