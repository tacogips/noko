#+build darwin
package handoff

import "core:reflect"
import app "../../../../odin/appmodel"
import service "../../../../odin/appservice"
import jobs "../../../../odin/desktopjobs"
import local "../../../../odin/instanceexecution/local"

@(private)
native_mode_of :: proc(mode: Mode) -> app.Desktop_Mode {
	modes := [Mode]app.Desktop_Mode{
		.Instance = .Instance_Run, .Concurrent = .Instance_Concurrent,
		.Reload = .Instance_Reload, .Catalog = .Catalog_Run,
	}
	return modes[mode]
}

@(private)
projection_mode :: proc(mode: app.Desktop_Mode) -> Mode {
	switch mode {
	case .None, .Instance_Run: return .Instance
	case .Instance_Concurrent: return .Concurrent
	case .Instance_Reload: return .Reload
	case .Catalog_Run: return .Catalog
	}
	return .Instance
}

@(private)
offer_callback :: proc(user: rawptr, _: u64, key: app.Desktop_Key, _: ^service.Signal) -> app.Desktop_Outcome {
	// The registry exposes the callback to its caller. Take alone must not invoke it.
	(^Fixture)(user).offer_starts += 1
	return {key = key, state = .Refused}
}

@(private)
offer_key :: proc(f: ^Fixture, key: u64) -> app.Desktop_Key {
	exact := f.key
	// Offers replace preview targets under the same published section and stamp.
	exact.target = key
	return exact
}

@(private)
publish :: proc(s: Site, f: ^Fixture, operand: u64, successor := false) -> (Result, bool) {
	previous := jobs.offer_snapshot(&f.table, f.stamp)
	before := f.table.offer_serial
	key := offer_key(f, operand) if successor else f.key
	view := jobs.Offer_View{key = key, mode = .Instance_Run, source = "deskproof", target = f.target.binding.identity}
	serial, ok := jobs.offer_publish(&f.table, {view = view, user = f, start = offer_callback})
	if !ok {
		return .Refused, same(s, "offer.publish.counter", before, f.table.offer_serial) &&
			same(s, "offer.publish.unchanged", previous, jobs.offer_snapshot(&f.table, f.stamp))
	}
	view.serial = serial
	if !same(s, "offer.publish.view", view, jobs.offer_snapshot(&f.table, f.stamp)) ||
	   !same(s, "offer.publish.successor", before + 1, serial) ||
	   !same(s, "offer.publish.counter", serial, f.table.offer_serial) {return {}, false}
	if !successor && !same(s, "offer.publish.requested_serial", operand, serial) {return {}, false}
	return .Published, true
}

@(private)
take :: proc(s: Site, f: ^Fixture, serial: u64, key: app.Desktop_Key) -> (Result, bool) {
	previous := jobs.offer_snapshot(&f.table, f.stamp)
	offer, ok := jobs.offer_take(&f.table, serial, key)
	if !ok {
		return .Refused, same(s, "offer.take.unchanged", previous, jobs.offer_snapshot(&f.table, f.stamp))
	}
	if !same(s, "offer.take.view", previous, offer.view) ||
	   !same(s, "offer.take.empty", jobs.Offer_View{}, jobs.offer_snapshot(&f.table, f.stamp)) {return {}, false}
	f.taken = offer.view
	if !f.start.physical {
		f.ticket = f.taken.serial
		f.admission_key = f.taken.key
	}
	return .Taken, true
}

@(private)
invalidate :: proc(s: Site, f: ^Fixture, serial: u64, key: app.Desktop_Key) -> (Result, bool) {
	before := jobs.offer_snapshot(&f.table, f.stamp)
	jobs.offer_invalidate(&f.table, serial, key)
	after := jobs.offer_snapshot(&f.table, f.stamp)
	if before == after {return .Stale, true}
	return .Invalidated, same(s, "offer.invalidate.empty", jobs.Offer_View{}, after)
}

@(private)
review :: proc(s: Site, f: ^Fixture, input: Binding, mode: Mode) -> (Result, bool) {
	if mode == .Catalog {return review_catalog(s, f, input)}
	index := int(input.plan) - 1
	if index < 0 || index >= len(f.plans) {return {}, fail(s, "review.plan", "1 or 2", input.plan)}
	if mode != .Reload && !select_plan(s, f, index) {return {}, false}
	args: [40]string
	digits: [24]byte
	op: [1]string
	operands := reload_operands(f, index, &op) if mode == .Reload else nil
	native_mode := native_mode_of(mode)
	tail := local.command_tail(&f.target, native_mode, operands, &args, &digits)
	why := local.preview(f.target, native_mode, operands, tail, &f.review)
	if !same(s, "review.preview", "", why) ||
	   !same(s, "review.selected", f.plans[index], f.review.selected) ||
	   !same(s, "review.choice.mode", native_mode, f.review.choice.mode) ||
	   !same(s, "review.choice.operation", local.argv_digest(tail), f.review.choice.operation) ||
	   !same(s, "review.access.count", 0, f.review.count) {return {}, false}
	// These identifiers designate the offline literal fixture and its
	// request. Provider dispatch and approval mutations need their own
	// observation from the admitted child.
	f.binding = PLAN_A if f.review.selected == f.plans[0] else PLAN_B
	f.binding.stamp = f.stamp.selection_generation
	if mode != .Reload {f.binding.session = f.review.choice.next_session}
	f.binding.consent = input.consent
	f.approved = input.consent && f.review.choice.preview != {}
	return .Affirmative if f.approved else .Refused, true
}

@(private)
occupy_slots :: proc(s: Site, f: ^Fixture) -> bool {
	// Background tickets precede the distinguished ticket. Keep the two
	// namespaces ordered and project the native counter after that prefix.
	args: [40]string
	digits: [24]byte
	tail := local.command_tail(&f.target, .Instance_Run, nil, &args, &digits)
	warm: local.Review
	if why := local.preview(f.target, .Instance_Run, nil, tail, &warm); why != "" {
		return fail(s, "peer.full.preview", "", why)
	}
	if f.start.physical && f.start.hub_before < u64(len(f.table.visible)) {
		return fail(s, "peer.full.preimage", "three existing peer tickets or recovered slots before distinguished launch",
			f.start.hub_before)
	}
	for i in 0 ..< len(f.table.visible) {
		ticket := u64(i) + 1
		out := jobs.launch(&f.table, {ticket = ticket, key = f.key, choice = warm.choice, args = tail}, nil)
		if !same(s, "peer.full.launch", app.Desktop_State.Pending, out.state) {return false}
		f.peer_tickets = ticket
	}
	for row, i in jobs.snapshot(&f.table, f.stamp) {
		if !same(s, "peer.full.ticket", u64(i) + 1, row.ticket) ||
		   !same(s, "peer.full.busy", true, row.busy) ||
		   !same(s, "peer.full.pid", i32(0), row.pid) {return false}
	}
	return true
}

@(private)
enqueue :: proc(s: Site, f: ^Fixture, key: u64, mode: Mode) -> (Result, bool) {
	if !f.approved || key == 0 || key != f.ticket {
		// Only the request that owns this preview carries its commitment.
		before := jobs.snapshot(&f.table, f.stamp)
		counter := f.table.last_ticket
		out := jobs.launch(&f.table, {ticket = key, key = f.admission_key}, nil)
		return .Refused, same(s, "launch.no_authority", app.Desktop_State.Refused, out.state) &&
			same(s, "launch.no_authority.snapshot", before, jobs.snapshot(&f.table, f.stamp)) &&
			same(s, "launch.no_authority.counter", counter, f.table.last_ticket)
	}
	if mode == .Catalog {
		return {}, fail(s, "launch.catalog_lifecycle", "pinned Catalog launch and pending descriptor cleanup",
			"requires the synchronous desktopjobs companion")
	}
	args: [40]string
	digits: [24]byte
	op: [1]string
	operands := reload_operands(f, int(f.binding.plan) - 1, &op) if mode == .Reload else nil
	native_mode := native_mode_of(mode)
	tail := local.command_tail(&f.target, native_mode, operands, &args, &digits)
	checked: local.Review
	why := local.preview(f.target, native_mode, operands, tail, &checked)
	if !same(s, "launch.review.preview", "", why) ||
	   !same(s, "launch.review.frozen", f.review, checked) {return {}, false}
	before := jobs.snapshot(&f.table, f.stamp)
	native_ticket := key
	if !f.start.physical && key != 0 {native_ticket += f.peer_tickets}
	commit := Launch_Commit{table = &f.table, admission = {
		ticket = native_ticket, key = f.admission_key, choice = checked.choice, args = tail,
		catalog_config_fd = -1, catalog_store_fd = -1,
	}}
	selected := service.desktop_owner_select(f.owner, f.admission_key.stamp, &commit, commit_launch)
	if !same(s, "launch.selection", true, selected) {return {}, false}
	out := commit.outcome
	if !same(s, "launch.key", f.admission_key, out.key) ||
	   !same(s, "launch.run", app.Run_Reference{}, out.run) {return {}, false}
	after := jobs.snapshot(&f.table, f.stamp)
	if out.state != .Pending {
		name, known := reflect.enum_name_from_value(out.state)
		result, mapped := reflect.enum_from_name(Result, name)
		if !known || !mapped {return {}, fail(s, "launch.state", "handoff launch outcome", out.state)}
		return result, same(s, "launch.refusal.snapshot", before, after)
	}
	for view, i in after {
		want := before[i]
		if !before[i].busy && !before[i].blocked && f.slot < 0 {
			f.slot = i
			profile, _ := app.desktop_text(string(f.stamp.profile[:f.stamp.profile_n]))
			want = {outcome = out, ticket = native_ticket, mode = f.review.choice.mode,
				target = f.target.binding.identity, profile = profile, busy = true}
		}
		if !same(s, "launch.snapshot.row", want, view) {return {}, false}
	}
	if f.slot < 0 {return {}, fail(s, "launch.slot", "one enqueued slot", "none")}
	return .Pending, true
}

@(private)
Launch_Commit :: struct {
	table: ^jobs.Jobs,
	admission: app.Desktop_Admission,
	outcome: app.Desktop_Outcome,
}

@(private)
commit_launch :: proc(user: rawptr) -> bool {
	call := (^Launch_Commit)(user)
	call.outcome = jobs.launch(call.table, call.admission, nil)
	return true
}

@(private)
apply :: proc(s: Site, f: ^Fixture, input: Stimulus) -> (event: Event, success: bool) {
	out := Event{op = input.op, arg = input.arg, key = input.key, input = PLAN_A}
	switch input.op {
	case .init: out.result = .Idle
	case .offerPublish: out.result = publish(s, f, input.key) or_return
	case .offerSuccessor: out.result = publish(s, f, input.key, true) or_return
	case .offerTake: out.result = take(s, f, input.key, f.key) or_return
	case .offerInvalidate: out.result = invalidate(s, f, input.key, f.key) or_return
	case .offerTakeExact, .offerInvalidateExact:
		key := offer_key(f, input.offer_key)
		out.input.stamp = key.target
		if input.op == .offerTakeExact {
			out.result = take(s, f, input.key, key) or_return
		} else {
			out.result = invalidate(s, f, input.key, key) or_return
		}
	case .allocateTicket:
		if f.hub == nil || f.ticket != 0 || f.taken.serial == 0 ||
		   !same(s, "hub.taken.key", f.taken.key, offer_key(f, input.key)) {
			return {}, fail(s, "hub.taken", "exact previously taken offer and unused ticket", f.taken)
		}
		f.ticket = post_ticket(s, f, f.taken.key) or_return
		f.admission_key = f.taken.key
		out.result = .Allocated
	case .review:
		mode, _ := reflect.enum_from_name(Mode, input.arg)
		if !same(s, "review.ticket", f.ticket, input.key) {return {}, false}
		out.result = review(s, f, input.review, mode) or_return
		out.input = f.binding
	case .launch:
		mode, _ := reflect.enum_from_name(Mode, input.arg)
		out.result = enqueue(s, f, input.key, mode) or_return
		out.input = f.binding
	case .peer:
		if input.arg != "Full" {
			return {}, fail(s, "peer.fixture", input.arg, "peer requires controlled production service turns")
		}
		if !occupy_slots(s, f) {return {}, false}
		out.input, out.result = PLAN_B, .Full
	case .generationBoundary:
		return {}, fail(s, "slot.generation", "max(u64) on the physical Idle slot", "private generation boundary")
	case .spawn:
		return {}, fail(s, "spawn.turn", "controlled production slot turn on the enqueued Jobs",
			"requires the synchronous desktopjobs companion")
	case .frame, .persist, .queue, .flush, .receive, .reserve, .competingReserve,
	     .mkdir, .start, .issue, .finish, .stop, .loss, .exit, .reconcile, .retire, .signal,
	     .enterKey, .beforeQueue, .queueFailed, .childFailure, .sampleRunningWait:
		return {}, fail(s, "action.prerequisite", "observed production spawn", "no synchronous slot turn")
	}
	return out, true
}
