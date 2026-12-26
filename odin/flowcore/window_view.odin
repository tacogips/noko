package flowcore

// Read-only typed projection of checked window sources
// (docs/migration/noko-window-durable.md, Admission and pinning).
// A Window_View borrows a plan and a Window_Set from one owner. It holds no
// memory of its own and offers no write path. Every read is checked again, so
// a hand built or truncated view fails closed. The view is valid only until
// the owner releases. It never fills the fixed Step.items list and never infers
// a window from an item count.

Window_Read :: enum u8 {
	Ok,
	Not_Source,   // the step is not a tagged source
	Out_Of_Range, // ordinal or operand index past the declared count
	Corrupt,      // missing plan or set, bad span, bad row or truncated pool
}

// Value copy of one source row. It carries no pointer into the set.
Window_Shape :: struct {
	step, worker, join: u32,
	count, capacity:    u32, // count may be zero
}

Window_View :: struct {
	plan:    ^Plan,
	set:     ^Window_Set,
	sources: u32,
	total:   u32,
}

// Builds the projection after the full set check against the plan. A set that
// fails the check, or a nil argument, yields a zero view and false.
window_view_make :: proc(plan: ^Plan, set: ^Window_Set) -> (v: Window_View, ok: bool) {
	if !window_set_valid(plan, set) {
		return {}, false
	}
	for i in 0 ..< MAX_STEPS {
		if set.rows[i].present {
			v.sources += 1
		}
	}
	v.total = u32(len(set.items)) // at most WINDOW_MAX_ITEMS after the check
	v.plan, v.set = plan, set
	return v, true
}

// Rows are ordered by source step. Zero for a zero or unchecked view.
window_view_sources :: proc(v: Window_View) -> u32 {
	return v.sources if v.plan != nil && v.set != nil else 0
}

// Operands across all sources.
window_view_total :: proc(v: Window_View) -> u32 {
	return v.total if v.plan != nil && v.set != nil else 0
}

@(private)
window_view_row :: proc(v: Window_View, step: u32) -> (Window_Row, Window_Read) {
	if v.plan == nil || v.set == nil {
		return {}, .Corrupt
	}
	if step >= MAX_STEPS || int(step) >= v.plan.n_steps {
		return {}, .Not_Source
	}
	row := v.set.rows[step]
	if !row.present {
		return {}, .Not_Source
	}
	if row.n > WINDOW_MAX_ITEMS || row.c < 1 || row.c > MAX_CONCURRENCY ||
	   u64(row.first) + u64(row.n) > u64(len(v.set.items)) {
		return {}, .Corrupt
	}
	return row, .Ok
}

@(private)
window_view_shape_of :: proc(step: u32, row: Window_Row) -> Window_Shape {
	return {step = step, worker = row.worker, join = row.join, count = row.n, capacity = row.c}
}

// Shape of the source step. Not_Source for any other step.
window_view_shape :: proc(v: Window_View, step: u32) -> (Window_Shape, Window_Read) {
	row, r := window_view_row(v, step)
	if r != .Ok {
		return {}, r
	}
	return window_view_shape_of(step, row), .Ok
}

// Shape of the source with the given ordinal, counted in step order.
window_view_source :: proc(v: Window_View, ordinal: u32) -> (Window_Shape, Window_Read) {
	if v.plan == nil || v.set == nil {
		return {}, .Corrupt
	}
	seen: u32
	for i in 0 ..< MAX_STEPS {
		if !v.set.rows[i].present {
			continue
		}
		if seen == ordinal {
			return window_view_shape(v, u32(i))
		}
		seen += 1
	}
	return {}, .Out_Of_Range
}

// Operand k of a source. The text is borrowed from the owner and must not be
// written. Each call checks the span against the pool and the 4096 byte bound.
window_view_item :: proc(v: Window_View, step, k: u32) -> (text: string, r: Window_Read) {
	row, rr := window_view_row(v, step)
	if rr != .Ok {
		return "", rr
	}
	if k >= row.n {
		return "", .Out_Of_Range
	}
	span := v.set.items[u64(row.first) + u64(k)]
	if span.len > MAX_TEXT_BYTES || u64(span.off) + u64(span.len) > u64(len(v.set.pool)) {
		return "", .Corrupt
	}
	return string(v.set.pool[span.off:][:span.len]), .Ok
}
