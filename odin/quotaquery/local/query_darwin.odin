#+build darwin
package quotalocal

import "core:sync"
import q "../../agentquota"
import lc "../../localconfig"
import qq ".."

@(private)
Operation :: enum { Resolve, Begin, Validate, Publish }

@(private)
Decision :: struct {
	table: ^Table,
	op: Operation,
	row: ^Row,
	poll: qq.Poll,
	attempt: Attempt,
	outcome: ^q.Outcome,
	result: qq.Result,
	code: q.Code,
}

@(private)
find_row :: proc(table: ^Table, selector: qq.Selector) -> ^Row {
	if table == nil || table.epoch == 0 {return nil}
	for i in 0 ..< table.count {
		if table.rows[i].selector == selector {return &table.rows[i]}
	}
	return nil
}

@(private)
binding_of :: proc(table: ^Table, row: ^Row) -> qq.Binding {
	return {
		selector = row.selector,
		account = row.account,
		catalog_revision = table.revision,
		member_generation = row.generation,
		epoch = table.epoch,
		expiry_ms = row.expiry_ms,
		executable = path_text(&row.paths[0]),
		cwd = path_text(&row.paths[1]),
		home = path_text(&row.paths[2]),
	}
}

@(private)
matches_attempt :: proc(a, b: Attempt) -> bool {
	return a.ctx == b.ctx && a.check == b.check && a.deadline_ms == b.deadline_ms
}

// Caller holds table.mutex. Exact stale completions have no effect on the
// successor, including when their observation of a path or catalog failed.
@(private)
state_locked :: proc(d: ^Decision) -> q.Code {
	t := d.table
	if d.op == .Validate || d.op == .Publish {
		if code := original_attempt_locked(d); code != .Ok {return code}
		if t.latest_cancelled {return .Cancelled}
	}
	if t.stopped {return .Cancelled}
	if t.invalid != .Invalid {return t.invalid}
	if d.row.invalid != .Invalid {return d.row.invalid}
	if d.op == .Begin && t.cleanup_uncertain {return .Cleanup_Failed}
	return .Ok
}

@(private)
original_attempt_locked :: proc(d: ^Decision) -> q.Code {
	t := d.table
	if d.poll.owner_epoch != t.epoch || t.latest != d.poll {return .Superseded}
	return .Ok if matches_attempt(t.latest_attempt, d.attempt) else .Denied
}

@(private)
original_attempt :: proc(d: ^Decision) -> q.Code {
	sync.mutex_lock(&d.table.mutex)
	defer sync.mutex_unlock(&d.table.mutex)
	return original_attempt_locked(d)
}

@(private)
deadline_of :: proc(d: ^Decision) -> u64 {
	host := d.attempt.deadline_ms
	if d.op == .Validate || d.op == .Publish {
		return min(host, d.poll.deadline_ms) if host != 0 else d.poll.deadline_ms
	}
	return host
}

// Use the same monotonic origin as the Reader. Expiry wins at equality
// with the host deadline or the core's attempt deadline.
@(private)
decision_time :: proc(d: ^Decision) -> (u64, q.Code) {
	now, ok := monotonic_ms()
	if !ok {return 0, .Clock_Error}
	if now >= d.row.expiry_ms {return now, .Expired_Grant}
	deadline := deadline_of(d)
	if deadline != 0 && now >= deadline {return now, .Timeout}
	return now, .Ok
}

@(private)
accept_catalog :: proc(raw: rawptr, current: ^lc.Catalog) {
	d := (^Decision)(raw)
	t := d.table
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	d.code = state_locked(d)
	if d.code != .Ok {return}
	now, code := decision_time(d)
	d.code = code
	if code != .Ok {return}
	if current.revision < 0 || u64(current.revision) != t.revision {
		authority_loss_locked(d, true, .Denied)
		d.code = .Denied
		return
	}
	if !catalog_member(current, d.row) {
		authority_loss_locked(d, false, .Denied)
		d.code = .Denied
		return
	}
	switch d.op {
	case .Resolve, .Validate:
	case .Begin:
		binding := binding_of(t, d.row)
		remaining := u64(qq.BUDGET_MS)
		if d.attempt.deadline_ms != 0 {
			remaining = min(remaining, d.attempt.deadline_ms - now)
		}
		d.poll, d.code = qq.select_poll(&t.owner, d.row.selector, &binding, remaining)
		if d.code == .Ok {
			t.latest, t.latest_attempt = d.poll, d.attempt
			t.latest_cancelled = false
		}
	case .Publish:
		fence := qq.Fence{
			authority_epoch = t.epoch,
			catalog_match = true,
			live_attempt = true,
			deadline_ms = deadline_of(d),
		}
		d.result = qq.publish(&t.owner, d.poll, d.outcome^, fence)
		d.code = d.result.code
	}
}

@(private)
authority_loss_locked :: proc(d: ^Decision, all: bool, cause: q.Code) {
	t := d.table
	if all {t.invalid = cause}
	else {d.row.invalid = cause}
	// The active supervisor must see and latch its exact cause. A synchronous
	// discovery of lost authority may revoke the affected existing selection.
	if d.op == .Resolve || d.op == .Begin {
		if all || t.latest.selector == d.row.selector {qq.revoke(&t.owner)}
	}
}

@(private)
failed_observation :: proc(d: ^Decision, cause: q.Code, root: bool) -> q.Code {
	t := d.table
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	if code := state_locked(d); code != .Ok {return code}
	if cause == .Denied || cause == .Unavailable {authority_loss_locked(d, root, cause)}
	if cause == .Cleanup_Failed {t.cleanup_uncertain = true}
	return cause
}

@(private)
observe :: proc(d: ^Decision) -> q.Code {
	t := d.table
	sync.mutex_lock(&t.mutex)
	state := state_locked(d)
	sync.mutex_unlock(&t.mutex)
	if state != .Ok {return state}

	if d.attempt.check != nil {
		if code := d.attempt.check(d.attempt.ctx); code != .Ok {return recheck_state(d, code)}
	}
	if _, code := decision_time(d); code != .Ok {return recheck_state(d, code)}
	root := path_text(&t.root)
	if code := check_pin(t.root_pin, root, .Private_Dir); code != .Ok {
		return failed_observation(d, code, true)
	}
	for kind, j in PATH_KINDS {
		if code := check_pin(d.row.pins[j], path_text(&d.row.paths[j]), kind); code != .Ok {
			return failed_observation(d, code, false)
		}
	}
	if d.attempt.check != nil {
		if code := d.attempt.check(d.attempt.ctx); code != .Ok {return recheck_state(d, code)}
	}
	if _, code := decision_time(d); code != .Ok {return recheck_state(d, code)}
	observed := lc.catalog_observe_locked(root, t.root_pin.fd, accept_catalog, d)
	if observed == .Close_Failed {
		sync.mutex_lock(&t.mutex)
		t.cleanup_uncertain = true
		sync.mutex_unlock(&t.mutex)
		return .Cleanup_Failed
	}
	if observed != .Observed {
		return failed_observation(d, catalog_code(observed), observed == .Replaced)
	}
	// The catalog callback took only copied facts. Sample host liveness again
	// before returning a usable admission or release decision to the caller.
	if d.code == .Ok {
		if _, code := decision_time(d); code != .Ok {return recheck_state(d, code)}
		if d.attempt.check != nil {
			if code := d.attempt.check(d.attempt.ctx); code != .Ok {return recheck_state(d, code)}
		}
	}
	return d.code
}

@(private)
recheck_state :: proc(d: ^Decision, fallback: q.Code = .Ok) -> q.Code {
	sync.mutex_lock(&d.table.mutex)
	defer sync.mutex_unlock(&d.table.mutex)
	if code := state_locked(d); code != .Ok {return code}
	return fallback
}

@(private)
assert_executable :: proc(table: ^Table, row: ^Row, assertion: string) -> bool {
	return assertion == "" || (table.mode == .CLI && assertion == path_text(&row.paths[0]))
}

resolve :: proc(table: ^Table, selector: qq.Selector, executable_assertion: string = "", attempt: Attempt = {}) -> (qq.Binding, q.Code) {
	row := find_row(table, selector)
	if row == nil || !assert_executable(table, row, executable_assertion) {return {}, .Denied}
	d := Decision{table = table, row = row, attempt = attempt}
	if code := observe(&d); code != .Ok {return {}, code}
	return binding_of(table, row), .Ok
}

begin :: proc(table: ^Table, selector: qq.Selector, executable_assertion: string = "", attempt: Attempt = {}) -> (qq.Poll, q.Code) {
	row := find_row(table, selector)
	if row == nil || !assert_executable(table, row, executable_assertion) {return {}, .Denied}
	d := Decision{table = table, op = .Begin, row = row, attempt = attempt}
	if code := observe(&d); code != .Ok {
		if d.poll.owner_epoch != 0 {qq.cancel(&table.owner, d.poll)}
		return {}, code
	}
	return d.poll, .Ok
}

validate :: proc(table: ^Table, poll: qq.Poll, attempt: Attempt = {}) -> q.Code {
	row := find_row(table, poll.selector)
	if row == nil {return .Denied}
	d := Decision{table = table, op = .Validate, row = row, poll = poll, attempt = attempt}
	return observe(&d)
}

@(private)
Supervision :: struct {
	table: ^Table,
	attempt: Attempt,
}

@(private)
observe_poll :: proc(raw: rawptr, poll: qq.Poll) -> q.Code {
	state := (^Supervision)(raw)
	return validate(state.table, poll, state.attempt)
}

supervise :: proc(table: ^Table, poll: qq.Poll, attempt: Attempt = {}, allocator := context.allocator) -> q.Outcome {
	row := find_row(table, poll.selector)
	if row == nil {return {code = .Denied}}
	// A different remote attempt cannot even ask the core to cancel a poll.
	d := Decision{table = table, op = .Validate, row = row, poll = poll, attempt = attempt}
	if code := original_attempt(&d); code != .Ok {return {code = code}}
	watch := Supervision{table = table, attempt = attempt}
	// The core invokes observe_poll only on this caller thread and returns
	// after the acquisition worker joins. watch never goes to the worker.
	outcome := qq.supervise(&table.owner, poll, qq.Observe{ctx = &watch, check = observe_poll}, allocator)
	if outcome.cleanup.lost || outcome.cleanup.overrun || outcome.cleanup.reap_failed {
		sync.mutex_lock(&table.mutex)
		table.cleanup_uncertain = true
		sync.mutex_unlock(&table.mutex)
	}
	return outcome
}

prepare :: proc(table: ^Table, poll: qq.Poll, outcome: q.Outcome) -> qq.Result {
	if table == nil || table.epoch == 0 {return {code = .Denied, cleanup = outcome.cleanup}}
	return qq.prepare(&table.owner, poll, outcome)
}

publish :: proc(table: ^Table, poll: qq.Poll, outcome: q.Outcome, attempt: Attempt = {}) -> qq.Result {
	row := find_row(table, poll.selector)
	if row == nil {return {code = .Denied, cleanup = outcome.cleanup}}
	candidate := outcome
	d := Decision{table = table, op = .Publish, row = row, poll = poll, attempt = attempt, outcome = &candidate}
	if code := original_attempt(&d); code != .Ok {return {code = code, cleanup = outcome.cleanup}}
	if code := observe(&d); code != .Ok {
		// Cancel only the original poll. Its successor is never affected.
		qq.cancel(&table.owner, poll)
		return {code = code, cleanup = outcome.cleanup}
	}
	return d.result
}

cancel :: proc(table: ^Table, poll: qq.Poll) -> bool {
	if table == nil || table.epoch == 0 {return false}
	sync.mutex_lock(&table.mutex)
	defer sync.mutex_unlock(&table.mutex)
	if poll.owner_epoch != table.epoch || table.latest != poll || table.latest_cancelled {return false}
	table.latest_cancelled = true
	qq.cancel(&table.owner, poll)
	return true
}

stop :: proc(table: ^Table) {
	if table == nil || table.epoch == 0 {return}
	sync.mutex_lock(&table.mutex)
	defer sync.mutex_unlock(&table.mutex)
	if table.stopped {return}
	table.stopped = true
	qq.stop(&table.owner)
}
