package flowcore

// The checked operand set of tagged window sources
// (docs/migration/noko-window-durable.md). Pure: the caller owns every slice.

// One tagged source step. Operands are [first, first+n) of Window_Set.items.
Window_Row :: struct {
	present:      bool,
	worker, join: u32,
	first, n, c:  u32,
}

// Borrowed by the caller until run_windows returns. Operand spans point into
// `pool`. Rows are keyed by source step.
Window_Set :: struct {
	rows:  [MAX_STEPS]Window_Row,
	items: []Span,
	pool:  []u8,
}

// Roles, capacity, exact counts, contiguous ranges and operand bounds.
window_set_valid :: proc(plan: ^Plan, set: ^Window_Set) -> bool {
	if plan == nil || set == nil {
		return false
	}
	total: u64
	for i in 0 ..< MAX_STEPS {
		row := set.rows[i]
		if i >= plan.n_steps {
			if row.present {
				return false
			}
			continue
		}
		st := &plan.steps[i]
		if row.present != (st.succ == .Fanout && st.n_items == 0) {
			return false
		}
		if !row.present {
			continue
		}
		if row.n > WINDOW_MAX_ITEMS || row.c < 1 || row.c > MAX_CONCURRENCY ||
		   row.worker != st.a || row.join != st.b || row.c != st.conc ||
		   int(row.worker) >= plan.n_steps || int(row.join) >= plan.n_steps {
			return false
		}
		worker, join := &plan.steps[row.worker], &plan.steps[row.join]
		if worker.role != .Worker || join.role != .Join || worker.follow != row.join {
			return false
		}
		if u64(row.first) != total || u64(row.first) + u64(row.n) > u64(len(set.items)) {
			return false
		}
		for k in 0 ..< row.n {
			span := set.items[row.first + k]
			if span.len > MAX_TEXT_BYTES || u64(span.off) + u64(span.len) > u64(len(set.pool)) {
				return false
			}
		}
		total += u64(row.n)
	}
	return total == u64(len(set.items)) && total <= WINDOW_MAX_ITEMS
}
