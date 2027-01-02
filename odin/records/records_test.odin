#+test
package records

import "core:encoding/json"
import "core:testing"

@(private = "file")
set :: proc(t: ^testing.T, s: ^Store, scope, key, value: string, expected: u64) -> (Decision, Error) {
	return apply(s, scope, .Ordinary, key, .Set, expected, value, "t")
}

@(private = "file")
del :: proc(s: ^Store, scope, key: string, expected: u64) -> (Decision, Error) {
	return apply(s, scope, .Ordinary, key, .Delete, expected, "", "t")
}

@(test)
revisions_are_monotone_and_the_fence_survives_delete :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	d, err := set(t, &s, "w", "k", `"a"`, 0)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, d.revision, u64(1))
	testing.expect(t, d.created)
	d, err = set(t, &s, "w", "k", `"b"`, 1)
	testing.expect_value(t, d.revision, u64(2))
	testing.expect(t, !d.created)
	// A stale writer conflicts.
	_, err = set(t, &s, "w", "k", `"c"`, 1)
	testing.expect_value(t, err, Error.Conflict)
	// A stale delete conflicts too.
	_, err = del(&s, "w", "k", 1)
	testing.expect_value(t, err, Error.Conflict)
	d, err = del(&s, "w", "k", 2)
	testing.expect_value(t, d.verdict, Verdict.Applied)
	testing.expect_value(t, d.revision, u64(3))
	_, found := get(&s, "w", .Ordinary, "k")
	testing.expect(t, !found)
	// The workflow sees a miss. The typed reader still sees the fence.
	testing.expect_value(t, head_of(&s, "w", .Ordinary, "k").revision, u64(3))
	// A second matching delete is a no-op that does not advance.
	d, err = del(&s, "w", "k", 3)
	testing.expect_value(t, d.verdict, Verdict.Noop)
	testing.expect_value(t, head_of(&s, "w", .Ordinary, "k").revision, u64(3))
	// Recreation refuses zero and the stale revision and accepts the fence.
	_, err = set(t, &s, "w", "k", `"n"`, 0)
	testing.expect_value(t, err, Error.Conflict)
	_, err = set(t, &s, "w", "k", `"n"`, 2)
	testing.expect_value(t, err, Error.Conflict)
	d, err = set(t, &s, "w", "k", `"n"`, 3)
	testing.expect_value(t, d.revision, u64(4))
	testing.expect(t, d.created)
}

@(test)
delete_of_a_missing_stream_is_a_noop_only_at_zero :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	d, err := del(&s, "w", "none", 0)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, d.verdict, Verdict.Noop)
	testing.expect_value(t, len(s.entries), 0)
	_, err = del(&s, "w", "none", 5)
	testing.expect_value(t, err, Error.Conflict)
}

@(test)
two_writers_at_one_parent_have_one_winner :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	_, e1 := set(t, &s, "w", "k", `1`, 0)
	_, e2 := set(t, &s, "w", "k", `2`, 0)
	testing.expect_value(t, e1, Error.None)
	testing.expect_value(t, e2, Error.Conflict)
	v, _ := get(&s, "w", .Ordinary, "k")
	testing.expect_value(t, v, "1")
	// write against delete
	_, e3 := del(&s, "w", "k", 1)
	_, e4 := set(t, &s, "w", "k", `3`, 1)
	testing.expect_value(t, e3, Error.None)
	testing.expect_value(t, e4, Error.Conflict)
}

@(test)
scopes_and_kinds_are_isolated :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "fixture", "k", `42`, 0)
	set(t, &s, "other", "k", `99`, 0)
	v, _ := get(&s, "fixture", .Ordinary, "k")
	testing.expect_value(t, v, "42")
	_, ok := del(&s, "other", "k", 1)
	testing.expect_value(t, ok, Error.None)
	v, _ = get(&s, "fixture", .Ordinary, "k")
	testing.expect_value(t, v, "42")
	_, err := apply(&s, "fixture", .Internal, "noko/page-state/61", .Set, 0, `{"count":1}`, "t")
	testing.expect_value(t, err, Error.None)
	// Internal rows never surface in ordinary counts or lists.
	testing.expect_value(t, live_count(&s, "fixture", .Ordinary), 1)
	keys := list(&s, "fixture", "", 100, 0)
	defer delete(keys)
	testing.expect_value(t, len(keys), 1)
	_, found := get(&s, "fixture", .Ordinary, "noko/page-state/61")
	testing.expect(t, !found)
	_, err = apply(&s, "", .Ordinary, "k", .Set, 0, `1`, "t")
	testing.expect_value(t, err, Error.Bad_Scope)
}

@(test)
admission_rejects_reserved_blank_and_long_keys :: proc(t: ^testing.T) {
	testing.expect_value(t, admit_key("noko/page-state/61"), Error.Reserved_Key)
	testing.expect_value(t, admit_key("noko/gateway/x"), Error.Reserved_Key)
	testing.expect_value(t, admit_key("noko/page-state"), Error.None)
	testing.expect_value(t, admit_key("Noko/page-state/61"), Error.None)
	testing.expect_value(t, admit_key("noko%2Fpage-state/61"), Error.None)
	testing.expect_value(t, admit_key(""), Error.Bad_Key)
	testing.expect_value(t, admit_key(" \t\n"), Error.Bad_Key)
	testing.expect_value(t, admit_key("a\x00z"), Error.None)
	long: [MAX_KEY + 1]u8
	for i in 0 ..< len(long) {
		long[i] = 'k'
	}
	testing.expect_value(t, admit_key(string(long[:MAX_KEY])), Error.None)
	testing.expect_value(t, admit_key(string(long[:])), Error.Bad_Key)
	testing.expect_value(t, admit_page_key("noko/page-state/61"), Error.None)
	testing.expect_value(t, admit_page_key("a"), Error.Bad_Key)
	testing.expect(t, valid_scope("x"))
	testing.expect(t, !valid_scope(""))
	scope: [MAX_SCOPE + 1]u8
	for i in 0 ..< len(scope) {
		scope[i] = 's'
	}
	testing.expect(t, valid_scope(string(scope[:MAX_SCOPE])))
	testing.expect(t, !valid_scope(string(scope[:])))
}

@(test)
list_pages_are_literal_and_ordered :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	for k in ([]string{"a%1", "a%2", "a_3", "a\x00z", "b"}) {
		set(t, &s, "w", k, `1`, 0)
	}
	keys := list(&s, "w", "a%", 100, 0)
	defer delete(keys)
	testing.expect_value(t, len(keys), 2)
	testing.expect_value(t, keys[0], "a%1")
	paged := list(&s, "w", "a%", 100, 1)
	defer delete(paged)
	testing.expect_value(t, len(paged), 1)
	testing.expect_value(t, paged[0], "a%2")
	nul := list(&s, "w", "a\x00", 100, 0)
	defer delete(nul)
	testing.expect_value(t, len(nul), 1)
	past := list(&s, "w", "", 3, 99)
	defer delete(past)
	testing.expect_value(t, len(past), 0)
	_, _, perr := admit_page(101, 0)
	testing.expect_value(t, perr, Error.Bad_Page)
	_, _, perr = admit_page(1, MAX_OFFSET + 1)
	testing.expect_value(t, perr, Error.Bad_Page)
	lim, off, perr2 := admit_page(0, 0)
	testing.expect_value(t, perr2, Error.None)
	testing.expect_value(t, lim, DEFAULT_LIMIT)
	testing.expect_value(t, off, 0)
}

@(test)
value_size_edge_is_exact :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	big := make([]u8, MAX_JSON + 1)
	defer delete(big)
	for i in 0 ..< len(big) {
		big[i] = 'x'
	}
	_, err := set(t, &s, "w", "k", string(big[:MAX_JSON]), 0)
	testing.expect_value(t, err, Error.None)
	_, err = set(t, &s, "w", "k2", string(big), 0)
	testing.expect_value(t, err, Error.Too_Large)
	testing.expect_value(t, head_of(&s, "w", .Ordinary, "k2").exists, false)
}

@(test)
decide_hits_the_signed_maximum :: proc(t: ^testing.T) {
	top := u64(max(i64))
	d := decide(.Set, Head{exists = true, live = true, revision = top}, top, {})
	testing.expect_value(t, d.verdict, Verdict.Overflow)
	d = decide(.Set, Head{exists = true, live = true, revision = top - 1}, top - 1, {})
	testing.expect_value(t, d.verdict, Verdict.Applied)
	testing.expect_value(t, d.revision, top)
	d = decide(.Delete, Head{exists = true, live = false, revision = top}, top, {})
	testing.expect_value(t, d.verdict, Verdict.Noop)
}

@(private = "file")
query_for :: proc(t: ^testing.T, s: ^Store, pattern: string, b: Budget) -> Query_Result {
	alts, err := parse_pattern(pattern, context.temp_allocator)
	testing.expect_value(t, err, Query_Error.None)
	return query(s, "w", alts, b, context.temp_allocator)
}

@(test)
query_matches_unicode_substrings :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "jp", `"日本語"`, 0)
	set(t, &s, "w", "mark", `"é"`, 0)
	set(t, &s, "w", "multi", `"first\nsecond"`, 0)
	set(t, &s, "w", "obj", `{"n":5}`, 0)
	r := query_for(t, &s, "日", default_budget())
	testing.expect(t, r.complete)
	testing.expect_value(t, len(r.keys), 1)
	testing.expect_value(t, r.keys[0], "jp")
	r = query_for(t, &s, "日本", default_budget())
	testing.expect_value(t, len(r.keys), 1)
	r = query_for(t, &s, "本語", default_budget())
	testing.expect_value(t, len(r.keys), 1)
	r = query_for(t, &s, "語日", default_budget())
	testing.expect(t, r.complete)
	testing.expect_value(t, len(r.keys), 0)
	// A bare letter does not match its combining sequence by normalization.
	r = query_for(t, &s, "́", default_budget())
	testing.expect_value(t, len(r.keys), 1)
	// Anchors are line anchors and alternatives need no mandatory literal.
	r = query_for(t, &s, "^second$", default_budget())
	testing.expect_value(t, len(r.keys), 1)
	r = query_for(t, &s, "^second|zzz", default_budget())
	testing.expect_value(t, len(r.keys), 1)
	r = query_for(t, &s, "\"n\":5", default_budget())
	testing.expect_value(t, len(r.keys), 1)
	testing.expect_value(t, r.keys[0], "obj")
	free_all(context.temp_allocator)
}

@(test)
query_rejects_unsupported_syntax_and_long_patterns :: proc(t: ^testing.T) {
	for p in ([]string{"a.b", "(a)", "[a]", "a\\d", "a{2}", "a^b", "a$b"}) {
		_, err := parse_pattern(p, context.temp_allocator)
		testing.expect_value(t, err, Query_Error.Unsupported_Syntax)
	}
	_, err := parse_pattern("", context.temp_allocator)
	testing.expect_value(t, err, Query_Error.Empty_Pattern)
	_, err = parse_pattern("a|", context.temp_allocator)
	testing.expect_value(t, err, Query_Error.Empty_Pattern)
	long: [MAX_PATTERN + 1]u8
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	_, err = parse_pattern(string(long[:MAX_PATTERN]), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.None)
	_, err = parse_pattern(string(long[:]), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.Pattern_Too_Long)
	free_all(context.temp_allocator)
}

@(private = "file")
stop_at_two :: proc(data: rawptr, visited: int) -> bool {
	return visited >= 2
}

@(test)
query_reports_incomplete_never_a_complete_miss :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	for k in ([]string{"a", "b", "c", "d"}) {
		set(t, &s, "w", k, `"zzzz"`, 0)
	}
	b := default_budget()
	b.rows = 3
	r := query_for(t, &s, "needle", b)
	testing.expect(t, !r.complete)
	testing.expect_value(t, r.reason, Reason.Rows)
	testing.expect_value(t, r.visited, 3)
	b = default_budget()
	b.bytes = 13
	r = query_for(t, &s, "needle", b)
	testing.expect_value(t, r.reason, Reason.Bytes)
	testing.expect_value(t, r.visited, 2)
	b = default_budget()
	b.transitions = 5
	r = query_for(t, &s, "zy", b)
	testing.expect_value(t, r.reason, Reason.Transitions)
	// An interrupted scan reports it, and the next call succeeds.
	b = default_budget()
	b.poll = stop_at_two
	r = query_for(t, &s, "needle", b)
	testing.expect_value(t, r.reason, Reason.Interrupted)
	testing.expect(t, !r.complete)
	r = query_for(t, &s, "zzz", default_budget())
	testing.expect(t, r.complete)
	testing.expect_value(t, len(r.keys), 4)
	free_all(context.temp_allocator)
}

@(test)
query_budget_edges_are_exact :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "a", `"ab"`, 0)
	set(t, &s, "w", "b", `"ab"`, 0)
	b := default_budget()
	b.rows = 2
	b.bytes = 8
	r := query_for(t, &s, "zz", b)
	testing.expect(t, r.complete)
	b.rows = 1
	r = query_for(t, &s, "zz", b)
	testing.expect(t, !r.complete)
	b.rows, b.bytes = 2, 7
	r = query_for(t, &s, "zz", b)
	testing.expect_value(t, r.reason, Reason.Bytes)
	free_all(context.temp_allocator)
}

@(private = "file")
parse_json :: proc(src: string) -> json.Value {
	v, _ := json.parse(transmute([]u8)src, allocator = context.temp_allocator)
	return v
}

@(test)
templates_preserve_types_and_reject_mixed_interpolation :: proc(t: ^testing.T) {
	input := parse_json(`{"a":{"b":[1,2]},"n":null,"s":"x"}`)
	spent := 0
	v, err := render(parse_json(`{"k":["{{ a.b }}","{{n}}"],"lit":"plain"}`), input, &spent, context.temp_allocator)
	testing.expect_value(t, err, Render_Error.None)
	obj := v.(json.Object)
	arr := obj["k"].(json.Array)
	_, is_arr := arr[0].(json.Array)
	testing.expect(t, is_arr)
	_, is_null := arr[1].(json.Null)
	testing.expect(t, is_null)
	for bad in ([]string{`"pre {{s}}"`, `"{{s"`, `"{{}}"`, `"{{a..b}}"`, `"{{missing}}"`, `"}}"`, `"{{ {{s}} }}"`}) {
		sp := 0
		_, e := render(parse_json(bad), input, &sp, context.temp_allocator)
		testing.expect(t, e != .None, bad)
	}
	free_all(context.temp_allocator)
}

@(test)
template_depth_and_expansion_are_bounded :: proc(t: ^testing.T) {
	deep :: proc(n: int) -> string {
		b := make([dynamic]u8, context.temp_allocator)
		for _ in 0 ..< n {
			append(&b, '[')
		}
		append(&b, '1')
		for _ in 0 ..< n {
			append(&b, ']')
		}
		return string(b[:])
	}
	input := parse_json(`{}`)
	sp := 0
	_, err := render(parse_json(deep(MAX_DEPTH)), input, &sp, context.temp_allocator)
	testing.expect_value(t, err, Render_Error.None)
	_, err = render(parse_json(deep(MAX_DEPTH + 1)), input, &sp, context.temp_allocator)
	testing.expect_value(t, err, Render_Error.Depth)
	// Repeated expansion of one large value passes the shared budget.
	big := make([]u8, 150000)
	for i in 0 ..< len(big) {
		big[i] = 'x'
	}
	src := make([dynamic]u8, context.temp_allocator)
	append(&src, `{"v":"`)
	append(&src, ..big)
	append(&src, `"}`)
	delete(big)
	in2 := parse_json(string(src[:]))
	sp = 0
	_, err = render(parse_json(`["{{v}}","{{v}}","{{v}}","{{v}}","{{v}}"]`), in2, &sp, context.temp_allocator)
	testing.expect_value(t, err, Render_Error.Too_Large)
	free_all(context.temp_allocator)
}

// ---- Bounded repetition matcher regressions ----

@(private = "file")
keys_text :: proc(keys: []string) -> string {
	b := make([dynamic]u8, context.temp_allocator)
	for k, i in keys {
		if i > 0 {
			append(&b, ',')
		}
		append(&b, ..transmute([]u8)k)
	}
	return string(b[:])
}

// A complete scan whose matching keys are exactly want.
@(private = "file")
check :: proc(t: ^testing.T, s: ^Store, pattern, want: string, loc := #caller_location) {
	r := query_for(t, s, pattern, default_budget())
	got := keys_text(r.keys)
	testing.expectf(
		t,
		r.complete && r.reason == .None && got == want,
		"pattern %q: want %q got %q complete %v reason %v",
		pattern,
		want,
		got,
		r.complete,
		r.reason,
		loc = loc,
	)
}

@(private = "file")
repeat_str :: proc(unit: string, n: int) -> string {
	b := make([dynamic]u8, context.temp_allocator)
	for _ in 0 ..< n {
		append(&b, ..transmute([]u8)unit)
	}
	return string(b[:])
}

@(private = "file")
quoted :: proc(body: string) -> string {
	b := make([dynamic]u8, context.temp_allocator)
	append(&b, '"')
	append(&b, ..transmute([]u8)body)
	append(&b, '"')
	return string(b[:])
}

@(private = "file")
key4 :: proc(i: int) -> string {
	k := make([]u8, 5, context.temp_allocator)
	k[0] = 'k'
	k[1] = u8('0' + i / 1000 % 10)
	k[2] = u8('0' + i / 100 % 10)
	k[3] = u8('0' + i / 10 % 10)
	k[4] = u8('0' + i % 10)
	return string(k)
}

@(test)
query_repetitions_match_empty_repeated_and_anchored_lines :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "e", `""`, 0)
	set(t, &s, "w", "a1", `"a"`, 0)
	set(t, &s, "w", "a3", `"aaa"`, 0)
	set(t, &s, "w", "ba", `"ba"`, 0)
	set(t, &s, "w", "nl", `"x\naab\ny"`, 0)
	set(t, &s, "w", "obj", `{"n":5}`, 0)
	set(t, &s, "w", "tr", `"x\n"`, 0)
	set(t, &s, "w", "blank", `"a\n\nb"`, 0)
	set(t, &s, "w", "ov", `"aaaab"`, 0)
	cases := [?][2]string {
		// Zero-width success counts on every row, even the empty one.
		{"a*", "a1,a3,ba,blank,e,nl,obj,ov,tr"},
		{"a+", "a1,a3,ba,blank,nl,ov"},
		{"^a*$", "a1,a3,blank,e,tr"},
		{"^a+$", "a1,a3,blank"},
		{"^ba?$", "ba,blank"},
		{"a+b", "nl,ov"},
		{"aa+b", "nl,ov"},
		{"^a+b", "nl,ov"},
		// The final empty line after a trailing LF and blank lines match.
		{"^$", "blank,e,tr"},
		{"^", "a1,a3,ba,blank,e,nl,obj,ov,tr"},
		{"$", "a1,a3,ba,blank,e,nl,obj,ov,tr"},
		// A literal LF is repeatable and crosses lines.
		{"a\n+b", "blank"},
		{"a\n?b", "nl,ov"},
		// Alternatives need no mandatory literal and keep their own anchors.
		{"zzz|a*", "a1,a3,ba,blank,e,nl,obj,ov,tr"},
		{"^x$|^y$", "nl,tr"},
		{"^zz|yy$|a+b", "nl,ov"},
		// Compact JSON of a non-string value.
		{"n\"?:5", "obj"},
		{":5?", "obj"},
		{"^a?z", ""},
	}
	for c in cases {
		check(t, &s, c[0], c[1])
	}
	free_all(context.temp_allocator)
}

@(test)
query_repetitions_respect_scalars_marks_and_lines :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "jp", `"日本語"`, 0)
	set(t, &s, "w", "dec", "\"é\"", 0)
	set(t, &s, "w", "comp", "\"é\"", 0)
	set(t, &s, "w", "em", `"😀😀x"`, 0)
	set(t, &s, "w", "esc", `"日x"`, 0)
	cases := [?][2]string {
		{"日", "esc,jp"},
		{"日本", "jp"},
		{"日?本", "jp"},
		{"日+語", ""},
		{"日本+語", "jp"},
		{"本*語", "jp"},
		{"^日+$", ""},
		{"^日*日本語$", "jp"},
		{"日x", "esc"},
		{"日+x$", "esc"},
		// Composed and decomposed forms are different scalars.
		{"é", "comp"},
		{"é", "dec"},
		{"e", "dec"},
		{"́+", "dec"},
		{"e?́", "dec"},
		{"^e$", ""},
		{"^é$", "dec"},
		// Four byte scalars.
		{"😀", "em"},
		{"😀+x", "em"},
		{"😀*x", "em,esc"},
		{"^😀?x", ""},
		{"^😀😀x$", "em"},
	}
	for c in cases {
		check(t, &s, c[0], c[1])
	}
	free_all(context.temp_allocator)
}

@(test)
query_anchors_treat_lf_as_the_only_line_break :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "crlf", `"a\r\nb"`, 0)
	set(t, &s, "w", "lf3", `"a\n\n\nb"`, 0)
	set(t, &s, "w", "lone", `"a"`, 0)
	cases := [?][2]string {
		{"^a$", "lf3,lone"},
		{"^a\r$", "crlf"},
		{"a\r\n+b", "crlf"},
		{"^$", "lf3"},
		{"a\n?b", ""},
		{"a\n+b", "lf3"},
		{"b$", "crlf,lf3"},
		{"^", "crlf,lf3,lone"},
		{"$", "crlf,lf3,lone"},
	}
	for c in cases {
		check(t, &s, c[0], c[1])
	}
	set(t, &s, "w", "arr", `[1,2]`, 0)
	set(t, &s, "w", "num", `42`, 0)
	set(t, &s, "w", "nul", `null`, 0)
	set(t, &s, "w", "tru", `true`, 0)
	cases2 := [?][2]string{{"1,+2", "arr"}, {"^4+2$", "num"}, {"^nu?ll$", "nul"}, {"^t?r+ue$", "tru"}, {"^$", "lf3"}}
	for c in cases2 {
		check(t, &s, c[0], c[1])
	}
	free_all(context.temp_allocator)
}

@(test)
query_pattern_syntax_is_strict_and_precise :: proc(t: ^testing.T) {
	unsupported := [?]string {
		"a.b",
		"(a)",
		"[a]",
		"a\\d",
		"a\\+",
		"a{2}",
		"a{2,3}",
		"a^b",
		"a$b",
		"^^",
		"$$",
		".*",
		"^(a)",
		// Orphan, doubled and mixed postfixes.
		"*",
		"+",
		"?",
		"+a",
		"a**",
		"a++",
		"a??",
		"a+*",
		"a*?",
		"a?+",
		"a*b*+",
		"a|*",
		"a|b|+",
		// A postfix on an anchor.
		"^*",
		"^+",
		"^?$",
		"*$",
		"$*",
		"^+$",
		// Malformed UTF-8.
		"\xff",
		"a\xc3",
		"a|\xff",
		"\xc3(",
		"\xe6\x97",
		"\xed\xa0\x80",
		// Syntax is checked in branch order.
		"a.|",
	}
	for p in unsupported {
		_, err := parse_pattern(p, context.temp_allocator)
		testing.expectf(t, err == .Unsupported_Syntax, "pattern %q gave %v", p, err)
	}
	empty := [?]string{"", "|", "||", "a|", "|a", "a||b", "a|b|", "|."}
	for p in empty {
		_, err := parse_pattern(p, context.temp_allocator)
		testing.expectf(t, err == .Empty_Pattern, "pattern %q gave %v", p, err)
	}
	// Anchor alone and both anchors are valid branches.
	alts, err := parse_pattern("^|$|^$|^日+$|a?", context.temp_allocator)
	testing.expect_value(t, err, Query_Error.None)
	testing.expect_value(t, len(alts), 5)
	if len(alts) == 5 {
		testing.expect_value(t, alts[0], Alt{text = "", front = true})
		testing.expect_value(t, alts[1], Alt{text = "", back = true})
		testing.expect_value(t, alts[2], Alt{text = "", front = true, back = true})
		testing.expect_value(t, alts[3], Alt{text = "日+", front = true, back = true})
		testing.expect_value(t, alts[4], Alt{text = "a?"})
	}
	// Literal characters with no meaning stay literal and exact.
	for p in ([]string{"a b", "%", "_", "\x00", "\x00*", "-", ",", "\"", "\n+", "\r?"}) {
		_, perr := parse_pattern(p, context.temp_allocator)
		testing.expectf(t, perr == .None, "pattern %q gave %v", p, perr)
	}
	free_all(context.temp_allocator)
}

@(test)
query_pattern_length_is_counted_in_bytes :: proc(t: ^testing.T) {
	// 341 three byte scalars and one byte is exactly 1024 bytes.
	edge := repeat_str("日", 341)
	_, err := parse_pattern(strings_join(edge, "a"), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.None)
	_, err = parse_pattern(strings_join(edge, "aa"), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.Pattern_Too_Long)
	_, err = parse_pattern(repeat_str("日", 342), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.Pattern_Too_Long)
	// Postfixes count as bytes too.
	_, err = parse_pattern(repeat_str("a*", 512), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.None)
	_, err = parse_pattern(strings_join(repeat_str("a*", 512), "a"), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.Pattern_Too_Long)
	// Length is checked before syntax, then malformed text is rejected.
	_, err = parse_pattern(repeat_str("\xff", 1025), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.Pattern_Too_Long)
	_, err = parse_pattern(repeat_str("\xff", 1024), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.Unsupported_Syntax)
	_, err = parse_pattern(strings_join(repeat_str("a", 1023), "\xe6"), context.temp_allocator)
	testing.expect_value(t, err, Query_Error.Unsupported_Syntax)
	// A pattern of 1024 bytes with the most atoms still compiles and runs.
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "k", `"aaa"`, 0)
	r := query_for(t, &s, repeat_str("a*", 512), default_budget())
	testing.expect(t, r.complete)
	testing.expect_value(t, len(r.keys), 1)
	free_all(context.temp_allocator)
}

@(private = "file")
strings_join :: proc(a, b: string) -> string {
	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, ..transmute([]u8)a)
	append(&buf, ..transmute([]u8)b)
	return string(buf[:])
}

@(private = "file")
expect_run :: proc(
	t: ^testing.T,
	r: Query_Result,
	complete: bool,
	reason: Reason,
	keys: string,
	visited, scanned, steps: int,
	loc := #caller_location,
) {
	testing.expect_value(t, r.complete, complete, loc)
	testing.expect_value(t, r.reason, reason, loc)
	testing.expect_value(t, keys_text(r.keys), keys, loc)
	testing.expect_value(t, r.visited, visited, loc)
	testing.expect_value(t, r.scanned, scanned, loc)
	testing.expect_value(t, r.steps, steps, loc)
}

@(private = "file")
Stop_Case :: struct {
	limit:    int,
	complete: bool,
	reason:   Reason,
	keys:     string,
	visited:  int,
	scanned:  int,
	used:     int,
}

@(private = "file")
Trip_Case :: struct {
	trip:    int,
	keys:    string,
	visited: int,
	scanned: int,
	used:    int,
}

@(private = "file")
Trip :: struct {
	polls:        int,
	trip_at:      int,
	last_visited: int,
}

@(private = "file")
trip_poll :: proc(data: rawptr, visited: int) -> bool {
	p := (^Trip)(data)
	p.polls += 1
	p.last_visited = visited
	return p.polls >= p.trip_at
}

@(test)
query_budgets_stop_exactly_at_each_limit :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "k1", `"ab"`, 0)
	set(t, &s, "w", "k2", `"zzzz"`, 0)
	set(t, &s, "w", "k3", `"zzzz"`, 0)
	// `ab` hits k1 in 7 charges, then misses each zzzz row in 10 charges.
	r := query_for(t, &s, "ab", default_budget())
	expect_run(t, r, true, .None, "k1", 3, 16, 27)
	b := default_budget()
	// Transitions: equality fits, one short stops, a hit stays retained.
	stops := [?]Stop_Case {
		{27, true, .None, "k1", 3, 16, 27},
		{26, false, .Transitions, "k1", 3, 16, 26},
		{17, false, .Transitions, "k1", 3, 16, 17},
		{7, false, .Transitions, "k1", 2, 10, 7},
		{6, false, .Transitions, "", 1, 4, 6},
		{0, false, .Transitions, "", 1, 4, 0},
		{-5, false, .Transitions, "", 1, 4, 0},
	}
	for c in stops {
		b.transitions = c.limit
		r = query_for(t, &s, "ab", b)
		expect_run(t, r, c.complete, c.reason, c.keys, c.visited, c.scanned, c.used)
	}
	// Rows: the hit before a refused row is retained and nothing is charged.
	b = default_budget()
	b.rows = 3
	expect_run(t, query_for(t, &s, "ab", b), true, .None, "k1", 3, 16, 27)
	b.rows = 2
	expect_run(t, query_for(t, &s, "ab", b), false, .Rows, "k1", 2, 10, 17)
	b.rows = 1
	expect_run(t, query_for(t, &s, "ab", b), false, .Rows, "k1", 1, 4, 7)
	b.rows = 0
	expect_run(t, query_for(t, &s, "ab", b), false, .Rows, "", 0, 0, 0)
	b.rows = -3
	expect_run(t, query_for(t, &s, "ab", b), false, .Rows, "", 0, 0, 0)
	// Bytes: a refused row costs neither rows nor bytes.
	b = default_budget()
	b.bytes = 16
	expect_run(t, query_for(t, &s, "ab", b), true, .None, "k1", 3, 16, 27)
	b.bytes = 15
	expect_run(t, query_for(t, &s, "ab", b), false, .Bytes, "k1", 2, 10, 17)
	b.bytes = 10
	expect_run(t, query_for(t, &s, "ab", b), false, .Bytes, "k1", 2, 10, 17)
	b.bytes = 9
	expect_run(t, query_for(t, &s, "ab", b), false, .Bytes, "k1", 1, 4, 7)
	b.bytes = 3
	expect_run(t, query_for(t, &s, "ab", b), false, .Bytes, "", 0, 0, 0)
	b.bytes = -1
	expect_run(t, query_for(t, &s, "ab", b), false, .Bytes, "", 0, 0, 0)
	// Cancellation at each poll site: before a row, inside a row's first
	// charge, between rows and at the first charge of the next row.
	trips := [?]Trip_Case{{1, "", 0, 0, 0}, {2, "", 1, 4, 0}, {9, "k1", 1, 4, 7}, {10, "k1", 2, 10, 7}}
	for c in trips {
		trip := Trip {
			trip_at = c.trip,
		}
		b = default_budget()
		b.poll = trip_poll
		b.data = &trip
		r = query_for(t, &s, "ab", b)
		expect_run(t, r, false, .Interrupted, c.keys, c.visited, c.scanned, c.used)
		testing.expect_value(t, trip.polls, c.trip)
	}
	// A clean retry after each stop completes with the same answer.
	r = query_for(t, &s, "ab", default_budget())
	expect_run(t, r, true, .None, "k1", 3, 16, 27)
	free_all(context.temp_allocator)
}

@(test)
query_reports_a_miss_of_one_scalar_exactly :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "k", `"日"`, 0)
	// Boundary and one pop at offset zero, then the same at end of text.
	r := query_for(t, &s, "z", default_budget())
	expect_run(t, r, true, .None, "", 1, 5, 4)
	b := default_budget()
	b.transitions = 3
	r = query_for(t, &s, "z", b)
	expect_run(t, r, false, .Transitions, "", 1, 5, 3)
	// A hit by a one scalar atom: boundary, pop of the atom, boundary, pop of
	// the terminal.
	r = query_for(t, &s, "日", default_budget())
	expect_run(t, r, true, .None, "k", 1, 5, 4)
	free_all(context.temp_allocator)
}

@(test)
query_failed_anchored_starts_cost_one_charge_per_boundary :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "plain", `"xxxx"`, 0)
	set(t, &s, "w", "lines", `"x\nx\nx"`, 0)
	// plain: five boundaries and one pop. lines: six boundaries and the
	// three line starts each pop once.
	r := query_for(t, &s, "^zz", default_budget())
	expect_run(t, r, true, .None, "", 2, 6 + 9, 6 + 9)
	free_all(context.temp_allocator)
}

@(test)
query_many_star_atoms_stay_within_the_row_bound :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	body := repeat_str("a", 100)
	set(t, &s, "w", "k", quoted(body), 0)
	// A hundred stars and a missing suffix keep every slot live at every
	// boundary: (N + 1)(1 + k + 1) with N = 100 and k = 100.
	pattern := strings_join(repeat_str("a*", 100), "z")
	r := query_for(t, &s, pattern, default_budget())
	expect_run(t, r, true, .None, "", 1, 102, 101 * 102)
	// The documented bound (N + 1)(A + 2B) holds with A = 101 and B = 1.
	testing.expect(t, r.steps <= 101 * (101 + 2))
	// Exact cutoff on the same row.
	b := default_budget()
	b.transitions = 101 * 102
	expect_run(t, query_for(t, &s, pattern, b), true, .None, "", 1, 102, 101 * 102)
	b.transitions = 101 * 102 - 1
	expect_run(t, query_for(t, &s, pattern, b), false, .Transitions, "", 1, 102, 101 * 102 - 1)
	// With the terminal reachable the same atoms hit at the first boundary
	// where the closure reaches the end.
	r = query_for(t, &s, repeat_str("a*", 100), default_budget())
	testing.expect(t, r.complete)
	testing.expect_value(t, len(r.keys), 1)
	free_all(context.temp_allocator)
}

@(test)
query_long_shared_prefix_is_linear_not_quadratic_in_matches :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "k", quoted(repeat_str("a", 1000)), 0)
	// Slot j is live at boundary p when j <= min(p, 500): the sum of
	// 1 + (min(p, 500) + 1) over p = 0 .. 1000.
	pattern := strings_join(repeat_str("a", 500), "b")
	r := query_for(t, &s, pattern, default_budget())
	expect_run(t, r, true, .None, "", 1, 1002, 377252)
	// A star row of 1000: three charges at each of 1001 boundaries.
	b := default_budget()
	b.transitions = 3003
	expect_run(t, query_for(t, &s, "a*z", b), true, .None, "", 1, 1002, 3003)
	b.transitions = 3002
	expect_run(t, query_for(t, &s, "a*z", b), false, .Transitions, "", 1, 1002, 3002)
	free_all(context.temp_allocator)
}

@(test)
query_cancellation_inside_one_long_row_then_clean_retry :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	set(t, &s, "w", "long", quoted(repeat_str("a", 10000)), 0)
	trip := Trip {
		trip_at = 5000,
	}
	b := default_budget()
	b.poll = trip_poll
	b.data = &trip
	// Poll one precedes the row. Polls two to 4999 each precede one charge.
	r := query_for(t, &s, "a*z", b)
	expect_run(t, r, false, .Interrupted, "", 1, 10002, 4998)
	testing.expect_value(t, trip.polls, 5000)
	testing.expect_value(t, trip.last_visited, 1)
	// The next call runs the whole row: three charges at each of 10001
	// boundaries.
	r = query_for(t, &s, "a*z", default_budget())
	expect_run(t, r, true, .None, "", 1, 10002, 3 * 10001)
	free_all(context.temp_allocator)
}

@(test)
query_lost_decode_fails_closed_never_a_miss :: proc(t: ^testing.T) {
	// A stored value the decoder cannot read stops the scan after the earlier
	// hit. It is never skipped as a miss and never matched as raw text.
	for bad in ([]string{"\"\xff\"", `"abc`}) {
		s: Store
		set(t, &s, "w", "a0", `"zz"`, 0)
		set(t, &s, "w", "bad", bad, 0)
		set(t, &s, "w", "zz", `"zz"`, 0)
		r := query_for(t, &s, "zz", default_budget())
		testing.expectf(t, !r.complete, "value %q", bad)
		testing.expect_value(t, r.reason, Reason.Interrupted)
		testing.expect_value(t, keys_text(r.keys), "a0")
		testing.expect_value(t, r.visited, 2)
		testing.expect_value(t, r.scanned, 4 + len(bad))
		destroy(&s)
		free_all(context.temp_allocator)
	}
}

@(test)
query_budgets_clamp_to_the_hard_caps :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	for i in 0 ..< MAX_ROWS {
		set(t, &s, "w", key4(i), `"v"`, 0)
	}
	huge := Budget {
		rows        = max(int),
		bytes       = max(int),
		transitions = max(int),
	}
	// 4096 rows of `"v"`: three bytes and four charges each, a complete miss.
	r := query_for(t, &s, "zzz", huge)
	expect_run(t, r, true, .None, "", MAX_ROWS, 3 * MAX_ROWS, 4 * MAX_ROWS)
	set(t, &s, "w", key4(MAX_ROWS), `"v"`, 0)
	r = query_for(t, &s, "zzz", huge)
	expect_run(t, r, false, .Rows, "", MAX_ROWS, 3 * MAX_ROWS, 4 * MAX_ROWS)
	free_all(context.temp_allocator)
}

@(test)
query_transition_cap_clamps_oversized_budgets_in_a_long_scan :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	row := make([]u8, MAX_JSON)
	defer delete(row)
	for i in 0 ..< len(row) {
		row[i] = 'a'
	}
	row[0], row[len(row) - 1] = '"', '"'
	for k in ([]string{"r1", "r2", "r3", "r4", "r5", "r6"}) {
		_, err := set(t, &s, "w", k, string(row), 0)
		testing.expect_value(t, err, Error.None)
	}
	// Each row of 999998 scalars costs three charges at each of 999999
	// boundaries. Five rows use 14999985, the sixth runs into the cap.
	huge := Budget {
		rows        = max(int),
		bytes       = max(int),
		transitions = max(int),
	}
	r := query_for(t, &s, "a*z", huge)
	expect_run(t, r, false, .Transitions, "", 6, 6 * MAX_JSON, MAX_TRANSITIONS)
	free_all(context.temp_allocator)
}
