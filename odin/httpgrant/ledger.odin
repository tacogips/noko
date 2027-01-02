package httpgrant

import "core:sync"
import "../adapter"
import policy "../agentpolicy"

// Result of a ledger operation. Every value other than Ok and Settled leaves the
// ledger, the grant and the lifecycle of the named key unchanged.
Result :: enum u8 {
	Ok,
	Invalid,
	Missing_Authority,
	Denied,
	Duplicate,
	// The key was recovered or settled without conclusive success. Never retried.
	Fenced,
	Stale,
	Expired,
	Revoked,
	Ledger_Full,
	Closed,
	// The attempt was reserved and has reached a final nonsecret outcome.
	Settled,
}

// Prepares one empty ledger for a run. The owner epoch is the current writer. The
// shared clock identity and the absolute run end come from run admission.
ledger_init :: proc(l: ^Ledger, run, plan, epoch, clock_id, run_end_ms: u64) -> bool {
	if l == nil || l.self != nil || run == 0 || plan == 0 || epoch == 0 || clock_id == 0 || run_end_ms == 0 {
		return false
	}
	l^ = {}
	l.self = l
	l.run, l.plan, l.epoch, l.clock_id, l.run_end_ms = run, plan, epoch, clock_id, run_end_ms
	return true
}

// A ledger that was copied or never initialized fails here.
ledger_ok :: proc(l: ^Ledger) -> bool {
	return l != nil && l.self == l
}

// A new owner supersedes the old one. The epoch only grows. The old owner can
// no longer issue or begin, and every key it created stays fenced for the new one.
ledger_adopt :: proc(l: ^Ledger, epoch: u64) -> bool {
	if !ledger_ok(l) {
		return false
	}
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	if l.closed || epoch <= l.epoch {
		return false
	}
	l.epoch = epoch
	return true
}

// Records an attempt that a durable record shows as possibly touched. The key
// cannot be issued afterwards, whatever owner, slot or serial comes next.
ledger_fence :: proc(l: ^Ledger, id: Identity) -> Result {
	if !ledger_ok(l) {
		return .Invalid
	}
	if id.run != l.run || id.plan != l.plan || id.execution == 0 || id.step == 0 || id.node == 0 || id.attempt_ordinal == 0 || id.serial == 0 {
		return .Invalid
	}
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	if find(l, key_of(id)) != nil {
		return .Duplicate
	}
	// A serial names exactly one key, also one that a durable record fenced.
	if serial_used(l, id.serial) {
		return .Duplicate
	}
	if l.count >= MAX_ATTEMPTS {
		return .Ledger_Full
	}
	e := &l.entries[l.count]
	e^ = {}
	e.state = .Fenced
	e.key = key_of(id)
	e.identity = id
	e.outcome = {charged = true, unresolved = true, uncertain = true}
	l.count += 1
	return .Ok
}

// Latches revocation of one live attempt from any thread. The sticky flag is
// sampled at the next policy boundary.
ledger_revoke :: proc(l: ^Ledger, key: Key) -> bool {
	if !ledger_ok(l) {
		return false
	}
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	e := find(l, key)
	if e == nil || (e.state != .Issued && e.state != .Held && e.state != .Dispatched) {
		return false
	}
	policy.control_revoke(&e.control)
	return true
}

ledger_cancel :: proc(l: ^Ledger, key: Key) -> bool {
	if !ledger_ok(l) {
		return false
	}
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	e := find(l, key)
	if e == nil || (e.state != .Issued && e.state != .Held && e.state != .Dispatched) {
		return false
	}
	policy.control_cancel(&e.control)
	return true
}

// Ends the run. No further issue or begin is accepted and every live attempt is
// revoked. Settled entries stay readable, so a late result cannot reopen a key.
ledger_terminate :: proc(l: ^Ledger) -> int {
	if !ledger_ok(l) {
		return 0
	}
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	l.closed = true
	revoked := 0
	for i in 0 ..< l.count {
		e := &l.entries[i]
		if e.state == .Issued || e.state == .Held || e.state == .Dispatched {
			policy.control_revoke(&e.control)
			revoked += 1
		}
	}
	return revoked
}

// A copy of the immutable outcome. False until the attempt is settled or fenced.
outcome_of :: proc(l: ^Ledger, key: Key) -> (out: Outcome, ok: bool) {
	if !ledger_ok(l) {
		return {}, false
	}
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	e := find(l, key)
	if e == nil || (e.state != .Settled && e.state != .Fenced) {
		return {}, false
	}
	return e.outcome, true
}

state_of :: proc(l: ^Ledger, key: Key) -> Entry_State {
	if !ledger_ok(l) {
		return .Empty
	}
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	e := find(l, key)
	if e == nil {
		return .Empty
	}
	return e.state
}

// True while the ledger accepts new work.
ledger_open :: proc(l: ^Ledger) -> bool {
	if !ledger_ok(l) {
		return false
	}
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	return !l.closed && !l.quarantined
}

// The lock must be held. Entries are only appended, so addresses stay stable.
@(private)
find :: proc(l: ^Ledger, key: Key) -> ^Entry {
	for i in 0 ..< l.count {
		if l.entries[i].key == key {
			return &l.entries[i]
		}
	}
	return nil
}

@(private)
serial_used :: proc(l: ^Ledger, serial: u64) -> bool {
	for i in 0 ..< l.count {
		if l.entries[i].identity.serial == serial {
			return true
		}
	}
	return false
}

@(private)
epoch_of :: proc(l: ^Ledger) -> u64 {
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	return l.epoch
}

// One reading of the shared monotonic clock. A missing clock or a reading before
// the previous one is refused, so a backward step never extends a budget.
@(private)
sample_clock :: proc(l: ^Ledger, c: adapter.Clock) -> (now: u64, ok: bool) {
	if c.now_ms == nil {
		return 0, false
	}
	now = c.now_ms(c.ctx)
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	if now < l.last_ms {
		return 0, false
	}
	l.last_ms = now
	return now, true
}

// Fenced for an attempt that may have reached the provider, Duplicate otherwise.
@(private)
existing_result :: proc(e: ^Entry) -> Result {
	if e.state == .Fenced || e.outcome.unresolved {
		return .Fenced
	}
	return .Duplicate
}
