package sessiondiff

import "base:runtime"

// Ordered semantic comparison of two final projections. Chains, session IDs,
// revisions, boot identity and clocks never decide equality. The merge walks
// both key-sorted row lists once and emits exactly the unequal union entries.

Counts :: struct {
	added, removed, changed, unchanged: u32,
	entries: int,
}

@(private)
rows_equal :: proc "contextless" (a, b: Row) -> bool {
	return a.state == b.state && a.failure == b.failure && a.attempt == b.attempt &&
		a.issuances == b.issuances && a.output == b.output
}

@(private)
keys_equal :: proc "contextless" (a, b: Row) -> bool {
	return a.step == b.step && a.wave == b.wave && a.item == b.item && a.occurrence == b.occurrence
}

@(private)
one_sided :: proc "contextless" (r: Row, kind: Entry_Kind) -> Entry {
	e := Entry{kind = kind, step = r.step, wave = r.wave, item = r.item, occurrence = r.occurrence}
	if kind == .Added || kind == .Right_Row {
		e.right, e.right_failure, e.right_attempt, e.right_issuances = r.state, r.failure, r.attempt, r.issuances
	} else {
		e.left, e.left_failure, e.left_attempt, e.left_issuances = r.state, r.failure, r.attempt, r.issuances
	}
	return e
}

@(private)
both_sided :: proc "contextless" (a, b: Row) -> Entry {
	return Entry{kind = .Changed, step = a.step, wave = a.wave, item = a.item, occurrence = a.occurrence,
		left = a.state, right = b.state, left_failure = a.failure, right_failure = b.failure,
		left_attempt = a.attempt, right_attempt = b.attempt, left_issuances = a.issuances, right_issuances = b.issuances,
		result_changed = a.output != b.output}
}

// Merge sorted unique rows. A nil out only counts. Entries come out in key order.
merge_rows :: proc "contextless" (l, r: ^Projection, out: []Entry) -> Counts {
	c: Counts
	emit :: proc "contextless" (c: ^Counts, out: []Entry, e: Entry) {
		if c.entries < len(out) {out[c.entries] = e}
		c.entries += 1
	}
	i, j := 0, 0
	for i < int(l.row_count) || j < int(r.row_count) {
		switch {
		case j >= int(r.row_count) || (i < int(l.row_count) && row_less(l.rows[l.order[i]], r.rows[r.order[j]])):
			emit(&c, out, one_sided(l.rows[l.order[i]], .Removed))
			c.removed += 1
			i += 1
		case i >= int(l.row_count) || row_less(r.rows[r.order[j]], l.rows[l.order[i]]):
			emit(&c, out, one_sided(r.rows[r.order[j]], .Added))
			c.added += 1
			j += 1
		case:
			a, b := l.rows[l.order[i]], r.rows[r.order[j]]
			if rows_equal(a, b) {
				c.unchanged += 1
			} else {
				emit(&c, out, both_sided(a, b))
				c.changed += 1
			}
			i += 1
			j += 1
		}
	}
	return c
}

@(private)
side_of :: proc "contextless" (p: ^Projection) -> Side {
	return {run_id = p.run_id, revision = p.revision, cause = p.terminal.cause, rows = p.row_count}
}

// Build an owned report. entries is nil when empty. Allocation failure
// returns a zero report and false.
compare :: proc(l, r: ^Projection, allocator: runtime.Allocator) -> (rep: Report, ok: bool) {
	if l == nil || r == nil || l.row_count > MAX_ROWS || r.row_count > MAX_ROWS {return {}, false}
	rep.left, rep.right = side_of(l), side_of(r)
	rep.definition_changed = l.definition != r.definition
	rep.policy_changed = l.policy != r.policy
	rep.terminal_changed = l.terminal != r.terminal
	rep.compatible = !rep.definition_changed
	if !rep.compatible {
		n := int(l.row_count) + int(r.row_count)
		if n > 0 {
			err: runtime.Allocator_Error
			rep.entries, err = make([]Entry, n, allocator)
			if err != nil {return {}, false}
		}
		for i in 0 ..< int(l.row_count) {
			rep.entries[i] = one_sided(l.rows[l.order[i]], .Left_Row)
		}
		for j in 0 ..< int(r.row_count) {
			rep.entries[int(l.row_count) + j] = one_sided(r.rows[r.order[j]], .Right_Row)
		}
		return rep, true
	}
	counts := merge_rows(l, r, nil)
	if counts.entries > 0 {
		err: runtime.Allocator_Error
		rep.entries, err = make([]Entry, counts.entries, allocator)
		if err != nil {return {}, false}
		_ = merge_rows(l, r, rep.entries)
	}
	rep.added, rep.removed, rep.changed, rep.unchanged = counts.added, counts.removed, counts.changed, counts.unchanged
	rep.equal = !rep.policy_changed && !rep.terminal_changed && counts.entries == 0
	return rep, true
}

report_release :: proc(rep: ^Report, allocator: runtime.Allocator) {
	if rep == nil {return}
	if rep.entries != nil {delete(rep.entries, allocator)}
	rep^ = {}
}

// Operand reversal as a pure function of a report, for the swap property.
// Counts and entries exchange sides. Order stays by key.
swapped :: proc(rep: Report, allocator: runtime.Allocator) -> (out: Report, ok: bool) {
	out = rep
	out.left, out.right = rep.right, rep.left
	out.added, out.removed = rep.removed, rep.added
	out.entries = nil
	if len(rep.entries) == 0 {return out, true}
	err: runtime.Allocator_Error
	out.entries, err = make([]Entry, len(rep.entries), allocator)
	if err != nil {return {}, false}
	// Incompatible lists put the left rows first, so the halves trade places.
	split := 0
	if !rep.compatible {split = int(rep.left.rows)}
	for e, i in rep.entries {
		pos := i
		if !rep.compatible {
			if i < split {pos = i + len(rep.entries) - split} else {pos = i - split}
		}
		s := e
		s.left, s.right = e.right, e.left
		s.left_failure, s.right_failure = e.right_failure, e.left_failure
		s.left_attempt, s.right_attempt = e.right_attempt, e.left_attempt
		s.left_issuances, s.right_issuances = e.right_issuances, e.left_issuances
		#partial switch e.kind {
		case .Added: s.kind = .Removed
		case .Removed: s.kind = .Added
		case .Left_Row: s.kind = .Right_Row
		case .Right_Row: s.kind = .Left_Row
		}
		out.entries[pos] = s
	}
	return out, true
}

// Evidence for one comparison, produced by the reader. A report may publish
// only when every item holds. This is the single production decision for the
// common validity interval and it is replayed by the Quint model.
Confirmation :: struct {
	lock_held:                 bool, // shared lock held from first pin to this decision
	left_valid, right_valid:   bool, // each side passed the full sealed validation and fold
	left_stable, right_stable: bool, // second pass stamp and projection equal the first
	pins_ok:                   bool, // pins, names, clean staging, root and lock identity still hold
}

Verdict :: enum u8 {Reject, Confirm}

confirm :: proc "contextless" (c: Confirmation) -> Verdict {
	if c.lock_held && c.left_valid && c.right_valid && c.left_stable && c.right_stable && c.pins_ok {
		return .Confirm
	}
	return .Reject
}

// Classification of an optional pair of projections. An invalid operand can
// neither be equal nor different.
Classification :: enum u8 {Invalid, Equal, Different}

classify :: proc(l, r: ^Projection, allocator: runtime.Allocator) -> Classification {
	if l == nil || r == nil {return .Invalid}
	rep, ok := compare(l, r, allocator)
	if !ok {return .Invalid}
	defer report_release(&rep, allocator)
	if rep.equal {return Classification.Equal}
	return Classification.Different
}

// Stable key of the stamp pair used by the second pass.
stamps_equal :: proc "contextless" (a, b: ^Projection) -> bool {
	return a.run_id == b.run_id && a.revision == b.revision && a.base_used == b.base_used && a.definition == b.definition && a.policy == b.policy &&
		a.terminal == b.terminal && a.row_count == b.row_count && projection_rows_equal(a, b)
}

@(private)
projection_rows_equal :: proc "contextless" (a, b: ^Projection) -> bool {
	for i in 0 ..< int(a.row_count) {
		if a.rows[i] != b.rows[i] {return false}
	}
	return true
}
