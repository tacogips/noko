#+build darwin
package overlap

import "core:fmt"
import x "../../../../odin/instanceexecution"
import host "../../../../odin/instancehost"
import ins "../../../../odin/instances"

@(private)
replay :: proc(path: string, states: []State) -> bool {
	s := Site{path, 0}
	dir: [4096]u8
	root := open_fixture(s, &dir) or_return
	store: Store
	ok := init_store(s, &store, root) && replay_steps(path, states, &store)
	// This is the directory returned by mkdtemp, never the caller's TMPDIR.
	cleaned := close_fixture(s, root)
	return ok && cleaned
}

@(private)
History :: struct {
	path: string,
	states: []State,
	store: ^Store,
	frozen: host.Desktop_Run,
	frozen_admission: Frozen_Admission,
	locked_writer, full_seen, race_seen: bool,
	previous: Event,
}

@(private)
replay_steps :: proc(path: string, states: []State, store: ^Store) -> bool {
	if len(states) == 0 {return false}
	s := Site{path, 0}
	base := freeze(s, store) or_return
	h := History{path = path, states = states, store = store, locked_writer = states[0].locked_writer,
		frozen_admission = project_admission(store, base)}
	h.frozen_admission.next = 0
	return walk(&h, 0)
}

@(private)
project_admission :: proc(store: ^Store, guard: host.Desktop_Run) -> Frozen_Admission {
	return {
		row = guard.binding.row, selected = digest_id(guard.binding.selection.digests.revision, store.plans, true),
		selected_rev = guard.binding.selection.revision, next = guard.next,
		sessions = guard.sessions, count = guard.count,
	}
}

@(private)
walk :: proc(h: ^History, start: int) -> bool {
	for i in start ..< len(h.states) {
		s := Site{h.path, i}
		want := h.states[i]
		input := want.event.input
		store := h.store
		before, current, image := observe_preimage(s, store) or_return
		defer delete(image.bytes)
		if input.op != .probe && !compare_projection(s, "last.before", want.event.before, before) {
			return false
		}
		actual := Event{input = input, before = before}
		d: x.Decision
		mutated := false
		switch input.op {
		case .init:
		case .freezeTwo:
			if !same(s, "freeze.nextId", input.target, before.next) ||
			   !same(s, "freeze.previous", u64(0), h.frozen.next) {return false}
			h.frozen = admission(store.pin, current)
			if !same(s, "freeze.root", store.pin, h.frozen.binding.root) ||
			   !same(s, "freeze.birth", store.plans[0], h.frozen.binding.birth) ||
			   !same(s, "freeze.selection", selection(store, before.selected, before.selected_rev),
				h.frozen.binding.selection) {return false}
			h.frozen_admission = project_admission(store, h.frozen)
		case .probe:
			actual.before, d = probe(s, store, input) or_return
		case .slotProbe:
			c := current.ctx
			d = x.decide_overlap(c, {op = .Run, expected = c.row}, .Concurrent_Run, current.cohort)
			if d.effect == .Reserve {
				record := x.Record{session = c.next, revision = c.row, phase = .Starting,
					selected = c.selection.digests}
				if !same(s, "slots.reserve.record", record, d.record) {return false}
			}
			actual.physical = physical_probe(s, int(input.target)) or_return
		case .Run:
			historical, policy := run_queries(current, input.target)
			actual.reason, actual.effect, actual.first = historical.reason, historical.effect, historical.first
			actual.run.policy = verdict(policy)
			if historical.reason == .Busy && before.length == 3 {
				a, b, c := before.rows[0], before.rows[1], before.rows[2]
				h.full_seen = h.full_seen || (a.plan == 1 && b.plan == 1 && c.plan == 2 &&
					a.phase == .Running && b.phase == .Running && c.phase == .Running)
			}
			pending := Run_Step{history = h, step = i, event = actual}
			cut: Created_Cut
			if h.locked_writer {cut = {&pending, replay_create}}
			guard := h.frozen if input.arg == 1 else admission(store.pin, current)
			writer := run_guarded(s, store, input, guard, cut) or_return
			if pending.created {return true} // The pre-Start hook already checked the suffix.
			actual.run.writer = verdict(writer)
			mutated = writer.effect == .Reserve
			if !h.locked_writer && historical.effect == .Reserve && !mutated {
				if !unchanged_image(s, store, image) ||
				   !compare_event(h, s, actual) {return false}
				// The old abstract schedule cannot advance with this frozen
				// authority. Report the unresolved native post-state.
				return fail(s, "run.abstract_native_correspondence", verdict(historical), verdict(writer))
			}
		case .Reload, .Start, .Cancel, .Settle:
			d = change(s, store, input) or_return
			actual.reason, actual.effect, actual.first = d.reason, d.effect, d.first
			mutated = d.effect == .Select || d.effect == .Update
			if input.op == .Reload && d.reason == .Busy && h.previous.input.op == .Run &&
			   h.previous.input.arg == 1 && h.previous.reason == .Stale && before.length == 1 &&
			   before.rows[0].id == h.frozen.next {h.race_seen = true}
		}
		if input.op == .probe || input.op == .slotProbe {
			actual.reason, actual.effect, actual.first = d.reason, d.effect, d.first
		}
		if !mutated && !unchanged_image(s, store, image) {return false}
		if !compare_step(h, s, actual) {return false}
	}
	return true
}

@(private)
Run_Step :: struct {
	history: ^History,
	step: int,
	event: Event,
	created: bool,
}

@(private)
replay_create :: proc(data: rawptr, observed: Run_Observation) -> bool {
	pending := (^Run_Step)(data)
	h := pending.history
	s := Site{h.path, pending.step}
	actual := pending.event
	actual.run = observed
	actual.run.policy = pending.event.run.policy
	pending.created = true
	return compare_step(h, s, actual) && walk(h, pending.step + 1)
}

@(private)
compare_event :: proc(h: ^History, s: Site, actual: Event) -> bool {
	want := h.states[s.step]
	a, b := want.event.run, actual.run
	f, g := want.frozen_admission, h.frozen_admission
	if !same(s, "last.reason", want.event.reason, actual.reason) ||
	   !same(s, "last.effect", want.event.effect, actual.effect) ||
	   !same(s, "last.first", want.event.first, actual.first) ||
	   !same(s, "last.physical", want.event.physical, actual.physical) ||
	   !same(s, "last.policy", a.policy, b.policy) ||
	   !same(s, "last.writer", a.writer, b.writer) ||
	   !same(s, "last.fit", a.fit, b.fit) ||
	   !same(s, "last.prepare", a.prepare, b.prepare) ||
	   !same(s, "last.reserved", a.reserved, b.reserved) ||
	   !same(s, "last.create", a.create, b.create) ||
	   (actual.input.op == .probe && !compare_projection(s, "last.before", want.event.before, actual.before)) ||
	   !same(s, "frozen", want.frozen, h.frozen.next) ||
	   !same(s, "frozenAdmission.row", f.row, g.row) ||
	   !same(s, "frozenAdmission.selected", f.selected, g.selected) ||
	   !same(s, "frozenAdmission.selectedRev", f.selected_rev, g.selected_rev) ||
	   !same(s, "frozenAdmission.nextId", f.next, g.next) ||
	   !same(s, "frozenAdmission.count", f.count, g.count) ||
	   !same(s, "frozenAdmission.sessions", f.sessions, g.sessions) ||
	   !same(s, "lockedWriter", want.locked_writer, h.locked_writer) ||
	   !same(s, "fullSeen", want.full_seen, h.full_seen) ||
	   !same(s, "raceSeen", want.race_seen, h.race_seen) {return false}
	return true
}

@(private)
compare_step :: proc(h: ^History, s: Site, actual: Event) -> bool {
	if !compare_event(h, s, actual) {return false}
	after := observe(s, h.store) or_return
	if !compare_projection(s, "c", h.states[s.step].current, after) {return false}
	h.previous = actual
	return true
}

@(private)
compare_projection :: proc(s: Site, name: string, want, got: Projection) -> bool {
	if !same(s, fmt.tprintf("%s.rows.length", name), want.length, got.length) ||
	   !same(s, fmt.tprintf("%s.count", name), want.count, got.count) ||
	   !same(s, fmt.tprintf("%s.held", name), want.held, got.held) ||
	   !same(s, fmt.tprintf("%s.row", name), want.row, got.row) ||
	   !same(s, fmt.tprintf("%s.nextId", name), want.next, got.next) ||
	   !same(s, fmt.tprintf("%s.selected", name), want.selected, got.selected) ||
	   !same(s, fmt.tprintf("%s.selectedRev", name), want.selected_rev, got.selected_rev) ||
	   !same(s, fmt.tprintf("%s.authorized", name), want.authorized, got.authorized) ||
	   !same(s, fmt.tprintf("%s.live", name), want.live, got.live) {return false}
	for i in 0 ..< want.length {
		a, b := want.rows[i], got.rows[i]
		prefix := fmt.tprintf("%s.rows[%d]", name, i)
		if !same(s, fmt.tprintf("%s.id", prefix), a.id, b.id) ||
		   !same(s, fmt.tprintf("%s.revision", prefix), a.revision, b.revision) ||
		   !same(s, fmt.tprintf("%s.plan", prefix), a.plan, b.plan) ||
		   !same(s, fmt.tprintf("%s.instance", prefix), a.instance, b.instance) ||
		   !same(s, fmt.tprintf("%s.grant", prefix), a.grant, b.grant) ||
		   !same(s, fmt.tprintf("%s.phase", prefix), a.phase, b.phase) ||
		   !same(s, fmt.tprintf("%s.retired", prefix), a.retired, b.retired) ||
		   !same(s, fmt.tprintf("%s.label", prefix), a.label, b.label) {return false}
	}
	return true
}

@(private)
Locked :: struct {ctx: x.Context, cohort: x.Cohort}

@(private)
locked :: proc(s: Site, store: ^Store) -> (view_out: Locked, success: bool) {
	result: Locked
	visit :: proc(data: rawptr, view: ^ins.Key_View) -> ins.Change {
		out := (^Locked)(data)
		out.ctx, _ = host.decision_context(view, 0)
		out.cohort = host.active_cohort(view)
		return {}
	}
	err := ins.execution_transact(store.target, IDENTITY, true, &store.pin, &result, visit)
	if !same(s, "read.locked", ins.Error.None, err) {return {}, false}
	return result, true
}

@(private)
probe_row :: proc(id: u64) -> Row {
	return {id = id, revision = 1, plan = 1, instance = 11, grant = 21, phase = .Running}
}

@(private)
probe :: proc(s: Site, store: ^Store, input: Input) -> (projection: Projection, decision: x.Decision, success: bool) {
	// Each fault is an input to the pure public boundary. The real store
	// rejects many of these images before a policy callback can be reached.
	p := Projection{row = 1, next = 1, selected = 1, selected_rev = 1,
		authorized = input.arg != 1, live = input.arg == 0 || input.arg == 3}
	if input.target <= 16 && input.target != 13 {
		p.rows[0], p.rows[1] = probe_row(1), probe_row(2)
		p.length, p.count, p.held, p.next = 2, 2, 2, 3
	}
	mode := x.Overlap_Mode.Concurrent_Run
	switch input.target {
	case 1: p.rows[0].retired = true
	case 2: p.rows[0] = p.rows[1]
	case 3: p.rows[0], p.rows[1], p.held = p.rows[1], p.rows[0], 1
	case 4: p.rows[0].id = 0
	case 5: p.next = 2
	case 6: p.count = -1
	case 7:
		p.rows[2], p.rows[3] = probe_row(3), probe_row(4)
		p.length, p.count, p.held, p.next = 4, 4, 4, 5
	case 8: p.held = 1
	case 9: p.rows[0].revision = 0
	case 10: p.rows[0].revision = 2
	case 11: p.rows[0].plan = 0
	case 12: p.rows[0].instance = 0
	case 13: p.held = 1
	case 14: p.held = 0
	case 15: mode = .None
	case 16: mode = .Future_Reload
	case 17: p.selected = 0
	case 18: p.selected_rev = 0
	case 19: p.next = 0
	case 20: p.next = x.MAX_SESSION
	case 21: p.next = x.MAX_SESSION + 1
	case 22: p.next = x.MAX_SESSION - 1
	}
	c := x.Context{authorized = p.authorized, live = p.live, row = p.row,
		next = p.next, held = {session = p.held}, selection = selection(store, p.selected, p.selected_rev)}
	cohort: x.Cohort
	for r in p.rows[:p.length] {
		record := x.Record{session = r.id, revision = r.revision, phase = r.phase}
		if r.plan != 0 {record.selected.revision = store.plans[r.plan - 1].revision}
		if r.instance != 0 {record.selected.instance = store.plans[r.instance - 11].instance}
		x.cohort_add(&cohort, record, r.retired, p.row, p.next)
	}
	// Inject the negative count at the decision boundary, after checking
	// that the native fold actually counted the two rows of that probe.
	if !same(s, "probe.fold.count", p.length, cohort.count) {return {}, {}, false}
	if input.target == 6 {cohort.count = p.count}
	r := x.Request{op = .Run, expected = 1 if input.arg == 0 else 0}
	d := x.decide_overlap(c, r, mode, cohort)
	if d.effect == .Reserve {
		record := x.Record{session = p.next, revision = p.row,
			selected = c.selection.digests, phase = .Starting}
		if !same(s, "probe.reserve.record", record, d.record) {return {}, {}, false}
	}
	return p, d, true
}
