package runprogress

import rc "../recovery"

Watch_Ingress_Stamp :: struct {
	owner, job_token, dispatch_revision: u64,
}

Watch_Bound :: struct {
	bound: Bound,
	stamp: Watch_Ingress_Stamp,
	fenced, spent_start: bool,
}

Watch_Ingress :: struct {
	stamp: Watch_Ingress_Stamp,
	evidence: Evidence,
}

// The coordinator supplies the current owner and the slot for the committed
// dispatch. The worker supplies only its captured stamp and producer event.
// Refusal consumes neither a producer sequence nor an engine sequence.
watch_admit :: proc(slot: Watch_Bound, packet: Watch_Ingress, id, next_engine_seq: u64) -> (rc.Request, Admit) {
	if slot.fenced || !slot.spent_start || slot.stamp.owner == 0 || slot.stamp.job_token == 0 ||
	   slot.stamp.dispatch_revision == 0 || slot.bound.generation == 0 || slot.bound.key.attempt == 0 ||
	   slot.stamp != packet.stamp || id == 0 || next_engine_seq == 0 {
		return {}, .Inactive
	}
	req, admitted := admit(slot.bound, packet.evidence, id)
	if admitted == .Progress || admitted == .Liveness {
		req.seq = next_engine_seq
	}
	return req, admitted
}
