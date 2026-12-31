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
publish :: proc(s: Site, f: ^Fixture, key: u64) -> (Result, bool) {
	previous := jobs.offer_snapshot(&f.table, f.stamp)
	view := jobs.Offer_View{key = f.key, mode = .Instance_Run, source = "deskproof", target = f.target.binding.identity}
	serial, ok := jobs.offer_publish(&f.table, {view = view, user = f, start = offer_callback})
	if !ok {
		return .Refused, same(s, "offer.publish.unchanged", previous, jobs.offer_snapshot(&f.table, f.stamp))
	}
	view.serial = serial
	if !same(s, "offer.publish.view", view, jobs.offer_snapshot(&f.table, f.stamp)) ||
	   !same(s, "offer.publish.requested_serial", key, serial) {return {}, false}
	return .Published, true
}

@(private)
take :: proc(s: Site, f: ^Fixture, key: u64) -> (Result, bool) {
	previous := jobs.offer_snapshot(&f.table, f.stamp)
	offer, ok := jobs.offer_take(&f.table, key, f.key)
	if !ok {
		return .Refused, same(s, "offer.take.unchanged", previous, jobs.offer_snapshot(&f.table, f.stamp))
	}
	if !same(s, "offer.take.view", previous, offer.view) ||
	   !same(s, "offer.take.empty", jobs.Offer_View{}, jobs.offer_snapshot(&f.table, f.stamp)) {return {}, false}
	f.taken = offer.view
	return .Taken, true
}

@(private)
invalidate :: proc(s: Site, f: ^Fixture, key: u64) -> (Result, bool) {
	before := jobs.offer_snapshot(&f.table, f.stamp)
	jobs.offer_invalidate(&f.table, key, f.key)
	after := jobs.offer_snapshot(&f.table, f.stamp)
	if before == after {return .Stale, true}
	return .Invalidated, same(s, "offer.invalidate.empty", jobs.Offer_View{}, after)
}

@(private)
review :: proc(s: Site, f: ^Fixture, input: Binding, mode: Mode) -> (Result, bool) {
	if mode == .Catalog {
		return {}, fail(s, "review.catalog", "frozen catalog admission from a pinned catalog", "catalog fixture unavailable")
	}
	index := int(input.plan) - 1
	if index < 0 || index >= len(f.plans) {return {}, fail(s, "review.plan", "1 or 2", input.plan)}
	if !select_plan(s, f, index) {return {}, false}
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
	f.binding = PLAN_A if index == 0 else PLAN_B
	f.binding.stamp = f.stamp.selection_generation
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
	if !f.approved {
		// No affirmative review supplies no preview authority.
		out := jobs.launch(&f.table, {ticket = key, key = f.key}, nil)
		return .Refused, same(s, "launch.unreviewed", app.Desktop_State.Refused, out.state)
	}
	args: [40]string
	digits: [24]byte
	op: [1]string
	operands := reload_operands(f, int(f.binding.plan) - 1, &op) if mode == .Reload else nil
	tail := local.command_tail(&f.target, native_mode_of(mode), operands, &args, &digits)
	before := jobs.snapshot(&f.table, f.stamp)
	native_ticket := key + f.peer_tickets if key != 0 else 0
	out := jobs.launch(&f.table, {ticket = native_ticket, key = f.key, choice = f.review.choice, args = tail,
		catalog_config_fd = -1, catalog_store_fd = -1}, nil)
	if !same(s, "launch.key", f.key, out.key) ||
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
	f.phase, f.status = .Enqueued, .Pending
	return .Pending, true
}

@(private)
apply :: proc(s: Site, f: ^Fixture, input: Stimulus) -> (event: Event, success: bool) {
	out := Event{op = input.op, arg = input.arg, key = input.key, input = PLAN_A}
	switch input.op {
	case .init: out.result = .Idle
	case .offerPublish: out.result = publish(s, f, input.key) or_return
	case .offerTake: out.result = take(s, f, input.key) or_return
	case .offerInvalidate: out.result = invalidate(s, f, input.key) or_return
	case .review:
		mode, _ := reflect.enum_from_name(Mode, input.arg)
		if !same(s, "review.ticket", f.taken.serial, input.key) {return {}, false}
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
		return {}, fail(s, "spawn.turn", "controlled production slot turn", "no public single-turn service entry")
	case .frame, .persist, .queue, .flush, .receive, .reserve, .competingReserve,
	     .mkdir, .start, .issue, .finish, .stop, .loss, .exit, .reconcile, .retire, .signal:
		return {}, fail(s, "action.prerequisite", "observed production spawn", f.phase)
	}
	return out, true
}
