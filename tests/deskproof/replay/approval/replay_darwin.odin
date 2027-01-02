#+build darwin
package approval

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import link "../../transport/link"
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
	history: History,
	dispatched: bool,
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
	old_current := file_id(f.root_fd, "Noko.app")
	old_previous := file_id(f.root_fd, ".delivery-previous")
	r := interrupt_upgrade(s, f, a.state, target, 9) or_return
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

// Build the interrupted preimage by cancelling an ordinary install after its
// swap. The retained receipt and the saved journal must describe the same cut.
@(private)
interrupt_upgrade :: proc(s: Site, f: ^Fixture, state: dd.State, target: dd.Bundle_Pin, serial: u64) -> (dd.Request, bool) {
	old_current := file_id(f.root_fd, "Noko.app")
	old_previous := file_id(f.root_fd, ".delivery-previous")
	f.stop_from = old_current
	cut, ok := seed_install(s, f, state, target, serial)
	f.stop_from = {}
	if !ok ||
	   !same(s, "cut.primary", dd.Error.Cancelled, cut.primary) ||
	   !same(s, "cut.publication", dd.Publication.Recovery_Required, cut.publication) ||
	   !same(s, "cut.receipt", state, cut.state) ||
	   !same(s, "cut.transaction", tag_id(serial), cut.transaction) ||
	   !same(s, "cut.candidate", old_current, file_id(f.root_fd, ".delivery-candidate")) ||
	   !same(s, "cut.retiredPrevious", old_previous, file_id(f.root_fd, ".delivery-retired-previous")) {
		return {}, false
	}
	return {verb = .Recover, expect = state, transaction = cut.transaction}, true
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
	case .exact, .conflict, .positive, .negative, .lost, .regressed, .peer, .wire:
	}
}

@(private)
decide :: proc(s: Site, q: ^Session, i: Input, g: dd.Grant, argv: u64) -> (result_out: Result, binding_out: Binding, success: bool) {
	r, candidate, snapshot, arg_tag := q.request, g, q.snapshot, argv
	alter(&r, &candidate, &snapshot, i.fault, &arg_tag)
	b := project_grant(q, candidate, arg_tag)
	if q.history == .Reviewed && (i.fault == .fenced || i.fault == .aliased) {
		return .Invalid, b, fail(s, "acquire.layout", "installer observation of the exact physical preimage",
			"external fixture can only edit the abstract Snapshot for this layout")
	}
	if i.fault == .conflict && (i.op == .acquire || (i.op == .consume && !q.p.spent)) {
		result := conflict_probe(s, q) or_return
		return result, b, true
	}
	if i.fault == .interrupted && snapshot.journal == {} {
		recovery := interrupt_upgrade(s, q.f, q.request.expect, pin(3), 10) or_return
		_, _, ok := native_preview(s, q.f, recovery)
		if !ok {return .Invalid, b, false}
		snapshot = q.f.snapshot
		if !same(s, "interrupted.journal.transaction", recovery.transaction, snapshot.journal.transaction) ||
		   !check_records(s, snapshot) {return .Invalid, b, false}
		q.snapshot = snapshot
	}
	snapshot.now = i.time
	step, d := dd.decide(r, snapshot, candidate)
	if i.fault == .argv {
		return .Invalid, b, fail(s, "last.result", "launcher argv rejection before installer acquisition",
			fmt.tprintf("installer policy=%v with no argv input", result_of(d, step)))
	}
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
		if d != .Allow && i.fault != .fenced && i.fault != .aliased {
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
	before := install_image(s, q.f) or_return
	q.f.incompatible = i.fault == .incompatible
	q.f.refuse_consume = true
	count, leases := q.f.consumes, q.f.acquires
	out := local.apply(&q.f.root, &q.f.workspace, r, &g)
	q.f.incompatible = false
	q.f.refuse_consume = false
	after := install_image(s, q.f) or_return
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
		same(s, "refusal.remaining", occupied(&before), out.remaining) &&
		same(s, "refusal.physicalImage", true, before == after) &&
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
	image, first: Install_Image,
	grant: dd.Grant,
	samples: [3]u64,
	started, consume_returned: u64,
	cuts: int,
	effect, observed_effect: bool,
	failed: bool,
}

@(private)
observe_consume :: proc(a: ^Attempt, grant: dd.Grant) -> dd.Error {
	q := a.q
	s := a.site
	install_held, inspected := held(s, q.f.root_fd)
	now := clock_ns(4)
	if !inspected || !same(s, "consume.grant", true, a.grant == grant) ||
	   !same(s, "consume.clockCuts", 2, a.cuts) ||
	   !same(s, "consume.clock", true, a.samples[1] <= now && now < grant.deadline) ||
	   !same(s, "consume.custody", true, q.f.lease) ||
	   !same(s, "consume.installLock", true, install_held) {
		a.failed = true
		return .Authority
	}
	q.p.spent = q.f.last_nonce == grant.nonce
	q.p.attempts += 1
	q.p.accepted_at = q.last.input.time
	q.p.phase = .Attempt
	q.last.result = .Attempted
	for {
		s.step = a.next
		image, observed := install_image(s, q.f)
		if !observed || !same(s, "consume.pending.physicalImage", true, a.image == image) ||
		   !compare_row(s, q, a.rows[a.next]) {
			a.failed = true
			return .Authority
		}
		a.next += 1
		if a.next == len(a.rows) || a.rows[a.next].last.input.op == .release {return .Authority}
		s.step = a.next
		i := a.rows[a.next].last.input
		if !advance(s, q, a.rows[a.next]) {
			a.failed = true
			return .Authority
		}
		if i.op == .effect {
			a.effect = true
			if q.last.result != .Allow do return .Authority
			a.consume_returned = clock_ns(4)
			return .None
		}
	}
}

@(private)
apply_attempt :: proc(site: Site, q: ^Session, rows: []Row, next: ^int) -> bool {
	s := site
	g := q.ticket
	g.deadline = live_deadline()
	image := install_image(s, q.f) or_return
	a := Attempt{
		q = q, rows = rows, next = s.step, site = s, before = inventory(q.f),
		grant = g, image = image, started = clock_ns(4),
	}
	// lifetime: apply calls consume synchronously while the attempt and rows
	// are alive at fixed addresses. The fixture drops the borrow immediately.
	q.f.attempt = &a
	count, leases := q.f.consumes, q.f.acquires
	out := local.apply(&q.f.root, &q.f.workspace, q.request, &g)
	q.f.attempt = nil
	if !same(s, "consume.cleanup", dd.Error.None, out.cleanup) ||
	   !same(s, "consume.count", count + 1, q.f.consumes) ||
	   !same(s, "consume.nonce", true, g.nonce == q.f.last_nonce) ||
	   !same(s, "consume.acquireCount", leases + 1, q.f.acquires) ||
	   !same(s, "consume.releaseCount", q.f.acquires, q.f.releases) {return false}
	next^ = a.next
	if a.effect {s.step = a.next}
	after := inventory(q.f)
	if a.failed || !a.effect || q.last.result != .Allow {
		refused_image := install_image(s, q.f) or_return
		if !same(s, "consume.refusal", dd.Error.Authority, out.primary) ||
		   !same(s, "consume.refused.physicalImage", true, a.image == refused_image) ||
		   !same(s, "consume.refused.remaining", occupied(&a.image), out.remaining) ||
		   !same(s, "consume.refused.transaction", q.snapshot.journal.transaction, out.transaction) ||
		   !same(s, "consume.refused.publication", dd.Publication.Recovery_Required if q.snapshot.journal != {} else dd.Publication.Unchanged, out.publication) ||
		   !same(s, "consume.refused.receipt", q.request.expect, out.state) ||
		   !same(s, "consume.refused.decision", dd.Decision.Unauthorized, out.decision) {return false}
		if a.failed || !same(s, "consume.refused.clockCuts", 2, a.cuts) {return false}
		if a.effect {
			return fail(s, "effect.revalidation", "native first-effect authorization in the attempted install",
				"consume callback returned Authority before the installer reached that cut")
		}
		return true
	}
	if !same(s, "effect.observedWhileHeld", true, a.observed_effect) ||
	   !same(s, "effect.clockCuts", 3, a.cuts) {return false}
	if q.history == .Reviewed {
		// The reviewed effect row increments its inode counter at the same
		// cut as the durable intent. Compare the actual first effect here,
		// before any later successful publication can be used as evidence.
		changed := a.first.slots != a.image.slots
		if !same(s, "effect.first.inodeChanges", rows[s.step].state.inode_changes, u64(changed)) do return false
		return fail(s, "effect.first.projection", "complete first-effect row and ordered publication observations",
			"no reviewed projection for the first native action of this recovery schedule")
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
	q.p.accepted_at = q.last.input.time
	q.p.inode_changes += 1
	q.last.publication = out.publication
	q.p.approved_recovery = q.verb == .Recover && out.state.current == q.request.expect.current
	next^ += 1
	return compare_row(s, q, rows[s.step])
}

@(private)
replay :: proc(path: string, rows: []Row, history: History) -> bool {
	f: Fixture
	s := Site{path, 0}
	if !fixture_open(s, &f) {
		_ = fixture_close(s, &f)
		return false
	}
	context.user_ptr = &f
	q := Session{f = &f, history = history, p = {review = BASE, grant = BASE, physical = rows[0].state.physical}}
	ok := replay_steps(path, rows, &q)
	cleaned := fixture_close(s, &f)
	return ok && cleaned
}

@(private)
replay_steps :: proc(path: string, rows: []Row, q: ^Session) -> bool {
	for n := 0; n < len(rows); {
		s := Site{path, n}
		i := rows[n].last.input
		if !advance(s, q, rows[n]) {return false}
		if q.dispatched && i.op == .consume && q.last.result == .Allow {
			if !apply_attempt(s, q, rows, &n) {return false}
			continue
		}
		if !compare_row(s, q, rows[n]) {return false}
		n += 1
	}
	return true
}

@(private)
advance :: proc(s: Site, q: ^Session, row: Row) -> bool {
	// Historical traces lack the discriminator. Done enables only stutter
	// there. Reviewed traces also enable outerRelease from Done.
	q.dispatched = q.p.phase != .Done if q.history == .Historical else row.dispatched
	if q.dispatched {return dispatch(s, q, row.last.input)}
	return q.p.phase == .Done || fail(s, "dispatched", "stutter only after Done", q.p.phase)
}

@(private)
compare_row :: proc(s: Site, q: ^Session, row: Row) -> bool {
	locked := held(s, q.f.parent_fd) or_return
	if q.p.physical {
		if !same(s, "outer.lock", q.p.outer, locked) {return false}
	} else {
		q.p.held = locked
	}
	if !same(s, "last.input", row.last.input, q.last.input) ||
	   !same(s, "last.result", row.last.result, q.last.result) ||
	   !compare_binding(s, "last.grant", row.last.grant, q.last.grant) ||
	   !compare_binding(s, "s.grant", row.state.grant, q.p.grant) ||
	   !compare_binding(s, "s.review", row.state.review, q.p.review) ||
	   !same(s, "s.phase", row.state.phase, q.p.phase) ||
	   !same(s, "s.layout", row.state.layout, q.p.layout) ||
	   !same(s, "s.now", row.state.now, q.p.now) ||
	   !same(s, "s.held", row.state.held, q.p.held) ||
	   !same(s, "s.spent", row.state.spent, q.p.spent) ||
	   !same(s, "s.reply", row.state.reply, q.p.reply) ||
	   !same(s, "s.lost", row.state.lost, q.p.lost) ||
	   !same(s, "s.effects", row.state.effects, q.p.effects) ||
	   !same(s, "s.approvedRecovery", row.state.approved_recovery, q.p.approved_recovery) {return false}
	if q.history == .Historical {return true}
	return compare_reviewed(s, row, q)
}

@(private)
compare_reviewed :: proc(s: Site, row: Row, q: ^Session) -> bool {
	want, got := row.state, q.p
	return same(s, "dispatched", row.dispatched, q.dispatched) &&
		same(s, "last.actor", row.last.actor, q.last.actor) &&
		same(s, "last.primary", row.last.primary, q.last.primary) &&
		same(s, "last.cleanup", row.last.cleanup, q.last.cleanup) &&
		same(s, "last.publication", row.last.publication, q.last.publication) &&
		same(s, "s.physical", want.physical, got.physical) &&
		same(s, "s.outer", want.outer, got.outer) &&
		same(s, "s.checked", want.checked, got.checked) &&
		same(s, "s.acceptedAt", want.accepted_at, got.accepted_at) &&
		same(s, "s.snapshotAt", want.snapshot_at, got.snapshot_at) &&
		same(s, "s.grantAt", want.grant_at, got.grant_at) &&
		same(s, "s.attempts", want.attempts, got.attempts) &&
		same(s, "s.acquisitions", want.acquisitions, got.acquisitions) &&
		same(s, "s.releases", want.releases, got.releases) &&
		same(s, "s.journal", want.journal, got.journal) &&
		same(s, "s.receipt", want.receipt, got.receipt) &&
		same(s, "s.inodeChanges", want.inode_changes, got.inode_changes)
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
	actual := Event{input = i, grant = q.p.grant, publication = .Unchanged}
	phase := q.p.phase
	if i.op != .clock && !q.p.physical && i.time < q.p.now {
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
	case .outerAcquire, .outerRelease:
		releasing := i.op == .outerRelease
		if !q.p.physical || q.p.outer != releasing || q.p.held || i.time != q.p.now ||
		   phase != (.Done if releasing else .Preview) {
			return fail(s, "outer.action", "physical outer lease transition", i)
		}
		if flock(i32(q.f.parent_fd), 8 if releasing else 2 | 4) != 0 {
			return fail(s, "outer.flock", "successful outer lease transition", posix.errno())
		}
		q.p.outer = !releasing
		actual.result = .Released if releasing else .Held
		if !releasing {actual.grant = q.p.review}
	case .validateWire:
		return fail(s, "wire.validation", "launcher ticket predicate with actual ordered argv",
			"read_ticket is private to the delivery command")
	case .sampleGrant:
		return fail(s, "grant.sample", "actual installer grant sample under custody",
			"install_grant_matches is private and does not expose its raw sample")
	case .acquireConflict, .consumeConflict:
		return fail(s, "competitor.custody", "competing apply inside the same held installer lease",
			"public apply acquires and releases in one call")
	case .publishReceipt:
		return fail(s, "receipt.publication", "receipt cut of the same installer invocation",
			"public apply returns after publication and cleanup")
	case .acquire:
		if q.p.physical {
			return fail(s, "installer.acquire", "installer lease after native wire validation", "wire validation unavailable")
		}
		if phase != .Preview {return fail(s, "last.acquire", Phase.Preview, phase)}
		if i.fault != .conflict && flock(i32(q.f.parent_fd), 2 | 4) != 0 {
			return fail(s, "custody.acquire", "exclusive run lock", posix.errno())
		}
		result, submitted, ok := decide(s, q, i, q.ticket, q.argv)
		if !ok {return false}
		actual.result, actual.grant = result, submitted
		q.p.grant, q.p.layout, q.p.now = submitted, i.fault, i.time
		if i.fault != .conflict {
			q.p.acquisitions += 1
			q.p.snapshot_at = i.time
		}
		if result == .Allow || result == .Complete {q.p.accepted_at = i.time}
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
		if q.p.reply {q.p.accepted_at = i.time}
		if !q.p.reply {actual.primary = .Authority}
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
		q.p.releases += 1
	}
	q.last = actual
	return true
}

@(private)
check_bound_trace :: proc(path: string, allocator: mem.Allocator) -> bool {
	s := Site{path, 0}
	id, id_err := link.launch_identity()
	result := false
	if id_err == .None {
		result = bound_history(s, id, allocator)
	} else {
		_ = fail(s, "launch.identity", link.Error.None, id_err)
	}
	return same(s, "launch.close", POSIX_OK, posix.close(link.RECORD_FD)) && result
}

@(private)
bound_history :: proc(s: Site, selected: link.Identity, allocator: mem.Allocator) -> bool {
	data, err := read_bound_trace(s.path, allocator)
	if err != .None do return fail(s, "trace.read", link.Error.None, err)
	defer delete(data, allocator)
	rows, history, ok := decode_rows(s.path, data, allocator)
	if !ok do return false
	defer delete(rows, allocator)
	if history != .Reviewed || u64(len(rows)) > u64(max(u32)) {
		return fail(s, "trace.schema", History.Reviewed, history)
	}
	start := link.Start.Physical if rows[0].state.physical else link.Start.Init
	init := Row{
		last = {input = {op = .init}, grant = BASE, publication = .Unchanged},
		state = {review = BASE, grant = BASE, physical = start == .Physical},
		dispatched = true,
	}
	if !same(s, "trace.init", init, rows[0]) do return false
	plan, bind_err := link.bind(s.path, data, .Approval, .Current, start, u32(len(rows)))
	if bind_err != .None do return fail(s, "launch.bind", link.Error.None, bind_err)
	id, private_route, root, _, info_err := link.launch_info(&plan)
	if info_err != .None || id != selected do return fail(s, "launch.boundIdentity", true, false)
	if !private_route do return replay(s.path, rows, history)
	return run_bound_admission(s, &plan, id, &root, allocator)
}

@(private)
run_bound_admission :: proc(s: Site, plan: ^link.Plan, id: link.Identity, root: ^link.Path, allocator: mem.Allocator) -> bool {
	now, err := link.now_ms()
	if err != .None {
		_ = same(s, "launch.projectionClose", POSIX_OK, posix.close(link.PROJECTION_FD))
		return fail(s, "launch.clock", link.Error.None, err)
	}
	output := s.path[:strings.last_index_byte(s.path, '/')]
	logs: link.Diagnostic_Logs
	parent, log_err := link.create_diagnostics(&logs, output, now+link.STEP_MS)
	lease := Approval_Parent{dirs = {-1, -1, -1}, sockets = {-1, -1}}
	client: link.Client
	cut := link.First_Cut{row = 0, occurrence = 1, field = "launch.diagnostics"}
	err = log_err
	if err == .None {
		cut.field = "launch.approvalParent"
		err = open_approval_parent(&lease, &parent, root)
	}
	if err == .None {
		cut.field = "launch.companion"
		err = link.open(&client, plan, parent, allocator)
	}
	cleanup: [6]link.Error
	count := 0
	if !client.projection_consumed && posix.close(link.PROJECTION_FD) != .OK {
		cleanup[count] = .Close
		count += 1
	}
	close_approval_fd(&lease.sockets[1], &cleanup, &count)
	if err == .None do err = exchange_admission(&client, &lease, &cut)
	link.abort(&client)
	close_approval_fd(&lease.sockets[0], &cleanup, &count)
	for &fd in lease.dirs do close_approval_fd(&fd, &cleanup, &count)
	end, clock_err := link.now_ms()
	if clock_err != .None do return fail(s, cut.field, link.Error.None, err)
	report := link.finish_diagnostics(&logs, &client, id, output, end+link.STEP_MS, err, &cut, cleanup[:count])
	failure := fail(s, cut.field, "admitted production command session", cut.remoteError if err == .Remote else i64(err))
	if report != .None do _ = fail(s, "launch.report", link.Error.None, report)
	return failure
}

@(private)
exchange_admission :: proc(client: ^link.Client, parent: ^Approval_Parent, cut: ^link.First_Cut) -> link.Error {
	cut.field = "launch.admissionReply"
	now, err := link.now_ms()
	if err != .None do return err
	initial := [3]u8{1, 0, 0}
	reply, remote := link.exchange(client, 0, initial[:], now+link.STEP_MS)
	if remote != .Remote do return .Identity if remote == .None else remote
	if len(reply) != 50 do return .Frame
	cur := link.Cursor{data = reply, offset = 36}
	code := link.get_be(&cur, u16)
	cut.remoteError = link.get_i64(&cur)
	cleanup := link.get_be(&cur, u32)
	if !link.exact(&cur) do return .Frame
	switch code {
	case 1: cut.field = "launch.ticketPredicates"
	case 2: cut.field = "launch.commandArguments"
	case 3: cut.field = "launch.readTicket"
	case 4: cut.field = "launch.openSession.environment"
	case 5: cut.field = "launch.initialObservation"
	case: return .Frame
	}
	if cleanup != 0 {
		fmt.eprintf("approval companion cleanup errors=%d\n", cleanup)
	}
	if parent.sent != len(parent.frame) {
		fmt.eprintf("approval partial launcher ticket bytes=%d\n", parent.sent)
	}
	return .Remote
}

@(private)
attempt_clock_veto :: proc(f: ^Fixture, cut: local.Install_Clock_Cut, g: dd.Grant, sample, after: u64) -> bool {
	a := f.attempt
	s := a.site
	index := a.cuts
	locked, verified := held(s, f.root_fd)
	image, read := install_image(s, f)
	if index >= len(a.samples) || cut != local.Install_Clock_Cut(index+1) ||
	   !verified || !locked || !read || image != a.image || !f.lease || a.q.f != f || g != a.grant ||
	   a.started == 0 || sample < a.started || sample > after || sample >= g.deadline ||
	   (index > 0 && sample < a.samples[index-1]) ||
	   (cut == .First_Enactment && (a.consume_returned == 0 || sample < a.consume_returned)) {
		a.failed = true
		return fail(s, "consume.clockObservation", "ordered live sample and unchanged custody", cut)
	}
	a.samples[index] = sample
	a.cuts += 1
	return true
}
