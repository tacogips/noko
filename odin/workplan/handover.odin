package workplan

// Typed requests for the seven signed handover actions and the read of their
// signing inputs. The signed request carries the topic, task, action and every
// fence, so the operation is derived from the signed action alone. Payload and
// finding bytes inside a request are borrowed from the caller.

import wb "../workboard"

// Largest canonical signed request: the fixed fields, the topic, two length
// prefixes and two bounded blobs. Callers use it to bound wire input.
MAX_SIGNED_WIRE :: 1024 + 2 * wb.MAX_TEXT

Handover_Req :: struct {
	signed: wb.Request,
	sig:    wb.Signature,
}

Handover_Show_Req :: struct {
	topic: wb.Topic_ID,
	task:  wb.Task_ID,
}

// One authorized signed edit. The expected version is the original outer
// version, and the store compares it again under its writer lock.
Signed_Dispatch :: struct {
	op:       Operation,
	req:      wb.Request,
	sig:      wb.Signature,
	expected: u64,
}

// The operation a signed action names. None has no operation.
action_operation :: proc "contextless" (a: wb.Action) -> (Operation, bool) {
	switch a {
	case .Assign: return .Assign, true
	case .Deliver: return .Deliver, true
	case .Reject: return .Reject, true
	case .Retry: return .Retry, true
	case .Supersede: return .Supersede, true
	case .Accept: return .Accept, true
	case .Reopen: return .Reopen, true
	case .None, .Renew, .Suspend, .Answer, .Release, .Cancel: return .Register, false
	}
	return .Register, false
}

// The signed action of an edit operation. Other operations have none.
operation_action :: proc "contextless" (op: Operation) -> wb.Action {
	#partial switch op {
	case .Assign: return .Assign
	case .Deliver: return .Deliver
	case .Reject: return .Reject
	case .Retry: return .Retry
	case .Supersede: return .Supersede
	case .Accept: return .Accept
	case .Reopen: return .Reopen
	}
	return .None
}

// A read of signing inputs needs a registered topic and a task of that topic.
@(private)
handover_show_refusal :: proc(facts: Facts) -> Refusal {
	if !facts.registered {return .Missing_Topic}
	return ref_refusal(facts.a)
}
