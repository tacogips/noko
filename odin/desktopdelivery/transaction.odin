#+vet explicit-allocators
package desktopdelivery

import "core:mem"

@(private)
Layout :: struct {
	slots: [Slot]Tree,
	cleanup: bit_set[Slot],
	committed: bool,
}

@(private)
Schedule :: struct {
	count: int,
	positions: [MAX_CHANGES + 1]Layout,
	changes: [MAX_CHANGES]Change,
}

@(private)
valid_pin :: proc(pin: Bundle_Pin) -> bool {
	return pin == {} || (pin.generation != {} && pin.digest != {})
}

@(private)
valid_root :: proc(id: Root_ID) -> bool {
	return id.device != 0 && id.inode != 0
}

@(private)
valid_tree :: proc(tree: Tree, root: Root_ID) -> bool {
	return tree == {} ||
	       (tree.pin != {} && valid_pin(tree.pin) && tree.id.inode != 0 &&
	        tree.id.device == root.device && tree.id != root)
}

@(private)
valid_state :: proc(state: State) -> bool {
	return valid_root(state.root) && valid_pin(state.current) && valid_pin(state.previous) &&
	       (state.previous == {} || (state.current != {} && state.current.generation != state.previous.generation)) &&
	       (state.sequence != 0 || state.current == {})
}

@(private)
request_valid :: proc(request: Request) -> bool {
	if !valid_state(request.expect) || request.build != {} || request.build_request != {} ||
	   request.signing_file != "" || request.dry_run || !valid_pin(request.bundle) {
		return false
	}
	#partial switch request.verb {
	case .Install, .Rollback:
		return request.bundle != {} && request.transaction == {}
	case .Uninstall:
		return request.bundle == {} && request.transaction == {}
	case .Recover:
		return request.bundle == {} && request.transaction != {}
	case:
		return false
	}
}

@(private)
observations_valid :: proc(s: ^Snapshot) -> bool {
	if s.fenced || !valid_state(s.state) || s.slots[.None] != {} ||
	   s.partial_cleanup - {.Candidate, .Retired_Current, .Retired_Previous} != {} {
		return false
	}
	for slot in Slot {
		tree := s.slots[slot]
		if !valid_tree(tree, s.state.root) do return false
		if tree == {} {
			if slot in s.partial_cleanup do return false
			continue
		}
		for other in Slot {
			if int(other) < int(slot) && s.slots[other].id == tree.id do return false
		}
	}
	if s.incomplete_candidate && s.slots[.Candidate] == {} do return false
	return receipt_valid({
		state = s.state, current = s.receipt_current, previous = s.receipt_previous,
		transaction = s.receipt_transaction, review = s.receipt_review, resolution = s.resolution,
	})
}

@(private)
old_layout :: proc(j: ^Journal) -> (layout: Layout) {
	layout.slots[.Current] = j.old_current
	layout.slots[.Previous] = j.old_previous
	return
}

@(private)
clean_matches_receipt :: proc(s: ^Snapshot) -> bool {
	layout: [Slot]Tree
	layout[.Current] = {s.receipt_current, s.state.current}
	layout[.Previous] = {s.receipt_previous, s.state.previous}
	return s.slots == layout && s.partial_cleanup == {} && !s.incomplete_candidate
}

@(private)
append_change :: proc(p: ^Schedule, effect: Effect, source, destination: Slot, incoming := Tree{}) {
	// The longest schedule has eight effects before the initial intent is counted.
	layout := p.positions[p.count]
	change := Change{effect = effect, source = source, destination = destination}
	change.before_source = layout.slots[source]
	change.before_destination = layout.slots[destination]
	switch effect {
	case .Copy_Candidate:
		change.before_source = incoming
		layout.slots[destination] = incoming
	case .Move_Exclusive:
		layout.slots[destination] = layout.slots[source]
		layout.slots[source] = {}
	case .Swap:
		layout.slots[destination], layout.slots[source] = layout.slots[source], layout.slots[destination]
	case .Publish_Receipt:
		layout.committed = true
	case .Start_Cleanup:
		layout.cleanup += {source}
	case .Remove_Tree:
		layout.slots[source] = {}
	case .Clear_Intent, .Write_Intent, .Invalid, .Preview, .Complete:
	}
	p.changes[p.count] = change
	p.count += 1
	p.positions[p.count] = layout
}

@(private)
append_cleanup :: proc(p: ^Schedule, slot: Slot) {
	layout := p.positions[p.count]
	if layout.slots[slot] == {} do return
	if slot not_in layout.cleanup do append_change(p, .Start_Cleanup, slot, .None)
	append_change(p, .Remove_Tree, slot, .None)
}

@(private)
forward :: proc(j: ^Journal) -> (p: Schedule) {
	p.positions[0] = old_layout(j)
	#partial switch j.verb {
	case .Install:
		append_change(&p, .Copy_Candidate, .None, .Candidate, j.candidate)
		if j.old_current == {} {
			append_change(&p, .Move_Exclusive, .Candidate, .Current)
		} else {
			if j.old_previous != {} do append_change(&p, .Move_Exclusive, .Previous, .Retired_Previous)
			append_change(&p, .Swap, .Candidate, .Current)
			append_change(&p, .Move_Exclusive, .Candidate, .Previous)
		}
	case .Rollback:
		append_change(&p, .Swap, .Previous, .Current)
	case .Uninstall:
		append_change(&p, .Move_Exclusive, .Current, .Retired_Current)
		if j.old_previous != {} do append_change(&p, .Move_Exclusive, .Previous, .Retired_Previous)
	case:
		return
	}
	append_change(&p, .Publish_Receipt, .None, .None)
	append_cleanup(&p, .Retired_Current)
	append_cleanup(&p, .Retired_Previous)
	append_change(&p, .Clear_Intent, .None, .None)
	return
}

@(private)
write_root :: proc(w: ^Writer, id: Root_ID) {
	write_uint(w, id.device)
	write_uint(w, id.inode)
}

@(private)
write_pin :: proc(w: ^Writer, pin: Bundle_Pin) {
	pin := pin
	write_uint(w, u8(pin != {}))
	if pin == {} do return
	write_bytes(w, pin.generation[:])
	write_bytes(w, pin.digest[:])
}

@(private)
write_state :: proc(w: ^Writer, state: State) {
	write_root(w, state.root)
	write_uint(w, state.sequence)
	write_pin(w, state.current)
	write_pin(w, state.previous)
}

@(private)
write_tree :: proc(w: ^Writer, tree: Tree) {
	write_root(w, tree.id)
	write_pin(w, tree.pin)
}

@(private)
write_changes :: proc(w: ^Writer, p: ^Schedule) {
	write_uint(w, u32(p.count))
	for c in p.changes[:p.count] {
		write_uint(w, u8(c.effect))
		write_uint(w, u8(c.source))
		write_uint(w, u8(c.destination))
		write_tree(w, c.before_source)
		write_tree(w, c.before_destination)
	}
}

@(private)
review_operation :: proc(j: ^Journal) -> Digest {
	// The copy's local identity does not exist when it is reviewed. All
	// subsequent effects still bind to the desired pin and the durable ID
	// obtained at copy time. Existing objects bind both parts at preview.
	logical := j^
	logical.candidate.id = {}
	p := forward(&logical)
	w: Writer
	start_hash(&w)
	write_text(&w, "noko.desktop.operation.v1")
	write_uint(&w, u8(j.verb))
	write_state(&w, j.before)
	write_bytes(&w, j.prior_transaction[:])
	write_bytes(&w, j.prior_review[:])
	write_uint(&w, u8(j.profile_compatible))
	write_changes(&w, &p)
	digest, _ := finish_hash(&w)
	return digest
}

@(private)
journal_valid :: proc(j: ^Journal) -> bool {
	if j.transaction == {} || j.review == {} || !valid_state(j.before) ||
	   j.before.sequence == max(u64) ||
	   (j.before.sequence == 0 && (j.prior_transaction != {} || j.prior_review != {})) ||
	   (j.before.sequence != 0 && (j.prior_transaction == {} || j.prior_review == {})) ||
	   j.transaction == j.prior_transaction ||
	   j.old_current.pin != j.before.current || j.old_previous.pin != j.before.previous ||
	   !valid_tree(j.old_current, j.before.root) || !valid_tree(j.old_previous, j.before.root) ||
	   (j.old_current != {} && j.old_current.id == j.old_previous.id) ||
	   j.cleanup_started - {.Candidate, .Retired_Current, .Retired_Previous} != {} {
		return false
	}
	#partial switch j.verb {
	case .Install:
		if j.candidate.pin == {} || !valid_pin(j.candidate.pin) ||
		   j.candidate.pin.generation == j.before.current.generation ||
		   j.candidate.pin.generation == j.before.previous.generation ||
		   (j.old_current != {} && !j.profile_compatible) ||
		   .Retired_Current in j.cleanup_started {
			return false
		}
		if j.candidate.id != {} &&
		   (!valid_tree(j.candidate, j.before.root) ||
		    j.candidate.id == j.old_current.id || j.candidate.id == j.old_previous.id) {
			return false
		}
	case .Rollback, .Uninstall:
		if j.candidate != {} || j.old_current == {} || .Candidate in j.cleanup_started ||
		   (j.verb == .Rollback && (j.old_previous == {} || j.cleanup_started != {})) {
			return false
		}
	case:
		return false
	}
	return review_operation(j) == j.review
}

@(private)
grant_matches :: proc(g: Grant, s: ^Snapshot, verb: Verb, state: State,
                     desired: Bundle_Pin, transaction: ID, review: Digest) -> bool {
	return s.custody && s.caller != {} && s.run != {} && g.verified &&
	       g.caller == s.caller && g.run == s.run && g.nonce != {} &&
	       g.root == state.root && g.verb == verb && g.sequence == state.sequence &&
	       g.source == state.current && g.desired == desired && g.transaction == transaction &&
	       transaction != {} && g.review == review && s.now < g.deadline
}

@(private)
step_for :: proc(j: Journal, p: ^Schedule, i: int, review: Digest) -> (step: Step) {
	step = {change = p.changes[i], transaction = j.transaction, review = review, intent = j}
	if step.change.effect == .Publish_Receipt {
		layout := p.positions[i + 1]
		current, previous := layout.slots[.Current], layout.slots[.Previous]
		step.next_state = {j.before.root, j.before.sequence + 1, current.pin, previous.pin}
		step.next_current, step.next_previous = current.id, previous.id
	}
	if step.change.effect == .Start_Cleanup do step.intent.cleanup_started += {step.change.source}
	return
}

@(private)
preview_for :: proc(p: ^Schedule, review: Digest, transaction: ID, write_intent := false) -> Step {
	step := Step{change = {effect = .Preview}, review = review, transaction = transaction}
	if write_intent {
		step.preview[0] = {effect = .Write_Intent}
		step.preview_count = 1
	}
	copy(step.preview[step.preview_count:], p.changes[:p.count])
	step.preview_count += p.count
	return step
}

@(private)
begin_operation :: proc(r: ^Request, s: ^Snapshot, g: Grant) -> (Step, Decision) {
	if !clean_matches_receipt(s) do return {}, .Recovery_Required
	if r.expect != s.state {
		// The just-completed invocation can read its existing acknowledgement.
		// Subsequent callers use recover with the receipt transaction ID.
		if s.receipt_review != {} && s.receipt_review == r.review &&
		   grant_matches(g, s, r.verb, r.expect, r.bundle, s.receipt_transaction, r.review) &&
		   r.expect.sequence < max(u64) && s.state.sequence == r.expect.sequence + 1 &&
		   s.state.root == r.expect.root {
			return {change = {effect = .Complete}, transaction = s.receipt_transaction, review = r.review, next_state = s.state}, .Allow
		}
		return {}, .Stale
	}
	if s.state.sequence == max(u64) do return {}, .Malformed
	j := Journal{
		verb = r.verb, before = s.state, prior_transaction = s.receipt_transaction,
		prior_review = s.receipt_review, old_current = s.slots[.Current], old_previous = s.slots[.Previous],
	}
	#partial switch r.verb {
	case .Install:
		if r.bundle.generation == s.state.current.generation || r.bundle.generation == s.state.previous.generation {
			return {}, .Mismatch
		}
		if j.old_current != {} && !s.profile_compatible do return {}, .Unauthorized
		j.profile_compatible = j.old_current != {}
		j.candidate.pin = r.bundle
	case .Rollback:
		if r.bundle != s.state.previous do return {}, .Mismatch
	case .Uninstall:
		if s.state.current == {} do return {}, .Mismatch
	case:
		return {}, .Malformed
	}
	j.review = review_operation(&j)
	if r.review == {} {
		p := forward(&j)
		return preview_for(&p, j.review, {}, true), .Allow
	}
	if r.review != j.review do return {}, .Stale
	if !grant_matches(g, s, r.verb, s.state, r.bundle, g.transaction, j.review) ||
	   s.active_transaction != {} || s.recovery_start != {} ||
	   g.transaction == s.receipt_transaction {
		return {}, .Unauthorized
	}
	j.transaction = g.transaction
	return {change = {effect = .Write_Intent}, transaction = j.transaction, review = j.review, intent = j}, .Allow
}

@(private)
receipt_phase :: proc(j: ^Journal, s: ^Snapshot, p: ^Schedule) -> (committed, ok: bool) {
	if s.state == j.before {
		return false, s.receipt_transaction == j.prior_transaction && s.receipt_review == j.prior_review &&
		       s.receipt_current == j.old_current.id && s.receipt_previous == j.old_previous.id
	}
	last := p.positions[p.count]
	current, previous := last.slots[.Current], last.slots[.Previous]
	want := State{j.before.root, j.before.sequence + 1, current.pin, previous.pin}
	return true, s.state == want && s.receipt_transaction == j.transaction &&
	       s.receipt_review == j.review && s.receipt_current == current.id &&
	       s.receipt_previous == previous.id
}

@(private)
position :: proc(p: ^Schedule, layout: Layout, partial: bit_set[Slot], incomplete: bool) -> (int, bool) {
	if partial - layout.cleanup != {} do return 0, false
	for i in 0 ..< p.count {
		if p.positions[i] != layout do continue
		if partial != {} {
			c := p.changes[i]
			if c.effect != .Remove_Tree || partial != {c.source} do return 0, false
		}
		if incomplete && layout.slots[.Candidate] == {} do return 0, false
		return i, true
	}
	return 0, false
}

@(private)
continue_operation :: proc(r: ^Request, s: ^Snapshot, g: Grant, p: ^Schedule, layout: Layout) -> (Step, Decision) {
	j := &s.journal
	if s.active_transaction != j.transaction || s.recovery_start != {} ||
	   r.expect != j.before || r.verb != j.verb || r.review != j.review ||
	   !grant_matches(g, s, r.verb, j.before, r.bundle, j.transaction, j.review) {
		return {}, .Recovery_Required
	}
	want := Bundle_Pin{}
	#partial switch j.verb {
	case .Install: want = j.candidate.pin
	case .Rollback: want = j.before.previous
	case .Uninstall:
	case: return {}, .Malformed
	}
	if r.bundle != want || s.incomplete_candidate do return {}, .Recovery_Required
	i, ok := position(p, layout, s.partial_cleanup, false)
	if !ok do return {}, .Recovery_Required
	return step_for(j^, p, i, j.review), .Allow
}

// Record the observation only after accepting a matching recovery review and
// while retaining the same lock. The adapter discards it when that lock ends.
capture_recovery :: proc(s: Snapshot) -> Recovery_Start {
	return {
		transaction = s.journal.transaction, slots = s.slots,
		cleanup_started = s.journal.cleanup_started, partial_cleanup = s.partial_cleanup,
		incomplete_candidate = s.incomplete_candidate,
	}
}

@(private)
recovery_schedule :: proc(j: ^Journal, p: ^Schedule, layout: Layout,
                          partial: bit_set[Slot], incomplete: bool) -> (undo: Schedule, ok: bool) {
	undo.positions[0] = layout
	if layout.committed {
		i, found := position(p, layout, partial, incomplete)
		if !found || incomplete do return {}, false
		for c in p.changes[i:p.count] {
			if c.effect != .Start_Cleanup && c.effect != .Remove_Tree && c.effect != .Clear_Intent {
				return {}, false
			}
			append_change(&undo, c.effect, c.source, c.destination)
		}
		return undo, true
	}

	if .Candidate in layout.cleanup {
		// A restarted cleanup must have already restored the old mapping.
		// It can delete only the same candidate identity recorded before copy.
		old := old_layout(j)
		old.cleanup = {.Candidate}
		old.slots[.Candidate] = layout.slots[.Candidate]
		if j.candidate.id == {} || old != layout ||
		   (layout.slots[.Candidate] != {} && layout.slots[.Candidate] != j.candidate) ||
		   partial - {.Candidate} != {} || (incomplete && layout.slots[.Candidate] == {}) {
			return {}, false
		}
	} else {
		i, found := position(p, layout, partial, incomplete)
		if !found || (incomplete && (i != 1 || j.verb != .Install)) do return {}, false
		for k := i - 1; k >= 0; k -= 1 {
			c := p.changes[k]
			#partial switch c.effect {
			case .Move_Exclusive: append_change(&undo, .Move_Exclusive, c.destination, c.source)
			case .Swap: append_change(&undo, .Swap, c.destination, c.source)
			case .Copy_Candidate:
			case: return {}, false
			}
		}
	}
	append_cleanup(&undo, .Candidate)
	append_change(&undo, .Clear_Intent, .None, .None)
	return undo, true
}

@(private)
recovery_review :: proc(j: ^Journal, state: State, start: ^Recovery_Start, p: ^Schedule) -> Digest {
	w: Writer
	start_hash(&w)
	write_text(&w, "noko.desktop.recovery.v1")
	write_bytes(&w, j.transaction[:])
	write_bytes(&w, j.review[:])
	write_state(&w, state)
	for tree in start.slots do write_tree(&w, tree)
	write_uint(&w, transmute(u8)start.cleanup_started)
	write_uint(&w, transmute(u8)start.partial_cleanup)
	write_uint(&w, u8(start.incomplete_candidate))
	write_changes(&w, p)
	digest, _ := finish_hash(&w)
	return digest
}

@(private)
recover_operation :: proc(r: ^Request, s: ^Snapshot, g: Grant, p: ^Schedule, layout: Layout) -> (Step, Decision) {
	j := &s.journal
	if r.transaction != j.transaction || r.expect != s.state do return {}, .Stale
	if s.active_transaction != {} do return {}, .Busy
	start := s.recovery_start
	if start == {} do start = capture_recovery(s^)
	if start.transaction != j.transaction do return {}, .Recovery_Required
	begin := Layout{start.slots, start.cleanup_started, layout.committed}
	undo, ok := recovery_schedule(j, p, begin, start.partial_cleanup, start.incomplete_candidate)
	if !ok do return {}, .Recovery_Required
	i, found := position(&undo, layout, s.partial_cleanup, s.incomplete_candidate)
	if !found || (s.incomplete_candidate && !start.incomplete_candidate) do return {}, .Recovery_Required
	review := recovery_review(j, s.state, &start, &undo)
	if r.review == {} do return preview_for(&undo, review, j.transaction), .Allow
	if r.review != review do return {}, .Stale
	if !grant_matches(g, s, .Recover, s.state, s.state.current, j.transaction, review) {
		return {}, .Unauthorized
	}
	step := step_for(j^, &undo, i, review)
	if step.change.effect == .Clear_Intent {
		step.resolution = {j.transaction, review, s.state.sequence, layout.committed}
	}
	return step, .Allow
}

// Returns one effect only. It is executable only under the adapter's pinned
// descriptors, exclusive custody, fresh consumed grant and synced evidence.
decide :: proc(request: Request, snapshot: Snapshot, grant: Grant) -> (Step, Decision) {
	request, snapshot := request, snapshot
	r, s := &request, &snapshot
	if !request_valid(r^) do return {}, .Malformed
	if !observations_valid(s) do return {}, .Recovery_Required
	if request.expect.root != snapshot.state.root do return {}, .Stale
	if snapshot.journal == {} {
		if r.verb == .Recover {
			if !clean_matches_receipt(s) do return {}, .Recovery_Required
			if r.expect != s.state do return {}, .Stale
			resolution := s.resolution
			if resolution.transaction == r.transaction && resolution.sequence == s.state.sequence &&
			   (r.review == {} || r.review == resolution.review) {
				return {change = {effect = .Complete}, transaction = r.transaction, next_state = s.state, resolution = resolution}, .Allow
			}
			if r.transaction != s.receipt_transaction || r.review != {} do return {}, .Stale
			return {change = {effect = .Complete}, transaction = r.transaction, next_state = s.state}, .Allow
		}
		return begin_operation(r, s, grant)
	}
	j := &s.journal
	if !journal_valid(j) || j.before.root != s.state.root do return {}, .Recovery_Required
	p := forward(j)
	committed, ok := receipt_phase(j, s, &p)
	if !ok || (committed && j.verb == .Install && j.candidate.id == {}) do return {}, .Recovery_Required
	layout := Layout{s.slots, j.cleanup_started, committed}
	if r.verb == .Recover do return recover_operation(r, s, grant, &p, layout)
	return continue_operation(r, s, grant, &p, layout)
}

@(private)
STATE_FORMAT :: "noko.desktop.state.v1"
@(private)
RECEIPT_FORMAT :: "noko.desktop.receipt.v1"
@(private)
JOURNAL_FORMAT :: "noko.desktop.journal.v1"

@(private)
read_root :: proc(r: ^Reader) -> Root_ID {
	return {read_uint(r, u64), read_uint(r, u64)}
}

@(private)
read_id :: proc(r: ^Reader) -> (id: ID) {
	copy(id[:], read_bytes(r, len(id)))
	return
}

@(private)
read_bool :: proc(r: ^Reader) -> bool {
	value := read_uint(r, u8)
	if value > 1 do r.bad = true
	return value == 1
}

@(private)
read_pin :: proc(r: ^Reader) -> Bundle_Pin {
	if !read_bool(r) do return {}
	pin := Bundle_Pin{read_id(r), read_digest(r)}
	if pin == {} do r.bad = true
	return pin
}

@(private)
read_state :: proc(r: ^Reader) -> State {
	return {read_root(r), read_uint(r, u64), read_pin(r), read_pin(r)}
}

@(private)
read_tree :: proc(r: ^Reader) -> Tree {
	return {read_root(r), read_pin(r)}
}

@(private)
write_id :: proc(w: ^Writer, id: ID) {
	id := id
	write_bytes(w, id[:])
}

@(private)
write_digest :: proc(w: ^Writer, digest: Digest) {
	digest := digest
	write_bytes(w, digest[:])
}

@(private)
valid_resolution :: proc(resolution: Resolution, state: State, transaction: ID) -> bool {
	if resolution == {} do return true
	return resolution.transaction != {} && resolution.review != {} && resolution.sequence == state.sequence &&
	       resolution.committed == (resolution.transaction == transaction)
}

@(private)
receipt_valid :: proc(r: Receipt) -> bool {
	if !valid_state(r.state) || !valid_resolution(r.resolution, r.state, r.transaction) do return false
	if r.state.sequence == 0 {
		return r.transaction == {} && r.review == {} && r.current == {} && r.previous == {}
	}
	return r.transaction != {} && r.review != {} &&
	       valid_tree({r.current, r.state.current}, r.state.root) &&
	       valid_tree({r.previous, r.state.previous}, r.state.root) &&
	       (r.current == {} || r.current != r.previous)
}

@(private)
write_receipt :: proc(w: ^Writer, receipt: Receipt) {
	write_text(w, RECEIPT_FORMAT)
	write_state(w, receipt.state)
	write_root(w, receipt.current)
	write_root(w, receipt.previous)
	write_id(w, receipt.transaction)
	write_digest(w, receipt.review)
	resolution := receipt.resolution
	write_uint(w, u8(resolution != {}))
	if resolution != {} {
		write_id(w, resolution.transaction)
		write_digest(w, resolution.review)
		write_uint(w, resolution.sequence)
		write_uint(w, u8(resolution.committed))
	}
}

@(private)
write_journal :: proc(w: ^Writer, journal: Journal) {
	write_text(w, JOURNAL_FORMAT)
	write_id(w, journal.transaction)
	write_uint(w, u8(journal.verb))
	write_state(w, journal.before)
	write_id(w, journal.prior_transaction)
	write_digest(w, journal.prior_review)
	write_tree(w, journal.old_current)
	write_tree(w, journal.old_previous)
	write_tree(w, journal.candidate)
	write_digest(w, journal.review)
	write_uint(w, transmute(u8)journal.cleanup_started)
	write_uint(w, u8(journal.profile_compatible))
}

// Encoders return exact allocations in the caller's allocator. The state
// encoding is suitable for --expect transport, but carries no authority.
encode_state :: proc(state: State, allocator: mem.Allocator) -> (result: []u8, error: Error) {
	if !valid_state(state) do return nil, .Record
	w: Writer
	write_text(&w, STATE_FORMAT)
	write_state(&w, state)
	bytes := allocate_record(w, allocator) or_return
	w = {bytes = bytes}
	write_text(&w, STATE_FORMAT)
	write_state(&w, state)
	return bytes, .None
}

decode_state :: proc(data: []u8) -> (State, Error) {
	if len(data) > MAX_RECORD_BYTES do return {}, .Bounds
	r := Reader{rest = data}
	if read_text(&r) != STATE_FORMAT do return {}, .Record
	state := read_state(&r)
	if r.bad || len(r.rest) != 0 || !valid_state(state) do return {}, .Record
	return state, .None
}

encode_receipt :: proc(receipt: Receipt, allocator: mem.Allocator) -> (result: []u8, error: Error) {
	if !receipt_valid(receipt) do return nil, .Record
	w: Writer
	write_receipt(&w, receipt)
	bytes := allocate_record(w, allocator) or_return
	w = {bytes = bytes}
	write_receipt(&w, receipt)
	return bytes, .None
}

// Storage authenticity comes from the adapter's checked private descriptor.
decode_receipt :: proc(data: []u8) -> (Receipt, Error) {
	if len(data) > MAX_RECORD_BYTES do return {}, .Bounds
	r := Reader{rest = data}
	if read_text(&r) != RECEIPT_FORMAT do return {}, .Record
	receipt := Receipt{
		state = read_state(&r), current = read_root(&r), previous = read_root(&r),
		transaction = read_id(&r), review = read_digest(&r),
	}
	if read_bool(&r) {
		receipt.resolution = {read_id(&r), read_digest(&r), read_uint(&r, u64), read_bool(&r)}
		if receipt.resolution == {} do return {}, .Record
	}
	if r.bad || len(r.rest) != 0 || !receipt_valid(receipt) do return {}, .Record
	return receipt, .None
}

encode_journal :: proc(journal: Journal, allocator: mem.Allocator) -> (result: []u8, error: Error) {
	journal := journal
	if !journal_valid(&journal) do return nil, .Record
	w: Writer
	write_journal(&w, journal)
	bytes := allocate_record(w, allocator) or_return
	w = {bytes = bytes}
	write_journal(&w, journal)
	return bytes, .None
}

decode_journal :: proc(data: []u8) -> (Journal, Error) {
	if len(data) > MAX_RECORD_BYTES do return {}, .Bounds
	r := Reader{rest = data}
	if read_text(&r) != JOURNAL_FORMAT do return {}, .Record
	j := Journal{
		transaction = read_id(&r), verb = Verb(read_uint(&r, u8)),
		before = read_state(&r),
		prior_transaction = read_id(&r), prior_review = read_digest(&r),
		old_current = read_tree(&r), old_previous = read_tree(&r), candidate = read_tree(&r),
		review = read_digest(&r), cleanup_started = transmute(bit_set[Slot])read_uint(&r, u8),
		profile_compatible = read_bool(&r),
	}
	if r.bad || len(r.rest) != 0 || !journal_valid(&j) do return {}, .Record
	return j, .None
}
