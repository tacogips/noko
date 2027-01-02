package local

// Checked owner of one supported durable window plan
// (docs/migration/noko-window-durable.md, Admission and pinning).
// It owns the private View and its paired Window_Table as one heap object, so
// the borrowed flowrun projection keeps a stable address until release.
// The supported shape is exactly three steps. One entry source with a tagged
// fanout, one worker and one terminal join. Standalone `execute_windows` and
// the default rejection in `make_view` stay unchanged.
//
// Public entry points
//   open_window_owner     builds view, table and projection from a checked plan
//   window_owner_view     read-only typed projection, borrowed until release
//   window_owner_matches  true when a plan equals the one the owner was built from
//   release_window_owner  wipes and frees everything, idempotent
// The owner offers no write path to committed state. Callers must not copy an
// owner and release both copies.
import "core:mem"
import fp ".."
import fr "../../flowrun"

DURABLE_WINDOW_STEPS :: 3

@(private)
Window_Core :: struct {
	view:  View,
	table: Window_Table,
	set:   fr.Window_Set,
	entry: u32,
}

Window_Owner :: struct {
	core: ^Window_Core,
	a:    mem.Allocator,
}

// Wipes and frees in reverse order of creation. Safe on a zero owner. Any view
// taken from the owner is invalid afterwards.
release_window_owner :: proc(o: ^Window_Owner) {
	if o == nil {return}
	if o.core != nil {
		release_window_table(&o.core.table)
		release_view(&o.core.view)
		mem.zero_explicit(o.core, size_of(Window_Core))
		free(o.core, o.a)
	}
	o^ = {}
}

// Compiles nothing. Requires a plan from `compile_checked`. Any failure
// releases everything and returns a zero owner. Out_Of_Memory only for
// allocation, every structural refusal is Internal.
open_window_owner :: proc(source: ^fp.Plan, a: mem.Allocator) -> (o: Window_Owner, code: fp.Code) {
	if a.procedure == nil {return {}, .Out_Of_Memory}
	if mode, known := fp.plan_mode(source); !known || mode != .Checked_Window {return {}, .Internal}
	v, vcode := make_view(source, a, true)
	if vcode != .None {return {}, vcode}
	t, tcode := make_window_table(source, &v, a)
	if tcode != .None {
		release_view(&v)
		return {}, tcode
	}
	o, code = adopt_window_owner(source, v, t, a)
	if code != .None {
		release_window_table(&t)
		release_view(&v)
		return {}, code
	}
	return o, .None
}

// Takes a view and table only on success. On failure the caller still owns both.
@(private)
adopt_window_owner :: proc(source: ^fp.Plan, v: View, t: Window_Table, a: mem.Allocator) -> (o: Window_Owner, code: fp.Code) {
	entry, valid := check_window_shape(source, v, t)
	if !valid {return {}, .Internal}
	core, err := new(Window_Core, a)
	if err != nil {return {}, .Out_Of_Memory}
	core.view, core.table, core.entry = v, t, entry
	core.set = window_set(&core.table)
	if _, ok := fr.window_view_make(core.view.plan, &core.set); !ok || !window_paired(&core.table, &core.view) {
		core^ = {}
		free(core, a)
		return {}, .Internal
	}
	return Window_Owner{core = core, a = a}, .None
}

// Pairing, the three steps, roles, routes, capacity and every operand against
// the source plan. Returns the entry step.
@(private)
check_window_shape :: proc(source: ^fp.Plan, v: View, t: Window_Table) -> (entry: u32, ok: bool) {
	vv, tt := v, t
	s, found := fp.summary(source)
	if !found || s.steps != DURABLE_WINDOW_STEPS || v.plan == nil || u32(v.plan.n_steps) != s.steps ||
	   !window_paired(&tt, &vv) || t.n_sources != 1 || u32(s.entry) >= s.steps {
		return 0, false
	}
	entry = u32(s.entry)
	row, present := window_source(&tt, entry)
	if !present || row.worker >= s.steps || row.join >= s.steps || row.worker == entry ||
	   row.join == entry || row.worker == row.join || row.c < 1 || row.c > fr.MAX_CONCURRENCY ||
	   row.n > fp.WINDOW_MAX_ITEMS || row.first != 0 || row.n != t.n_items {
		return 0, false
	}
	steps := &v.plan.steps
	if steps[entry].role != .Ordinary || steps[entry].succ != .Fanout ||
	   steps[row.worker].role != .Worker || steps[row.worker].follow != row.join ||
	   steps[row.join].role != .Join || steps[row.join].succ != .Finish {
		return 0, false
	}
	st, has_step := fp.step(source, fp.Step_Index(entry))
	if !has_step || st.route != .Fanout || st.first != row.edge {return 0, false}
	w, known := fp.window_edge(source, row.edge)
	e, edge_ok := fp.edge(source, row.edge)
	if !known || !w.tagged || !edge_ok || w.count != row.n || w.concurrency != row.c ||
	   u32(e.destination) != row.worker || u32(e.join) != row.join {
		return 0, false
	}
	for k in 0 ..< row.n {
		want, has_text := fp.window_item_text(source, row.edge, k)
		got, copied := window_text(&tt, entry, k)
		if !has_text || !copied || want != got {return 0, false}
	}
	return entry, true
}

// Read-only projection of the owned set. Borrowed until the owner releases.
window_owner_view :: proc(o: ^Window_Owner) -> (fr.Window_View, bool) {
	if o == nil || o.core == nil {return {}, false}
	return fr.window_view_make(o.core.view.plan, &o.core.set)
}

// True only when the plan has the same checked shape and every operand byte of
// the plan the owner was built from. A released owner never matches.
window_owner_matches :: proc(o: ^Window_Owner, source: ^fp.Plan) -> bool {
	if o == nil || o.core == nil {return false}
	_, ok := check_window_shape(source, o.core.view, o.core.table)
	return ok
}
