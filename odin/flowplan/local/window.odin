package local

// Invocation-owned companion of a View for checked window sources. The View
// keeps zero legacy items for such a source. This table keeps the count, the
// capacity and a private copy of every operand, keyed by source step. It is
// built beside the view and released with it. The driver must treat a missing
// or unpaired table as an internal error and must not infer a window from text.
import "core:mem"
import fp ".."
import fr "../../flowrun"

Window_Source :: struct {
	present: bool,
	edge: fp.Edge_Index,
	worker, join: u32,
	first, n, c: u32, // operands [first, first+n) of Window_Table.items
}

Window_Table :: struct {
	a: mem.Allocator,
	pool: []u8,
	plan: ^fr.Plan, // identity of the view this table was projected beside
	rows: [fr.MAX_STEPS]Window_Source,
	items: [fp.WINDOW_MAX_ITEMS]fr.Span,
	n_sources, n_items: u32,
}

// Wipes and frees owned bytes. Safe on a zero table and idempotent.
release_window_table :: proc(t: ^Window_Table) {
	if t == nil {return}
	if t.pool != nil {
		mem.zero_explicit(raw_data(t.pool), len(t.pool))
		delete(t.pool, t.a)
	}
	t^ = {}
}

// Checks every window source against the view before any copy. An error
// returns a zero table. A legacy plan yields an empty but paired table.
make_window_table :: proc(source: ^fp.Plan, v: ^View, a: mem.Allocator) -> (t: Window_Table, code: fp.Code) {
	t.a = a
	s, ok := fp.summary(source)
	total, counted := fp.window_total(source)
	if !ok || !counted || v == nil || v.plan == nil || s.steps > fr.MAX_STEPS ||
	   u32(v.plan.n_steps) != s.steps || total > fp.WINDOW_MAX_ITEMS {
		return {}, .Internal
	}
	bytes: u64
	for i in 0 ..< s.steps {
		st, found := fp.step(source, fp.Step_Index(i))
		if !found {return {}, .Internal}
		if st.route != .Fanout {continue}
		w, known := fp.window_edge(source, st.first)
		if !known {return {}, .Internal}
		if !w.tagged {continue}
		e, valid := fp.edge(source, st.first)
		worker, has_worker := fp.step(source, e.destination)
		join, has_join := fp.step(source, e.join)
		if !valid || !has_worker || !has_join || e.source != fp.Step_Index(i) || !e.wave || e.items != 0 ||
		   worker.role != .Worker || worker.owner != fp.Step_Index(i) ||
		   join.role != .Join || join.owner != fp.Step_Index(i) {
			return {}, .Internal
		}
		if w.concurrency == 0 || w.concurrency > fr.MAX_CONCURRENCY || w.count > fp.WINDOW_MAX_ITEMS ||
		   t.n_items + w.count > fp.WINDOW_MAX_ITEMS {
			return {}, .Internal
		}
		row := &v.plan.steps[i]
		if row.succ != .Fanout || row.b != u32(e.join) || row.conc != w.concurrency || row.n_items != 0 {
			return {}, .Internal
		}
		for k in 0 ..< w.count {
			size, sized := fp.window_item_size(source, st.first, k)
			if !sized || size > fp.WINDOW_MAX_TEXT {return {}, .Internal}
			bytes += u64(size)
		}
		t.rows[i] = {true, st.first, u32(e.destination), u32(e.join), t.n_items, w.count, w.concurrency}
		t.n_items += w.count
		t.n_sources += 1
	}
	if t.n_items != total {return {}, .Internal}
	pool, err := make([]u8, int(bytes), a)
	if err != nil {return {}, .Out_Of_Memory}
	t.pool, t.plan = pool, v.plan
	cursor: u64
	for i in 0 ..< s.steps {
		row := t.rows[i]
		if !row.present {continue}
		for k in 0 ..< row.n {
			text, found := fp.window_item_text(source, row.edge, k)
			if !found || cursor + u64(len(text)) > u64(len(t.pool)) {
				release_window_table(&t)
				return {}, .Internal
			}
			copy(t.pool[cursor:], text)
			t.items[row.first + k] = {off = u32(cursor), len = u32(len(text))}
			cursor += u64(len(text))
		}
	}
	if cursor != u64(len(t.pool)) {
		release_window_table(&t)
		return {}, .Internal
	}
	return t, .None
}

// The flowrun view of the table. Borrows the table until the run returns.
window_set :: proc(t: ^Window_Table) -> (s: fr.Window_Set) {
	if t == nil {return}
	for i in 0 ..< fr.MAX_STEPS {
		r := t.rows[i]
		if r.present {s.rows[i] = {true, r.worker, r.join, r.first, r.n, r.c}}
	}
	s.items, s.pool = t.items[:t.n_items], t.pool
	return
}

// True only for the view this table was built beside.
window_paired :: proc(t: ^Window_Table, v: ^View) -> bool {
	return t != nil && v != nil && v.plan != nil && t.plan == v.plan
}

// Present is false for every step that is not a window source.
window_source :: proc(t: ^Window_Table, step: u32) -> (Window_Source, bool) {
	if t == nil || step >= fr.MAX_STEPS || !t.rows[step].present {return {}, false}
	return t.rows[step], true
}

// Operand k of a window source, borrowed from the table until release.
window_text :: proc(t: ^Window_Table, step, k: u32) -> (string, bool) {
	row, ok := window_source(t, step)
	if !ok || k >= row.n {return "", false}
	span := t.items[row.first + k]
	if u64(span.off) + u64(span.len) > u64(len(t.pool)) {return "", false}
	return string(t.pool[span.off:][:span.len]), true
}
