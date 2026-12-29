#+build darwin
package flowrun

import "core:mem"
import "../adapter"

// Owned by the invocation thread. Resume text borrows its private confirmed
// source until all workers join. Only one worker records a conversation.
Call_Agent_Conversation :: struct {
	resume_id: string,
	run_id: u64,
	ordinal: u32,
	node: string,
	ticket: Ticket,
	event: adapter.Call_Vendor_Event,
}

bind_call_worker :: proc(call: ^Call_Agent_Conversation, rec: ^Agent_Rec) -> bool {
	if call == nil || rec.effect.ticket.step != call.ordinal {return true}
	if rec.effect.ticket.run_id != call.run_id || rec.effect.node_id != call.node ||
	   rec.effect.ticket.wave != 0 || rec.effect.kind != .Agent || rec.grant == nil || rec.grant.route != .Claude_Code {
		return false
	}
	if call.ticket.serial == 0 {
		call.ticket = rec.effect.ticket
		rec.persistent, rec.resume_id = true, call.resume_id
	}
	return true
}

collect_call_event :: proc(call: ^Call_Agent_Conversation, rec: ^Agent_Rec) {
	if call != nil && rec.persistent && rec.effect.ticket == call.ticket {call.event = rec.event}
	mem.zero_explicit(&rec.event,size_of(rec.event))
}
