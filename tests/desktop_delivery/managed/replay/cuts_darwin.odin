#+build darwin
package main

import jobs "../../../../odin/desktopjobs"

PHASE_OPS :: [20]Op{
	.Init, .Exec, .Challenge, .Elect, .First_Sibling, .Before_Selection, .Catalog_Before_Reserve,
	.Enqueue, .Before_Slot, .Before_Spawn, .Queue_Intent, .Flush_Intent, .Flush_Intent,
	.Queue_Prepared_Ack, .Flush_Prepared_Ack, .Flush_Prepared_Ack, .Queue_Start_Ack, .Flush_Start_Ack,
	.Flush_Start_Ack, .Observe_Start,
}

physical_fault :: proc(code: u8) -> bool {
	switch code {
	case 2..=10, 18, 20..=29, 31, 34, 37, 40..=43: return true
	}
	return false
}

direct_fault :: proc(phase: int, code: u8) -> bool {
	full := (physical_fault(code) && code != 31 && code != 34 && code != 37) || code == 30
	switch phase {
	case 1: return full
	case 2: return (code >= 7 && code <= 19) || code == 30 || code == 31 || code == 34 || code == 38 || code == 39
	case 3: return full || code == 34
	case 4: return full || (code >= 32 && code <= 34) || code == 37
	case 5, 6, 8: return full || code == 34 || code == 37
	case 7: return code == 35
	case 9: return full || code == 34 || code == 36 || code == 37
	case 10..=18: return code == 25 || code == 28 || code == 36
	}
	return false
}

// These are legality checks on decoded inputs. Refusal of a legal attempt
// (including an operation attempted under custody) belongs to the guard.
valid_cut :: proc(r: ^Replay, event: Event, row: int, view: jobs.Generation_View,
	request: jobs.Generation_Request_View) -> bool {
	if row < 0 || row >= MAX_ROWS || ((event.op == .Init) != (row == 0)) ||
	   !valid_event(event) {return false}
	phase := project_phase(view, request)
	active := view.life == .Held || view.life == .Stopping
	phase_ops := PHASE_OPS
	switch event.op {
	case .Install, .Input_Write: return int(event.arg) == r.installed
	case .Approve_Unreviewed: return view.life == .Available && int(event.input) == r.installed
	case .Disturb:
		return view.life != .Joined_Fenced && r.drift == 0 &&
		       (event.arg != 34 || phase >= 2) && (event.arg != 37 || phase >= 4)
	case .Restore_Names: return view.life != .Joined_Fenced && int(event.arg) == r.drift
	case .Lose_Owner: return active && !view.lost
	case .Drain: return view.life == .Held
	case .Join: return view.life == .Stopping
	case .Reconcile: return event.arg == 0 || event.input == 1 || view.attached
	case .Observe_Start: return active && phase >= 10 && phase <= 19 && !request.started
	case .Init, .Approve, .Untrusted_Entry: return true
	case .Exec, .Challenge, .Elect, .First_Sibling, .Before_Selection, .Catalog_Before_Reserve,
	     .Enqueue, .Before_Slot, .Before_Spawn, .Queue_Intent, .Flush_Intent, .Queue_Prepared_Ack,
	     .Flush_Prepared_Ack, .Queue_Start_Ack, .Flush_Start_Ack:
		return active && phase >= 1 && phase < 19 && event.op == phase_ops[phase] &&
		       (phase != 6 || request.route == .Catalog) &&
		       (event.input == 0 || (view.life == .Held && r.drift == 0 && direct_fault(phase, event.input)))
	}
	return false
}

pending_bytes :: proc(effects: Effects, next: jobs.Generation_Cut) -> bool {
	switch next {
	case .Flush_Intent: return .Intent_Bytes in effects && .Intent_Sent not_in effects
	case .Flush_Prepared_Ack: return .Prepared_Bytes in effects && .Prepared_Sent not_in effects
	case .Flush_Start_Ack: return .Start_Bytes in effects && .Start_Sent not_in effects
	case .None, .Catalog_Before_Reserve, .Enqueue, .Before_Slot, .Before_Spawn,
	     .Queue_Intent, .Queue_Prepared_Ack, .Queue_Start_Ack, .Observe_Start: return false
	}
	return false
}
