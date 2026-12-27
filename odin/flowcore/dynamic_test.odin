#+test
package flowcore

// Expected values are typed by hand. Nothing here derives them from the code
// under test.

import "core:strings"
import "core:testing"

@(private = "file")
spans_new :: proc() -> ^[MAX_DYNAMIC_ITEMS]Span {
	return new([MAX_DYNAMIC_ITEMS]Span)
}

// Checks items_find and items_decode on a private copy of source.
@(private = "file")
expect_items :: proc(t: ^testing.T, source, pointer: string, want: []string, loc := #caller_location) {
	text := transmute([]u8)strings.clone(source)
	defer delete(text)
	spans := spans_new()
	defer free(spans)
	n, why := items_find(text, pointer, spans)
	testing.expect_value(t, why, Items_Refusal.None, loc = loc)
	testing.expect_value(t, string(text), source, loc = loc) // finding changes nothing
	if !testing.expect_value(t, n, u32(len(want)), loc = loc) {return}
	items_decode(text, spans, n)
	for w, i in want {
		testing.expect_value(t, string(text[spans[i].off:][:spans[i].len]), w, loc = loc)
	}
}

@(private = "file")
refusal_of :: proc(source, pointer: string) -> Items_Refusal {
	spans := spans_new()
	defer free(spans)
	n, why := items_find(transmute([]u8)source, pointer, spans)
	if why != .None && n != 0 {return .None} // a refusal gives no item
	return why
}

@(test)
items_are_read_as_written_by_hand :: proc(t: ^testing.T) {
	VECTOR :: `{"x/y":[0, ["a\n\u00e9", {"k" : [1, "p q\u0041"]}, 1.0e5, "\ud83d\ude00", true]]}`
	expect_items(t, VECTOR, "/x~1y/1", {"a\n\u00e9", `{"k":[1,"p q\u0041"]}`, "1.0e5", "\U0001F600", "true"})
	// The last of two equal names wins, also when one is spelled with an escape.
	expect_items(t, `{"a":[1],"a":[2]}`, "/a", {"2"})
	expect_items(t, `{"a":[1],"\u0061":[3]}`, "/a", {"3"})
	expect_items(t, `{"m~n":[1]}`, "/m~0n", {"1"})
	expect_items(t, `{"":[7]}`, "/", {"7"})
	expect_items(t, ` [ "a" , "b" ] `, "", {"a", "b"})
	expect_items(t, `[[1],[2]]`, "/1", {"2"})
	expect_items(t, `[[1],[2]]`, "/0", {"1"})
	expect_items(t, `{"a":{"}":"[","b":[null]}}`, "/a/b", {"null"})
	expect_items(t, `[]`, "", {})
	for pointer in ([?]string{"/01", "/-", "/2", "/9999999999", "/x"}) {
		testing.expectf(t, refusal_of(`[[1],[2]]`, pointer) == .Missing, "%s", pointer)
	}
}

@(test)
item_refusals_name_their_rule :: proc(t: ^testing.T) {
	dependency_graph_validation_is_all_or_nothing(t)
	testing.expect_value(t, refusal_of(`{`, ""), Items_Refusal.Json)
	testing.expect_value(t, refusal_of(`[1] x`, ""), Items_Refusal.Json)
	deep := strings.concatenate({strings.repeat("[", 65, context.temp_allocator), strings.repeat("]", 65, context.temp_allocator)}, context.temp_allocator)
	defer free_all(context.temp_allocator)
	testing.expect_value(t, refusal_of(deep, ""), Items_Refusal.Json)
	testing.expect_value(t, refusal_of(`{}`, "/a"), Items_Refusal.Missing)
	testing.expect_value(t, refusal_of(`{"a":1}`, "/a/b"), Items_Refusal.Missing)
	testing.expect_value(t, refusal_of(`{"a":1}`, "/a"), Items_Refusal.Type)
	testing.expect_value(t, refusal_of(`"a"`, ""), Items_Refusal.Type)
	for bad in ([?]string{`[""]`, `["  "]`, `["a\u0000b"]`, `["ok",""]`}) {
		testing.expectf(t, refusal_of(bad, "") == .Text, "%s", bad)
	}

	// 254 elements pass, 255 fail.
	ones := strings.repeat("1,", 253, context.temp_allocator)
	testing.expect_value(t, refusal_of(strings.concatenate({"[", ones, "1]"}, context.temp_allocator), ""), Items_Refusal.None)
	testing.expect_value(t, refusal_of(strings.concatenate({"[", ones, "1,1]"}, context.temp_allocator), ""), Items_Refusal.Count)

	// An item of 4096 bytes passes, 4097 fail: a string and a compact object.
	long := strings.repeat("a", 4096, context.temp_allocator)
	testing.expect_value(t, refusal_of(strings.concatenate({`["`, long, `"]`}, context.temp_allocator), ""), Items_Refusal.None)
	testing.expect_value(t, refusal_of(strings.concatenate({`["`, long, `a"]`}, context.temp_allocator), ""), Items_Refusal.Text)
	// {"k":"…"} is 8 bytes around the value.
	body := strings.repeat("a", 4088, context.temp_allocator)
	testing.expect_value(t, refusal_of(strings.concatenate({`[{ "k" : "`, body, `" }]`}, context.temp_allocator), ""), Items_Refusal.None)
	testing.expect_value(t, refusal_of(strings.concatenate({`[{"k":"`, body, `a"}]`}, context.temp_allocator), ""), Items_Refusal.Text)

	// 65,536 bytes of source pass, one more fails before the scan.
	pad := strings.repeat(" ", 65534, context.temp_allocator)
	testing.expect_value(t, refusal_of(strings.concatenate({"[", pad, "]"}, context.temp_allocator), ""), Items_Refusal.None)
	testing.expect_value(t, refusal_of(strings.concatenate({"[", pad, " ]"}, context.temp_allocator), ""), Items_Refusal.Source_Size)

	// The seven stored texts, and nothing near them.
	testing.expect_value(t, items_failure(.None), "")
	testing.expect_value(t, items_failure(.Count), `{"status":"failed","op":"fanout","reason":"items_count"}`)
	testing.expect_value(t, items_failure(.Join_Size), `{"status":"failed","op":"fanout","reason":"join_size"}`)
	count := 0
	for why in Items_Refusal {
		if why == .None || why > .Join_Size {continue}
		count += 1
		testing.expect(t, items_failure_known(transmute([]u8)items_failure(why)))
	}
	testing.expect_value(t, count, 7)
	testing.expect_value(t, items_failure(.Dependency_Id), `{"status":"failed","op":"fanout","reason":"branch_id"}`)
	testing.expect_value(t, items_failure(.Dependency_Parents), `{"status":"failed","op":"fanout","reason":"branch_parents"}`)
	testing.expect_value(t, items_failure(.Dependency_Cycle), `{"status":"failed","op":"fanout","reason":"branch_cycle"}`)
	for why in ([3]Items_Refusal{.Dependency_Id, .Dependency_Parents, .Dependency_Cycle}) {
		text := transmute([]u8)items_failure(why)
		testing.expect(t, dependency_failure_known(text) && !items_failure_known(text))
	}
	for other in ([?]string{"", `{"status":"failed","op":"fanout","reason":"other"}`, `{"status":"failed","op":"fanout","reason":"items_count"} `}) {
		testing.expectf(t, !items_failure_known(transmute([]u8)other), "%q", other)
	}
	testing.expect_value(t, escaped_size(transmute([]u8)string("a\"\\\x01")), 1 + 2 + 2 + 6)
}

@(test)
decoding_in_place_equals_decoding_apart :: proc(t: ^testing.T) {
	SOURCE :: `["a\"","a\\","a\/","a\b","a\f","a\n","a\r","a\t","\u0041","\u00E9","\u20ac","\ud83d\ude00x\u0041", { "a" : "b \" c" , "d":[ 1 , 2 ] },  -1.5E+3 , false]`
	text := transmute([]u8)strings.clone(SOURCE)
	defer delete(text)
	spans := spans_new()
	defer free(spans)
	n, why := items_find(text, "", spans)
	if !testing.expect_value(t, why, Items_Refusal.None) || !testing.expect_value(t, n, u32(15)) {return}
	apart: [15][64]u8
	sizes: [15]int
	for k in 0 ..< 15 {
		size, fits := item_text(text[spans[k].off:][:spans[k].len], apart[k][:])
		testing.expect(t, fits)
		sizes[k] = size
	}
	items_decode(text, spans, n)
	for k in 0 ..< 15 {
		testing.expect_value(t, string(text[spans[k].off:][:spans[k].len]), string(apart[k][:sizes[k]]))
	}
	testing.expect_value(t, string(apart[11][:sizes[11]]), "\U0001F600xA")
	testing.expect_value(t, string(apart[12][:sizes[12]]), `{"a":"b \" c","d":[1,2]}`)
}

@(private = "file")
open_wave :: proc(t: ^testing.T, limit, n, c: u32) -> (s: Sched, ok: bool) {
	plan := new(Plan)
	defer free(plan)
	plan.admitted = true
	s = sched_init(plan, 1, limit) or_return
	source := sched_issue(&s) or_return
	sched_open_dynamic(&s, source, {kind = .Fanout, worker = 1, join = 2, n = n, c = c}) or_return
	return s, true
}

@(test)
a_free_slot_takes_the_next_item :: proc(t: ^testing.T) {
	s, ok := open_wave(t, 16, 4, 2)
	if !testing.expect(t, ok) {return}
	first, a := sched_issue(&s)
	second, b := sched_issue(&s)
	testing.expect(t, a && b && first.item == 0 && second.item == 1 && first.wave == 1 && second.serial == 3)
	_, full := sched_issue(&s)
	testing.expect(t, !full)
	// Item 1 finishes first; item 2 starts while item 0 is still live.
	testing.expect(t, sched_settle_success(&s, second, {}))
	third, c := sched_issue(&s)
	testing.expect(t, c && third.item == 2 && third.serial == 4 && sched_is_live(&s, first))
	testing.expect(t, sched_settle_success(&s, third, {}))
	fourth, d := sched_issue(&s)
	testing.expect(t, d && fourth.item == 3)
	testing.expect(t, sched_settle_success(&s, first, {}))
	testing.expect(t, !s.has_ready)
	testing.expect(t, sched_settle_success(&s, fourth, {}))
	testing.expect_value(t, s.joins, u32(1))
	join, e := sched_issue(&s)
	testing.expect(t, e && join.step == 2 && join.wave == 0 && join.item == 0 && join.serial == 6)
}

@(test)
the_whole_wave_must_fit_the_budget :: proc(t: ^testing.T) {
	// Source, three items and the join: five issues.
	exact, ok := open_wave(t, 5, 3, 2)
	if !testing.expect(t, ok) {return}
	for k in 0 ..< 3 {
		ticket, issued := sched_issue(&exact)
		testing.expect(t, issued && ticket.item == u32(k))
		testing.expect(t, sched_settle_success(&exact, ticket, {}))
	}
	join, last := sched_issue(&exact)
	testing.expect(t, last && join.serial == 5 && join.step == 2)

	short, fine := open_wave(t, 4, 3, 2)
	if !testing.expect(t, fine) {return}
	_, issued := sched_issue(&short)
	testing.expect(t, !issued)
	testing.expect_value(t, short.cause, Term.Step_Limit)
	testing.expect_value(t, short.used, u32(1))
	testing.expect_value(t, short.live_n, u32(0))
}

@(test)
an_empty_wave_readies_the_join :: proc(t: ^testing.T) {
	s, ok := open_wave(t, 4, 0, 1)
	if !testing.expect(t, ok) {return}
	testing.expect(t, !s.has_wave)
	testing.expect_value(t, s.joins, u32(1))
	join, issued := sched_issue(&s)
	testing.expect(t, issued && join.serial == 2 && join.wave == 0 && join.step == 2)
}

@(test)
the_old_settle_refuses_a_dynamic_route :: proc(t: ^testing.T) {
	plan := new(Plan)
	defer free(plan)
	plan.admitted = true
	s, ok := sched_init(plan, 1, 8)
	if !testing.expect(t, ok) {return}
	source, issued := sched_issue(&s)
	testing.expect(t, issued)
	// A dynamic source routes with no item count, so a runner without the
	// feature fails closed.
	testing.expect(t, sched_settle_success(&s, source, {kind = .Fanout, worker = 1, join = 2, c = 1}))
	testing.expect(t, sched_terminal(&s))
	testing.expect_value(t, s.cause, Term.Internal)
	// And the dynamic form refuses what is out of range.
	other, fine := sched_init(plan, 1, 8)
	if !testing.expect(t, fine) {return}
	ticket, _ := sched_issue(&other)
	testing.expect(t, !sched_open_dynamic(&other, ticket, {kind = .Fanout, n = 255, c = 1}))
	testing.expect(t, !sched_open_dynamic(&other, ticket, {kind = .Fanout, n = 1, c = 3}))
	testing.expect(t, !sched_open_dynamic(&other, ticket, {kind = .Local}))
	testing.expect(t, sched_is_live(&other, ticket))
}

@(private = "file")
dependency_graph_validation_is_all_or_nothing :: proc(t: ^testing.T) {
	spans: [MAX_DYNAMIC_ITEMS]Span
	graph: Dependency_Graph
	for row in ([?]struct{text: string, why: Items_Refusal}{
		{`[]`, .None},
		{`[{"id":"a","deps":[]}]`, .None},
		{`[{"id":0,"id":"a","deps":[]}]`, .None},
		{`[{"id":"a","deps":[]},{"id":"\u0061","deps":[]}]`, .Dependency_Id},
		{`[{"id":"\u0000","deps":[]}]`, .Dependency_Id},
		{`[{"id":42,"deps":[]}]`, .Dependency_Id},
		{`[{"id":"a"}]`, .Dependency_Parents},
		{`[{"id":"a","deps":"a"}]`, .Dependency_Parents},
		{`[{"id":"a","deps":[0]}]`, .Dependency_Parents},
		{`[{"id":"a","deps":["a"]}]`, .Dependency_Parents},
		{`[{"id":"a","deps":["absent"]}]`, .Dependency_Parents},
		{`[{"id":"a","deps":["b","\u0062"]},{"id":"b","deps":[]}]`, .Dependency_Parents},
		{`[{"id":"root","deps":[]},{"id":"a","deps":["b"]},{"id":"b","deps":["a"]}]`, .Dependency_Cycle},
		{`[{"id":"d","deps":["b","c"]},{"id":"b","deps":["a"]},{"id":"c","deps":["a"]},{"id":"a","deps":[]}]`, .None},
	}) {
		raw := transmute([]u8)row.text
		n, why := items_find(raw, "", &spans)
		if !testing.expect_value(t, why, Items_Refusal.None) {return}
		testing.expect_value(t, dependency_find(raw, spans[:n], "/id", "/deps", &graph), row.why)
	}
	for bytes in ([2]int{128, 129}) {
		id := strings.repeat("é", bytes / 2, context.temp_allocator)
		tail := "x" if bytes == 129 else ""
		text := strings.concatenate({`[["`, id, tail, `",[]]]`}, context.temp_allocator)
		raw := transmute([]u8)text
		n, why := items_find(raw, "", &spans)
		if !testing.expect_value(t, why, Items_Refusal.None) {return}
		testing.expect_value(t, dependency_find(raw, spans[:n], "/0", "/1", &graph),
			Items_Refusal.None if bytes == 128 else Items_Refusal.Dependency_Id)
	}
}
