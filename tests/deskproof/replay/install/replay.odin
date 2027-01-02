package install

import "core:reflect"
import dd "../../../../odin/desktopdelivery"

@(private)
ROOT :: dd.Root_ID{17, 100}
@(private)
OTHER_ROOT :: dd.Root_ID{17, 200}
@(private)
PRIOR :: dd.ID{0 = 1}
@(private)
TRANSACTION :: dd.ID{0 = 2}
@(private)
PRIOR_REVIEW :: dd.Digest{0 = 1}
@(private)
FOREIGN_REVIEW :: dd.Digest{0 = 9}

@(private)
tree :: proc(id, pin: u64) -> (t: dd.Tree) {
	if id != 0 do t.id = {ROOT.device, ROOT.inode + id}
	if pin != 0 do t.pin = {{0 = u8(pin)}, {0 = u8(pin)}}
	return
}

@(private)
A :: dd.Tree{{17, 101}, {{0 = 11}, {0 = 11}}}
@(private)
B :: dd.Tree{{17, 102}, {{0 = 12}, {0 = 12}}}
@(private)
C :: dd.Tree{{17, 103}, {{0 = 13}, {0 = 13}}}
@(private)
X :: dd.Tree{{17, 104}, {{0 = 14}, {0 = 14}}}

@(private)
fresh_snapshot :: proc() -> dd.Snapshot {
	return {state = {root = ROOT}, caller = {0 = 7}, run = {0 = 8},
	        custody = true, profile_compatible = true, now = 10}
}

@(private)
initial_observation :: proc() -> Observation {return {root = 1}}

@(private)
Replay :: struct {
	disk: dd.Snapshot,
	kind: Kind,
	seq, sequence_offset: u64,
	mode: Mode,
	due: u64,
	origin: Observation,
	undo_crash, entered_swap, partial_commit, repeated: bool,
	forward_request, request: dd.Request,
	forward_grant, grant: dd.Grant,
	plan: dd.Step,
	cursor: int,
	last_begin: Event,
}

@(private)
project :: proc(r: ^Replay, s: ^dd.Snapshot, fault := u64(0)) -> Observation {
	o := Observation{
		trees = s.slots, cleanup = s.journal.cleanup_started,
		sequence = s.state.sequence - r.sequence_offset,
		root = 1 if s.state.root == ROOT else 2,
		incomplete = s.incomplete_candidate,
	}
	for slot in s.partial_cleanup do o.partial = slot
	if s.journal.transaction != {} do o.journal = u64(s.journal.transaction[0])
	// First-install boundary fixtures at nonzero sequence carry a native
	// receipt from a synthetic prior uninstall. The model omits that history.
	if s.receipt_transaction == TRANSACTION {
		o.receipt = 2
		if s.receipt_review == r.forward_request.review do o.review = 2
	} else if r.kind != .First && s.receipt_transaction == PRIOR {
		o.receipt = 1
		if s.receipt_review == PRIOR_REVIEW do o.review = 1
	}
	if s.receipt_review == FOREIGN_REVIEW && fault == 4 do o.review = 9
	return o
}

@(private)
compare_row :: proc(site: Site, e: Event, v: View, actual: Event, r: ^Replay) -> bool {
	return same(site, "last.op", e.op, actual.op) &&
	       same(site, "last.input", e.input, actual.input) &&
	       same(site, "last.status", e.status, actual.status) &&
	       same(site, "last.effect.effect", e.effect.effect, actual.effect.effect) &&
	       same(site, "last.effect.src", e.effect.src, actual.effect.src) &&
	       same(site, "last.effect.dst", e.effect.dst, actual.effect.dst) &&
	       compare_observation(site, "last.observed", e.observed, actual.observed) &&
	       same(site, "s.kind", v.kind, r.kind) &&
	       same(site, "s.seq", v.seq, r.seq) &&
	       compare_observation(site, "s.disk", v.disk, project(r, &r.disk)) &&
	       compare_observation(site, "s.origin", v.origin, r.origin) &&
	       same(site, "s.mode", v.mode, r.mode) &&
	       same(site, "s.due", v.due, r.due) &&
	       same(site, "s.undoCrash", v.undo_crash, r.undo_crash) &&
	       same(site, "s.enteredSwap", v.entered_swap, r.entered_swap) &&
	       same(site, "s.partialCommit", v.partial_commit, r.partial_commit) &&
	       same(site, "s.repeated", v.repeated, r.repeated)
}

@(private)
make_grant :: proc(s: dd.Snapshot, r: dd.Request, nonce: u8) -> dd.Grant {
	return {
		caller = s.caller, run = s.run, nonce = {0 = nonce}, root = s.state.root,
		verb = r.verb, sequence = r.expect.sequence, source = r.expect.current,
		desired = r.expect.current if r.verb == .Recover else r.bundle,
		transaction = TRANSACTION, review = r.review, deadline = 20, verified = true,
	}
}

@(private)
begin :: proc(site: Site, r: ^Replay, kind: Kind, sequence: u64) -> (result: Status, success: bool) {
	if r.kind != .None || (sequence != 0 && sequence != 1 && sequence < max(u64) - 1) {
		return {}, fail(site, "begin", "first operation and bounded sequence", sequence)
	}
	current := A if kind != .First else dd.Tree{}
	previous := B if kind == .Upgrade || kind == .Rollback || kind == .Uninstall else dd.Tree{}
	// Native state zero is reserved for a vacant, never-used root. Represent
	// the occupied logical zero by native one, preserving the exact +1 delta.
	r.sequence_offset = 1 if sequence == 0 && current != {} else 0
	r.seq, r.kind = sequence, kind
	r.disk.state = {ROOT, sequence + r.sequence_offset, current.pin, previous.pin}
	r.disk.slots[.Current], r.disk.slots[.Previous] = current, previous
	r.disk.receipt_current, r.disk.receipt_previous = current.id, previous.id
	if r.disk.state.sequence != 0 do r.disk.receipt_transaction, r.disk.receipt_review = PRIOR, PRIOR_REVIEW
	request := dd.Request{expect = r.disk.state}
	switch kind {
	case .First, .Upgrade, .UpgradeSingle: request.verb, request.bundle = .Install, C.pin
	case .Rollback: request.verb, request.bundle = .Rollback, B.pin
	case .Uninstall, .UninstallSingle: request.verb = .Uninstall
	case .None: return {}, fail(site, "begin.kind", "install operation", kind)
	}
	p, decision := dd.decide(request, r.disk, {})
	if decision == .Malformed {
		r.mode = .Malformed
		return .Malformed, same(site, "malformed.step", dd.Step{}, p)
	}
	if !same(site, "begin.decision", dd.Decision.Allow, decision) ||
	   !same(site, "begin.transaction", dd.ID{}, p.transaction) { return {}, false }
	request.review = p.review
	grant := make_grant(r.disk, request, 3)
	if !validate_preview(site, r.disk, request, grant, p) do return {}, false
	r.forward_request, r.request = request, request
	r.forward_grant, r.grant = grant, grant
	r.plan = p
	r.mode = .Forward
	return .Preview, true
}

@(private)
effect_of :: proc(c: dd.Change) -> Effect {return {c.effect, c.source, c.destination}}

@(private)
planned_step :: proc(site: Site, s: dd.Snapshot, request: dd.Request, grant: dd.Grant,
                     plan: dd.Step, cursor: int) -> (result: dd.Step, success: bool) {
	step, decision := dd.decide(request, s, grant)
	if !same(site, "cut.decision", dd.Decision.Allow, decision) do return {}, false
	if cursor == plan.preview_count {
		review := request.review if request.verb != .Recover else dd.Digest{}
		end := dd.Step{change = {effect = .Complete}, review = review,
		               transaction = grant.transaction, next_state = s.state, resolution = s.resolution}
		return step, same(site, "cut.complete", end, step)
	}
	expected := plan.preview[cursor]
	// A forward preview can bind the incoming pin before the copy has
	// acquired its inode. Match that inode to the independently observed copy.
	if request.verb == .Install && s.journal.candidate.id != {} {
		if expected.before_source == (dd.Tree{pin = C.pin}) do expected.before_source = C
		if expected.before_destination == (dd.Tree{pin = C.pin}) do expected.before_destination = C
	}
	if !same(site, "cut.preview.change", expected, step.change) ||
	   !same(site, "cut.transaction", grant.transaction, step.transaction) ||
	   !same(site, "cut.review", request.review, step.review) { return {}, false }
	return step, true
}

@(private)
validate_preview :: proc(site: Site, s: dd.Snapshot, request: dd.Request, grant: dd.Grant, preview: dd.Step) -> bool {
	if !same(site, "preview.effect", dd.Change{effect = .Preview}, preview.change) ||
	   !same(site, "preview.empty.payload", dd.Step{}, dd.Step{
			next_state = preview.next_state, next_current = preview.next_current,
			next_previous = preview.next_previous, intent = preview.intent, resolution = preview.resolution,
	   }) { return false }
	if preview.review == {} || preview.preview_count < 1 || preview.preview_count > dd.MAX_CHANGES {
		return fail(site, "preview.count/review", "1..MAX_CHANGES and nonzero review", preview)
	}
	for i in preview.preview_count ..< dd.MAX_CHANGES {
		if !same(site, "preview.padding", dd.Change{}, preview.preview[i]) do return false
	}
	read_only := request
	read_only.review = {}
	again, decision := dd.decide(read_only, s, {})
	if !same(site, "preview.repeat.decision", dd.Decision.Allow, decision) ||
	   !same(site, "preview.repeat.step", preview, again) { return false }
	refused, unapproved := dd.decide(request, s, {})
	if !same(site, "preview.unapproved.decision", dd.Decision.Unauthorized, unapproved) ||
	   !same(site, "preview.unapproved.step", dd.Step{}, refused) { return false }
	probe := s
	for i in 0 ..< preview.preview_count {
		step := planned_step(site, probe, request, grant, preview, i) or_return
		if !apply_cut(site, &probe, request, grant, step) do return false
	}
	_, ok := planned_step(site, probe, request, grant, preview, preview.preview_count)
	return ok
}

// The observation seam enacts one native instruction on synthetic disk
// objects. It owns no schedule and checks the instruction's complete preimage.
@(private)
apply_cut :: proc(site: Site, s: ^dd.Snapshot, request: dd.Request, grant: dd.Grant, step: dd.Step) -> bool {
	ch := step.change
	src := s.slots[ch.source]
	if ch.effect == .Copy_Candidate do src = s.journal.candidate
	if !same(site, "change.before_source", src, ch.before_source) ||
	   !same(site, "change.before_destination", s.slots[ch.destination], ch.before_destination) { return false }
	intent := s.journal
	if ch.effect == .Start_Cleanup do intent.cleanup_started += {ch.source}
	if ch.effect == .Write_Intent {
		candidate := dd.Tree{pin = request.bundle} if request.verb == .Install else dd.Tree{}
		intent = {transaction = grant.transaction, verb = request.verb, before = s.state,
		          prior_transaction = s.receipt_transaction, prior_review = s.receipt_review,
		          old_current = s.slots[.Current], old_previous = s.slots[.Previous],
		          candidate = candidate, review = request.review,
		          profile_compatible = request.verb == .Install && s.state.current != {}}
	}
	if !same(site, "effect.intent", intent, step.intent) do return false
	next := dd.State{}
	current, previous: dd.Root_ID
	if ch.effect == .Publish_Receipt {
		if s.state.sequence == max(u64) do return fail(site, "receipt.sequence", "incrementable", s.state.sequence)
		a, b := s.slots[.Current], s.slots[.Previous]
		next = {s.state.root, s.state.sequence + 1, a.pin, b.pin}
		current, previous = a.id, b.id
	}
	resolution := dd.Resolution{}
	if ch.effect == .Clear_Intent && request.verb == .Recover {
		resolution = {grant.transaction, request.review, s.state.sequence, s.receipt_transaction == grant.transaction}
	}
	if !same(site, "effect.next_state", next, step.next_state) ||
	   !same(site, "effect.next_current", current, step.next_current) ||
	   !same(site, "effect.next_previous", previous, step.next_previous) ||
	   !same(site, "effect.resolution", resolution, step.resolution) { return false }

	#partial switch ch.effect {
	case .Write_Intent:
		s.journal, s.active_transaction = step.intent, step.transaction
	case .Copy_Candidate:
		if !same(site, "copy.pin", C.pin, src.pin) || !same(site, "copy.id", dd.Root_ID{}, src.id) do return false
		s.journal.candidate, s.slots[.Candidate] = C, C
	case .Move_Exclusive, .Swap:
		if ch.effect == .Move_Exclusive && !same(site, "exclusive.destination", dd.Tree{}, ch.before_destination) do return false
		s.slots[ch.source], s.slots[ch.destination] = s.slots[ch.destination], s.slots[ch.source]
	case .Publish_Receipt:
		s.state, s.receipt_current, s.receipt_previous = step.next_state, step.next_current, step.next_previous
		s.receipt_transaction, s.receipt_review, s.resolution = step.transaction, s.journal.review, {}
	case .Start_Cleanup:
		s.journal = step.intent
	case .Remove_Tree:
		if ch.source < .Candidate || ch.source not_in s.journal.cleanup_started {
			return fail(site, "remove.source", "authorized cleanup slot", ch.source)
		}
		s.slots[ch.source] = {}
		s.partial_cleanup -= {ch.source}
		if ch.source == .Candidate do s.incomplete_candidate = false
	case .Clear_Intent:
		s.journal, s.active_transaction, s.recovery_start = {}, {}, {}
		s.resolution = step.resolution
	case:
		return fail(site, "cut.effect", "native mutating effect", ch.effect)
	}
	return true
}

@(private)
capture :: proc(site: Site, s: dd.Snapshot) -> (result: dd.Recovery_Start, success: bool) {
	start := dd.capture_recovery(s)
	return start, same(site, "recovery.capture", dd.Recovery_Start{
		transaction = s.journal.transaction, slots = s.slots,
		cleanup_started = s.journal.cleanup_started, partial_cleanup = s.partial_cleanup,
		incomplete_candidate = s.incomplete_candidate,
	}, start)
}

@(private)
recover_preview :: proc(site: Site, r: ^Replay, fault: u64, complete: bool) -> (result: Event, success: bool) {
	e := Event{op = "preview", input = fault, observed = initial_observation()}
	if complete do e.op = "complete"
	s := r.disk
	switch fault {
	case 0:
	case 1: s.state.root = OTHER_ROOT
	case 2: s.slots[.Current] = X
	case 3: s.partial_cleanup = {.Current}
	case 4: s.receipt_review = FOREIGN_REVIEW
	case 5: s.slots[.Current].pin = tree(0, 99).pin
	case: return {}, fail(site, "preview.input", "0..5", fault)
	}
	if !complete do e.observed = project(r, &s, fault)
	request := dd.Request{verb = .Recover, expect = r.disk.state, transaction = TRANSACTION}
	step, decision := dd.decide(request, s, {})
	has_transaction := s.journal != {} || s.resolution.transaction == TRANSACTION || s.receipt_transaction == TRANSACTION
	if s.journal == {} && (!has_transaction || fault == 4) {
		// A clean root with no transaction has no Recover acknowledgement.
		// Check the original reviewed operation instead: a prior receipt can
		// only admit its unchanged review; a committed receipt must read back
		// that exact review on the original, already-reviewed invocation.
		probe, reason := dd.decide(r.forward_request, s, r.forward_grant)
		step, decision = probe, reason
		if reason == .Allow && probe.change.effect == .Write_Intent && !has_transaction {
			if !same(site, "clean.original_intent", r.forward_request.review, probe.review) do return {}, false
			e.status = .Unchanged
		}
	}
	if decision != .Allow {
		if !same(site, "refusal.step", dd.Step{}, step) do return {}, false
		// Root and review are stale at the production request boundary.
		if decision == .Recovery_Required || (decision == .Stale && (fault == 1 || fault == 4)) {
			e.status = .Recovery_Required
			return e, true
		}
		return {}, fail(site, "recover.decision", "Allow, Recovery_Required or stale root/review", decision)
	}
	#partial switch step.change.effect {
	case .Preview:
		if complete do return {}, fail(site, "complete.effect", dd.Effect.Complete, step.change.effect)
		if !same(site, "recover.preview.transaction", TRANSACTION, step.transaction) do return {}, false
		start := capture(site, s) or_return
		s.recovery_start = start
		request.review = step.review
		grant := make_grant(s, request, 4)
		if !validate_preview(site, s, request, grant, step) do return {}, false
		r.disk.recovery_start = start
		r.request, r.grant, r.plan, r.cursor = request, grant, step, 0
		r.origin, r.mode, e.status = project(r, &s), .Recovery, .Recovery
		return e, true
	case .Complete:
		if !same(site, "complete.state", s.state, step.next_state) ||
		   !same(site, "complete.transaction", TRANSACTION, step.transaction) ||
		   !same(site, "complete.resolution", s.resolution, step.resolution) { return {}, false }
		e.status = .Committed if s.receipt_transaction == step.transaction else .Unchanged
	case .Write_Intent:
		if e.status != .Unchanged do return {}, fail(site, "preview.effect", "read-only result", step.change.effect)
	case:
		return {}, fail(site, "preview.effect", "Preview or Complete", step.change.effect)
	}
	r.repeated, r.mode = r.mode == .Done, .Done
	if complete do r.origin = initial_observation()
	return e, true
}

@(private)
drive :: proc(site: Site, r: ^Replay, op: string, input: u64) -> (result: Event, success: bool) {
	e := Event{op = op, observed = initial_observation()}
	if site.step == 0 {
		if !same(site, "init.op", "init", op) || !same(site, "init.input", u64(0), input) do return {}, false
		r.origin = initial_observation()
		return e, true
	}
	if r.mode == .Malformed {
		return r.last_begin, same(site, "malformed.stutter.op", r.last_begin.op, op) &&
		                     same(site, "malformed.stutter.input", r.last_begin.input, input)
	}
	switch op {
	case "First", "Upgrade", "UpgradeSingle", "Rollback", "Uninstall", "UninstallSingle":
		kind, _ := reflect.enum_from_name(Kind, op)
		status := begin(site, r, kind, input) or_return
		e.input, e.status = r.seq, status
		r.last_begin = e
	case "effect":
		if r.due != 0 || (r.mode != .Forward && r.mode != .Recovery) || r.cursor >= r.plan.preview_count {
			return {}, fail(site, "effect.position", "active cut with no pending sync", r.cursor)
		}
		if _, ok := capture(site, r.disk); !ok do return {}, false
		step := planned_step(site, r.disk, r.request, r.grant, r.plan, r.cursor) or_return
		if !apply_cut(site, &r.disk, r.request, r.grant, step) do return {}, false
		if _, ok := capture(site, r.disk); !ok do return {}, false
		if _, ok := planned_step(site, r.disk, r.request, r.grant, r.plan, r.cursor + 1); !ok do return {}, false
		r.entered_swap |= r.kind == .Upgrade && r.mode == .Forward && step.change.effect == .Swap
		e.input, e.effect, e.status = u64(r.cursor), effect_of(step.change), .Applied
		r.cursor += 1
		r.due = 1
	case "fileSync", "directorySync":
		stage := "fileSync" if r.due == 1 else "directorySync"
		if r.due == 0 do return {}, fail(site, "sync.due", "pending file or directory sync", r.due)
		if !same(site, "sync.op", stage, op) do return {}, false
		if _, ok := planned_step(site, r.disk, r.request, r.grant, r.plan, r.cursor); !ok do return {}, false
		e.input, e.status = r.due, .Synced
		r.due = 2 if r.due == 1 else 0
	case "crash", "partial", "incomplete":
		if r.mode != .Forward && r.mode != .Recovery do return {}, fail(site, "crash.mode", "active schedule", r.mode)
		step := planned_step(site, r.disk, r.request, r.grant, r.plan, r.cursor) or_return
		if step.change.effect != .Complete do e.effect = effect_of(step.change)
		committed := r.disk.receipt_transaction == TRANSACTION
		r.undo_crash |= r.mode == .Recovery && r.entered_swap && !committed && r.disk.slots[.Current] == A
		if op == "partial" {
			if !same(site, "partial.due", u64(0), r.due) ||
			   !same(site, "partial.effect", dd.Effect.Remove_Tree, step.change.effect) { return {}, false }
			r.disk.partial_cleanup = {step.change.source}
			r.partial_commit |= committed
		}
		if op == "incomplete" {
			if !same(site, "incomplete.due", u64(0), r.due) ||
			   !same(site, "incomplete.effect", dd.Effect.Copy_Candidate, step.change.effect) { return {}, false }
			r.disk.slots[.Candidate], r.disk.journal.candidate = C, C
			r.disk.incomplete_candidate = true
		}
		e.input, e.status = r.due, .Lost
		r.disk.active_transaction, r.disk.recovery_start = {}, {}
		if _, ok := capture(site, r.disk); !ok do return {}, false
		r.request, r.grant, r.plan, r.cursor = {}, {}, {}, 0
		r.due, r.mode, r.origin = 0, .Lost, initial_observation()
	case "preview", "complete":
		if r.due != 0 || (op == "complete" && (r.mode != .Recovery || r.disk.journal != {})) ||
		   (op == "preview" && r.mode != .Lost && r.mode != .Done &&
		    !(r.mode == .Forward && r.disk.journal == {} && r.disk.receipt_transaction == TRANSACTION)) {
			return {}, fail(site, "preview.mode/due", "eligible synchronized observation", r.mode)
		}
		return recover_preview(site, r, input if op == "preview" else 0, op == "complete")
	case:
		return {}, fail(site, "last.op", "install action", op)
	}
	return e, true
}
