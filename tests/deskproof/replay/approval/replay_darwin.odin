#+build darwin
package approval

import "core:fmt"
import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
BASE :: Binding{argv = 1, caller = 1, run_id = 1, nonce = 1, root = 1,
	sequence = 1, source = 1, desired = 3, transaction = 1, review = 1,
	verb = .Upgrade, verified = true}

@(private)
Session :: struct {
	f: ^Fixture,
	p: Projection,
	last: Event,
	request: dd.Request,
	snapshot: dd.Snapshot,
	ticket: dd.Grant,
	argv: u64,
	verb: Verb,
}

@(private)
result_of :: proc(d: dd.Decision, step: dd.Step) -> Result {
	switch d {
	case .Invalid: return .Invalid
	case .Allow:
		#partial switch step.change.effect {
		case .Complete: return .Complete
		case .Preview: return .Preview
		case: return .Allow
		}
	case .Malformed: return .Malformed
	case .Mismatch: return .Mismatch
	case .Stale: return .Stale
	case .Busy: return .Busy
	case .Unauthorized: return .Unauthorized
	case .Recovery_Required: return .Recovery_Required
	}
	return .Invalid
}

@(private)
seed :: proc(s: Site, f: ^Fixture, verb: Verb) -> (request: dd.Request, success: bool) {
	for n in 1..=3 {
		if !stage(s, f, pin(u64(n))) {return {}, false}
	}
	return seed_pinned(s, f, verb, pin(2), pin(1), pin(3))
}

@(private)
seed_pinned :: proc(s: Site, f: ^Fixture, verb: Verb, previous, current, target: dd.Bundle_Pin) -> (request: dd.Request, success: bool) {
	b := seed_install(s, f, {root = f.root_id}, previous, 12) or_return
	if !same(s, "seed.B.publication", dd.Publication.Committed, b.publication) ||
	   !same(s, "seed.B.primary", dd.Error.None, b.primary) {return {}, false}
	a := seed_install(s, f, b.state, current, 11) or_return
	if !same(s, "seed.A.publication", dd.Publication.Committed, a.publication) ||
	   !same(s, "seed.A.primary", dd.Error.None, a.primary) ||
	   !same(s, "seed.A.state", dd.State{f.root_id, 2, current, previous}, a.state) {
		return {}, false
	}
	if verb == .Upgrade {return {verb = .Install, expect = a.state, bundle = target}, true}
	if verb == .Rollback {return {verb = .Rollback, expect = a.state, bundle = previous}, true}
	const_tx :: dd.ID{0 = 9}
		old_current := file_id(f.root_fd, "Noko.app")
	old_previous := file_id(f.root_fd, ".delivery-previous")
	f.stop_from = old_current
	cut := seed_install(s, f, a.state, target, u64(const_tx[0])) or_return
	f.stop_from = {}
	if !same(s, "cut.primary", dd.Error.Cancelled, cut.primary) ||
	   !same(s, "cut.publication", dd.Publication.Recovery_Required, cut.publication) ||
	   !same(s, "cut.receipt", a.state, cut.state) ||
	   !same(s, "cut.transaction", const_tx, cut.transaction) ||
	   !same(s, "cut.candidate", old_current, file_id(f.root_fd, ".delivery-candidate")) ||
	   !same(s, "cut.retiredPrevious", old_previous, file_id(f.root_fd, ".delivery-retired-previous")) {
		return {}, false
	}
	r := dd.Request{verb = .Recover, expect = a.state, transaction = cut.transaction}
	if verb == .Complete {
		step, _, ok := native_preview(s, f, r)
		if !ok {return {}, false}
		frozen := r
		frozen.review = step.review
		g := native_grant(frozen, r.transaction, tag_id(8))
		restored := local.apply(&f.root, &f.workspace, frozen, &g)
		if !same(s, "seed.complete.primary", dd.Error.None, restored.primary) ||
		   !same(s, "seed.complete.publication", dd.Publication.Unchanged, restored.publication) ||
		   !same(s, "seed.complete.inventory", [2]dd.Root_ID{old_current, old_previous},
			[2]dd.Root_ID{file_id(f.root_fd, "Noko.app"), file_id(f.root_fd, ".delivery-previous")}) {
			return {}, false
		}
	}
	return r, true
}

@(private)
held :: proc(s: Site, parent: posix.FD) -> (bool, bool) {
	fd := posix.openat(parent, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false, fail(s, "custody.probe", "open independent description", posix.errno())}
	rc := flock(i32(fd), 2 | 4)
	err := posix.errno()
	if !same(s, "custody.probeClose", POSIX_OK, posix.close(fd)) {return false, false}
	if rc == 0 {return false, true}
	if err == .EWOULDBLOCK || err == .EAGAIN {return true, true}
	return false, fail(s, "custody.probe", "exclusive lock or contention", err)
}

@(private)
conflict_probe :: proc(s: Site, q: ^Session) -> (Result, bool) {
	fd := posix.openat(q.f.root_fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return .Invalid, fail(s, "conflict.open", "open install directory", posix.errno())}
	if flock(i32(fd), 2 | 4) != 0 {
		err := posix.errno()
		closed := posix.close(fd)
		_ = fail(s, "conflict.lock", "independent competing lock", err)
		_ = same(s, "conflict.close", POSIX_OK, closed)
		return .Invalid, false
	}
	before, consumes, leases := inventory(q.f), q.f.consumes, q.f.acquires
	record := file_id(q.f.root_fd, ".delivery-control/state")
	g := q.ticket
	g.deadline = live_deadline()
	out := local.apply(&q.f.root, &q.f.workspace, q.request, &g)
	ok := same(s, "conflict.close", POSIX_OK, posix.close(fd)) &&
		same(s, "conflict.primary", dd.Error.Busy, out.primary) &&
		same(s, "conflict.cleanup", dd.Error.None, out.cleanup) &&
		same(s, "conflict.publication", dd.Publication.Unchanged, out.publication) &&
		same(s, "conflict.inventory", before, inventory(q.f)) &&
		same(s, "conflict.recordIdentity", record, file_id(q.f.root_fd, ".delivery-control/state")) &&
		same(s, "conflict.acquireCount", leases, q.f.acquires) &&
		same(s, "conflict.releaseCount", leases, q.f.releases) &&
		same(s, "conflict.consumeCount", consumes, q.f.consumes)
	return result_of(out.decision, {}), ok
}

// Exercise rejection of an unrecorded slot through the Darwin observer.
// The sentinel remains in place until this fixture owner removes it.
@(private)
foreign_probe :: proc(s: Site, q: ^Session, r: dd.Request, grant: dd.Grant) -> (Result, bool) {
	leaf := local.slot_leaf(.Retired_Current)
	f := q.f
	fd := directory(f.root_fd, leaf)
	if fd < 0 {return .Invalid, fail(s, "foreign.open", "new private sentinel", posix.errno())}
	id := file_id(fd)
	before, count, leases := inventory(f), f.consumes, f.acquires
	record := file_id(f.root_fd, ".delivery-control/state")
	g := grant
	g.deadline = live_deadline()
	f.refuse_consume = true
	out := local.apply(&f.root, &f.workspace, r, &g)
	f.refuse_consume = false
	ok := same(s, "foreign.primary", dd.Error.Identity, out.primary) &&
		same(s, "foreign.cleanup", dd.Error.None, out.cleanup) &&
		same(s, "foreign.publication", dd.Publication.Recovery_Required, out.publication) &&
		same(s, "foreign.recordIdentity", record, file_id(f.root_fd, ".delivery-control/state")) &&
		same(s, "foreign.inventory", before, inventory(f)) &&
		same(s, "foreign.receipt", r.expect, out.state) &&
		same(s, "foreign.consumeCount", count, f.consumes) &&
		same(s, "foreign.acquireCount", leases+1, f.acquires) &&
		same(s, "foreign.releaseCount", f.acquires, f.releases)
	closed := posix.close(fd)
	named := id != {} && file_id(f.root_fd, leaf) == id
	removed := posix.unlinkat(f.root_fd, leaf, {.REMOVEDIR}) if named else POSIX_OK
	ok = same(s, "foreign.close", POSIX_OK, closed) &&
		same(s, "foreign.sentinelIdentity", true, named) &&
		same(s, "foreign.unlink", POSIX_OK, removed) && ok
	return result_of(out.decision, {}), ok
}

// Decode the abstract equality tags from the concrete grant. Zero represents
// explicit absence only in the nonce and pin domains.
@(private)
project_grant :: proc(q: ^Session, g: dd.Grant, argv: u64) -> Binding {
	verb: Verb
	#partial switch g.verb {
	case .Rollback: verb = .Rollback
	case .Recover: verb = .Complete if q.verb == .Complete else .Recover
	case .Install: verb = .Upgrade if q.verb == .Upgrade else .Install
	case: verb = .Install
	}
	desired, source := u64(g.desired.generation[0]), u64(g.source.generation[0])
	if g.desired != pin(desired) {desired = max(u64)}
	if g.source != pin(source) {source = max(u64)}
	return {
		argv = argv,
		caller = 1 if g.caller == tag_id(1) else 2,
		run_id = 1 if g.run == tag_id(1) else 2,
		nonce = 0 if g.nonce == {} else (1 if g.nonce == tag_id(1) else max(u64)),
		root = 1 if g.root == q.request.expect.root else 2,
		verb = verb,
		verified = g.verified,
		sequence = 1 if g.sequence == q.request.expect.sequence else 2,
		source = source, desired = desired,
		transaction = 1 if g.transaction == q.ticket.transaction else 2,
		review = 1 if g.review == q.ticket.review else 2,
	}
}

@(private)
alter :: proc(r: ^dd.Request, g: ^dd.Grant, snapshot: ^dd.Snapshot, f: Fault, argv: ^u64) {
	switch f {
	case .argv: argv^ = 2
	case .caller: g.caller = tag_id(2)
	case .run: g.run = tag_id(2)
	case .nonce: g.nonce = {}
	case .unverified: g.verified = false
	case .root:
		g.root.inode += 1
		r.expect.root = g.root
	case .verb: g.verb = .Uninstall
	case .sequence:
		g.sequence += 1
		r.expect.sequence = g.sequence
	case .source: g.source = pin(2)
	case .pin:
		g.desired = pin(4)
		if r.verb == .Rollback {r.bundle = g.desired}
	case .desired: g.desired = {}
	case .transaction: g.transaction = snapshot.receipt_transaction
	case .review:
		g.review[0] ~= 1
		r.review = g.review
	case .incompatible: snapshot.profile_compatible = false
	case .interrupted:
	case .fenced: snapshot.fenced = true
	case .aliased: snapshot.slots[.Candidate] = snapshot.slots[.Current]
	case .foreign_tree: snapshot.slots[.Retired_Current] = {{snapshot.state.root.device, 987654321}, pin(4)}
	case .exact, .conflict, .positive, .negative, .lost, .regressed:
	}
}

@(private)
decide :: proc(s: Site, q: ^Session, i: Input, g: dd.Grant, argv: u64) -> (result_out: Result, binding_out: Binding, success: bool) {
	r, candidate, snapshot, arg_tag := q.request, g, q.snapshot, argv
	alter(&r, &candidate, &snapshot, i.fault, &arg_tag)
	b := project_grant(q, candidate, arg_tag)
	if i.op == .acquire && i.fault == .conflict {
		result := conflict_probe(s, q) or_return
		return result, b, true
	}
	snapshot.now = i.time
	if i.fault == .interrupted && snapshot.journal == {} {
		cut := snapshot
		cut.now = LIVE
		intent, d := dd.decide(q.request, cut, q.ticket)
		if d == .Allow && intent.change.effect == .Write_Intent {
			snapshot.journal = intent.intent
		}
	}
	step, d := dd.decide(r, snapshot, candidate)
	// A completed recovery is read-only in the policy. The Darwin adapter
	// still checks the full grant when an apply invocation supplies one.
	if i.op == .acquire {
		if i.fault == .foreign_tree {
			result := foreign_probe(s, q, r, candidate) or_return
			if !same(s, "foreign.policyDecision", result_of(d, step), result) {return .Invalid, b, false}
			return result, b, true
		}
		if d == .Allow && step.change.effect == .Complete {
			result := native_complete(s, q, r, candidate, i.time) or_return
			return result, b, true
		}
		// These faults are representable by the public installer inputs. A
		// refusal must also survive the real lock, adapter and receipt path.
		if d != .Allow && i.fault != .interrupted && i.fault != .fenced &&
		   i.fault != .aliased {
			if !native_refusal(s, q, r, candidate, d, i) {return .Invalid, b, false}
		}
	}
	if i.op == .consume && !q.p.spent && d != .Allow {
		if !native_refusal(s, q, r, candidate, d, i) {return .Invalid, b, false}
	}
	return result_of(d, step), b, true
}

@(private)
native_refusal :: proc(s: Site, q: ^Session, r: dd.Request, candidate: dd.Grant, decision: dd.Decision, i: Input) -> bool {
	g := candidate
	g.deadline = 1 if i.time >= candidate.deadline else live_deadline()
	q.f.incompatible = i.fault == .incompatible
	q.f.refuse_consume = true
	before, count, leases := inventory(q.f), q.f.consumes, q.f.acquires
	record := file_id(q.f.root_fd, ".delivery-control/state")
	out := local.apply(&q.f.root, &q.f.workspace, r, &g)
	q.f.incompatible = false
	q.f.refuse_consume = false
	primary: dd.Error
	switch decision {
	case .Invalid, .Malformed: primary = .Invalid
	case .Mismatch: primary = .Pin
	case .Stale: primary = .Stale
	case .Busy: primary = .Busy
	case .Unauthorized: primary = .Authority
	case .Recovery_Required: primary = .Recovery_Required
	case .Allow: return fail(s, "refusal.decision", "refusal", decision)
	}
	journal := q.snapshot.journal
	publication := dd.Publication.Recovery_Required if journal != {} || decision == .Recovery_Required else dd.Publication.Unchanged
	return same(s, "refusal.decision", decision, out.decision) &&
		same(s, "refusal.primary", primary, out.primary) &&
		same(s, "refusal.cleanup", dd.Error.None, out.cleanup) &&
		same(s, "refusal.publication", publication, out.publication) &&
		same(s, "refusal.receipt", q.request.expect, out.state) &&
		same(s, "refusal.transaction", journal.transaction, out.transaction) &&
		same(s, "refusal.recordIdentity", record, file_id(q.f.root_fd, ".delivery-control/state")) &&
		same(s, "refusal.inventory", before, inventory(q.f)) &&
		same(s, "refusal.consumeCount", count, q.f.consumes) &&
		same(s, "refusal.acquireCount", leases+1, q.f.acquires) &&
		same(s, "refusal.releaseCount", q.f.acquires, q.f.releases)
}

@(private)
native_complete :: proc(s: Site, q: ^Session, request: dd.Request, grant: dd.Grant, now: u64) -> (Result, bool) {
	g := grant
	// The adapter samples the kernel clock independently of the pure policy.
	// Use a comfortably live deadline or an expired one for this second check.
	g.deadline = 1 if now >= grant.deadline else live_deadline()
	before, consumes, leases := inventory(q.f), q.f.consumes, q.f.acquires
	out := local.apply(&q.f.root, &q.f.workspace, request, &g)
	ok := same(s, "complete.cleanup", dd.Error.None, out.cleanup) &&
		same(s, "complete.publication", dd.Publication.Unchanged, out.publication) &&
		same(s, "complete.receipt", q.request.expect, out.state) &&
		same(s, "complete.inventory", before, inventory(q.f)) &&
		same(s, "complete.consumeCount", consumes, q.f.consumes) &&
		same(s, "complete.acquireCount", leases+1, q.f.acquires) &&
		same(s, "complete.releaseCount", q.f.acquires, q.f.releases)
	if out.decision == .Allow {
		ok = ok && same(s, "complete.primary", dd.Error.None, out.primary) &&
			same(s, "complete.transaction", q.request.transaction, out.transaction)
		return .Complete, ok
	}
	return result_of(out.decision, {}), ok && same(s, "complete.primary", dd.Error.Authority, out.primary)
}

@(private)
preview :: proc(s: Site, q: ^Session, verb: Verb) -> (result: Result, success: bool) {
	r := seed(s, q.f, verb) or_return
	step, out, ok := native_preview(s, q.f, r)
	if !ok {return .Invalid, false}
	q.snapshot = q.f.snapshot
	if !same(s, "preview.receipt", r.expect, out.state) ||
	   !same(s, "preview.snapshot", r.expect, q.snapshot.state) ||
	   !same(s, "preview.transaction", r.transaction, step.transaction) {return .Invalid, false}
	policy, decision := dd.decide(r, q.snapshot, {})
	if !same(s, "preview.policyDecision", decision, out.decision) ||
	   !same(s, "preview.policyStep", policy, step) ||
	   !check_records(s, q.snapshot) {return .Invalid, false}
	r.review = step.review
	if step.change.effect == .Complete {r.review = q.snapshot.resolution.review}
	q.request, q.verb = r, verb
	tx := r.transaction if r.verb == .Recover else tag_id(9)
	q.ticket = native_grant(r, tx, tag_id(1))
	q.ticket.deadline = DEADLINE
	q.argv = 1
	q.p.review = project_grant(q, q.ticket, q.argv)
	q.p.phase = .Preview
	return result_of(out.decision, step), true
}

@(private)
inventory :: proc(f: ^Fixture) -> (ids: [dd.Slot]dd.Root_ID) {
	for slot in dd.Slot {
		if slot != .None {ids[slot] = file_id(f.root_fd, local.slot_leaf(slot))}
	}
	return
}

// The native installer is suspended inside its consume callback while the
// abstract peer responds. Physical publication is observed only after the
// callback returns and only for the effect row that authorizes it.
@(private)
Attempt :: struct {
	q: ^Session,
	rows: []Row,
	next: int,
	site: Site,
	before: [dd.Slot]dd.Root_ID,
	record: dd.Root_ID,
	grant: dd.Grant,
	effect: bool,
	failed: bool,
}

@(private)
observe_consume :: proc(a: ^Attempt, grant: dd.Grant) -> dd.Error {
	q := a.q
	s := a.site
	install_held, inspected := held(s, q.f.root_fd)
	if !inspected || !same(s, "consume.grant", a.grant, grant) ||
	   !same(s, "consume.custody", true, q.f.lease) ||
	   !same(s, "consume.installLock", true, install_held) {
		a.failed = true
		return .Authority
	}
	q.p.spent = q.f.last_nonce == grant.nonce
	q.p.phase = .Attempt
	q.last.result = .Attempted
	for {
		s.step = a.next
		if !same(s, "consume.pending.inventory", a.before, inventory(q.f)) ||
		   !same(s, "consume.pending.recordIdentity", a.record, file_id(q.f.root_fd, ".delivery-control/state")) ||
		   !compare_row(s, q, a.rows[a.next]) {
			a.failed = true
			return .Authority
		}
		a.next += 1
		if a.next == len(a.rows) || a.rows[a.next].last.input.op == .release {return .Authority}
		s.step = a.next
		i := a.rows[a.next].last.input
		if !dispatch(s, q, i) {
			a.failed = true
			return .Authority
		}
		if i.op == .effect {
			a.effect = true
			return .None if q.last.result == .Allow else .Authority
		}
	}
}

@(private)
apply_attempt :: proc(site: Site, q: ^Session, rows: []Row, next: ^int) -> bool {
	s := site
	g := q.ticket
	g.deadline = live_deadline()
	a := Attempt{
		q = q, rows = rows, next = s.step, site = s, before = inventory(q.f), grant = g,
		record = file_id(q.f.root_fd, ".delivery-control/state"),
	}
	// lifetime: apply calls consume synchronously while the attempt and rows
	// are alive at fixed addresses. The fixture drops the borrow immediately.
	q.f.attempt = &a
	count, leases := q.f.consumes, q.f.acquires
	out := local.apply(&q.f.root, &q.f.workspace, q.request, &g)
	q.f.attempt = nil
	if a.failed {return false}
	if !same(s, "consume.count", count + 1, q.f.consumes) ||
	   !same(s, "consume.nonce", g.nonce, q.f.last_nonce) ||
	   !same(s, "consume.acquireCount", leases + 1, q.f.acquires) ||
	   !same(s, "consume.releaseCount", q.f.acquires, q.f.releases) ||
	   !same(s, "consume.cleanup", dd.Error.None, out.cleanup) {return false}
	next^ = a.next
	if a.effect {s.step = a.next}
	after := inventory(q.f)
	if !a.effect || q.last.result != .Allow {
		if !same(s, "consume.refusal", dd.Error.Authority, out.primary) ||
		   !same(s, "consume.refused.inventory", a.before, after) ||
		   !same(s, "consume.refused.recordIdentity", a.record, file_id(q.f.root_fd, ".delivery-control/state")) ||
		   !same(s, "consume.refused.publication", dd.Publication.Recovery_Required if q.snapshot.journal != {} else dd.Publication.Unchanged, out.publication) ||
		   !same(s, "consume.refused.receipt", q.request.expect, out.state) ||
		   !same(s, "consume.refused.decision", dd.Decision.Unauthorized, out.decision) {return false}
		if a.effect {
			// Reopen the refused attempt with the same action inputs after
			// returning from consume. The second invocation may observe the
			// new root, layout or deadline, but must never consume again.
			i := rows[s.step].last.input
			r, candidate, snapshot, argv := q.request, q.ticket, q.snapshot, q.argv
			alter(&r, &candidate, &snapshot, i.fault, &argv)
			#partial switch q.last.result {
			case .Stale:
				if !native_refusal(s, q, r, candidate, .Stale, i) {return false}
			case .Unauthorized:
				if !native_refusal(s, q, r, candidate, .Unauthorized, i) {return false}
			case .Recovery_Required:
				if i.fault == .foreign_tree {
					result := foreign_probe(s, q, r, candidate) or_return
					if !same(s, "effect.foreign", q.last.result, result) {return false}
				}
			}
			next^ += 1
			return compare_row(s, q, rows[s.step])
		}
		return true
	}
	before := a.before
	if !same(s, "effect.primary", dd.Error.None, out.primary) ||
	   !same(s, "effect.decision", dd.Decision.Allow, out.decision) ||
	   !same(s, "effect.remaining", bit_set[dd.Slot]{.Current, .Previous}, out.remaining) ||
	   !same(s, "effect.clearedJournal", dd.Journal{}, q.f.snapshot.journal) ||
	   !check_records(s, q.f.snapshot) ||
	   !same(s, "effect.transaction", g.transaction, out.transaction) ||
	   !same(s, "effect.noScratch", [3]dd.Root_ID{}, [3]dd.Root_ID{
		after[.Candidate], after[.Retired_Current], after[.Retired_Previous],
	   }) {return false}
	status := local.apply(&q.f.root, &q.f.workspace, {verb = .Status}, nil)
	if !same(s, "effect.reopened.primary", dd.Error.None, status.primary) ||
	   !same(s, "effect.reopened.cleanup", dd.Error.None, status.cleanup) ||
	   !same(s, "effect.reopened.state", out.state, status.state) ||
	   !same(s, "effect.reopened.publication", dd.Publication.Committed, status.publication) ||
	   !same(s, "effect.reopened.transaction", q.snapshot.receipt_transaction if q.verb == .Recover else g.transaction, status.transaction) {return false}
	if q.verb == .Recover {
		start := dd.capture_recovery(q.snapshot)
		if !same(s, "recovery.transaction", g.transaction, start.transaction) ||
		   !same(s, "recovery.restored.current", start.slots[.Candidate].id, after[.Current]) ||
		   !same(s, "recovery.restored.previous", start.slots[.Retired_Previous].id, after[.Previous]) ||
		   !same(s, "recovery.receipt", q.request.expect, out.state) ||
		   !same(s, "recovery.publication", dd.Publication.Unchanged, out.publication) {return false}
		repeated := local.apply(&q.f.root, &q.f.workspace, q.request, &g)
		if !same(s, "recovery.repeat.primary", dd.Error.None, repeated.primary) ||
		   !same(s, "recovery.repeat.cleanup", dd.Error.None, repeated.cleanup) ||
		   !same(s, "recovery.repeat.transaction", g.transaction, repeated.transaction) ||
		   !same(s, "recovery.repeat.receipt", out.state, repeated.state) ||
		   !same(s, "recovery.repeat.publication", out.publication, repeated.publication) ||
		   !same(s, "recovery.repeat.consumeCount", count+1, q.f.consumes) ||
		   !same(s, "recovery.repeat.inventory", after, inventory(q.f)) {return false}
	} else {
		prior := q.request.expect
		want := dd.State{prior.root, prior.sequence+1, q.request.bundle, prior.current}
		if !same(s, "effect.receipt", want, out.state) ||
		   !same(s, "effect.publication", dd.Publication.Committed, out.publication) ||
		   !same(s, "effect.previous", before[.Current], after[.Previous]) {return false}
		if after[.Current] == {} || after[.Current] == before[.Current] {
			return fail(s, "effect.current", "a different pinned current tree", after[.Current])
		}
		if q.verb == .Rollback &&
		   !same(s, "rollback.current", before[.Previous], after[.Current]) {return false}
	}
	q.last.result, q.p.phase = .Applied, .Applied
	q.p.effects += 1
	q.p.approved_recovery = q.verb == .Recover && out.state.current == q.request.expect.current
	next^ += 1
	return compare_row(s, q, rows[s.step])
}

@(private)
replay :: proc(path: string, rows: []Row) -> bool {
	f: Fixture
	s := Site{path, 0}
	if !fixture_open(s, &f) {
		_ = fixture_close(s, &f)
		return false
	}
	context.user_ptr = &f
	q := Session{f = &f, p = {review = BASE, grant = BASE}}
	ok := replay_steps(path, rows, &q)
	cleaned := fixture_close(s, &f)
	return ok && cleaned
}

@(private)
replay_steps :: proc(path: string, rows: []Row, q: ^Session) -> bool {
	for n := 0; n < len(rows); {
		s := Site{path, n}
		i := rows[n].last.input
		if q.p.phase != .Done || i != q.last.input {
			if !dispatch(s, q, i) {return false}
			if i.op == .consume && q.last.result == .Allow {
				if !apply_attempt(s, q, rows, &n) {return false}
				continue
			}
		}
		if !compare_row(s, q, rows[n]) {return false}
		n += 1
	}
	return true
}

@(private)
compare_row :: proc(s: Site, q: ^Session, row: Row) -> bool {
	q.p.held = held(s, q.f.parent_fd) or_return
	return same(s, "last.result", row.last.result, q.last.result) &&
		compare_binding(s, "last.grant", row.last.grant, q.last.grant) &&
		compare_binding(s, "s.grant", row.state.grant, q.p.grant) &&
		compare_binding(s, "s.review", row.state.review, q.p.review) &&
		same(s, "s.phase", row.state.phase, q.p.phase) &&
		same(s, "s.layout", row.state.layout, q.p.layout) &&
		same(s, "s.now", row.state.now, q.p.now) &&
		same(s, "s.held", row.state.held, q.p.held) &&
		same(s, "s.spent", row.state.spent, q.p.spent) &&
		same(s, "s.reply", row.state.reply, q.p.reply) &&
		same(s, "s.lost", row.state.lost, q.p.lost) &&
		same(s, "s.effects", row.state.effects, q.p.effects) &&
		same(s, "s.approvedRecovery", row.state.approved_recovery, q.p.approved_recovery)
}

@(private)
compare_binding :: proc(s: Site, name: string, a, b: Binding) -> bool {
	return same(s, fmt.tprintf("%s.argv", name), a.argv, b.argv) &&
		same(s, fmt.tprintf("%s.caller", name), a.caller, b.caller) &&
		same(s, fmt.tprintf("%s.runID", name), a.run_id, b.run_id) &&
		same(s, fmt.tprintf("%s.nonce", name), a.nonce, b.nonce) &&
		same(s, fmt.tprintf("%s.root", name), a.root, b.root) &&
		same(s, fmt.tprintf("%s.sequence", name), a.sequence, b.sequence) &&
		same(s, fmt.tprintf("%s.source", name), a.source, b.source) &&
		same(s, fmt.tprintf("%s.desired", name), a.desired, b.desired) &&
		same(s, fmt.tprintf("%s.transaction", name), a.transaction, b.transaction) &&
		same(s, fmt.tprintf("%s.review", name), a.review, b.review) &&
		same(s, fmt.tprintf("%s.verb", name), a.verb, b.verb) &&
		same(s, fmt.tprintf("%s.verified", name), a.verified, b.verified)
}

@(private)
dispatch :: proc(s: Site, q: ^Session, i: Input) -> bool {
	actual := Event{input = i, grant = q.p.grant}
	phase := q.p.phase
	if i.op != .clock && i.time < q.p.now {
		return fail(s, "last.time", "monotonic action input", i.time)
	}
	switch i.op {
	case .init:
		if s.step != 0 || i.time != 0 {return fail(s, "last.init", "initial action at time zero", i)}
		out := local.apply(&q.f.root, &q.f.workspace, {verb = .Status}, nil)
		if !same(s, "init.primary", dd.Error.None, out.primary) ||
		   !same(s, "init.cleanup", dd.Error.None, out.cleanup) ||
		   !same(s, "init.state", dd.State{root = q.f.root_id}, out.state) ||
		   !same(s, "init.transaction", dd.ID{}, out.transaction) ||
		   !same(s, "init.publication", dd.Publication.Unchanged, out.publication) ||
		   !same(s, "init.inventory", [dd.Slot]dd.Root_ID{}, inventory(q.f)) ||
		   !same(s, "init.consumeCount", 0, q.f.consumes) ||
		   !same(s, "init.acquires", 1, q.f.acquires) ||
		   !same(s, "init.releases", 1, q.f.releases) {return false}
	case .preview:
		if phase != .Initial || i.time != q.p.now {return fail(s, "last.preview", "initial preview", i)}
		actual.result = preview(s, q, i.verb) or_return
		actual.grant = q.p.review
	case .acquire:
		if phase != .Preview {return fail(s, "last.acquire", Phase.Preview, phase)}
		if i.fault != .conflict && flock(i32(q.f.parent_fd), 2 | 4) != 0 {
			return fail(s, "custody.acquire", "exclusive run lock", posix.errno())
		}
		result, submitted, ok := decide(s, q, i, q.ticket, q.argv)
		if !ok {return false}
		actual.result, actual.grant = result, submitted
		q.p.grant, q.p.layout, q.p.now = submitted, i.fault, i.time
		q.p.phase = .Denied
		#partial switch result {
		case .Allow: q.p.phase = .Lease
		case .Busy: q.p.phase = .Done
		case .Complete: q.p.phase = .ReadOnly
		case:
		}
	case .consume:
		if !q.p.held || (phase != .Lease && !q.p.spent) {
			return fail(s, "last.consume", "held lease or attempted nonce", phase)
		}
		result, submitted, ok := decide(s, q, i, q.ticket, q.argv)
		if !ok {return false}
		actual.grant, actual.result = submitted, result
		q.p.now = i.time
		if q.f.last_nonce == q.ticket.nonce {
			actual.result = .Spent
		} else if result != .Allow {
			q.p.phase = .Denied
		}
	case .reply:
		if phase != .Attempt {return fail(s, "last.reply", Phase.Attempt, phase)}
		actual.result = .Unauthorized
		if i.fault == .positive {
			result, _, ok := decide(s, q, i, q.ticket, q.argv)
			if !ok {return false}
			if result == .Allow {actual.result = .Positive}
		}
		q.p.now, q.p.reply, q.p.lost = i.time, actual.result == .Positive, i.fault == .lost
		q.p.phase = .Positive if q.p.reply else .Denied
	case .effect:
		if phase != .Positive {return fail(s, "last.effect", Phase.Positive, phase)}
		result, submitted, ok := decide(s, q, i, q.ticket, q.argv)
		if !ok {return false}
		actual.grant, actual.result = submitted, result
		q.p.now = i.time
		q.p.phase = .Denied
	case .clock:
		if !q.p.held || i.time >= q.p.now {return fail(s, "last.clock", "held with regressed clock", i)}
		// The policy has a sampled time but no previous clock observation.
		// Preserve the production verdict here so an unsupported cut diverges.
		result, _, ok := decide(s, q, i, q.ticket, q.argv)
		if !ok {return false}
		actual.result = result
	case .release:
		if !q.p.held || i.time != q.p.now {return fail(s, "last.release", "held at current time", i)}
		if flock(i32(q.f.parent_fd), 8) != 0 {
			return fail(s, "custody.release", "released run lock", posix.errno())
		}
		actual.result, q.p.phase = .Released, .Done
	}
	q.last = actual
	return true
}
