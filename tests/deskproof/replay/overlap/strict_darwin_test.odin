#+build darwin
package overlap

import "core:fmt"
import "core:testing"
import x "../../../../odin/instanceexecution"
import host "../../../../odin/instancehost"
import ins "../../../../odin/instances"

@(private = "file")
EMPTY_A :: Projection{authorized = true, live = true, row = 1, next = 1, selected = 1, selected_rev = 1}
@(private = "file")
EMPTY_B :: Projection{authorized = true, live = true, row = 1, next = 1, selected = 2, selected_rev = 1}
@(private = "file")
NO_REVIEW :: Frozen_Admission{row = 1, selected = 1, selected_rev = 1}
@(private = "file")
REVIEW_A :: Frozen_Admission{row = 1, selected = 1, selected_rev = 1, next = 1}
@(private = "file")
STARTED_B :: Projection{authorized = true, live = true, row = 1, next = 2, selected = 2, selected_rev = 1,
	count = 1, held = 1, length = 1, rows = {0 = {id = 1, revision = 1, plan = 2, instance = 12,
		grant = 22, phase = .Starting}}}

@(private = "file")
expected_state :: proc(physical: bool, input: Input, before, after: Projection,
	captured := false, reason := x.Reason.None, effect := x.Effect.None) -> State {
	return {locked_writer = physical, current = after, frozen = 1 if captured else 0,
		frozen_admission = REVIEW_A if captured else NO_REVIEW,
		event = {input = input, before = before, reason = reason, effect = effect}}
}

@(private = "file")
prefix109 :: proc(physical: bool) -> [13]State {
	init := expected_state(physical, {.init, 0, 0}, EMPTY_A, EMPTY_A)
	probe := expected_state(physical, {.probe, 1, 3}, EMPTY_A, EMPTY_A, false, .Stale)
	probe.event.before.next, probe.event.before.held = 3, 2
	probe.event.before.length, probe.event.before.count = 2, 2
	probe.event.before.rows[0] = {id = 1, revision = 1, plan = 1, instance = 11, grant = 21, phase = .Running, retired = true}
	probe.event.before.rows[1] = {id = 2, revision = 1, plan = 1, instance = 11, grant = 21, phase = .Running}
	slot := expected_state(physical, {.slotProbe, 2, 0}, EMPTY_A, EMPTY_A, false, .None, .Reserve)
	slot.event.physical = .Pending
	freeze := expected_state(physical, {.freezeTwo, 1, 0}, EMPTY_A, EMPTY_A, true)
	settle := expected_state(physical, {.Settle, 3, 2}, EMPTY_A, EMPTY_A, true, .Not_Found)
	cancel_a := expected_state(physical, {.Cancel, 4, 0}, EMPTY_A, EMPTY_A, true, .Not_Found)
	reload := expected_state(physical, {.Reload, 2, 0}, EMPTY_A, EMPTY_B, true, .None, .Select)
	equal := expected_state(physical, {.Reload, 2, 0}, EMPTY_B, EMPTY_B, true)
	cancel_b := expected_state(physical, {.Cancel, 4, 0}, EMPTY_B, EMPTY_B, true, .Not_Found)
	cancel_peer := expected_state(physical, {.Cancel, 2, 0}, EMPTY_B, EMPTY_B, true, .Not_Found)
	refuse := expected_state(physical, {.Run, 1, 1}, EMPTY_B, EMPTY_B if physical else STARTED_B, true, .None, .Reserve)
	refuse.event.run = {policy = .Reserve, writer = .Stale}
	return {init, probe, slot, freeze, settle, cancel_a, cancel_a, reload, equal, cancel_b, cancel_peer, equal, refuse}
}

@(private = "file")
expect_failure :: proc(t: ^testing.T, states: []State, physical: bool, step: int, field: string) {
	got: Failure
	testing.expect(t, !replay("native strict mutation", states, physical, &got))
	testing.expect_value(t, got.step, step)
	testing.expect_value(t, string(got.field[:got.length]), field)
}

@(test)
overlap_strict_109_prefix_and_minimum_keep_historical_failure :: proc(t: ^testing.T) {
	historical, physical := prefix109(false), prefix109(true)
	testing.expect(t, replay("historical 109 predecessor", historical[:12], false))
	expect_failure(t, historical[:], false, 12, "run.abstract_native_correspondence")
	testing.expect(t, replay("physical 109 prefix", physical[:], true))

	minimum := [4]State{historical[0], historical[3], historical[7], historical[12]}
	testing.expect(t, replay("historical 109 minimum predecessor", minimum[:3], false))
	expect_failure(t, minimum[:], false, 3, "run.abstract_native_correspondence")

	// Delete freeze: B is selected but there is no saved request to submit.
	without_freeze := [3]State{minimum[0],
		expected_state(false, {.Reload, 2, 0}, EMPTY_A, EMPTY_B, false, .None, .Select),
		expected_state(false, {.Run, 1, 1}, EMPTY_B, EMPTY_B)}
	expect_failure(t, without_freeze[:], false, 2, "run.frozen")
	// Delete Reload: the capture still authorizes A and publishes exactly A.
	starting_a := STARTED_B
	starting_a.selected = 1
	starting_a.rows[0].plan, starting_a.rows[0].instance, starting_a.rows[0].grant = 1, 11, 21
	without_reload := [3]State{minimum[0], minimum[1],
		expected_state(false, {.Run, 1, 1}, EMPTY_A, starting_a, true, .None, .Reserve)}
	without_reload[2].event.run = {policy = .Reserve, writer = .Reserve}
	testing.expect(t, replay("historical 109 without Reload", without_reload[:], false))
	// Deleting only Run is the passing two-edge predecessor checked above.

	// The separate fresh request can publish precisely the pair B refused above.
	fresh := [14]State{}
	copy(fresh[:], physical[:])
	fresh[13] = expected_state(true, {.Run, 1, 0}, EMPTY_B, STARTED_B, true, .None, .Reserve)
	fresh[13].event.run = {.Reserve, .Reserve, true, true, true, true}
	testing.expect(t, replay("fresh B after 109 refusal", fresh[:], true))
}

@(private = "file")
Projection_Mutation :: enum {
	Authorized, Live, Row, Next, Selected, Selected_Rev, Count, Held, Length,
	Id, Revision, Plan, Instance, Grant, Phase, Retired, Label,
}

@(private = "file")
mutate_projection :: proc(p: ^Projection, field: Projection_Mutation) {
	switch field {
	case .Authorized: p.authorized = !p.authorized
	case .Live: p.live = !p.live
	case .Row: p.row = 0
	case .Next: p.next += 1
	case .Selected: p.selected = 1
	case .Selected_Rev: p.selected_rev = 0
	case .Count: p.count += 1
	case .Held: p.held = 0
	case .Length: p.length -= 1
	case .Id: p.rows[0].id += 1
	case .Revision: p.rows[0].revision += 1
	case .Plan: p.rows[0].plan = 1
	case .Instance: p.rows[0].instance = 11
	case .Grant: p.rows[0].grant = 21
	case .Phase: p.rows[0].phase = .Running
	case .Retired: p.rows[0].retired = true
	case .Label: p.rows[0].label = 1
	}
}

@(test)
overlap_strict_ledger_rejects_each_projection_event_and_capture_mutation :: proc(t: ^testing.T) {
	init := expected_state(true, {.init, 0, 0}, EMPTY_A, EMPTY_A)
	select_b := expected_state(true, {.Reload, 2, 0}, EMPTY_A, EMPTY_B, false, .None, .Select)
	publish := expected_state(true, {.Run, 1, 0}, EMPTY_B, STARTED_B, false, .None, .Reserve)
	publish.event.run = {.Reserve, .Reserve, true, true, true, true}
	missing := expected_state(true, {.Cancel, 4, 0}, STARTED_B, STARTED_B, false, .Not_Found)
	clean := [4]State{init, select_b, publish, missing}
	testing.expect(t, replay("physical ledger control", clean[:], true))

	names := [Projection_Mutation]string{
		.Authorized = ".authorized", .Live = ".live", .Row = ".row", .Next = ".nextId",
		.Selected = ".selected", .Selected_Rev = ".selectedRev", .Count = ".count",
		.Held = ".held", .Length = ".rows.length", .Id = ".rows[0].id",
		.Revision = ".rows[0].revision", .Plan = ".rows[0].plan", .Instance = ".rows[0].instance",
		.Grant = ".rows[0].grant", .Phase = ".rows[0].phase", .Retired = ".rows[0].retired",
		.Label = ".rows[0].label",
	}
	for field in Projection_Mutation {
		states := clean
		mutate_projection(&states[2].current, field)
		expect_failure(t, states[:], true, 2, fmt.tprintf("c%s", names[field]))
		states = clean
		mutate_projection(&states[3].event.before, field)
		expect_failure(t, states[:], true, 3, fmt.tprintf("last.before%s", names[field]))
	}

	Event_Mutation :: enum {
		Reason, Effect, First, Physical, Policy, Writer, Fit, Prepare, Reserved, Create, Next, Arg,
	}
	event_names := [Event_Mutation]string{
		.Reason = "last.reason", .Effect = "last.effect", .First = "last.first", .Physical = "last.physical",
		.Policy = "last.policy", .Writer = "last.writer", .Fit = "last.fit", .Prepare = "last.prepare",
		.Reserved = "last.reserved", .Create = "last.create", .Next = "run.input.nextId", .Arg = "last.input",
	}
	for field in Event_Mutation {
		states := clean
		event := &states[2].event
		switch field {
		case .Reason: event.reason = .Busy
		case .Effect: event.effect = .None
		case .First: event.first = true
		case .Physical: event.physical = .Pending
		case .Policy: event.run.policy = .Busy
		case .Writer: event.run.writer = .Stale
		case .Fit: event.run.fit = false
		case .Prepare: event.run.prepare = false
		case .Reserved: event.run.reserved = false
		case .Create: event.run.create = false
		case .Next: event.input.target = 2
		case .Arg: event.input.arg = 2
		}
		expect_failure(t, states[:], true, 2, event_names[field])
	}

	Capture_Mutation :: enum {Marker, Row, Selected, Revision, Next, Sessions, Count, Full, Race, Mode, Swap, Policy, Writer}
	capture_names := [Capture_Mutation]string{
		.Marker = "frozen", .Row = "frozenAdmission.row", .Selected = "frozenAdmission.selected",
		.Revision = "frozenAdmission.selectedRev", .Next = "frozenAdmission.nextId",
		.Sessions = "frozenAdmission.sessions", .Count = "frozenAdmission.count", .Full = "fullSeen",
		.Race = "raceSeen", .Mode = "lockedWriter", .Swap = "last.policy", .Policy = "last.policy", .Writer = "last.writer",
	}
	for field in Capture_Mutation {
		states := prefix109(true)
		s := &states[12]
		switch field {
		case .Marker: s.frozen = 0
		case .Row: s.frozen_admission.row = 0
		case .Selected: s.frozen_admission.selected = 2
		case .Revision: s.frozen_admission.selected_rev = 0
		case .Next: s.frozen_admission.next = 0
		case .Sessions: s.frozen_admission.sessions[0] = 1
		case .Count: s.frozen_admission.count = 1
		case .Full: s.full_seen = true
		case .Race: s.race_seen = true
		case .Mode: s.locked_writer = false
		case .Swap: s.event.run.policy, s.event.run.writer = .Stale, .Reserve
		case .Policy: s.event.run.policy = .Busy
		case .Writer: s.event.run.writer = .Reserve
		}
		expect_failure(t, states[:], true, 12, capture_names[field])
	}

	states := prefix109(true)
	for &state in states {state.locked_writer = false}
	expect_failure(t, states[:], true, 0, "lockedWriter")
}

@(test)
overlap_strict_writer_rejects_independent_reviews_with_ordered_peers :: proc(t: ^testing.T) {
	s := Site{path = "independent writer authority"}
	buf: [4096]byte
	root, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, root))
	store: Store
	if !testing.expect(t, init_store(s, &store, root)) {return}
	for id in u64(1) ..= 2 {
		d, ran := run(s, &store, {.Run, id, 0}, {})
		if !testing.expect(t, ran && d.effect == .Reserve) {return}
		started, updated := change(s, &store, {.Start, id, 0})
		if !testing.expect(t, updated && started.effect == .Update) {return}
	}
	d, loaded := change(s, &store, {.Reload, 2, 0})
	if !testing.expect(t, loaded && d.effect == .Select) {return}
	before, current, image, read := observe_preimage(s, &store)
	if !testing.expect(t, read) {return}
	defer delete(image.bytes)
	guard := admission(store.pin, current)
	testing.expect_value(t, guard.sessions, [x.MAX_CONCURRENT]u64{1, 2, 0})
	testing.expect_value(t, guard.count, 2)
	testing.expect_value(t, guard.next, 3)
	testing.expect_value(t, guard.binding.selection.digests, store.plans[1])

	Guard_Mutation :: enum {
		Birth_Revision, Birth_Instance, Row, Present, Selected_Revision,
		Revision_Digest, Instance_Digest, Next, Session, Order, Count,
	}
	for field in Guard_Mutation {
		bad := guard
		switch field {
		case .Birth_Revision: bad.binding.birth.revision[31] ~= 1
		case .Birth_Instance: bad.binding.birth.instance[0] ~= 1
		case .Row: bad.binding.row += 1
		case .Present: bad.binding.selection.present = false
		case .Selected_Revision: bad.binding.selection.revision += 1
		case .Revision_Digest: bad.binding.selection.digests.revision[31] ~= 1
		case .Instance_Digest: bad.binding.selection.digests.instance[0] ~= 1
		case .Next: bad.next += 1
		case .Session: bad.sessions[0] = 3
		case .Order: bad.sessions[0], bad.sessions[1] = bad.sessions[1], bad.sessions[0]
		case .Count: bad.count -= 1
		}
		s.path = fmt.tprintf("independent writer authority %v", field)
		writer, ran := run(s, &store, {.Run, bad.next, 1}, bad)
		if !testing.expect(t, ran) {return}
		testing.expect_value(t, writer, x.Decision{reason = .Stale})
		testing.expect(t, unchanged_image(s, &store, image))
	}

	// Terminal settlement changes the active cohort at the same next and
	// leaves the terminal record and its B-independent admission peer intact.
	settled, updated := change(s, &store, {.Settle, 1, 1})
	if !testing.expect(t, updated && settled.effect == .Update) {return}
	terminal, locked_after, terminal_image, reopened := observe_preimage(s, &store)
	if !testing.expect(t, reopened) {return}
	defer delete(terminal_image.bytes)
	testing.expect_value(t, terminal.rows[0].phase, x.Phase.Completed)
	testing.expect_value(t, terminal.rows[1], before.rows[1])
	testing.expect_value(t, locked_after.cohort.sessions, [x.MAX_CONCURRENT]u64{2, 0, 0})
	testing.expect_value(t, terminal.next, guard.next)
	writer, rejected := run(s, &store, {.Run, guard.next, 1}, guard)
	if !testing.expect(t, rejected) {return}
	testing.expect_value(t, writer, x.Decision{reason = .Stale})
	retry, handled := change(s, &store, {.Settle, 1, 1})
	if !testing.expect(t, handled) {return}
	testing.expect_value(t, retry, x.Decision{record = settled.record})
	conflict, handled_conflict := change(s, &store, {.Settle, 1, 2})
	if !testing.expect(t, handled_conflict) {return}
	testing.expect_value(t, conflict, x.Decision{reason = .Settled})
	testing.expect(t, unchanged_image(s, &store, terminal_image))

	fresh := admission(store.pin, locked_after)
	approved, published := run(s, &store, {.Run, 3, 1}, fresh)
	if !testing.expect(t, published) {return}
	testing.expect_value(t, approved, x.Decision{effect = .Reserve,
		record = {session = 3, revision = 1, phase = .Starting, selected = store.plans[1]}})
	after, observed := observe(s, &store)
	if !testing.expect(t, observed) {return}
	testing.expect_value(t, after.rows[0], terminal.rows[0])
	testing.expect_value(t, after.rows[1], terminal.rows[1])
	testing.expect_value(t, after.rows[2], Row{id = 3, revision = 1, plan = 2, instance = 12, grant = 22, phase = .Starting})
	testing.expect_value(t, after.next, 4)
}

@(test)
overlap_strict_public_writer_checks_pin_key_and_liveness_before_callbacks :: proc(t: ^testing.T) {
	s := Site{path = "public writer pin, key and liveness"}
	buf: [4096]byte
	root, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, root))
	store: Store
	if !testing.expect(t, init_store(s, &store, root)) {return}
	before, current, image, read := observe_preimage(s, &store)
	if !testing.expect(t, read) {return}
	defer delete(image.bytes)

	Authority_Mutation :: enum {Pin, Profile, Scope, Identity, Initially_Dead, Revoked_Under_Lock}
	Calls :: struct {
		alive, fit, prepare, reserve, create, start, engine: int,
		allow_checks: int,
	}
	for field in Authority_Mutation {
		target, identity := store.target, IDENTITY
		guard := admission(store.pin, current)
		expected := "Stale"
		calls := Calls{allow_checks = max(int)}
		switch field {
		case .Pin: guard.binding.root.inode ~= 1; expected = "Unsafe"
		case .Profile: target.profile = "other"
		case .Scope: target.scope = .Project
		case .Identity: identity = "other"
		case .Initially_Dead: calls.allow_checks = 0; expected = "Denied"
		case .Revoked_Under_Lock: calls.allow_checks = 1
		}
		guard.user = &calls
		guard.alive = proc(data: rawptr) -> bool {
			c := (^Calls)(data)
			c.alive += 1
			return c.alive <= c.allow_checks
		}
		guard.prepare = proc(data: rawptr, _: x.Record) -> bool {
			((^Calls)(data)).prepare += 1
			return false
		}
		guard.reserved = proc(data: rawptr, _: x.Record) -> bool {
			((^Calls)(data)).reserve += 1
			return false
		}
		result := host.run_desktop(target, identity, &guard, &calls,
			proc(data: rawptr, _: ^ins.Key_View, _: x.Decision) -> string {
				((^Calls)(data)).fit += 1
				return "UnexpectedFit"
			}, nil,
			{ctx = &calls, before = proc(data: rawptr, stage: host.Stage) {
				c := (^Calls)(data)
				#partial switch stage {
				case .Create: c.create += 1
				case .Start: c.start += 1
				case .Engine: c.engine += 1
				}
			}, issue = proc(_: rawptr, stage: host.Stage) -> bool {return stage == .Reserve}})
		testing.expect_value(t, result.failure, expected)
		testing.expect(t, !result.owned)
		testing.expect_value(t, result.record, x.Record{})
		testing.expect_value(t, [6]int{calls.fit, calls.prepare, calls.reserve, calls.create, calls.start, calls.engine}, [6]int{})
		testing.expect_value(t, calls.alive, 1 if field == .Initially_Dead || field == .Pin else 2)
		testing.expect(t, unchanged_image(s, &store, image))
		after, observed := observe(s, &store)
		if !testing.expect(t, observed) {return}
		testing.expect_value(t, after, before)
	}
	control, ran := run(s, &store, {.Run, 1, 1}, admission(store.pin, current))
	if !testing.expect(t, ran) {return}
	testing.expect_value(t, control, x.Decision{effect = .Reserve,
		record = {session = 1, revision = 1, phase = .Starting, selected = store.plans[0]}})
}

@(test)
overlap_strict_run_decisions_reject_deep_payload_mutations :: proc(t: ^testing.T) {
	failure: Failure
	s := Site{path = "complete native Run decision", failure = &failure}
	buf: [4096]byte
	root, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, root))
	store: Store
	if !testing.expect(t, init_store(s, &store, root)) {return}
	current, read := locked(s, &store)
	if !testing.expect(t, read) {return}
	historical, policy := run_queries(current, 1)
	testing.expect(t, check_run_queries(s, current, 1, historical, policy))
	Decision_Mutation :: enum {
		Session, Revision, Plan_Byte, Instance_Byte, Phase, Selection_Presence, Selection_Revision,
		Selection_Digest, First, Effect, Reason,
	}
	for field in Decision_Mutation {
		mutated := policy
		switch field {
		case .Session: mutated.record.session += 1
		case .Revision: mutated.record.revision += 1
		case .Plan_Byte: mutated.record.selected.revision[31] ~= 1
		case .Instance_Byte: mutated.record.selected.instance[31] ~= 1
		case .Phase: mutated.record.phase = .Running
		case .Selection_Presence: mutated.selection.present = true
		case .Selection_Revision: mutated.selection.revision += 1
		case .Selection_Digest: mutated.selection.digests.instance[31] ~= 1
		case .First: mutated.first = true
		case .Effect: mutated.effect = .None
		case .Reason: mutated.reason = .Stale
		}
		failure = {}
		testing.expect(t, !check_run_queries(s, current, 1, historical, mutated))
		testing.expect_value(t, string(failure.field[:failure.length]), "run.policy.decision")
		failure = {}
		testing.expect(t, !check_run_queries(s, current, 1, mutated, policy))
		testing.expect_value(t, string(failure.field[:failure.length]), "run.historical.decision")
	}
	stale, live := run_queries(current, 2)
	testing.expect_value(t, stale, x.Decision{reason = .Stale})
	testing.expect_value(t, live, policy)
	testing.expect(t, check_run_queries(s, current, 2, stale, live))
}


@(test)
overlap_strict_equal_reload_preserves_capture_and_return_to_a_restores_match :: proc(t: ^testing.T) {
	init := expected_state(true, {.init, 0, 0}, EMPTY_A, EMPTY_A)
	capture_a := expected_state(true, {.freezeTwo, 1, 0}, EMPTY_A, EMPTY_A, true)
	equal_a := expected_state(true, {.Reload, 1, 0}, EMPTY_A, EMPTY_A, true)
	starting_a := STARTED_B
	starting_a.selected = 1
	starting_a.rows[0].plan, starting_a.rows[0].instance, starting_a.rows[0].grant = 1, 11, 21
	run_a := expected_state(true, {.Run, 1, 1}, EMPTY_A, starting_a, true, .None, .Reserve)
	run_a.event.run = {.Reserve, .Reserve, true, true, true, true}
	equal := [4]State{init, capture_a, equal_a, run_a}
	testing.expect(t, replay("equal A keeps frozen A", equal[:], true))

	choose_b := expected_state(true, {.Reload, 2, 0}, EMPTY_A, EMPTY_B, true, .None, .Select)
	choose_a := expected_state(true, {.Reload, 1, 0}, EMPTY_B, EMPTY_A, true, .None, .Select)
	return_to_a := [6]State{init, capture_a, choose_b, choose_a, equal_a, run_a}
	testing.expect(t, replay("A to B to A with original capture", return_to_a[:], true))

	choose_b.frozen, choose_b.frozen_admission = 0, NO_REVIEW
	capture_b := expected_state(true, {.freezeTwo, 1, 0}, EMPTY_B, EMPTY_B, true)
	capture_b.frozen_admission.selected = 2
	run_b := expected_state(true, {.Run, 1, 1}, EMPTY_B, STARTED_B, true, .None, .Reserve)
	run_b.frozen_admission.selected = 2
	run_b.event.run = {.Reserve, .Reserve, true, true, true, true}
	selected_before_capture := [4]State{init, choose_b, capture_b, run_b}
	testing.expect(t, replay("capture selected B", selected_before_capture[:], true))
}
