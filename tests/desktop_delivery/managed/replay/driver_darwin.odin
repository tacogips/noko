#+build darwin
package main

import app "../../../../odin/appmodel"
import service "../../../../odin/appservice"
import jobs "../../../../odin/desktopjobs"
import wh "../../../../odin/workerhost"

Op :: enum u8 {
	Init, Install, Input_Write, Approve, Approve_Unreviewed, Disturb, Restore_Names,
	Untrusted_Entry, Lose_Owner, Drain, Join, Reconcile, Observe_Start,
	Exec, Challenge, Elect, First_Sibling, Before_Selection, Catalog_Before_Reserve,
	Enqueue, Before_Slot, Before_Spawn, Queue_Intent, Flush_Intent, Queue_Prepared_Ack,
	Flush_Prepared_Ack, Queue_Start_Ack, Flush_Start_Ack,
}
Event :: struct {op: Op, arg, input: u8}

Effect :: enum {
	Exec, Election, Sibling, Selection, Reservation, Pending, Slot, Spawn,
	Intent, Intent_Bytes, Intent_Sent, Prepared, Prepared_Bytes, Prepared_Sent,
	Start, Start_Bytes, Start_Sent, Child_Start,
}
Effects :: bit_set[Effect; u32]

Replay :: struct {
	guard: jobs.Generation_Guard,
	installed, drift: int,
	baseline: jobs.Generation_Pin,
	physical: jobs.Generation_Observation,
	request: jobs.Generation_Request,
	route: jobs.Generation_Route,
	frozen: jobs.Generation_Approval,
	effects: Effects,
}

Outcome :: struct {
	result: jobs.Generation_Result,
	changed: bool,
	observed: int,
	unsupported: bool,
	invalid: bool,
}

INCUMBENT :: jobs.Generation_Process{640, 4900}
STAMP :: app.Desktop_Stamp{
	owner = {0 = 1}, root = {1, 19}, profile = {0 = 'p'}, profile_n = 1, selection_generation = 1,
}

apply :: proc(r: ^Replay, event: Event, row: int) -> Outcome {
	return dispatch(r, event, row, false, nil)
}

apply_full :: proc(r: ^Replay, event: Event, row: int, source: Idle_Source) -> Outcome {
	view := jobs.generation_view(&r.guard)
	request, _ := jobs.generation_request_view(&r.guard, r.request)
	if !valid_cut(r, event, row, view, request) {
		return {result = {.Refused, .None}, invalid = true}
	}
	return dispatch(r, event, row, true, source)
}

// Publish the fixture's external commit and independent installed walk.
// The guard's frozen launch pin remains owned by that incarnation.
publish_install :: proc(r: ^Replay, reference: int) {
	r.installed = reference
	r.baseline = pin_for(reference)
	r.physical = observation_for(reference, {})
}

dispatch :: proc(r: ^Replay, event: Event, row: int, full: bool, source: Idle_Source) -> Outcome {
	if r.baseline.status.receipt.root == {} {publish_install(r, 0)}
	arg, input := int(event.arg), int(event.input)
	view := jobs.generation_view(&r.guard)
	session := view.session
	owner := view.owner
	if event.op == .Approve || event.op == .Approve_Unreviewed {owner = owner_for(arg)}

	code := r.drift
	observed := r.physical
	observed.names.owner = owner
	if event.op >= .Exec && (code == 0 || event.op == .Enqueue) {
		code = input
		// A direct challenge path failure belongs to the child resolution.
		// Persistent path drift also remains visible in the full inspection.
		if event.op != .Challenge || input != 31 {damage(&observed, code)}
	}
	if view.lost && (event.op >= .Exec || event.op == .Join) {
		observed.names.channel_live = false
	}
	out := Outcome{observed = code}
	switch event.op {
	case .Init:
		return {}
	case .Install, .Input_Write:
		if full {
			before := collect_idle(source, &observed)
			out.result = jobs.generation_delivery_idle(&r.guard, &r.baseline, &before)
			out.unsupported = !before.complete
		} else {
			status := &observed.status if status_carries(code, r.installed) else &r.baseline.status
			out.result = jobs.generation_delivery(&r.guard, &r.baseline.status, status)
			out.unsupported = out.result.decision == .Accepted && !status_carries(code, r.installed)
		}
		if out.result.decision == .Accepted && event.op == .Install {
			if r.installed < 4 {
				publish_install(r, r.installed + 1)
				// Preserve the disturbance if the status-only path cannot see it.
				damage(&r.physical, r.drift)
			} else {
				// End of the external fixture's receipt inventory.
				out.result.decision = .Refused
			}
		}
	case .Approve, .Approve_Unreviewed:
		wanted := jobs.Generation_Approval{
			pin = pin_for(input), owner = owner, session = {0 = u8(row)}, issued = 100, deadline = 300,
		}
		receipt := wanted.pin.status.receipt
		wanted.review = {receipt, receipt, {0 = 1}}
		if event.op == .Approve_Unreviewed {
			wanted.review.review = {}
			out.observed = 1
		} else if code == 0 {
			if r.baseline.status.receipt.current == {} {
				out.observed = 2
			} else if receipt.current != r.baseline.status.receipt.current {
				out.observed = 3
			} else if receipt != r.baseline.status.receipt {
				out.observed = 5
			}
		}
		out.result = jobs.generation_approve(&r.guard, &wanted, &observed)
		if out.result.decision == .Approved {
			r.frozen, r.request, r.route, r.effects = wanted, {}, .None, {}
		}
	case .Disturb:
		damage(&r.physical, arg)
		r.drift = arg
		out.changed, out.observed = true, arg
	case .Restore_Names:
		if arg == r.drift {
			switch r.drift {
			case 23, 24:
				r.physical.names.app_named = r.baseline.app.file
				r.physical.app = r.baseline.app.image
				r.drift = 25
				damage(&r.physical, r.drift)
			case 26, 27:
				r.physical.names.cli_named = r.baseline.cli.file
				r.physical.cli = r.baseline.cli.image
				r.drift = 28
				damage(&r.physical, r.drift)
			}
		}
		out.changed, out.observed = true, r.drift
	case .Untrusted_Entry:
		out.result = jobs.generation_entry(.Managed, false)
		out.observed = 39
	case .Lose_Owner:
		out.result = jobs.generation_lose_owner(&r.guard, session)
		out.observed = 19
	case .Drain:
		out.result = jobs.generation_drain(&r.guard, session)
		out.observed = 0
	case .Join:
		out.result = jobs.generation_join(&r.guard, session, jobs.Generation_Join(arg), &observed)
	case .Reconcile:
		// Read the permitted recovery record and the candidate after-walk
		// separately. Publish the candidate only when recovery succeeds.
		recovered := pin_for(r.installed)
		repaired := observation_for(r.installed, {})
		receipt := recovered.status.receipt
		review := jobs.Generation_Review{receipt, receipt, {}}
		if arg == 1 {review.review = {0 = 1}}
		exit := jobs.Generation_Incumbent_Exit{INCUMBENT, input == 1}
		if full {
			before := collect_idle(source, &observed)
			after := collect_idle(source, &repaired)
			out.result = jobs.generation_reconcile_idle(&r.guard, &r.baseline, &before, &recovered, &after, &review, exit)
			out.unsupported = !before.complete || !after.complete
		} else {
			status := &observed.status if status_carries(code, r.installed) else &r.baseline.status
			out.result = jobs.generation_reconcile(&r.guard, &r.baseline.status, status, &recovered.status, &review, exit)
			out.unsupported = view.life == .Available && arg == 1 && (!view.attached || exit.gone) &&
			                  !status_carries(code, r.installed)
		}
		if out.result.decision == .Reconciled {
			r.baseline, r.physical, r.drift = recovered, repaired, 0
		}
	case .Observe_Start:
		out.result = jobs.generation_observe_start(&r.guard, r.request)
		out.observed = 0
		if out.result.decision == .Started {r.effects += {.Child_Start}}
	case .Exec, .Challenge, .Elect, .First_Sibling, .Before_Selection, .Catalog_Before_Reserve,
	     .Enqueue, .Before_Slot, .Before_Spawn, .Queue_Intent, .Flush_Intent,
	     .Queue_Prepared_Ack, .Flush_Prepared_Ack, .Queue_Start_Ack, .Flush_Start_Ack:
		if view.lost {
			out.observed = 19
		} else if view.fenced {
			out.observed = 45
		} else if view.life != .Held {
			out.observed = 44
		}
		out.result = advance(r, event, view, &observed, code, &out.invalid)
	case:
		out.result = {.Refused, .Order}
	}
	return out
}

Write_Probe :: struct {
	outcome: jobs.Generation_Write,
	phase: wh.Desktop_Phase,
	ticket: u64,
	calls: int,
}
write_probe :: proc(data: rawptr, phase: wh.Desktop_Phase, ticket: u64) -> jobs.Generation_Write {
	probe := (^Write_Probe)(data)
	if probe == nil {return .Failed}
	probe.calls += 1
	probe.phase, probe.ticket = phase, ticket
	return probe.outcome
}

advance :: proc(r: ^Replay, event: Event, view: jobs.Generation_View,
	o: ^jobs.Generation_Observation, code: int, invalid: ^bool) -> jobs.Generation_Result {
	session := view.session
	result := jobs.Generation_Result{.Refused, .Order}
	effect: Effects
	stamp := STAMP
	if code == 35 {stamp.selection_generation += 1}
	now: u64 = 500
	if code == 36 {
		now = 0 if event.op == .Before_Spawn else 800
	}
	switch event.op {
	case .Exec:
		result = jobs.generation_exec(&r.guard, session, o)
		effect = {.Exec}
	case .Challenge:
		c := challenge_for(o, view.owner, session, int(event.input))
		result = jobs.generation_challenge(&r.guard, session, &c)
	case .Elect:
		election := [3]service.Desktop_Election{.Elected, .Attached, .Refused}
		result = jobs.generation_election(&r.guard, session, o, election[event.arg], INCUMBENT)
		effect = {.Election}
	case .First_Sibling:
		selected := o.cli
		if code == 32 {selected.path[1] = 'x'}
		result = jobs.generation_sibling(&r.guard, session, o, &selected, code != 33)
		effect = {.Sibling}
	case .Before_Selection:
		request: jobs.Generation_Request
		route := jobs.Generation_Route(event.arg)
		request, result = jobs.generation_select(&r.guard, session, route, stamp, o)
		if result.decision == .Accepted {r.request, r.route = request, route}
		effect = {.Selection}
	case .Catalog_Before_Reserve, .Before_Slot, .Before_Spawn:
		cut := jobs.Generation_Cut.Catalog_Before_Reserve
		effect = {.Reservation}
		if event.op == .Before_Slot {
			cut, effect = .Before_Slot, {.Slot}
		} else if event.op == .Before_Spawn {
			cut, effect = .Before_Spawn, {.Spawn}
		}
		result = jobs.generation_job_check_full(&r.guard, r.request, cut, o, stamp, now, 800, false)
	case .Enqueue:
		result = jobs.generation_enqueue(&r.guard, r.request, stamp, 1)
		effect = {.Pending}
	case .Queue_Intent, .Queue_Prepared_Ack, .Queue_Start_Ack, .Flush_Intent, .Flush_Prepared_Ack, .Flush_Start_Ack:
		return send(r, event, o, stamp, now, invalid)
	case .Init, .Install, .Input_Write, .Approve, .Approve_Unreviewed, .Disturb, .Restore_Names,
	     .Untrusted_Entry, .Lose_Owner, .Drain, .Join, .Reconcile, .Observe_Start:
		return result
	}
	if result.decision == .Accepted {r.effects += effect}
	return result
}

send :: proc(r: ^Replay, event: Event, o: ^jobs.Generation_Observation,
	stamp: app.Desktop_Stamp, now: u64, invalid: ^bool) -> jobs.Generation_Result {
	observation := jobs.Generation_Send_Observation{names = o.names, full = o, stamp = stamp, now = now}
	phase: wh.Desktop_Phase
	queued, bytes, sent: Effect
	if event.op == .Queue_Intent || event.op == .Flush_Intent {
		phase, queued, bytes, sent = .Intent, .Intent, .Intent_Bytes, .Intent_Sent
	} else if event.op == .Queue_Prepared_Ack || event.op == .Flush_Prepared_Ack {
		phase, queued, bytes, sent = .Prepared_Ack, .Prepared, .Prepared_Bytes, .Prepared_Sent
	} else if event.op == .Queue_Start_Ack || event.op == .Flush_Start_Ack {
		phase, queued, bytes, sent = .Start_Ack, .Start, .Start_Bytes, .Start_Sent
	} else {
		return {.Refused, .Order}
	}
	if event.op == .Queue_Intent || event.op == .Queue_Prepared_Ack || event.op == .Queue_Start_Ack {
		result := jobs.generation_queue(&r.guard, r.request, phase, &observation)
		if result.decision == .Accepted {r.effects += {queued}}
		return result
	}
	outcomes := [4]jobs.Generation_Write{.Partial, .Complete, .Would_Block, .Failed}
	probe := Write_Probe{outcome = outcomes[event.arg]}
	// lifetime: the synchronous guard call borrows this stack probe once.
	result := jobs.generation_flush(&r.guard, r.request, phase, &observation, write_probe, &probe)
	// Includes would-block and failed writes. Check the actual invocation
	// separately from the guard's verbatim decision and diagnostic.
	if probe.calls != (1 if result.fault == .None else 0) ||
	   (probe.calls == 1 && (probe.phase != phase || probe.ticket != 1)) {
		invalid^ = true
	}
	if probe.calls > 0 {
		if probe.outcome == .Partial || probe.outcome == .Complete {r.effects += {bytes}}
		if probe.outcome == .Complete {r.effects += {sent}}
	}
	return result
}

project_phase :: proc(view: jobs.Generation_View, request: jobs.Generation_Request_View) -> int {
	switch view.startup {
	case .Idle: return 0
	case .Exec: return 1
	case .Challenge: return 2
	case .Election: return 3
	case .Sibling: return 4
	case .Ready:
		switch request.next {
		case .None: return 5
		case .Catalog_Before_Reserve: return 6
		case .Enqueue: return 7
		case .Before_Slot: return 8
		case .Before_Spawn: return 9
		case .Queue_Intent: return 10
		case .Flush_Intent: return 12 if request.partial else 11
		case .Queue_Prepared_Ack: return 13
		case .Flush_Prepared_Ack: return 15 if request.partial else 14
		case .Queue_Start_Ack: return 16
		case .Flush_Start_Ack: return 18 if request.partial else 17
		case .Observe_Start: return 19
		}
	}
	return -1
}
