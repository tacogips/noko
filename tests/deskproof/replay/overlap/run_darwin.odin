#+build darwin
package overlap

import x "../../../../odin/instanceexecution"
import host "../../../../odin/instancehost"
import ins "../../../../odin/instances"
import rh "../../../../odin/runhost"

@(private)
freeze :: proc(s: Site, store: ^Store) -> (admission: host.Desktop_Run, success: bool) {
	got := locked(s, store) or_return
	return {
		binding = {root = store.pin, birth = got.ctx.birth, row = got.ctx.row,
			selection = got.ctx.selection},
		next = got.ctx.next, sessions = got.cohort.sessions, count = got.cohort.count,
		concurrent = true,
	}, true
}

@(private)
Runner :: struct {
	store: ^Store,
	fit, prepared, reserved, create: int,
	decision: x.Decision,
	prepared_record, reserved_record: x.Record,
	grant: u64,
}

@(private)
run :: proc(s: Site, store: ^Store, input: Input, frozen: host.Desktop_Run) -> (decision: x.Decision, success: bool) {
	guard := frozen
	if input.arg == 0 {guard = freeze(s, store) or_return}
	if guard.next == 0 || !same(s, "run.input.nextId", input.target, guard.next) {
		if guard.next == 0 {return {}, fail(s, "run.input.nextId", "a frozen admission", guard.next)}
		return {}, false
	}
	runner := Runner{store = store}
	// The host borrows the stack runner for this synchronous invocation.
	guard.user = &runner
	guard.alive = proc(_: rawptr) -> bool {return true}
	guard.prepare = proc(data: rawptr, r: x.Record) -> bool {
		run := (^Runner)(data)
		run.prepared += 1
		run.prepared_record = r
		return true
	}
	guard.reserved = proc(data: rawptr, r: x.Record) -> bool {
		run := (^Runner)(data)
		run.reserved += 1
		run.reserved_record = r
		// End at the durable publication cut. The trace supplies later Start
		// separately through the locked store, with no worker or provider.
		return false
	}
	fit :: proc(data: rawptr, p: ^ins.Key_View, d: x.Decision) -> string {
		run := (^Runner)(data)
		run.fit += 1
		run.decision = d
		grants := FIXTURE_GRANTS
		for source, i in SOURCES {
			if string(p.source) == source && d.record.selected == run.store.plans[i] {
				run.grant = grants[i]
				return ""
			}
		}
		return "FixtureGrantMismatch"
	}
	before :: proc(data: rawptr, stage: host.Stage) {
		if stage == .Create {((^Runner)(data)).create += 1}
	}
	issue :: proc(_: rawptr, stage: host.Stage) -> bool {return stage == .Reserve}
	offline :: proc(_: rawptr, _, _: string, _: x.Record, _: []u8) -> (rh.Pinned_End, string) {
		return {}, "UnexpectedEngine"
	}
	result := host.run_desktop(store.target, IDENTITY, &guard, &runner, fit, offline,
		{ctx = &runner, before = before, issue = issue})
	if !same(s, "run.mkdir.calls", 0, runner.create) {return {}, false}
	if result.owned {
		if !same(s, "run.cut", "Indeterminate", result.failure) ||
		   !same(s, "run.fit.calls", 1, runner.fit) ||
		   !same(s, "run.prepare.calls", 1, runner.prepared) ||
		   !same(s, "run.reserved.calls", 1, runner.reserved) ||
		   !same(s, "run.effect", x.Effect.Reserve, runner.decision.effect) ||
		   !same(s, "run.reserve.session", guard.next, result.record.session) ||
		   !same(s, "run.fit.record", result.record, runner.decision.record) ||
		   !same(s, "run.prepare.record", result.record, runner.prepared_record) ||
		   !same(s, "run.reserved.record", result.record, runner.reserved_record) {
			return {}, false
		}
		if result.record.session == 0 || result.record.session > u64(len(store.grants)) {
			return {}, fail(s, "run.reserve.session", "session in fixture range", result.record.session)
		}
		if !same(s, "run.grant.previous", u64(0), store.grants[result.record.session - 1]) {
			return {}, false
		}
		store.grants[result.record.session - 1] = runner.grant
		return runner.decision, true
	}
	if !same(s, "run.refused.fit.calls", 0, runner.fit) ||
	   !same(s, "run.refused.prepare.calls", 0, runner.prepared) ||
	   !same(s, "run.refused.reserved.calls", 0, runner.reserved) ||
	   !same(s, "run.refused.record", x.Record{}, result.record) {return {}, false}
	for reason in x.Reason {
		if reason != .None && result.failure == host.REASONS[reason] {return {reason = reason}, true}
	}
	return {}, fail(s, "run.result.failure", "native refusal", result.failure)
}
