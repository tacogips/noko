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
replay_steps :: proc(path: string, states: []State, store: ^Store) -> bool {
	frozen: host.Desktop_Run
	full_seen, race_seen: bool
	previous: Event
	for want, i in states {
		s := Site{path, i}
		input := want.event.input
		before := observe(s, store) or_return
		if input.op != .probe && !compare_projection(s, "last.before", want.event.before, before) {
			return false
		}
		actual := Event{input = input, before = before}
		d: x.Decision
		switch input.op {
		case .init:
		case .freezeTwo:
			if !same(s, "freeze.nextId", input.target, before.next) ||
			   !same(s, "freeze.previous", u64(0), frozen.next) {return false}
			frozen = freeze(s, store) or_return
		case .probe:
			actual.before, d = probe(s, store, input) or_return
		case .slotProbe:
			current := locked(s, store) or_return
			c := current.ctx
			d = x.decide_overlap(c, {op = .Run, expected = c.row}, .Concurrent_Run, current.cohort)
			if d.effect == .Reserve {
				record := x.Record{session = c.next, revision = c.row, phase = .Starting,
					selected = c.selection.digests}
				if !same(s, "slots.reserve.record", record, d.record) {return false}
			}
			actual.physical = physical_probe(s, int(input.target)) or_return
		case .Run:
			d = run(s, store, input, frozen) or_return
			if d.reason == .Busy && before.length == 3 {
				a, b, c := before.rows[0], before.rows[1], before.rows[2]
				full_seen = full_seen || (a.plan == 1 && b.plan == 1 && c.plan == 2 &&
					a.phase == .Running && b.phase == .Running && c.phase == .Running)
			}
		case .Reload, .Start, .Cancel, .Settle:
			d = change(s, store, input) or_return
			if input.op == .Reload && d.reason == .Busy && previous.input.op == .Run &&
			   previous.input.arg == 1 && previous.reason == .Stale && before.length == 1 &&
			   before.rows[0].id == frozen.next {race_seen = true}
		}
		actual.reason, actual.effect, actual.first = d.reason, d.effect, d.first
		if !same(s, "last.reason", want.event.reason, actual.reason) ||
		   !same(s, "last.effect", want.event.effect, actual.effect) ||
		   !same(s, "last.first", want.event.first, actual.first) ||
		   !same(s, "last.physical", want.event.physical, actual.physical) ||
		   (input.op == .probe && !compare_projection(s, "last.before", want.event.before, actual.before)) ||
		   !same(s, "frozen", want.frozen, frozen.next) ||
		   !same(s, "fullSeen", want.full_seen, full_seen) ||
		   !same(s, "raceSeen", want.race_seen, race_seen) {return false}
		after := observe(s, store) or_return
		if !compare_projection(s, "c", want.current, after) {return false}
		previous = actual
	}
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
	err := ins.execution_transact(store.target, IDENTITY, false, &store.pin, &result, visit)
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
