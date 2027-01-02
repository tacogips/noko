#+test
package flowplan

import "core:mem"
import "core:strings"
import "core:testing"

// Compiler tests for the checked window form. Helpers use the wt_ prefix.

@(private="file")
wt_join :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

// Quoted operands "i0","i1",... with a distinct text per index.
@(private="file")
wt_items :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< n {
		if i != 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, `"i`)
		strings.write_int(&b, i)
		strings.write_byte(&b, '"')
	}
	return strings.to_string(b)
}

@(private="file")
wt_name :: proc(k: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, 'i')
	strings.write_int(&b, k)
	return strings.to_string(b)
}

@(private="file")
wt_decl :: proc(items, concurrency, window: string) -> string {
	flag := wt_join(`,"window":`, window) if window != "" else ""
	return wt_join(`{"items":[`, items, `],"concurrency":`, concurrency, flag, `}`)
}

// One source s fans out to worker w and join j.
@(private="file")
wt_doc :: proc(decl: string, params := "", worker_extra := "") -> string {
	return wt_join(
		`{"format":"noko-plan-1","id":"wf","entryStepId":"s"`, params,
		`,"nodes":[{"id":"a","kind":"literal","text":"go"},{"id":"p","kind":"pass"}]`,
		`,"steps":[{"id":"s","nodeId":"a"},{"id":"w","nodeId":"p"`, worker_extra, `},{"id":"j","nodeId":"p"}]`,
		`,"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":`,
		decl, `}}]}`)
}

// Two chained sources. The join of the first fans out again.
@(private="file")
wt_chain :: proc(first, second: int) -> string {
	one := wt_decl(wt_items(first), "2", "true")
	two := wt_decl(wt_items(second), "2", "true")
	return wt_join(
		`{"format":"noko-plan-1","id":"wf","entryStepId":"s"`,
		`,"nodes":[{"id":"a","kind":"literal","text":"go"},{"id":"p","kind":"pass"}]`,
		`,"steps":[{"id":"s","nodeId":"a"},{"id":"w1","nodeId":"p"},{"id":"j1","nodeId":"p"},{"id":"w2","nodeId":"p"},{"id":"j2","nodeId":"p"}]`,
		`,"transitions":[`,
		`{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"j1","fanoutDecl":`, one, `}},`,
		`{"fromStepId":"j1","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":`, two, `}}]}`)
}

@(private="file")
wt_checked :: proc(src: string, bindings: []Binding = nil) -> (Plan, Diagnostic) {
	return compile_checked(transmute([]u8)src, bindings, context.allocator)
}

@(private="file")
wt_legacy :: proc(src: string, bindings: []Binding = nil) -> (Plan, Diagnostic) {
	return compile(transmute([]u8)src, bindings, context.allocator)
}

@(private="file")
wt_last :: proc(d: Diagnostic) -> Segment {
	return d.at.segments[d.at.count-1]
}

@(private="file")
wt_reject :: proc(t: ^testing.T, src: string, code: Code, phase: Phase) -> (d: Diagnostic) {
	plan, d2 := wt_checked(src)
	if plan != nil {release(&plan)}
	testing.expect_value(t, plan == nil, true)
	testing.expect_value(t, d2.code, code)
	testing.expect_value(t, d2.phase, phase)
	return d2
}

@(test)
window_counts_zero_one_seventeen_and_max :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for n in ([?]int{0, 1, 17, 254}) {
		plan, d := wt_checked(wt_doc(wt_decl(wt_items(n), "2", "true")))
		testing.expect_value(t, d.code, Code.None)
		defer release(&plan)
		mode, ok := plan_mode(&plan)
		testing.expect(t, ok && mode == .Checked_Window)
		total, _ := window_total(&plan)
		testing.expect_value(t, int(total), n)
		view, found := edge(&plan, 0)
		testing.expect(t, found && view.wave)
		testing.expect_value(t, view.items, u32(0)) // legacy view never lists operands
		w, wok := window_edge(&plan, 0)
		testing.expect(t, wok && w.tagged)
		testing.expect_value(t, int(w.count), n)
		testing.expect_value(t, w.concurrency, u32(2))
		for k in 0 ..< n {
			text, has_text := window_item_text(&plan, 0, u32(k))
			testing.expect(t, has_text && text == wt_name(k))
		}
		_, past := window_item_text(&plan, 0, u32(n))
		testing.expect_value(t, past, false)
		// Legacy item accessors never expose window operands.
		_, legacy := item(&plan, 0, 0)
		testing.expect_value(t, legacy, false)
	}
}

@(test)
window_empty_and_singleton_accept_capacity_one_or_two :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for n in ([?]int{0, 1}) {
		for c in ([?]string{"1", "2"}) {
			plan, d := wt_checked(wt_doc(wt_decl(wt_items(n), c, "true")))
			testing.expect_value(t, d.code, Code.None)
			w, _ := window_edge(&plan, 0)
			testing.expect(t, w.tagged && int(w.count) == n)
			release(&plan)
		}
	}
	// A legacy singleton still rejects capacity two and an empty list.
	legacy_decl := wt_decl(wt_items(1), "2", "")
	d := wt_reject(t, wt_doc(legacy_decl), .Invalid_Value, .Schema)
	testing.expect_value(t, wt_last(d).field, "concurrency")
	wt_reject(t, wt_doc(wt_decl("", "1", "")), .Count_Limit, .Schema)
}

@(test)
window_key_is_closed_without_opt_in :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	src := wt_doc(wt_decl(wt_items(2), "2", "true"))
	plan, d := wt_legacy(src)
	testing.expect_value(t, plan == nil, true)
	testing.expect_value(t, d.code, Code.Unsupported)
	testing.expect_value(t, d.phase, Phase.Schema)
	// The key is reported as the third unknown member of the declaration.
	testing.expect(t, d.at.count >= 2)
	testing.expect_value(t, d.at.segments[d.at.count-2].field, "member")
	testing.expect_value(t, wt_last(d).index, u32(2))
	// The same source in the legacy format rejects the key even when opted in.
	local, _ := strings.replace(src, "noko-plan-1", "noko-local-v1", 1, context.temp_allocator)
	d = wt_reject(t, local, .Unsupported, .Schema)
	testing.expect_value(t, d.at.segments[d.at.count-2].field, "member")
}

@(test)
window_checked_mode_keeps_legacy_sources_and_digests :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	src := wt_doc(wt_decl(wt_items(3), "2", ""))
	legacy, d1 := wt_legacy(src)
	checked, d2 := wt_checked(src)
	defer release(&legacy)
	defer release(&checked)
	testing.expect_value(t, d1.code, Code.None)
	testing.expect_value(t, d2.code, Code.None)
	a, _ := summary(&legacy)
	b, _ := summary(&checked)
	testing.expect_value(t, a.revision, b.revision)
	testing.expect_value(t, a.instance, b.instance)
	w, _ := window_edge(&checked, 0)
	testing.expect_value(t, w.tagged, false)
	size, ok := item(&checked, 0, 2)
	testing.expect(t, ok && size == 2)
	mode, _ := plan_mode(&legacy)
	testing.expect_value(t, mode, Plan_Mode.Legacy)
}

@(test)
window_flag_must_be_literal_true :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d := wt_reject(t, wt_doc(wt_decl(wt_items(1), "1", "false")), .Invalid_Value, .Schema)
	testing.expect_value(t, wt_last(d).field, "window")
	for bad in ([?]string{`"true"`, `1`, `[]`, `{}`}) {
		d = wt_reject(t, wt_doc(wt_decl(wt_items(1), "1", bad)), .Wrong_Type, .Schema)
		testing.expect_value(t, wt_last(d).field, "window")
	}
	plan, d3 := wt_checked(wt_doc(wt_decl(wt_items(1), "1", "null")))
	testing.expect_value(t, plan == nil, true)
	testing.expect(t, d3.code != .None)
	d = wt_reject(t, wt_doc(wt_join(`{"items":["x"],"concurrency":1,"window":true,"window":true}`)), .Duplicate_Key, .Schema)
	testing.expect(t, d.has_related)
	wt_reject(t, wt_doc(wt_join(`{"items":["x"],"concurrency":1,"window":true,"extra":1}`)), .Unsupported, .Schema)
}

@(test)
window_concurrency_is_one_or_two_even_when_empty :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for n in ([?]int{0, 1, 17}) {
		for c in ([?]string{"0", "3", "-1", "1.5", `"2"`, "99999999999"}) {
			plan, d := wt_checked(wt_doc(wt_decl(wt_items(n), c, "true")))
			testing.expect_value(t, plan == nil, true)
			testing.expect(t, d.code == .Invalid_Value || d.code == .Wrong_Type)
			testing.expect_value(t, d.phase, Phase.Schema)
		}
	}
}

@(test)
window_overflow_and_precise_failure_order :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// 255 operands fail at the 255th, before concurrency is checked.
	d := wt_reject(t, wt_doc(wt_decl(wt_items(255), "9", "true")), .Count_Limit, .Schema)
	testing.expect_value(t, wt_last(d).index, u32(254))
	// A malformed flag precedes the operand count and the concurrency.
	d = wt_reject(t, wt_doc(wt_decl(wt_items(255), "9", "false")), .Invalid_Value, .Schema)
	testing.expect_value(t, wt_last(d).field, "window")
	// A bad operand precedes a bad concurrency.
	wt_reject(t, wt_doc(wt_decl(`""`, "9", "true")), .Invalid_Text, .Schema)
	// Cumulative limit across declarations is exact at 254 and fails at 255.
	plan, dg := wt_checked(wt_chain(127, 127))
	testing.expect_value(t, dg.code, Code.None)
	total, _ := window_total(&plan)
	testing.expect_value(t, total, u32(254))
	release(&plan)
	d = wt_reject(t, wt_chain(127, 128), .Count_Limit, .Schema)
	testing.expect_value(t, wt_last(d).index, u32(127))
	// A schema failure precedes an unknown join step.
	bad := wt_join(`{"format":"noko-plan-1","id":"wf","entryStepId":"s","nodes":[{"id":"a","kind":"literal","text":"go"}],`,
		`"steps":[{"id":"s","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout",`,
		`"targetStepId":"nope","joinStepId":"nope","fanoutDecl":{"items":[],"concurrency":1,"window":false}}}]}`)
	wt_reject(t, bad, .Invalid_Value, .Schema)
	// With a valid declaration the same shape fails later in the graph phase.
	good := strings.replace(bad, `"window":false`, `"window":true`, 1, context.temp_allocator) or_else bad
	wt_reject(t, good, .Missing_Target, .Graph)
}

@(test)
window_cumulative_count_is_checked_in_the_schema_pass :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Counting runs over every declaration before any graph analysis.
	src := wt_chain(200, 55)
	wt_reject(t, src, .Count_Limit, .Schema)
	plan, d := wt_checked(wt_chain(200, 54))
	testing.expect_value(t, d.code, Code.None)
	release(&plan)
}

@(test)
window_operands_resolve_parameters_and_keep_equal_values_distinct :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	params := `,"parameters":[{"name":"p","type":"text","default":"dflt"},{"name":"q","type":"text"}]`
	decl := `{"items":["same",{"param":"q"},"same",{"param":"p"},{"param":"q"}],"concurrency":2,"window":true}`
	src := wt_doc(decl, params)
	_, missing := wt_checked(src)
	testing.expect_value(t, missing.code, Code.Missing_Binding)
	unicode := "café \"q\" \\ \n x"
	plan, d := wt_checked(src, []Binding{{"q", unicode}})
	testing.expect_value(t, d.code, Code.None)
	want := [?]string{"same", unicode, "same", "dflt", unicode}
	for text, k in want {
		got, ok := window_item_text(&plan, 0, u32(k))
		testing.expect(t, ok && got == text)
		size, sized := window_item_size(&plan, 0, u32(k))
		testing.expect(t, sized && int(size) == len(text))
	}
	// The plan owns its text. Changing the caller's source cannot alter it.
	mutable, _ := strings.clone(src, context.temp_allocator)
	again, d2 := compile_checked(transmute([]u8)mutable, []Binding{{"q", unicode}}, context.allocator)
	testing.expect_value(t, d2.code, Code.None)
	mem.set(rawptr(raw_data(mutable)), 'x', len(mutable))
	got, _ := window_item_text(&again, 0, 1)
	testing.expect_value(t, got, unicode)
	a, _ := summary(&plan)
	b, _ := summary(&again)
	testing.expect_value(t, a.revision, b.revision)
	testing.expect_value(t, a.instance, b.instance)
	release(&plan)
	release(&again)
	_, gone := window_item_text(&plan, 0, 0)
	testing.expect_value(t, gone, false)
	// A binding changes the instance and keeps the revision.
	p1, _ := wt_checked(src, []Binding{{"q", "one"}})
	p2, _ := wt_checked(src, []Binding{{"q", "two"}})
	s1, _ := summary(&p1)
	s2, _ := summary(&p2)
	testing.expect_value(t, s1.revision, s2.revision)
	testing.expect(t, s1.instance != s2.instance)
	release(&p1)
	release(&p2)
}

@(test)
window_text_bounds_and_operand_order_identity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	params := `,"parameters":[{"name":"q","type":"text"}]`
	src := wt_doc(`{"items":[{"param":"q"}],"concurrency":1,"window":true}`, params)
	exact, _ := strings.repeat("x", 4096, context.temp_allocator)
	plan, d := wt_checked(src, []Binding{{"q", exact}})
	testing.expect_value(t, d.code, Code.None)
	size, _ := window_item_size(&plan, 0, 0)
	testing.expect_value(t, size, u32(4096))
	release(&plan)
	over, _ := strings.repeat("x", 4097, context.temp_allocator)
	plan, d = wt_checked(src, []Binding{{"q", over}})
	testing.expect_value(t, plan == nil, true)
	testing.expect_value(t, d.code, Code.Invalid_Text)
	testing.expect_value(t, d.at.root, Root.Bindings)
	// Order is part of the revision.
	ab, _ := wt_checked(wt_doc(`{"items":["a","b"],"concurrency":1,"window":true}`))
	ba, _ := wt_checked(wt_doc(`{"items":["b","a"],"concurrency":1,"window":true}`))
	sa, _ := summary(&ab)
	sb, _ := summary(&ba)
	testing.expect(t, sa.revision != sb.revision)
	release(&ab)
	release(&ba)
}

@(test)
window_roles_and_policy_still_apply :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	decl := wt_decl(wt_items(2), "2", "true")
	// An advisory policy on a worker step is invalid.
	policy := `,"failurePolicy":{"kind":"advisory","text":"later"}`
	wt_reject(t, wt_doc(decl, "", policy), .Invalid_Policy, .Graph)
	// A worker that routes onward conflicts with its role.
	src := wt_doc(decl)
	src = strings.replace(src, `}}}]}`, `}}},{"fromStepId":"w","target":{"kind":"local","toStepId":"j"}}]}`, 1, context.temp_allocator) or_else src
	wt_reject(t, src, .Role_Conflict, .Graph)
	// A worker equal to the source is a role conflict.
	same := strings.replace(wt_doc(decl), `"targetStepId":"w"`, `"targetStepId":"s"`, 1, context.temp_allocator) or_else ""
	wt_reject(t, same, .Role_Conflict, .Graph)
}

@(test)
window_failed_compile_returns_zero_owner_and_releases_everything :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)
	src := wt_doc(wt_decl(wt_items(17), "2", "true"))
	for bad in ([]string{src, wt_doc(wt_decl(wt_items(255), "2", "true")), wt_doc(wt_decl(wt_items(1), "2", "false"))}) {
		plan, _ := compile_checked(transmute([]u8)bad, nil, a)
		release(&plan)
		release(&plan) // a second release is harmless
		testing.expect_value(t, plan == nil, true)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
}

@(private="file")
Wt_Failing :: struct {
	inner: mem.Allocator,
	calls, fail_at: int,
}

@(private="file")
wt_failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Wt_Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old, old_size, loc)
}

@(test)
window_allocation_failure_sweep_leaves_no_owner :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	src := wt_doc(wt_decl(wt_items(17), "2", "true"))
	failed, succeeded := 0, 0
	for at in 1 ..= 10 {
		f := Wt_Failing{inner = mem.tracking_allocator(&track), fail_at = at}
		plan, d := compile_checked(transmute([]u8)src, nil, {wt_failing_proc, &f})
		if plan == nil {
			failed += 1
			testing.expect_value(t, d.code, Code.Out_Of_Memory)
		} else {
			succeeded += 1
			testing.expect_value(t, d.code, Code.None)
			release(&plan)
		}
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	testing.expect(t, failed > 0 && succeeded > 0)
}
