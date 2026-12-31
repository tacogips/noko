#+build darwin
package overlap

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import x "../../../../odin/instanceexecution"

@(private = "file")
ITF_HEADER :: `{"#meta":{"format":"ITF","format-description":"ITF","source":"tests/deskproof/overlap.qnt","status":"ok","description":"native fixture","timestamp":0},"vars":["c","frozen","frozenAdmission","fullSeen","last","lockedWriter","raceSeen"],"states":[`
@(private = "file")
BASE :: `{"authorized":true,"count":{"#bigint":"0"},"held":{"#bigint":"0"},"live":true,"nextId":{"#bigint":"1"},"row":{"#bigint":"1"},"rows":[],"selected":{"#bigint":"1"},"selectedRev":{"#bigint":"1"}}`
@(private = "file")
FROZEN :: `{"row":{"#bigint":"1"},"selected":{"#bigint":"1"},"selectedRev":{"#bigint":"1"},"nextId":`
@(private = "file")
UNFROZEN :: FROZEN + `{"#bigint":"0"},"sessions":[],"count":{"#bigint":"0"}}`
@(private = "file")
FROZEN_ONE :: FROZEN + `{"#bigint":"1"},"sessions":[],"count":{"#bigint":"0"}}`
@(private = "file")
ZERO_RUN :: `,"policy":"None","writer":"None","fit":false,"prepare":false,"reserved":false,"create":false`
@(private = "file")
INIT :: `{"#meta":{"index":0},"c":` + BASE + `,"frozen":{"#bigint":"0"},"frozenAdmission":` + UNFROZEN +
	`,"lockedWriter":false,"fullSeen":false,"raceSeen":false,"last":{"arg":{"#bigint":"0"},"before":` + BASE +
	`,"effect":"None","first":false,"op":"init","physical":"None","reason":"None","target":{"#bigint":"0"}` + ZERO_RUN + `}}`
@(private = "file")
SLOT_PREFIX :: `,"last":{"arg":{"#bigint":"0"},"before":` + BASE + `,"effect":"Reserve","first":false,"op":"slotProbe","physical":"`
@(private = "file")
SLOT_HISTORY :: `,"frozen":{"#bigint":"0"},"frozenAdmission":` + UNFROZEN + `,"lockedWriter":false,"fullSeen":false,"raceSeen":false`
@(private = "file")
THREE_SLOTS :: `,{"#meta":{"index":1},"c":` + BASE + SLOT_HISTORY + SLOT_PREFIX +
	`Busy","reason":"None","target":{"#bigint":"3"}` + ZERO_RUN + `}}`
@(private = "file")
TWO_SLOTS :: `,{"#meta":{"index":2},"c":` + BASE + SLOT_HISTORY + SLOT_PREFIX +
	`Pending","reason":"None","target":{"#bigint":"2"}` + ZERO_RUN + `}}`

@(test)
overlap_itf_checks_physical_capacity_and_rejects_tampering :: proc(t: ^testing.T) {
	s := Site{path = "native ITF fixture", step = 0}
	buf: [4096]byte
	dir, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, dir))
	path := fmt.tprintf("%s/overlap.itf.json", dir)
	valid :: ITF_HEADER + INIT + THREE_SLOTS + TWO_SLOTS + `]}`
	bad_row :: ITF_HEADER + INIT + THREE_SLOTS + `,{"#meta":{"index":2}}]}`
	bad_effect :: ITF_HEADER + INIT + THREE_SLOTS + `,{"#meta":{"index":2},"c":` + BASE +
		SLOT_HISTORY + SLOT_PREFIX + `Busy","reason":"None","target":{"#bigint":"2"}` + ZERO_RUN + `}}]}`
	for test_case in ([3]struct {text: string, ok: bool}{{valid, true}, {bad_row, false}, {bad_effect, false}}) {
		err := os.write_entire_file(path, test_case.text, {.Read_User, .Write_User})
		if !testing.expect(t, err == nil) {return}
		testing.expect_value(t, check_trace(path, context.allocator), test_case.ok)
	}
}

@(test)
overlap_frozen_next_loser_cannot_mutate_published_reservation :: proc(t: ^testing.T) {
	s := Site{path = "native frozen reservation", step = 0}
	buf: [4096]byte
	root, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, root))
	store: Store
	if !testing.expect(t, init_store(s, &store, root)) {return}
	frozen, read := freeze(s, &store)
	if !testing.expect(t, read) {return}
	winner, admitted := run(s, &store, {op = .Run, target = 1, arg = 1}, frozen)
	if !testing.expect(t, admitted) {return}
	testing.expect_value(t, winner.effect, x.Effect.Reserve)
	testing.expect_value(t, winner.record.session, 1)
	before, observed := observe(s, &store)
	if !testing.expect(t, observed) {return}
	testing.expect_value(t, before.next, 2)
	testing.expect_value(t, before.rows[0].phase, x.Phase.Starting)

	loser, rejected := run(s, &store, {op = .Run, target = 1, arg = 1}, frozen)
	if !testing.expect(t, rejected) {return}
	testing.expect_value(t, loser.reason, x.Reason.Stale)
	testing.expect_value(t, loser.effect, x.Effect.None)
	reload, handled := change(s, &store, {op = .Reload, target = 2})
	if !testing.expect(t, handled) {return}
	testing.expect_value(t, reload.reason, x.Reason.Busy)
	after, reopened := observe(s, &store)
	if !testing.expect(t, reopened) {return}
	testing.expect(t, compare_projection(s, "c", before, after))
}

@(test)
overlap_cancel_and_terminal_retry_preserve_peer_and_first_label :: proc(t: ^testing.T) {
	s := Site{path = "native cancel and settle", step = 0}
	buf: [4096]byte
	root, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, root))
	store: Store
	if !testing.expect(t, init_store(s, &store, root)) {return}
	for id in u64(1) ..= 2 {
		d, admitted := run(s, &store, {op = .Run, target = id}, {})
		if !testing.expect(t, admitted && d.effect == .Reserve) {return}
		started, applied := change(s, &store, {op = .Start, target = id})
		if !testing.expect(t, applied && started.effect == .Update) {return}
	}
	before, observed := observe(s, &store)
	if !testing.expect(t, observed) {return}
	controls := [?]struct {input: Input, reason: x.Reason, effect: x.Effect, first: bool}{
		{{.Cancel, 4, 1}, .Not_Found, .None, false},
		{{.Cancel, 1, 0}, .Unavailable, .None, false},
		{{.Cancel, 1, 1}, .None, .Update, true},
		{{.Cancel, 1, 1}, .None, .Signal, false},
		{{.Settle, 1, 1}, .None, .Update, false},
		{{.Cancel, 1, 1}, .Settled, .None, false},
		{{.Settle, 1, 1}, .None, .None, false},
		{{.Settle, 1, 2}, .Settled, .None, false},
	}
	for control, i in controls {
		s.step = i + 1
		d, applied := change(s, &store, control.input)
		if !testing.expect(t, applied) {return}
		testing.expect_value(t, d.reason, control.reason)
		testing.expect_value(t, d.effect, control.effect)
		testing.expect_value(t, d.first, control.first)
		after, reopened := observe(s, &store)
		if !testing.expect(t, reopened) {return}
		testing.expect(t, after.rows[1] == before.rows[1])
		testing.expect_value(t, after.held, 2)
		testing.expect_value(t, after.next, 3)
		testing.expect_value(t, after.count, 2 if i < 4 else 1)
		testing.expect_value(t, after.rows[0].label, 0 if i < 2 else 1)
		testing.expect_value(t, after.rows[0].phase,
			x.Phase.Running if i < 2 else .Cancelling if i < 4 else .Completed)
	}
}

@(private = "file")
STARTING :: `{"authorized":true,"count":{"#bigint":"1"},"held":{"#bigint":"1"},"live":true,"nextId":{"#bigint":"2"},"row":{"#bigint":"1"},"rows":[{"id":{"#bigint":"1"},"revision":{"#bigint":"1"},"plan":{"#bigint":"1"},"instance":{"#bigint":"11"},"grant":{"#bigint":"21"},"label":{"#bigint":"0"},"phase":"Starting","retired":false}],"selected":{"#bigint":"1"},"selectedRev":{"#bigint":"1"}}`

@(test)
overlap_physical_itf_observes_publication_and_creation_and_rejects_tampering :: proc(t: ^testing.T) {
	s := Site{path = "physical overlap ITF", step = 0}
	buf: [4096]byte
	dir, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, dir))
	path := fmt.tprintf("%s/overlap.itf.json", dir)
	init, allocated := strings.replace_all(INIT, `"lockedWriter":false`, `"lockedWriter":true`)
	if !testing.expect(t, allocated) {return}
	defer delete(init)
	history :: `,"frozen":{"#bigint":"1"},"frozenAdmission":` + FROZEN_ONE +
		`,"lockedWriter":true,"fullSeen":false,"raceSeen":false`
	freeze_row :: `,{"#meta":{"index":1},"c":` + BASE + history +
		`,"last":{"op":"freezeTwo","target":{"#bigint":"1"},"arg":{"#bigint":"0"},"before":` + BASE +
		`,"reason":"None","effect":"None","first":false,"physical":"None"` + ZERO_RUN + `}}`
	publish_row :: `,{"#meta":{"index":2},"c":` + STARTING + history +
		`,"last":{"op":"Run","target":{"#bigint":"1"},"arg":{"#bigint":"1"},"before":` + BASE +
		`,"reason":"None","effect":"Reserve","first":false,"physical":"None","policy":"Reserve","writer":"Reserve","fit":true,"prepare":true,"reserved":true,"create":true}}`
	refuse_row :: `,{"#meta":{"index":3},"c":` + STARTING + history +
		`,"last":{"op":"Run","target":{"#bigint":"1"},"arg":{"#bigint":"1"},"before":` + STARTING +
		`,"reason":"Stale","effect":"None","first":false,"physical":"None","policy":"Reserve","writer":"Stale","fit":false,"prepare":false,"reserved":false,"create":false}}`
	text, err := strings.concatenate({ITF_HEADER, init, freeze_row, publish_row, refuse_row, `]}`})
	if !testing.expect(t, err == nil) {return}
	defer delete(text)
	if !testing.expect(t, os.write_entire_file(path, text, {.Read_User, .Write_User}) == nil) {return}
	testing.expect(t, check_trace(path, context.allocator))

	mutations := [?][2]string{
		{`"policy":"Reserve"`, `"policy":"Busy"`},
		{`"writer":"Reserve"`, `"writer":"Stale"`},
		{`"fit":true`, `"fit":false`},
		{`"prepare":true`, `"prepare":false`},
		{`"reserved":true`, `"reserved":false`},
		{`"create":true`, `"create":false`},
		{`"lockedWriter":true,"fullSeen"`, `"lockedWriter":false,"fullSeen"`},
		{`"frozenAdmission":{"row":{"#bigint":"1"}`, `"frozenAdmission":{"row":{"#bigint":"0"}`},
		{`"frozenAdmission":{"row":{"#bigint":"1"},"selected":{"#bigint":"1"}`,
		 `"frozenAdmission":{"row":{"#bigint":"1"},"selected":{"#bigint":"2"}`},
		{`"selectedRev":{"#bigint":"1"},"nextId":{"#bigint":"1"},"sessions"`,
		 `"selectedRev":{"#bigint":"0"},"nextId":{"#bigint":"1"},"sessions"`},
		{`"nextId":{"#bigint":"1"},"sessions"`, `"nextId":{"#bigint":"0"},"sessions"`},
		{`"sessions":[],"count":{"#bigint":"0"}`, `"sessions":[{"#bigint":"1"}],"count":{"#bigint":"0"}`},
		{`"sessions":[],"count":{"#bigint":"0"}`, `"sessions":[],"count":{"#bigint":"1"}`},
		{`"create":true`, `"create":true,"create":true`},
	}
	for mutation in mutations {
		changed, replaced := strings.replace(text, mutation[0], mutation[1], 1)
		if !testing.expect(t, replaced) {return}
		defer delete(changed)
		if !testing.expect(t, os.write_entire_file(path, changed, {.Read_User, .Write_User}) == nil) {return}
		testing.expect(t, !check_trace(path, context.allocator))
	}
}

@(test)
overlap_frozen_full_and_selection_refusals_preserve_store_image :: proc(t: ^testing.T) {
	for full in ([2]bool{true, false}) {
		s := Site{path = "native overlap frozen controls", step = 0}
		buf: [4096]byte
		root, ok := open_fixture(s, &buf)
		if !testing.expect(t, ok) {return}
		defer testing.expect(t, close_fixture(s, root))
		store: Store
		if !testing.expect(t, init_store(s, &store, root)) {return}
		frozen, captured := freeze(s, &store)
		if !testing.expect(t, captured) {return}
		if full {
			for id in u64(1) ..= 3 {
				d, admitted := run(s, &store, {op = .Run, target = id}, {})
				if !testing.expect(t, admitted && d.effect == .Reserve) {return}
			}
		} else {
			reload, loaded := change(s, &store, {op = .Reload, target = 2})
			if !testing.expect(t, loaded && reload.effect == .Select) {return}
		}
		current, observed := locked(s, &store)
		if !testing.expect(t, observed) {return}
		historical, policy := run_queries(current, frozen.next)
		testing.expect_value(t, verdict(historical), Verdict.Busy if full else .Reserve)
		testing.expect_value(t, verdict(policy), Verdict.Busy if full else .Reserve)
		testing.expect_value(t, current.ctx.next, 4 if full else frozen.next)
		testing.expect_value(t, current.cohort.count, 3 if full else 0)
		if !full {testing.expect_value(t, policy.record.selected, store.plans[1])}
		before, projected := observe(s, &store)
		image, imaged := read_image(s, &store)
		if !testing.expect(t, imaged) {return}
		defer delete(image.bytes)
		if !testing.expect(t, projected) {return}
		writer, rejected := run(s, &store, {op = .Run, target = frozen.next, arg = 1}, frozen)
		if !testing.expect(t, rejected) {return}
		testing.expect_value(t, writer, x.Decision{reason = .Stale})
		testing.expect(t, unchanged_image(s, &store, image))
		after, reopened := observe(s, &store)
		if !testing.expect(t, reopened) {return}
		testing.expect(t, compare_projection(s, "c", before, after))
	}
}

@(test)
overlap_recorded_101_keeps_historical_query_and_physical_writer_distinct :: proc(t: ^testing.T) {
	// The operations and original decision columns are the preserved
	// regressions/overlap prefix through step 15. Exercise both init modes.
	base := Projection{authorized = true, live = true, row = 1, next = 1, selected = 1, selected_rev = 1}
	cases := [?]struct {
		input: Input,
		reason: x.Reason,
		effect: x.Effect,
		policy, writer: Verdict,
		phase: x.Phase,
	}{
		{{.init, 0, 0}, .None, .None, .None, .None, .Starting},
		{{.freezeTwo, 1, 0}, .None, .None, .None, .None, .Starting},
		{{.Reload, 1, 0}, .None, .None, .None, .None, .Starting},
		{{.Run, 1, 1}, .None, .Reserve, .Reserve, .Reserve, .Starting},
		{{.Run, 1, 1}, .Stale, .None, .Reserve, .Stale, .Starting},
		{{.Run, 1, 1}, .Stale, .None, .Reserve, .Stale, .Starting},
		{{.Settle, 1, 0}, .Invalid, .None, .None, .None, .Starting},
		{{.Reload, 2, 0}, .Busy, .None, .None, .None, .Starting},
		{{.Cancel, 1, 1}, .None, .Update, .None, .None, .Cancelling},
		{{.Reload, 1, 0}, .None, .None, .None, .None, .Cancelling},
		{{.Run, 1, 1}, .Stale, .None, .Reserve, .Stale, .Cancelling},
		{{.Run, 1, 1}, .Stale, .None, .Reserve, .Stale, .Cancelling},
		{{.Run, 1, 1}, .Stale, .None, .Reserve, .Stale, .Cancelling},
		{{.Run, 2, 0}, .None, .Reserve, .Reserve, .Reserve, .Cancelling},
		{{.Run, 3, 0}, .None, .Reserve, .Reserve, .Reserve, .Cancelling},
		{{.Run, 1, 1}, .Busy, .None, .Busy, .Stale, .Cancelling},
	}
	for physical in ([2]bool{false, true}) {
		states: [len(cases)]State
		current := base
		for item, i in cases {
			before := current
			if item.effect == .Reserve {
				id := current.next
				current.rows[current.length] = {id = id, revision = 1, plan = 1, instance = 11,
					grant = 21, phase = .Starting}
				current.length += 1
				current.count += 1
				current.next += 1
				current.held = id
			}
			first := item.effect == .Update
			if first {
				current.rows[0].phase = item.phase
				current.rows[0].label = 1
			}
			observed := physical && item.writer == .Reserve
			frozen := u64(1) if i > 0 else 0
			states[i] = {
				current = current, frozen = frozen, locked_writer = physical,
				frozen_admission = {row = 1, selected = 1, selected_rev = 1, next = frozen},
				event = {input = item.input, before = before, reason = item.reason,
					effect = item.effect, first = first, run = {item.policy, item.writer,
						observed, observed, observed, observed}},
			}
		}
		testing.expect(t, replay("recorded101 physical" if physical else "recorded101 historical", states[:], physical))
	}
}

@(test)
overlap_selection_drift_replays_physical_history_and_leaves_abstract_difference_open :: proc(t: ^testing.T) {
	a := Projection{authorized = true, live = true, row = 1, next = 1, selected = 1, selected_rev = 1}
	b := a
	b.selected = 2
	initial_admission := Frozen_Admission{row = 1, selected = 1, selected_rev = 1}
	frozen := initial_admission
	frozen.next = 1
	states := [4]State{
		{current = a, locked_writer = true, frozen_admission = initial_admission,
			event = {input = {.init, 0, 0}, before = a}},
		{current = a, locked_writer = true, frozen = 1, frozen_admission = frozen,
			event = {input = {.freezeTwo, 1, 0}, before = a}},
		{current = b, locked_writer = true, frozen = 1, frozen_admission = frozen,
			event = {input = {.Reload, 2, 0}, before = a, effect = .Select}},
		{current = b, locked_writer = true, frozen = 1, frozen_admission = frozen,
			event = {input = {.Run, 1, 1}, before = b, effect = .Reserve,
				run = {policy = .Reserve, writer = .Stale}}},
	}
	testing.expect(t, replay("physical same-next selection drift", states[:], true))

	for &state in states {state.locked_writer = false}
	// The original abstract query advances on Reserve. The native replay
	// must report the discrepancy while preserving the rejected store.
	states[3].current.rows[0] = {id = 1, revision = 1, plan = 2, instance = 12, grant = 22, phase = .Starting}
	states[3].current.length = 1
	states[3].current.count = 1
	states[3].current.held = 1
	states[3].current.next = 2
	testing.expect(t, !replay("abstract same-next selection drift", states[:], false))
}

@(test)
overlap_recorded_109_same_next_requires_the_live_selection :: proc(t: ^testing.T) {
	s := Site{path = "recorded109 same-next selection drift", step = 0}
	buf: [4096]byte
	root, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, root))
	store: Store
	if !testing.expect(t, init_store(s, &store, root)) {return}
	frozen, captured := freeze(s, &store)
	if !testing.expect(t, captured) {return}

	s.step = 7
	a_image, imaged := read_image(s, &store)
	if !testing.expect(t, imaged) {return}
	defer delete(a_image.bytes)
	reload, applied := change(s, &store, {op = .Reload, target = 2})
	if !testing.expect(t, applied) {return}
	testing.expect_value(t, reload.effect, x.Effect.Select)
	testing.expect(t, changed_image(s, &store, a_image))
	b_image, imaged_b := read_image(s, &store)
	if !testing.expect(t, imaged_b) {return}
	defer delete(b_image.bytes)
	for step in ([2]int{8, 11}) {
		s.step = step
		equal, handled := change(s, &store, {op = .Reload, target = 2})
		if !testing.expect(t, handled) {return}
		testing.expect_value(t, equal.reason, x.Reason.None)
		testing.expect_value(t, equal.effect, x.Effect.None)
		testing.expect_value(t, equal, x.Decision{selection = selection(&store, 2, 1)})
		testing.expect(t, unchanged_image(s, &store, b_image))
	}

	s.step = 12
	before, current, image, read := observe_preimage(s, &store)
	if !testing.expect(t, read) {return}
	defer delete(image.bytes)
	want := Projection{authorized = true, live = true, row = 1, next = 1, selected = 2, selected_rev = 1}
	testing.expect(t, compare_projection(s, "last.before", want, before))
	live := admission(store.pin, current)
	// The selection alone changed. Compare every other field of the guard.
	want_guard := frozen
	want_guard.binding.selection = selection(&store, 2, 1)
	testing.expect_value(t, live, want_guard)
	testing.expect_value(t, frozen.binding.selection, selection(&store, 1, 1))

	historical, policy := run_queries(current, 1)
	want_record := x.Record{session = 1, revision = 1, phase = .Starting, selected = store.plans[1]}
	testing.expect_value(t, historical, x.Decision{effect = .Reserve, record = want_record})
	testing.expect_value(t, policy, historical)
	writer, rejected := run(s, &store, {op = .Run, target = 1, arg = 1}, frozen)
	if !testing.expect(t, rejected) {return}
	testing.expect_value(t, writer, x.Decision{reason = .Stale})
	testing.expect(t, unchanged_image(s, &store, image))
	after, reopened := observe(s, &store)
	if !testing.expect(t, reopened) {return}
	testing.expect(t, compare_projection(s, "c", before, after))

	// An independent fresh Run demonstrates that B is eligible at the same next ID.
	s.step += 1
	reserved, admitted := run(s, &store, {op = .Run, target = 1}, {})
	if !testing.expect(t, admitted) {return}
	testing.expect_value(t, reserved, policy)
	want.rows[0] = {id = 1, revision = 1, plan = 2, instance = 12, grant = 22, phase = .Starting}
	want.length, want.count, want.held, want.next = 1, 1, 1, 2
	after, reopened = observe(s, &store)
	if !testing.expect(t, reopened) {return}
	testing.expect(t, compare_projection(s, "c", want, after))
}

@(test)
overlap_strict_wire_rejects_noncanonical_fields_and_binds_init_mode :: proc(t: ^testing.T) {
	s := Site{path = "strict overlap wire"}
	buf: [4096]byte
	dir, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, dir))
	path := fmt.tprintf("%s/full_run.itf.json", dir)
	text :: ITF_HEADER + INIT + THREE_SLOTS + TWO_SLOTS + ` ]}`
	if !testing.expect(t, os.write_entire_file(path, text, {.Read_User, .Write_User}) == nil) {return}
	testing.expect(t, check_trace(path, context.allocator))
	testing.expect(t, check_trace_mode(path, context.allocator, false))

	mutations := [?]struct {from, to, field: string, step: int}{
		{`"index":0`, `"index":18446744073709551616`, "state.#meta.index", 0},
		{`"index":2`, `"index":1`, "state.#meta.index", 2},
		{`"nextId":{"#bigint":"1"}`, `"nextId":{"#bigint":"01"}`, "nextId", 0},
		{`"nextId":{"#bigint":"1"}`, `"nextId":{"#bigint":"18446744073709551616"}`, "nextId", 0},
		{`"count":{"#bigint":"0"}`, `"count":{"#bigint":"-0"}`, "count", 0},
		{`"authorized":true`, `"authorized":true,"\u0061uthorized":true`, "JSON", 0},
		{`"frozen","frozenAdmission"`, `"frozen","frozen"`, "vars[1] frozen occurrences", 0},
		{`"create":false`, `"unknown":false`, "create", 0},
		{`"op":"slotProbe","physical":"Busy","reason":"None","target":{"#bigint":"3"}`,
		 `"op":"slotProbe","physical":"Busy","reason":"None","target":{"#bigint":"1"}`, "last.input", 1},
	}
	for mutation in mutations {
		changed, replaced := strings.replace(text, mutation.from, mutation.to, 1)
		if !testing.expect(t, replaced) {return}
		defer delete(changed)
		if !testing.expect(t, os.write_entire_file(path, changed, {.Read_User, .Write_User}) == nil) {return}
		failure: Failure
		testing.expect(t, !check_file(path, context.allocator, .Historical, &failure))
		testing.expect_value(t, failure.step, mutation.step)
		testing.expect_value(t, string(failure.field[:failure.length]), mutation.field)
	}

	physical, replaced := strings.replace_all(text, `"lockedWriter":false`, `"lockedWriter":true`)
	if !testing.expect(t, replaced) {return}
	defer delete(physical)
	if !testing.expect(t, os.write_entire_file(path, physical, {.Read_User, .Write_User}) == nil) {return}
	testing.expect(t, !check_trace(path, context.allocator))
	testing.expect(t, check_trace_mode(path, context.allocator, true))
	failure: Failure
	testing.expect(t, !check_file(path, context.allocator, .Historical, &failure))
	testing.expect_value(t, failure.step, 0)
	testing.expect_value(t, string(failure.field[:failure.length]), "lockedWriter")
}

@(test)
overlap_strict_wire_checks_raw_index_in_its_state_metadata :: proc(t: ^testing.T) {
	s := Site{path = "raw overlap state index"}
	buf: [4096]byte
	dir, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, dir))
	path := fmt.tprintf("%s/full_run.itf.json", dir)

	// Member order, whitespace, and escaped names still resolve to the same path.
	prefix :: `,{"c":` + BASE + `,"\u0023meta" : {"\u0069ndex" : `
	suffix :: `}` + SLOT_HISTORY + SLOT_PREFIX +
		`Busy","reason":"None","target":{"#bigint":"3"}` + ZERO_RUN + `}}` + TWO_SLOTS + `]}`
	header, replaced := strings.replace(ITF_HEADER, `"states"`, `"\u0073tates"`, 1)
	if !testing.expect(t, replaced) {return}
	defer delete(header)

	tokens := [?]string{
		"1",
		"18446744073709551617",  // 2^64 + 1
		"-18446744073709551615", // 1 - 2^64
		"1.00000000000000001",   // rounds to 1 at binary64 precision
		"1e0",
		`"1"`,
	}
	for token in tokens {
		text := fmt.tprintf("%s%s%s%s%s", header, INIT, prefix, token, suffix)
		if !testing.expect(t, os.write_entire_file(path, text, {.Read_User, .Write_User}) == nil) {return}
		testing.expect_value(t, check_trace(path, context.allocator), token == "1")
		failure: Failure
		testing.expect_value(t, check_file(path, context.allocator, .Historical, &failure), token == "1")
		if token != "1" {
			testing.expect_value(t, failure.step, 1)
			testing.expect_value(t, string(failure.field[:failure.length]), "state.#meta.index")
		}
	}
}
