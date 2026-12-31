#+build darwin
package main

import "core:fmt"
import "core:os"
import jobs "../../../../odin/desktopjobs"

MAX_ROWS :: 61

main :: proc() {
	if len(os.args) != 2 {os.exit(2)}
	events: [MAX_ROWS]Event
	count := decode_packet(os.args[1], &events)
	if count == 0 {os.exit(2)}
	r: Replay
	for event, row in events[:count] {
		out := apply_full(&r, event, row, sample_idle)
		// A cut illegal in native pre-state stays failed without advancing
		// the fixture. Later legal cuts can still supply comparison evidence.
		if !emit(&r, out, row, event.op) {os.exit(3)}
	}
}

decode_packet :: proc(packet: string, events: ^[MAX_ROWS]Event) -> int {
	if len(packet) < 12 || len(packet) > MAX_ROWS * 6 || len(packet) % 6 != 0 {return 0}
	count := len(packet) / 6
	for row in 0..<count {
		bytes: [3]u8
		for i in 0..<3 {
			high, low := nibble(packet[row*6+i*2]), nibble(packet[row*6+i*2+1])
			if high < 0 || low < 0 {return 0}
			bytes[i] = u8(high*16 + low)
		}
		if bytes[0] > u8(Op.Flush_Start_Ack) {return 0}
		event := Event{Op(bytes[0]), bytes[1], bytes[2]}
		if (event.op == .Init) != (row == 0) || !valid_event(event) {return 0}
		events[row] = event
	}
	return count
}

nibble :: proc(c: u8) -> int {
	if c >= '0' && c <= '9' {return int(c - '0')}
	if c >= 'a' && c <= 'f' {return int(c - 'a') + 10}
	return -1
}

valid_event :: proc(event: Event) -> bool {
	a, i := event.arg, event.input
	switch event.op {
	case .Install, .Input_Write: return a <= 4 && i == 0
	case .Approve: return (a == 1 || a == 2) && i <= 3
	case .Approve_Unreviewed: return (a == 1 || a == 2) && i <= 4
	case .Disturb: return physical_fault(a) && i == 0
	case .Restore_Names: return (a == 23 || a == 24 || a == 26 || a == 27) && i == 0
	case .Join: return a <= 3 && i == 0
	case .Reconcile: return a == 1 && i <= 1 || a == 0 && i == 0
	case .Elect: return a <= 2 && i <= 43
	case .Before_Selection: return (a == 1 || a == 2) && i <= 43
	case .Flush_Intent, .Flush_Prepared_Ack, .Flush_Start_Ack: return a <= 3 && i <= 43
	case .Init, .Untrusted_Entry, .Lose_Owner, .Drain, .Observe_Start:
		return a == 0 && i == 0
	case .Exec, .Challenge, .First_Sibling, .Catalog_Before_Reserve, .Enqueue, .Before_Slot, .Before_Spawn,
	     .Queue_Intent, .Queue_Prepared_Ack, .Queue_Start_Ack:
		return a == 0 && i <= 43
	}
	return false
}

emit :: proc(r: ^Replay, out: Outcome, row: int, op: Op) -> bool {
	view := jobs.generation_view(&r.guard)
	request, found := jobs.generation_request_view(&r.guard, r.request)
	pin: jobs.Generation_Pin
	pinned := jobs.generation_pin(&r.guard, view.session, &pin)
	frozen_ok := view.session == r.frozen.session && view.owner == r.frozen.owner &&
		view.receipt == r.frozen.pin.status.receipt && pinned == (view.session != {}) && pin == r.frozen.pin
	request_ok := found == (r.request.serial != 0) &&
		(!found || (r.request.session == view.session && r.request.serial == 1 &&
		            request.route == r.route &&
		            request.ticket == (1 if .Pending in r.effects else 0) &&
		            request.partial == pending_bytes(r.effects, request.next) &&
		            request.started == (.Child_Start in r.effects)))
	decision_buffer: [32]u8
	decision := fmt.bprintf(decision_buffer[:], "%v", out.result.decision)
	if out.changed {decision = "Changed"}
	owner := 0
	if pinned {owner = int(view.owner.parent.pid) - 100}
	buffer: [512]u8
	line := fmt.bprintf(buffer[:],
		"%d,%d,%s,%v,%d,%d,%d,%d,%d,%d,%d,%d,%v,%v,%v,%v,%v,%v,%d,%v,%v\n",
		row, int(op), decision, out.result.fault, out.observed, r.installed,
		view.receipt.sequence, owner, project_phase(view, request), int(view.life), int(request.route),
		r.drift, view.lost, view.fenced, view.reconciled, view.fresh, view.attached, request.started,
		transmute(u32)r.effects, frozen_ok && request_ok && !out.invalid, out.unsupported)
	output := transmute([]u8)line
	for len(output) != 0 {
		n, err := os.write(os.stdout, output)
		if err != nil || n <= 0 {return false}
		output = output[n:]
	}
	return true
}
