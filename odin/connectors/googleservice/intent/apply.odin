package google_service_intent

import "../policy"
import "../spec"
import "../wire"

Status :: enum u8 {Denied, Drift, Replay, Storage, Outcome_Unknown, Dispatched}

Observation :: struct {
	binding: policy.Binding,
	cancelled: bool,
	unix_time, monotonic_time: i64,
}
Consumption :: enum u8 {Uncertain, Already_Consumed, Durable}
Marker :: enum u8 {Uncertain, Absent, Present}

Boundary :: struct {
	ctx: rawptr,
	live: proc(rawptr) -> Observation,
	marker: proc(rawptr, ID) -> Marker,
	fingerprint: proc(rawptr) -> (Digest, bool),
	consume: proc(rawptr, ID, Digest) -> Consumption,
	send: proc(rawptr, wire.Request) -> bool,
}

// consume must serialize and sync one exclusive marker for the ID before
// returning Durable. The host must keep it on every subsequent path. The
// send callback means one attempt only and uses the same live-admission guard
// inside transport at the point where the first bytes can be sent. Request
// bytes and the key are borrowed and must remain immutable through the call.
apply :: proc(plan: ^Plan, expected_op: spec.ID, account, grant: string, admitted_binding: policy.Binding,
              workflow: Context, request: wire.Request, confirmation: Digest, deadline: i64,
              key: ^Key, boundary: Boundary) -> Status {
	return apply_bound(plan, expected_op, account, grant, admitted_binding, workflow, {}, "", "",
	                   request, confirmation, deadline, key, boundary)
}

apply_preview :: proc(plan: ^Plan, expected_op: spec.ID, account, grant: string, admitted_binding: policy.Binding,
                      preview: Preview_Context, run, ticket: string, request: wire.Request,
                      confirmation: Digest, deadline: i64, key: ^Key, boundary: Boundary) -> Status {
	if preview == {} {return .Denied}
	return apply_bound(plan, expected_op, account, grant, admitted_binding, {}, preview, run, ticket,
	                   request, confirmation, deadline, key, boundary)
}

@(private)
apply_bound :: proc(plan: ^Plan, expected_op: spec.ID, account, grant: string, admitted_binding: policy.Binding,
                    workflow: Context, preview: Preview_Context, run, ticket: string, request: wire.Request,
                    confirmation: Digest, deadline: i64, key: ^Key, boundary: Boundary) -> Status {
	if plan == nil || boundary.live == nil || boundary.fingerprint == nil ||
	   boundary.marker == nil || boundary.consume == nil || boundary.send == nil {
		return .Denied
	}
	confirmed := plan^
	first := boundary.live(boundary.ctx)
	if !policy.admitted(expected_op, grant, account, admitted_binding, first.binding,
	                    first.cancelled, first.monotonic_time, deadline) || confirmed.op != expected_op {
		return .Denied
	}
	stamp := confirmed.confirmation
	if preview != {} {
		bound, ok := bind_dispatch(&confirmed, preview, first.binding, request, confirmation, run, ticket, first.unix_time, key)
		if !ok {return .Denied}
		stamp = bound
	} else if !verify(&confirmed, expected_op, first.binding, workflow, request, confirmation, first.unix_time, key) {
		return .Denied
	}
	switch boundary.marker(boundary.ctx, confirmed.id) {
	case .Present: return .Replay
	case .Uncertain: return .Storage
	case .Absent:
	}
	before_read := boundary.live(boundary.ctx)
	if !policy.admitted(expected_op, grant, account, admitted_binding, before_read.binding,
	                    before_read.cancelled, before_read.monotonic_time, deadline) ||
	   before_read.monotonic_time < first.monotonic_time || before_read.unix_time < first.unix_time || before_read.unix_time >= confirmed.expires {
		return .Denied
	}
	current, observed := boundary.fingerprint(boundary.ctx)
	if !observed {return .Denied}
	if current != confirmed.fingerprint {return .Drift}
	before_consumption := boundary.live(boundary.ctx)
	if !policy.admitted(expected_op, grant, account, admitted_binding, before_consumption.binding,
	                    before_consumption.cancelled, before_consumption.monotonic_time, deadline) ||
	   before_consumption.monotonic_time < before_read.monotonic_time ||
	   before_consumption.unix_time < before_read.unix_time || before_consumption.unix_time >= confirmed.expires {
		return .Denied
	}
	switch boundary.consume(boundary.ctx, confirmed.id, stamp) {
	case .Already_Consumed: return .Replay
	case .Uncertain: return .Outcome_Unknown if preview != {} else .Storage
	case .Durable:
	}
	before_send := boundary.live(boundary.ctx)
	if !policy.admitted(expected_op, grant, account, admitted_binding, before_send.binding,
	                    before_send.cancelled, before_send.monotonic_time, deadline) ||
	   before_send.monotonic_time < before_consumption.monotonic_time ||
	   before_send.unix_time < before_consumption.unix_time || before_send.unix_time >= confirmed.expires {
		return .Outcome_Unknown
	}
	return .Dispatched if boundary.send(boundary.ctx, request) else .Outcome_Unknown
}
