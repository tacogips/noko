#+build darwin
package overlap

import "core:fmt"
import "core:sys/posix"
import x "../../../../odin/instanceexecution"
import host "../../../../odin/instancehost"
import ins "../../../../odin/instances"
import rh "../../../../odin/runhost"

@(private)
admission :: proc(root: ins.Root_Pin, current: Locked) -> host.Desktop_Run {
	return {
		binding = {root = root, birth = current.ctx.birth, row = current.ctx.row,
			selection = current.ctx.selection},
		next = current.ctx.next, sessions = current.cohort.sessions, count = current.cohort.count,
		concurrent = true,
	}
}

@(private)
freeze :: proc(s: Site, store: ^Store) -> (guard: host.Desktop_Run, success: bool) {
	current := locked(s, store) or_return
	return admission(store.pin, current), true
}

@(private)
run_queries :: proc(c: Locked, next: u64) -> (historical, policy: x.Decision) {
	policy = x.decide_overlap(c.ctx, {op = .Run, expected = c.ctx.row}, .Concurrent_Run, c.cohort)
	historical = policy
	// The historical query checks its requested next only after policy
	// eligibility, so a full cohort still returns Busy for a stale next.
	if policy.effect == .Reserve && policy.record.session != next {
		historical = {reason = .Stale}
	}
	return
}

// Check the complete live policy payload before using either query's verdict.
@(private)
check_run_queries :: proc(s: Site, current: Locked, requested: u64, historical, policy: x.Decision) -> bool {
	required: x.Decision
	c := current.ctx
	switch {
	case !c.authorized: required.reason = .Denied
	case !c.live: required.reason = .Not_Found
	case current.cohort.inconsistent: required.reason = .Invalid
	case current.cohort.count == x.MAX_CONCURRENT: required.reason = .Busy
	case !c.selection.present || c.selection.revision != c.row: required.reason = .Unselected
	case c.next == 0 || c.next >= x.MAX_SESSION: required.reason = .Exhausted
	case:
		required = {effect = .Reserve,
			record = {session = c.next, revision = c.row, selected = c.selection.digests, phase = .Starting}}
	}
	original := required
	if required.effect == .Reserve && requested != c.next {original = {reason = .Stale}}
	return same(s, "run.policy.decision", required, policy) &&
		same(s, "run.historical.decision", original, historical)
}

// The writer receives its original guard regardless of this prediction.
@(private)
writer_prediction :: proc(pin: ins.Root_Pin, c: Locked, review: host.Desktop_Run, policy: x.Decision) -> x.Decision {
	b := review.binding
	if b.root != pin || !c.ctx.authorized || !c.ctx.live || b.birth != c.ctx.birth ||
	   b.row != c.ctx.row || b.selection != c.ctx.selection || review.next != c.ctx.next ||
	   review.sessions != c.cohort.sessions || review.count != c.cohort.count || c.cohort.inconsistent {
		return {reason = .Stale}
	}
	return policy
}

@(private)
verdict :: proc(d: x.Decision) -> Verdict {
	if d.effect == .Reserve {return .Reserve}
	reasons := [x.Reason]Verdict{
		.None = .None, .Denied = .Denied, .Not_Found = .Not_Found, .Stale = .Stale,
		.Busy = .Busy, .Mismatch = .Mismatch, .Unselected = .Unselected,
		.Exhausted = .Exhausted, .Settled = .Settled, .Unavailable = .Unavailable, .Invalid = .Invalid,
	}
	return reasons[d.reason]
}

@(private)
Created_Cut :: struct {
	user: rawptr,
	observe: proc(user: rawptr, observed: Run_Observation) -> bool,
}

@(private)
Runner :: struct {
	site: Site,
	store: ^Store,
	cut: Created_Cut,
	fit, prepared, reserved, create, start, engine: int,
	decision, expected: x.Decision,
	before, teardown: Projection,
	authority: Locked,
	image: ^Image, // borrowed until the synchronous writer and suffix return
	grants_before: [4]u64,
	prepared_record, reserved_record: x.Record,
	grant: u64,
	valid: bool,
}

@(private)
session_directory :: proc(r: ^Runner, present: bool) -> bool {
	buf: [4096]u8
	root := r.store.target.root
	if len(root) > len(buf) - 26 {
		return fail(r.site, "run.directory.path", "path with room for session", len(root))
	}
	fmt.bprintf(buf[:len(buf)-1], "%s/run-%d", root, r.reserved_record.session)
	st: posix.stat_t
	err := posix.lstat(cstring(&buf[0]), &st)
	if !present {
		return (err != .OK && posix.errno() == .ENOENT) ||
			fail(r.site, "run.directory.before_create", "ENOENT", err)
	}
	return (err == .OK && posix.S_ISDIR(st.st_mode) && st.st_ino != 0 &&
		u64(u32(st.st_dev)) == r.store.pin.device && st.st_uid == posix.geteuid() &&
		u32(transmute(posix._mode_t)st.st_mode) & 0o7777 == 0o700) ||
		fail(r.site, "run.directory.after_create", "private session directory on pinned device", st)
}

@(private)
run :: proc(s: Site, store: ^Store, input: Input, frozen: host.Desktop_Run) -> (decision: x.Decision, success: bool) {
	guard := frozen
	if input.arg == 0 {guard = freeze(s, store) or_return}
	return run_guarded(s, store, input, guard, {})
}

@(private)
run_guarded :: proc(s: Site, store: ^Store, input: Input, captured: host.Desktop_Run,
	cut: Created_Cut) -> (decision: x.Decision, success: bool) {
	guard := captured
	if guard.next == 0 || !same(s, "run.input.nextId", input.target, guard.next) {
		if guard.next == 0 {return {}, fail(s, "run.input.nextId", "a frozen admission", guard.next)}
		return {}, false
	}
	if !same(s, "run.guard.concurrent", true, guard.concurrent) ||
	   !same(s, "run.guard.root", store.pin, guard.binding.root) {return {}, false}
	before_state, current, image, read := observe_preimage(s, store)
	if !read {return {}, false}
	defer delete(image.bytes)
	historical, policy := run_queries(current, input.target)
	if !check_run_queries(s, current, input.target, historical, policy) {return {}, false}
	expected := writer_prediction(store.pin, current, guard, policy)
	runner := Runner{site = s, store = store, cut = cut, valid = true, before = before_state,
		image = &image, grants_before = store.grants, authority = current, expected = expected}
	// All callbacks borrow this runner for the synchronous invocation.
	guard.user = &runner
	guard.alive = proc(_: rawptr) -> bool {return true}
	guard.prepare = proc(data: rawptr, r: x.Record) -> bool {
		run := (^Runner)(data)
		run.prepared += 1
		run.prepared_record = r
		run.valid = same(run.site, "run.prepare.order", [4]int{1, 1, 0, 0},
			[4]int{run.fit, run.prepared, run.reserved, run.create}) &&
			same(run.site, "run.prepare.record", run.expected.record, r)
		return run.valid
	}
	guard.reserved = proc(data: rawptr, r: x.Record) -> bool {
		run := (^Runner)(data)
		run.reserved += 1
		run.reserved_record = r
		run.valid = same(run.site, "run.reserved.order", [4]int{1, 1, 1, 0},
			[4]int{run.fit, run.prepared, run.reserved, run.create}) &&
			same(run.site, "run.reserved.record", run.expected.record, r) &&
			same(run.site, "run.prepared.record", r, run.prepared_record) &&
			session_directory(run, false)
		if !run.valid {return false}
		if r.session == 0 || r.session > u64(len(run.store.grants)) {
			run.valid = fail(run.site, "run.reserve.session", "session in fixture range", r.session)
			return false
		}
		run.valid = same(run.site, "run.grant.previous", u64(0), run.store.grants[r.session - 1])
		if !run.valid {return false}
		run.store.grants[r.session - 1] = run.grant
		run.valid = check_publication(run, r)
		if !run.valid {return false}
		// The historical fixture ends at publication. The physical fixture
		// continues through the real mkdir and observes the next hook.
		return run.cut.observe != nil
	}
	fit :: proc(data: rawptr, p: ^ins.Key_View, d: x.Decision) -> string {
		run := (^Runner)(data)
		run.fit += 1
		run.decision = d
		run.valid = same(run.site, "run.fit.order", [4]int{1, 0, 0, 0},
			[4]int{run.fit, run.prepared, run.reserved, run.create}) &&
			same(run.site, "run.fit.decision", run.expected, d)
		if !run.valid {return "FixtureDecisionMismatch"}
		sources, grants := SOURCES, FIXTURE_GRANTS
		i := run.before.selected - 1
		c, _ := host.decision_context(p, 0)
		run.valid = same(run.site, "run.fit.context", run.authority.ctx, c) &&
			same(run.site, "run.fit.cohort", run.authority.cohort, host.active_cohort(p)) &&
			same(run.site, "run.fit.source", sources[i], string(p.source)) &&
			same(run.site, "run.fit.digests", run.store.plans[i], d.record.selected)
		if !run.valid {return "FixtureGrantMismatch"}
		run.grant = grants[i]
		return ""
	}
	before :: proc(data: rawptr, stage: host.Stage) {
		run := (^Runner)(data)
		#partial switch stage {
		case .Create:
			run.create += 1
			run.valid = run.valid &&
				same(run.site, "run.mkdir.order", [5]int{1, 1, 1, 1, 0},
					[5]int{run.fit, run.prepared, run.reserved, run.create, run.start}) &&
				session_directory(run, false)
		case .Start:
			run.start += 1
			run.valid = run.valid &&
				same(run.site, "run.create.order", [5]int{1, 1, 1, 1, 1},
					[5]int{run.fit, run.prepared, run.reserved, run.create, run.start}) &&
				session_directory(run, true)
			if run.valid && run.cut.observe != nil {
				// No writer lock is held at this hook. Observe this row and
				// run the remaining history before the host performs teardown.
				run.valid = run.cut.observe(run.cut.user, {
					writer = verdict(run.decision), fit = run.fit == 1,
					prepare = run.prepared == 1, reserved = run.reserved == 1, create = run.create == 1,
				})
				if run.valid {run.teardown, run.valid = observe(run.site, run.store)}
			}
		case .Engine: run.engine += 1
		}
	}
	issue :: proc(_: rawptr, stage: host.Stage) -> bool {return stage == .Reserve}
	offline :: proc(data: rawptr, _, _: string, _: x.Record, _: []u8) -> (rh.Pinned_End, string) {
		((^Runner)(data)).engine += 1
		return {}, "UnexpectedEngine"
	}
	result := host.run_desktop(store.target, IDENTITY, &guard, &runner, fit, offline,
		{ctx = &runner, before = before, issue = issue})
	if !runner.valid || !same(s, "run.engine.calls", 0, runner.engine) ||
	   !same(s, "run.result.owned", expected.effect == .Reserve, result.owned) {return {}, false}
	if result.owned {
		if cut.observe == nil {
			if !same(s, "run.cut", "Indeterminate", result.failure) ||
			   !same(s, "run.create.calls", 0, runner.create) ||
			   !same(s, "run.start.calls", 0, runner.start) {return {}, false}
		} else {
			if !same(s, "run.create.calls", 1, runner.create) ||
			   !same(s, "run.start.calls", 1, runner.start) {return {}, false}
			// Only after the final observation: refusing Start lets the host
			// release an active scratch reservation or find it already settled.
			if !check_teardown(&runner, result.failure) {return {}, false}
		}
		if !same(s, "run.fit.calls", 1, runner.fit) ||
		   !same(s, "run.prepare.calls", 1, runner.prepared) ||
		   !same(s, "run.reserved.calls", 1, runner.reserved) ||
		   !same(s, "run.effect", x.Effect.Reserve, runner.decision.effect) ||
		   !same(s, "run.reserve.session", guard.next, result.record.session) ||
		   !same(s, "run.fit.record", result.record, runner.decision.record) ||
		   !same(s, "run.prepare.record", result.record, runner.prepared_record) ||
		   !same(s, "run.reserved.record", result.record, runner.reserved_record) {
			return {}, false
		}
		return runner.decision, true
	}
	if !same(s, "run.refused.fit.calls", 0, runner.fit) ||
	   !same(s, "run.refused.prepare.calls", 0, runner.prepared) ||
	   !same(s, "run.refused.reserved.calls", 0, runner.reserved) ||
	   !same(s, "run.refused.create.calls", 0, runner.create) ||
	   !same(s, "run.refused.start.calls", 0, runner.start) ||
	   !same(s, "run.refused.record", x.Record{}, result.record) {return {}, false}
	if !same(s, "run.refused.grants", runner.grants_before, store.grants) {return {}, false}
	after, reopened, reopened_image := observe_preimage(s, store) or_return
	defer delete(reopened_image.bytes)
	if !same(s, "run.refused.authority", current, reopened) ||
	   !compare_projection(s, "run.refused.successor", before_state, after) ||
	   !same_image(s, image, reopened_image) {return {}, false}
	for reason in x.Reason {
		if reason == .None || result.failure != host.REASONS[reason] {continue}
		actual := x.Decision{reason = reason}
		if !same(s, "run.writer.decision", expected, actual) {return {}, false}
		return actual, true
	}
	return {}, fail(s, "run.result.failure", "native refusal", result.failure)
}

@(private)
check_publication :: proc(run: ^Runner, record: x.Record) -> bool {
	s, store := run.site, run.store
	want := append_projection(run.before, store, run.expected.record)
	p, committed, image := observe_preimage(s, store) or_return
	defer delete(image.bytes)
	grants, fixture_grants := run.grants_before, FIXTURE_GRANTS
	grants[record.session - 1] = fixture_grants[run.before.selected - 1]
	return same(s, "run.reserved.durable", record, committed.ctx.held) &&
		same(s, "run.reserved.grants", grants, store.grants) &&
		compare_projection(s, "run.reserved.successor", want, p) &&
		different_image(s, run.image^, image)
}

@(private)
check_teardown :: proc(run: ^Runner, failure: string) -> bool {
	want := run.teardown
	for row, i in want.rows[:want.length] {
		if row.id != run.reserved_record.session {continue}
		if !x.active(row.phase) {
			if !same(run.site, "run.teardown", "Settled", failure) {return false}
		} else {
			if !same(run.site, "run.teardown", "Cancelled", failure) {return false}
			for j in i ..< want.length - 1 {want.rows[j] = want.rows[j + 1]}
			want.length -= 1
			want.rows[want.length] = {}
			refold(&want)
		}
		after := observe(run.site, run.store) or_return
		return compare_projection(run.site, "run.teardown.successor", want, after)
	}
	return fail(run.site, "run.teardown.session", run.reserved_record.session, "absent before teardown")
}
