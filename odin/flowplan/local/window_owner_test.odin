#+test
package local

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import fp ".."
import fr "../../flowrun"

@(private = "file")
HEAD :: `{"format":"noko-plan-1","id":"wf","entryStepId":"s","nodes":[{"id":"a","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"a"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":[`

// Joined operands are already valid JSON strings.
@(private = "file")
doc :: proc(items: string, c: int, a := context.allocator) -> []u8 {
	b := strings.builder_make(a)
	strings.write_string(&b, HEAD)
	strings.write_string(&b, items)
	strings.write_string(&b, c == 2 ? `],"concurrency":2,"window":true}}}]}` : `],"concurrency":1,"window":true}}}]}`)
	return b.buf[:]
}

@(private = "file")
many :: proc(n: int, a := context.allocator) -> string {
	b := strings.builder_make(a)
	for i in 0 ..< n {
		if i > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, `"x"`)
	}
	return strings.to_string(b)
}

@(private = "file")
Fail_Alloc :: struct {
	count, fail_at, live: int,
}

@(private = "file")
fail_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	fa := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		fa.count += 1
		if fa.count == fa.fail_at {return nil, .Out_Of_Memory}
		fa.live += 1
	case .Free:
		if old_memory != nil {fa.live -= 1}
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

// Opens an owner over a compiled plan from the given operand text.
@(private = "file")
open_with :: proc(t: ^testing.T, items: string, c: int) -> (p: fp.Plan, o: Window_Owner, ok: bool) {
	src := doc(items, c)
	defer delete(src)
	d: fp.Diagnostic
	p, d = fp.compile_checked(src, nil, context.allocator)
	if !testing.expect_value(t, d.code, fp.Code.None) {return}
	code: fp.Code
	o, code = open_window_owner(&p, context.allocator)
	if !testing.expect_value(t, code, fp.Code.None) {
		fp.release(&p)
		return
	}
	return p, o, true
}

@(test)
owner_projects_three_step_scenario_with_unicode :: proc(t: ^testing.T) {
	p, o, ok := open_with(t, `"left","q\"uote","日本語 é","back\\slash"`, 2)
	if !ok {return}
	defer fp.release(&p)
	defer release_window_owner(&o)
	v, has := window_owner_view(&o)
	if !testing.expect(t, has, "view") {return}
	testing.expect_value(t, fr.window_view_sources(v), u32(1))
	testing.expect_value(t, fr.window_view_total(v), u32(4))
	shape, r := fr.window_view_source(v, 0)
	testing.expect_value(t, r, fr.Window_Read.Ok)
	testing.expect_value(t, shape, fr.Window_Shape{step = 0, worker = 1, join = 2, count = 4, capacity = 2})
	same, rs := fr.window_view_shape(v, 0)
	testing.expect_value(t, rs, fr.Window_Read.Ok)
	testing.expect_value(t, same, shape)
	want := [4]string{"left", `q"uote`, "日本語 é", `back\slash`}
	for k in 0 ..< u32(4) {
		text, rr := fr.window_view_item(v, 0, k)
		testing.expect_value(t, rr, fr.Window_Read.Ok)
		testing.expect_value(t, text, want[k])
	}
	testing.expect_value(t, len(want[2]), 12) // bytes, not runes
	_, past := fr.window_view_item(v, 0, 4)
	testing.expect_value(t, past, fr.Window_Read.Out_Of_Range)
	_, other := fr.window_view_item(v, 1, 0)
	testing.expect_value(t, other, fr.Window_Read.Not_Source)
	_, far := fr.window_view_item(v, 500, 0)
	testing.expect_value(t, far, fr.Window_Read.Not_Source)
	_, none := fr.window_view_source(v, 1)
	testing.expect_value(t, none, fr.Window_Read.Out_Of_Range)
	testing.expect(t, window_owner_matches(&o, &p), "same plan")
	// The projection never fills the legacy fixed list.
	testing.expect_value(t, o.core.view.plan.steps[0].n_items, u32(0))
}

@(test)
owner_accepts_zero_count_and_reads_nothing :: proc(t: ^testing.T) {
	p, o, ok := open_with(t, ``, 1)
	if !ok {return}
	defer fp.release(&p)
	defer release_window_owner(&o)
	v, has := window_owner_view(&o)
	if !testing.expect(t, has, "view") {return}
	shape, r := fr.window_view_shape(v, 0)
	testing.expect_value(t, r, fr.Window_Read.Ok)
	testing.expect_value(t, shape.count, u32(0))
	testing.expect_value(t, shape.capacity, u32(1))
	testing.expect_value(t, fr.window_view_total(v), u32(0))
	_, first := fr.window_view_item(v, 0, 0)
	testing.expect_value(t, first, fr.Window_Read.Out_Of_Range)
}

@(test)
owner_bounds_254_open_and_255_rejected :: proc(t: ^testing.T) {
	items := many(254)
	defer delete(items)
	p, o, ok := open_with(t, items, 2)
	if !ok {return}
	v, _ := window_owner_view(&o)
	testing.expect_value(t, fr.window_view_total(v), u32(254))
	last, r := fr.window_view_item(v, 0, 253)
	testing.expect_value(t, r, fr.Window_Read.Ok)
	testing.expect_value(t, last, "x")
	_, edge := fr.window_view_item(v, 0, 254)
	testing.expect_value(t, edge, fr.Window_Read.Out_Of_Range)
	release_window_owner(&o)
	release_window_owner(&o) // idempotent
	fp.release(&p)

	over := many(255)
	defer delete(over)
	src := doc(over, 2)
	defer delete(src)
	q, d := fp.compile_checked(src, nil, context.allocator)
	defer fp.release(&q)
	testing.expect(t, d.code != .None, "the compiler refuses 255 operands")
	_, code := open_window_owner(&q, context.allocator)
	testing.expect_value(t, code, fp.Code.Internal)
}

@(test)
owner_rejects_legacy_missing_and_wrong_shape :: proc(t: ^testing.T) {
	src := doc(`"a"`, 1)
	defer delete(src)
	legacy, d := fp.compile(src, nil, context.allocator)
	defer fp.release(&legacy)
	if d.code == .None {
		_, code := open_window_owner(&legacy, context.allocator)
		testing.expect_value(t, code, fp.Code.Internal)
	}
	_, none := open_window_owner(nil, context.allocator)
	testing.expect_value(t, none, fp.Code.Internal)
	_, nothing := open_window_owner(&legacy, mem.Allocator{})
	testing.expect_value(t, nothing, fp.Code.Out_Of_Memory)
	zero: Window_Owner
	_, seen := window_owner_view(&zero)
	testing.expect_value(t, seen, false)
	testing.expect_value(t, window_owner_matches(&zero, &legacy), false)
	release_window_owner(&zero)
	// A plan with one step and no source is not the supported shape.
	two := `{"format":"noko-plan-1","id":"wf","entryStepId":"s","nodes":[{"id":"a","kind":"literal","text":"go"}],"steps":[{"id":"s","nodeId":"a"}],"transitions":[]}`
	plain, pd := fp.compile_checked(transmute([]u8)two, nil, context.allocator)
	defer fp.release(&plain)
	if pd.code == .None {
		_, code := open_window_owner(&plain, context.allocator)
		testing.expect_value(t, code, fp.Code.Internal)
	}
}

@(test)
owner_rejects_mismatched_plan_and_pairing :: proc(t: ^testing.T) {
	a, oa, ok := open_with(t, `"one","two"`, 2)
	if !ok {return}
	defer fp.release(&a)
	defer release_window_owner(&oa)
	b, ob, ok2 := open_with(t, `"one","twp"`, 2)
	if !ok2 {return}
	defer fp.release(&b)
	defer release_window_owner(&ob)
	testing.expect_value(t, window_owner_matches(&oa, &b), false)
	testing.expect_value(t, window_owner_matches(&ob, &a), false)
	c, oc, ok3 := open_with(t, `"one","two","three"`, 2)
	if !ok3 {return}
	defer fp.release(&c)
	defer release_window_owner(&oc)
	testing.expect_value(t, window_owner_matches(&oa, &c), false)
	testing.expect_value(t, window_owner_matches(&oa, nil), false)

	// A table built beside another view is never adopted and stays caller owned.
	v1, c1 := make_view(&a, context.allocator, true)
	testing.expect_value(t, c1, fp.Code.None)
	defer release_view(&v1)
	v2, c2 := make_view(&a, context.allocator, true)
	testing.expect_value(t, c2, fp.Code.None)
	defer release_view(&v2)
	table, tc := make_window_table(&a, &v2, context.allocator)
	testing.expect_value(t, tc, fp.Code.None)
	defer release_window_table(&table)
	_, code := adopt_window_owner(&a, v1, table, context.allocator)
	testing.expect_value(t, code, fp.Code.Internal)
	// The caller still owns the table, so it stays readable.
	text, readable := window_text(&table, 0, 1)
	testing.expect(t, readable && text == "two", "table untouched after refusal")
	// A paired table over the wrong source plan is refused too.
	_, wrong := adopt_window_owner(&b, v2, table, context.allocator)
	testing.expect_value(t, wrong, fp.Code.Internal)
	good, ok_code := adopt_window_owner(&a, v2, table, context.allocator)
	testing.expect_value(t, ok_code, fp.Code.None)
	// The adopted copy shares the heap bytes with the caller owned originals,
	// so only the core wrapper is freed here and the caller releases the rest.
	if good.core != nil {
		good.core^ = {}
		free(good.core, good.a)
	}
}

@(test)
view_rejects_invalid_and_truncated_items :: proc(t: ^testing.T) {
	plan: fr.Plan
	plan.n_steps = 3
	plan.steps[0].succ = .Fanout
	plan.steps[0].a, plan.steps[0].b, plan.steps[0].conc = 1, 2, 2
	plan.steps[1].role, plan.steps[1].follow = .Worker, 2
	plan.steps[2].role = .Join
	pool := []u8{'a', 'b', 'c', 'd'}
	items := []fr.Span{{0, 2}, {2, 2}}
	set := fr.Window_Set{items = items, pool = pool}
	set.rows[0] = {true, 1, 2, 0, 2, 2}
	v, ok := fr.window_view_make(&plan, &set)
	if !testing.expect(t, ok, "base set is valid") {return}
	text, r := fr.window_view_item(v, 0, 1)
	testing.expect_value(t, r, fr.Window_Read.Ok)
	testing.expect_value(t, text, "cd")
	// A truncated pool fails the whole set and every later read.
	set.pool = pool[:3]
	_, truncated := fr.window_view_make(&plan, &set)
	testing.expect_value(t, truncated, false)
	_, still := fr.window_view_item(v, 0, 1)
	testing.expect_value(t, still, fr.Window_Read.Corrupt)
	set.pool = pool
	// A span past the pool, wrapping offsets and oversize operands are corrupt.
	items[1] = {off = max(u32), len = 2}
	_, wrap := fr.window_view_make(&plan, &set)
	testing.expect_value(t, wrap, false)
	_, bad := fr.window_view_item(v, 0, 1)
	testing.expect_value(t, bad, fr.Window_Read.Corrupt)
	items[1] = {off = 0, len = u32(fr.MAX_TEXT_BYTES) + 1}
	_, big := fr.window_view_make(&plan, &set)
	testing.expect_value(t, big, false)
	items[1] = {2, 2}
	// Rows with too many operands, bad capacity or a short item list.
	set.rows[0].n = 255
	_, many_ok := fr.window_view_make(&plan, &set)
	testing.expect_value(t, many_ok, false)
	_, cap255 := fr.window_view_item(v, 0, 0)
	testing.expect_value(t, cap255, fr.Window_Read.Corrupt)
	set.rows[0].n = 3
	_, short := fr.window_view_make(&plan, &set)
	testing.expect_value(t, short, false)
	set.rows[0].n = 2
	set.rows[0].c = 3
	_, cap_bad := fr.window_view_make(&plan, &set)
	testing.expect_value(t, cap_bad, false)
	set.rows[0].c = 0
	_, cap_zero := fr.window_view_make(&plan, &set)
	testing.expect_value(t, cap_zero, false)
	// Zero and nil views fail closed.
	zero: fr.Window_View
	_, zr := fr.window_view_item(zero, 0, 0)
	testing.expect_value(t, zr, fr.Window_Read.Corrupt)
	_, zs := fr.window_view_source(zero, 0)
	testing.expect_value(t, zs, fr.Window_Read.Corrupt)
	testing.expect_value(t, fr.window_view_sources(zero), u32(0))
	_, nilp := fr.window_view_make(nil, nil)
	testing.expect_value(t, nilp, false)
}

@(test)
owner_allocation_failure_sweep_is_clean :: proc(t: ^testing.T) {
	src := doc(`"a","b"`, 2)
	defer delete(src)
	p, d := fp.compile_checked(src, nil, context.allocator)
	if !testing.expect_value(t, d.code, fp.Code.None) {return}
	defer fp.release(&p)
	failed := 0
	for at in 1 ..= 16 {
		fa := Fail_Alloc{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_proc, data = &fa}
		o, code := open_window_owner(&p, a)
		if code == .None {
			testing.expect(t, fa.count < at, "a late failure point never fires")
			release_window_owner(&o)
		} else {
			failed += 1
			testing.expect_value(t, code, fp.Code.Out_Of_Memory)
			testing.expect_value(t, o.core, nil)
		}
		testing.expect_value(t, fa.live, 0)
	}
	testing.expect(t, failed >= 3, "view, pool, plan, table pool and core can each fail")
}
