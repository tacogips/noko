package runhost

// Pure part of the rerun selection. It folds the committed records of one
// confirmed parent into logical producer instances, then resolves the selected
// step against the sealed plan and the actual route history. It has no store
// access. Every decision about the latest authorized attempt goes through
// rerunevidence, and no branch name, graph shape or completion order enters.
//
// The fold is a projection of records the runstore has already chained and
// the runstate replay has already accepted. It still refuses any record that
// disagrees with its own state, so a bad projection never becomes a carry.

import fr "../flowrun"
import re "../rerunevidence"
import rs "../runstate"
import st "../runstore"

Select_Reason :: enum u8 {
	None,
	Invalid,
	Store,
	Memory,
	Unsettled,
	Uncertain_Work,
	Unknown_Step,
	Unreached,
	Ambiguous,
	Blocked,
	Unsupported_Carry,
	Corrupt,
	Depth,
	Cycle,
	Evidence,
}

// A refusal never carries user, provider or path data. Blocking names the
// producer instance the operator can select to regenerate. It is internal.
// Disclosure is zero unless the native selection finished every visibility
// check, and only it may be shown.
Select_Status :: struct {
	reason:     Select_Reason,
	store:      st.Reason,
	blocking:   re.Instance,
	blocked_by: re.Reason,
	disclosure: re.Blocker,
}

Source_Kind :: enum u8 {Initial, Seed, Local, Join, Wave}

// How a ready step was reached. Serial is the producing ticket for Local, and
// the wave ID for Join and Wave.
Source :: struct {
	kind:   Source_Kind,
	serial: u32,
}

Ticket_Fact :: struct {
	used:                   bool,
	success, has_route:     bool,
	step, wave, item:       u32,
	src:                    Source,
	last:                   int, // index of the latest attempt
	out:                    rs.Ref,
	route:                  fr.Route,
}

Wave_Fact :: struct {
	present, from_seed: bool,
	trigger, worker:    u32,
	join, n, done_n:    u32,
	done:               [fr.MAX_ITEMS]bool,
}

// Bounded, heap owned by the caller. About half a megabyte.
Select_Fold :: struct {
	plan:         ^fr.Plan,
	header:       rs.Header,
	base_used:    u32,
	seeded:       bool,
	seed_kind:    rs.Seed_Kind,
	seed_step:    u32,
	failed:       bool,
	next_serial:  u32,
	ready:        bool,
	ready_step:   u32,
	ready_src:    Source,
	n_attempts:   int,
	attempts:     [re.MAX_ATTEMPTS]re.Attempt,
	tickets:      [fr.MAX_BUDGET + 1]Ticket_Fact,
	waves:        [fr.MAX_BUDGET + 1]Wave_Fact,
	has_terminal: bool,
	terminal:     rs.Terminal,
}

// The attempt order handed to rerunevidence. Two keys issued by one recovery
// share a revision, so the position inside the record breaks the tie.
@(private)
attempt_order :: proc "contextless" (revision: u64, index: int) -> u64 {
	return revision * fr.MAX_CONCURRENCY + u64(index)
}

// A fresh fold for one parent. seeded is true for a derived parent whose seed
// kind and step come from its verified manifest.
select_fold_init :: proc(f: ^Select_Fold, plan: ^fr.Plan, header: rs.Header, seeded: bool, seed_kind: rs.Seed_Kind, seed_step: u32) -> bool {
	if f == nil || plan == nil || !plan.admitted || !rs.header_valid(header) {return false}
	f^ = {}
	f.plan, f.header, f.seeded, f.seed_kind, f.seed_step = plan, header, seeded, seed_kind, seed_step
	f.base_used = rs.seed_base(seed_kind) if seeded else 0
	f.next_serial = f.base_used + 1
	switch {
	case !seeded:
		f.ready, f.ready_step, f.ready_src = true, plan.entry, Source{kind = .Initial}
	case seed_kind == .Ready:
		if int(seed_step) >= plan.n_steps {return false}
		f.ready, f.ready_step, f.ready_src = true, seed_step, Source{kind = .Seed}
	case:
		if int(seed_step) >= plan.n_steps {return false}
		route := fr.plan_route(plan, seed_step, nil)
		if route.kind != .Fanout {return false}
		f.waves[1] = Wave_Fact{present = true, from_seed = true, trigger = seed_step, worker = route.worker, join = route.join, n = route.n}
	}
	return true
}

// Observer shape for runstore.committed. Revision 1 carries no record.
select_fold_observe :: proc(ctx: rawptr, revision: u64, digest: [32]u8, record: ^rs.Record) {
	f := (^Select_Fold)(ctx)
	if f == nil || f.failed || record == nil {return}
	if !fold_record(f, record) {f.failed = true}
}

@(private)
fold_record :: proc(f: ^Select_Fold, r: ^rs.Record) -> bool {
	if r.identity != f.header.identity || r.issued_count > fr.MAX_CONCURRENCY || r.closed_count > fr.MAX_CONCURRENCY {return false}
	for i in 0 ..< int(r.issued_count) {
		if !fold_issue(f, r, i) {return false}
	}
	for i in 0 ..< int(r.closed_count) {
		if !fold_close(f, r, r.closed[i]) {return false}
	}
	if r.terminal.cause != .None {
		if f.has_terminal {return false}
		f.terminal, f.has_terminal = r.terminal, true
	}
	return true
}

@(private)
fold_issue :: proc(f: ^Select_Fold, r: ^rs.Record, i: int) -> bool {
	key := r.issued[i]
	t := key.ticket
	if key.identity != f.header.identity || t.run_id != f.header.identity.run_id || f.n_attempts >= re.MAX_ATTEMPTS ||
	   key.attempt != u64(f.n_attempts) + 1 || t.serial == 0 || t.serial > fr.MAX_BUDGET || int(t.step) >= f.plan.n_steps {
		return false
	}
	switch r.event.op {
	case .Reserve:
		if t.serial != f.next_serial {return false}
		fact := &f.tickets[t.serial]
		fact^ = Ticket_Fact{used = true, step = t.step, wave = t.wave, item = t.item}
		if t.wave == 0 {
			if !f.ready || f.ready_step != t.step || t.item != 0 {return false}
			fact.src = f.ready_src
			f.ready = false
		} else {
			if t.wave >= t.serial {return false}
			w := &f.waves[t.wave]
			if !w.present || w.worker != t.step || t.item >= w.n {return false}
			fact.src = Source{kind = .Wave, serial = t.wave}
		}
		f.next_serial += 1
	case .Recover:
		fact := &f.tickets[t.serial]
		if !fact.used || fact.step != t.step || fact.wave != t.wave || fact.item != t.item {return false}
		previous := &f.attempts[fact.last]
		if previous.outcome != .Open {return false}
		previous.outcome = .Revoked
	case .Dispatch, .Progress, .Complete, .Stop, .Poll, .Park, .Answer_True, .Answer_False, .Replace_Reserve, .Reconcile, .Loss, .Prompt_Reject, .Prompt_Retry, .Watch_Meta:
		return false
	}
	f.tickets[t.serial].last = f.n_attempts
	f.attempts[f.n_attempts] = re.Attempt{
		revision = attempt_order(r.revision, i), instance = {t.step, t.wave, t.item},
		attempt = u32(key.attempt), serial = t.serial, outcome = .Open,
	}
	f.n_attempts += 1
	return true
}

@(private)
fold_close :: proc(f: ^Select_Fold, r: ^rs.Record, rc: rs.Receipt) -> bool {
	serial := rc.ticket.serial
	if serial == 0 || serial > fr.MAX_BUDGET || rc.attempt == 0 || rc.attempt > u64(f.n_attempts) {return false}
	fact := &f.tickets[serial]
	attempt := &f.attempts[rc.attempt - 1]
	if !fact.used || f.attempts[fact.last].attempt != u32(rc.attempt) || attempt.serial != serial || attempt.outcome != .Open ||
	   rc.ticket.step != fact.step || rc.ticket.wave != fact.wave || rc.ticket.item != fact.item {
		return false
	}
	switch rc.disposition {
	case .Success:
		if rc.output.size == 0 || rc.output.hash == ([32]u8{}) {return false}
		attempt.outcome, attempt.ref_size, attempt.ref_digest = .Success, u64(rc.output.size), rc.output.hash
		fact.success, fact.out = true, rc.output
		return fold_route(f, r, serial)
	case .Failure: attempt.outcome = .Failure
	case .Unlaunched: attempt.outcome = .Revoked
	case .Uncertain: attempt.outcome = .Uncertain
	case .Absent: return false
	}
	return true
}

// A success moves the scheduler. Ordinary tickets follow the committed route.
// A wave item marks its slot and the join becomes ready after the last one.
@(private)
fold_route :: proc(f: ^Select_Fold, r: ^rs.Record, serial: u32) -> bool {
	fact := &f.tickets[serial]
	if fact.wave != 0 {
		w := &f.waves[fact.wave]
		if !w.present || fact.item >= w.n || w.done[fact.item] {return false}
		w.done[fact.item] = true
		w.done_n += 1
		if w.done_n == w.n {
			f.ready, f.ready_step, f.ready_src = true, w.join, Source{kind = .Join, serial = fact.wave}
		}
		return true
	}
	if !r.has_route {return false}
	fact.route, fact.has_route = r.route, true
	switch r.route.kind {
	case .Sink:
	case .Local:
		if int(r.route.next) >= f.plan.n_steps {return false}
		f.ready, f.ready_step, f.ready_src = true, r.route.next, Source{kind = .Local, serial = serial}
	case .Fanout:
		if r.route.n == 0 || r.route.n > fr.MAX_ITEMS {return false}
		f.waves[serial] = Wave_Fact{present = true, trigger = fact.step, worker = r.route.worker, join = r.route.join, n = r.route.n}
	}
	return true
}

// A finished fold needs the terminal, no open attempt and the ticket count of
// the terminal. It is only trusted after the caller compares the terminal with
// the confirmed receipt.
select_fold_finish :: proc(f: ^Select_Fold) -> bool {
	if f == nil || f.failed || !f.has_terminal || f.terminal.used != f.next_serial - 1 {return false}
	for a in f.attempts[:f.n_attempts] {
		if a.outcome == .Open {return false}
	}
	return true
}

// ---------------------------------------------------------------------------
// Resolution
// ---------------------------------------------------------------------------

// What the new child starts from. Slots lists every producer instance whose
// latest attempt must be an accepted success. The trailing n_origins entries
// are the instances whose result blobs form the carried input.
Resolution :: struct {
	kind:         rs.Seed_Kind,
	form:         Input_Form,
	step:         u32, // the seed step of the child
	target:       re.Instance,
	imported:     bool, // carry is the parent's own seed, followed to its origins
	has_expected: bool,
	expected:     rs.Ref,
	slots:        [re.MAX_SLOTS]re.Instance,
	verified:     [re.MAX_SLOTS]re.Origin, // latest accepted attempt per slot
	n_slots:      int,
	n_origins:    int,
	invalidated:  [fr.MAX_STEPS]bool,
}

@(private)
refuse :: proc(reason: Select_Reason) -> Select_Status {
	return Select_Status{reason = reason}
}

@(private)
instance_of :: proc(t: ^Ticket_Fact) -> re.Instance {
	return re.Instance{t.step, t.wave, t.item}
}

@(private)
add_slot :: proc(c: ^Resolution, who: re.Instance) -> bool {
	if c.n_slots >= len(c.slots) {return false}
	c.slots[c.n_slots] = who
	c.n_slots += 1
	return true
}

// Whether the static plan can lead from one step to another.
@(private)
step_reaches :: proc(plan: ^fr.Plan, from, to: u32, seen: ^[fr.MAX_STEPS]bool) -> bool {
	seen^ = {}
	stack: [fr.MAX_STEPS]u32
	n := 1
	stack[0], seen[from] = from, true
	for n > 0 {
		n -= 1
		cur := stack[n]
		if cur == to {return true}
		s := &plan.steps[cur]
		next: [2]u32
		count := 0
		if s.role == .Worker {
			next[0], count = s.follow, 1
		} else {
			switch s.succ {
			case .Finish:
			case .Local: next[0], count = s.a, 1
			case .Branch, .Fanout: next[0], next[1], count = s.a, s.b, 2
			}
		}
		for i in 0 ..< count {
			if int(next[i]) < plan.n_steps && !seen[next[i]] && n < len(stack) {
				seen[next[i]] = true
				stack[n] = next[i]
				n += 1
			}
		}
	}
	return false
}

@(private)
mark_invalidated :: proc(f: ^Select_Fold, step: u32, out: ^[fr.MAX_STEPS]bool) {
	seen: [fr.MAX_STEPS]bool
	for i in 0 ..< f.plan.n_steps {
		if step_reaches(f.plan, step, u32(i), &seen) {out[i] = true}
	}
}

// The step was never reached. If the latest attempt of some producer that can
// lead here is a failure, open attempt, revocation or uncertain outcome, name
// that producer. Otherwise report an unreached step.
@(private)
diagnose_unreached :: proc(f: ^Select_Fold, step: u32) -> Select_Status {
	seen: [fr.MAX_STEPS]bool
	candidates: [fr.MAX_BUDGET]re.Instance
	n := 0
	for serial in 1 ..= fr.MAX_BUDGET {
		t := &f.tickets[serial]
		if !t.used || !step_reaches(f.plan, t.step, step, &seen) {continue}
		candidates[n] = instance_of(t)
		n += 1
	}
	// A real failure outranks work that was only fenced or left open.
	best: [1]re.Instance
	found: bool
	best[0], found = re.prefer_blocker(f.attempts[:f.n_attempts], candidates[:n])
	if !found {return refuse(.Unreached)}
	out: [1]re.Origin
	_, d := re.decide(f.attempts[:f.n_attempts], best[:], out[:])
	return Select_Status{reason = .Blocked, blocking = d.blocking, blocked_by = d.reason}
}

// Whether a blocker names an issued instance of this plan whose latest
// disposition is the stated one. Bounds are checked before any indexing.
@(private)
select_blocker_admitted :: proc(f: ^Select_Fold, who: re.Instance, reason: re.Reason) -> bool {
	if f == nil || f.failed || f.plan == nil || int(who.step) >= f.plan.n_steps {return false}
	if f.plan.steps[who.step].role == .Worker {
		if who.wave == 0 || who.wave > fr.MAX_BUDGET {return false}
		w := &f.waves[who.wave]
		if !w.present || w.worker != who.step || who.item >= w.n {return false}
	} else if who.wave != 0 || who.item != 0 {
		return false
	}
	issued := false
	for &t in f.tickets {
		if t.used && instance_of(&t) == who {issued = true}
	}
	if !issued {return false}
	a, found := re.latest(f.attempts[:f.n_attempts], who)
	if !found {return false}
	#partial switch a.outcome {
	case .Failure: return reason == .Latest_Failed
	case .Revoked: return reason == .Latest_Revoked
	}
	return false
}

@(private)
find_wave :: proc(f: ^Select_Fold, worker, join: u32, by_join: bool) -> (id: u32, status: Select_Status) {
	count := 0
	for i in 1 ..= fr.MAX_BUDGET {
		w := &f.waves[i]
		if !w.present {continue}
		if (by_join && w.join == join) || (!by_join && w.worker == worker) {
			id = u32(i)
			count += 1
		}
	}
	switch count {
	case 0: return 0, diagnose_unreached(f, join if by_join else worker)
	case 1: return id, {}
	}
	return 0, refuse(.Ambiguous)
}

// The workers of one wave in declaration order. Only agent workers have
// result blobs, so other kinds cannot be carried.
@(private)
add_wave_origins :: proc(f: ^Select_Fold, wave: u32, c: ^Resolution) -> Select_Status {
	w := &f.waves[wave]
	if !w.present || w.n == 0 || w.n > fr.MAX_ITEMS {return refuse(.Corrupt)}
	if fr.plan_node_kind(f.plan, w.worker) != .Agent {return refuse(.Unsupported_Carry)}
	for i in 0 ..< w.n {
		if !add_slot(c, re.Instance{w.worker, wave, i}) {return refuse(.Corrupt)}
	}
	c.form, c.n_origins = .Joined, int(w.n)
	return {}
}

// Follow the exact output of a succeeded ticket back to the accepted result
// blobs that produced it. Pass tickets add no evidence of their own, so their
// outputs must equal what they were given.
@(private)
carry_of :: proc(f: ^Select_Fold, serial: u32, c: ^Resolution) -> Select_Status {
	cur := serial
	for _ in 0 ..= fr.MAX_STEPS {
		t := &f.tickets[cur]
		if !t.used || !t.success || t.wave != 0 || (c.has_expected && t.out != c.expected) {return refuse(.Corrupt)}
		if !c.has_expected {
			c.expected, c.has_expected = t.out, true
		}
		if !add_slot(c, instance_of(t)) {return refuse(.Corrupt)}
		#partial switch fr.plan_node_kind(f.plan, t.step) {
		case .Agent:
			c.form, c.n_origins = .Single, 1
			return {}
		case:
			return refuse(.Unsupported_Carry)
		case .Fail:
			return refuse(.Corrupt)
		case .Pass:
			switch t.src.kind {
			case .Local:
				cur = t.src.serial
				continue
			case .Join:
				return add_wave_origins(f, t.src.serial, c)
			case .Seed:
				c.imported = true
				return {}
			case .Initial, .Wave:
				return refuse(.Corrupt)
			}
		}
	}
	return refuse(.Corrupt)
}

@(private)
find_ticket :: proc(f: ^Select_Fold, step: u32) -> (serial: u32, status: Select_Status) {
	count := 0
	for i in 1 ..= fr.MAX_BUDGET {
		t := &f.tickets[i]
		if t.used && t.step == step && t.wave == 0 {
			serial = u32(i)
			count += 1
		}
	}
	switch count {
	case 0: return 0, diagnose_unreached(f, step)
	case 1: return serial, {}
	}
	return 0, refuse(.Ambiguous)
}

// Resolve one selected step against the folded history. Use select_step to
// find the plan index of a step ID.
select_resolve :: proc(f: ^Select_Fold, step: u32) -> (r: Resolution, status: Select_Status) {
	if f == nil || f.failed || int(step) >= f.plan.n_steps {return {}, refuse(.Invalid)}
	role := f.plan.steps[step].role
	switch role {
	case .Worker:
		wave, found := find_wave(f, step, 0, false)
		if found.reason != .None {return {}, found}
		w := &f.waves[wave]
		r.kind, r.form, r.step, r.target = .Wave, .Empty, w.trigger, re.Instance{step, wave, 0}
		if !w.from_seed {
			// The wave is regenerated from its verified trigger.
			t := &f.tickets[wave]
			if !t.used || !t.success || !t.has_route || t.route.kind != .Fanout {return {}, refuse(.Corrupt)}
			add_slot(&r, instance_of(t))
		}
	case .Ordinary, .Join:
		serial, found := find_ticket(f, step)
		if found.reason != .None {return {}, found}
		t := &f.tickets[serial]
		r.kind, r.step, r.target = .Ready, step, instance_of(t)
		switch t.src.kind {
		case .Initial:
			r.form = .Empty
		case .Seed:
			r.imported = true
		case .Local:
			if s := carry_of(f, t.src.serial, &r); s.reason != .None {return {}, s}
		case .Join:
			if s := add_wave_origins(f, t.src.serial, &r); s.reason != .None {return {}, s}
		case .Wave:
			return {}, refuse(.Corrupt)
		}
	}
	if r.n_slots > 0 {
		_, d := re.decide(f.attempts[:f.n_attempts], r.slots[:r.n_slots], r.verified[:])
		if !d.ok {
			return {}, Select_Status{reason = .Blocked, blocking = d.blocking, blocked_by = d.reason}
		}
	}
	mark_invalidated(f, step, &r.invalidated)
	return r, {}
}

// The plan index of a step ID. Absent steps are an unknown selection.
select_step :: proc(plan: ^fr.Plan, id: string) -> (step: u32, ok: bool) {
	if plan == nil || !plan.admitted {return 0, false}
	for i in 0 ..< plan.n_steps {
		if fr.plan_step_id(plan, u32(i)) == id {return u32(i), true}
	}
	return 0, false
}

// The key and the accepted result of one producer instance at its latest
// attempt. The instance must have succeeded.
select_origin :: proc(f: ^Select_Fold, who: re.Instance) -> (o: Origin_Ref, ok: bool) {
	for i in 1 ..= fr.MAX_BUDGET {
		t := &f.tickets[i]
		if !t.used || instance_of(t) != who {continue}
		a := f.attempts[t.last]
		if a.outcome != .Success {return {}, false}
		ticket := fr.Ticket{run_id = f.header.identity.run_id, serial = u32(i), step = who.step, wave = who.wave, item = who.item}
		return Origin_Ref{key = rs.Key{identity = f.header.identity, ticket = ticket, attempt = u64(a.attempt)}, ref = t.out}, true
	}
	return {}, false
}
