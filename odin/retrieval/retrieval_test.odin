#+test
package retrieval

// Pure tests: literal representation, display bounds, eligibility and the
// publication machine. Engine and store behaviour is exercised by the
// independent consumer in tests/retrieval, which links the pinned SQLite.

import "core:testing"
import "core:unicode/utf8"
import hako "../../vendor/hako/search"
import wb "../workboard"

topic_of :: proc(text: string) -> wb.Topic_ID {
	t, _ := wb.topic_make(text)
	return t
}

make_grant :: proc(epoch: u64, topics: []wb.Topic_ID, tasks: []wb.Task_ID, comments: []wb.Comment_ID) -> Grant {
	g := Grant{allocator = context.allocator, active = true, principal = 7, epoch = epoch}
	g.topics = make([]wb.Topic_ID, len(topics))
	g.tasks = make([]wb.Task_ID, len(tasks))
	g.comments = make([]wb.Comment_ID, len(comments))
	copy(g.topics, topics)
	copy(g.tasks, tasks)
	copy(g.comments, comments)
	return g
}

make_gen :: proc(incarnation, version, epoch: u64, tasks: []wb.Task_ID) -> Generation {
	return Generation {
		incarnation = incarnation,
		version = version,
		grant = make_grant(epoch, {topic_of("topic:a")}, tasks, nil),
		view = View{kinds = {.Task, .Comment}},
	}
}

@(test)
literal_encoding_round_trips_and_is_tokenless :: proc(t: ^testing.T) {
	cases := []string{"a", "検", "検索語", "é", "a OR b", "\"quoted\" 'x'", "!!!", "\U0010FFFF", "a b"}
	for text in cases {
		code, ok := encode_literal(text, context.allocator)
		testing.expect(t, ok, text)
		defer delete(code)
		testing.expect_value(t, len(code), scalar_count(text) * CODE_BYTES)
		for c in transmute([]u8)code {
			letter_or_digit := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
			testing.expect(t, !letter_or_digit && c > ' ' && c < 0x7f, text)
		}
		back, bok := decode_literal(code, context.allocator)
		testing.expect(t, bok, text)
		defer delete(back)
		testing.expect_value(t, back, text)
	}
	// The marker occurs only at scalar boundaries, so an aligned match is the only match.
	code, _ := encode_literal("ab", context.allocator)
	defer delete(code)
	for c, i in transmute([]u8)code {
		testing.expect_value(t, c == LITERAL_MARKER, i % CODE_BYTES == 0)
	}
	big := make([]u8, wb.MAX_TEXT)
	defer delete(big)
	for &b in big {b = 'x'}
	enc, ok := encode_literal(string(big), context.allocator)
	defer delete(enc)
	testing.expect(t, ok)
	testing.expect_value(t, len(enc), MAX_FIELD_BYTES)
}

@(test)
literal_encoding_matches_the_limited_form_and_rejects_one_scalar_over :: proc(t: ^testing.T) {
	text := "検索 a~"
	plain, pok := encode_literal(text, context.allocator)
	defer delete(plain)
	limited, lok := encode_literal_limit(text, MAX_FIELD_BYTES / CODE_BYTES, context.allocator)
	defer delete(limited)
	testing.expect(t, pok && lok)
	testing.expect_value(t, plain, limited)

	empty, eok := encode_literal("", context.allocator)
	testing.expect(t, eok)
	testing.expect_value(t, empty, "")

	over := make([]u8, wb.MAX_TEXT + 1)
	defer delete(over)
	for &b in over {b = 'x'}
	rejected, rok := encode_literal(string(over), context.allocator)
	testing.expect(t, !rok)
	testing.expect_value(t, rejected, "")
	_, tight := encode_literal_limit("abc", 2, context.allocator)
	testing.expect(t, !tight)
}

@(test)
display_text_is_bounded_on_scalar_boundaries :: proc(t: ^testing.T) {
	long := make([dynamic]u8)
	defer delete(long)
	for _ in 0 ..< 500 {append_string(&long, "検")}
	text := string(long[:])
	title, ok := bounded_prefix(text, DISPLAY_SCALARS, context.allocator)
	defer delete(title)
	testing.expect(t, ok)
	testing.expect_value(t, scalar_count(title), DISPLAY_SCALARS)
	testing.expect_value(t, len(title), DISPLAY_SCALARS * 3)
	for start in ([]int{0, 10, 250, 499}) {
		w, wok := window_text(text, start, 1, DISPLAY_SCALARS, context.allocator)
		testing.expect(t, wok)
		testing.expect_value(t, scalar_count(w), DISPLAY_SCALARS)
		testing.expect_value(t, len(w), DISPLAY_SCALARS * 3)
		delete(w)
	}
	short, _ := window_text("検索", 0, 1, DISPLAY_SCALARS, context.allocator)
	defer delete(short)
	testing.expect_value(t, short, "検索")
	exact_display_windows(t)
}

exact_display_windows :: proc(t: ^testing.T) {
	// The byte offsets are recorded while authoring the fixture, independently of
	// the display code. Adjacent positions differ even when both are multibyte.
	alphabet := [?]string{"a", "é", "検", "🦉", "\u0301", "z", "ø"}
	bytes: [500 * 4]u8
	offsets: [501]int
	for i in 0 ..< 500 {
		part := alphabet[i % len(alphabet)]
		offsets[i + 1] = offsets[i] + copy(bytes[offsets[i]:], part)
	}
	cases := [?]struct{total, start, length, from, to: int}{
		{500, 0, 1, 0, 200}, {500, 49, 1, 0, 200}, {500, 50, 1, 0, 200},
		{500, 123, 1, 73, 273}, {500, 499, 1, 300, 500},
		{200, 40, 1, 0, 200}, {199, 40, 1, 0, 199},
		{500, 100, 150, 50, 250}, {500, 100, 151, 51, 251},
		{500, 100, 200, 100, 300}, {500, 100, 201, 100, 300},
	}
	for test in cases {
		text := string(bytes[:offsets[test.total]])
		last := test.start + test.length
		// A touching match can extend the coalesced span by a partial code.
		tail := 3 if last < test.total else 0
		spans := [?]hako.Span{
			{0, 7 * test.start, false},
			{7 * test.start, 7 * last + tail, true},
			{7 * last + tail, 7 * (test.total - 1), false},
			{7 * (test.total - 1), 7 * test.total, true},
		}
		count := 4 if last < test.total - 1 else 2
		hit := hako.Hit{spans = spans[:count]}
		start, length := match_range(hit, text, .Literal)
		testing.expectf(t, start == test.start, "exact literal scalar start %d vs %d", start, test.start)
		testing.expectf(t, length == test.length, "exact literal scalar length %d vs %d", length, test.length)
		testing.expect(t, scalar_offset(text, start) == offsets[test.start], "exact first match byte")
		testing.expect(t, scalar_offset(text, start + length) == offsets[last], "exact last match byte")
		snippet, ok := hit_snippet(hit, text, .Literal, context.allocator)
		defer delete(snippet)
		want := text[offsets[test.from]:offsets[test.to]]
		testing.expect(t, ok && utf8.valid_string(snippet), "valid display bytes")
		testing.expectf(t, snippet == want, "exact literal window bytes at start %d length %d", test.start, test.length)
	}
	unmatched, ok := hit_snippet({}, string(bytes[:offsets[500]]), .Literal, context.allocator)
	defer delete(unmatched)
	testing.expect(t, ok && unmatched == string(bytes[:offsets[200]]), "unmatched literal prefix")
}

@(test)
ungranted_task_is_never_visible :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a, b := topic_of("topic:a"), topic_of("topic:b")
	r1 := wb.apply(&s, s.version, wb.Create{topic = a, kind = .Task, title = "alpha"})
	r2 := wb.apply(&s, s.version, wb.Create{topic = a, kind = .Task, title = "beta"})
	r3 := wb.apply(&s, s.version, wb.Create{topic = b, kind = .Task, title = "gamma"})
	testing.expect(t, r1.reason == .None && r2.reason == .None && r3.reason == .None)
	c1 := wb.apply(&s, s.version, wb.Add_Comment{task = r1.task, body = "first"})
	c2 := wb.apply(&s, s.version, wb.Add_Comment{task = r2.task, body = "second"})
	testing.expect(t, c1.reason == .None && c2.reason == .None)

	// Only alpha and its comment are granted. beta lacks a task grant, gamma lacks a topic grant.
	g := make_grant(1, {a}, {r1.task, r3.task}, {c1.comment, c2.comment})
	defer grant_release(&g)
	view := View{kinds = {.Task, .Comment}}
	tasks, comments, ok := visible_ids(&g, view, &s, context.allocator)
	defer delete(tasks)
	defer delete(comments)
	testing.expect(t, ok)
	testing.expect_value(t, len(tasks), 1)
	testing.expect_value(t, len(comments), 1)
	testing.expect(t, len(tasks) == 1 && tasks[0] == r1.task)
	testing.expect(t, len(comments) == 1 && comments[0] == c1.comment)

	// A topic selector narrows further; an unknown topic selects nothing and changes nothing.
	before := wb.state_digest(&s)
	t2, c2s, _ := visible_ids(&g, View{kinds = {.Task}, topic = b}, &s, context.allocator)
	defer delete(t2)
	defer delete(c2s)
	testing.expect_value(t, len(t2), 0)
	unknown, u2, _ := visible_ids(&g, View{kinds = {.Task, .Comment}, topic = topic_of("topic:zzz")}, &s, context.allocator)
	defer delete(unknown)
	defer delete(u2)
	testing.expect_value(t, len(unknown) + len(u2), 0)
	testing.expect_value(t, wb.state_digest(&s), before)

	// Revoked grant: nothing is visible.
	g.active = false
	none, none2, _ := visible_ids(&g, view, &s, context.allocator)
	defer delete(none)
	defer delete(none2)
	testing.expect_value(t, len(none) + len(none2), 0)
}

@(test)
grant_shape_is_validated :: proc(t: ^testing.T) {
	a := topic_of("topic:a")
	g := make_grant(1, {a}, {1, 2}, {3})
	defer grant_release(&g)
	testing.expect(t, grant_valid(&g))
	g.tasks[0], g.tasks[1] = 2, 1
	testing.expect(t, !grant_valid(&g))
	g.tasks[0], g.tasks[1] = 1, 1
	testing.expect(t, !grant_valid(&g))
	g.tasks[0], g.tasks[1] = 1, 2
	g.topics[0] = wb.Topic_ID{}
	testing.expect(t, !grant_valid(&g))
}

@(test)
grant_change_blocks_publication :: proc(t: ^testing.T) {
	m: Machine
	defer machine_release(&m)
	attempt, _ := machine_begin(&m)
	built := make_gen(1, 5, 1, {1, 2})
	same := make_gen(1, 5, 1, {1, 2})
	defer generation_release(&same)
	testing.expect_value(t, publish_verdict(&m, attempt, true, &built, &same, false), Failure.None)
	// Same authority and version, different epoch, then different permissions.
	epoch_changed := make_gen(1, 5, 2, {1, 2})
	testing.expect_value(t, publish_verdict(&m, attempt, true, &built, &epoch_changed, false), Failure.Stale)
	generation_release(&epoch_changed)
	perms_changed := make_gen(1, 5, 1, {1})
	testing.expect_value(t, publish_verdict(&m, attempt, true, &built, &perms_changed, false), Failure.Stale)
	generation_release(&perms_changed)
	// Equal versions from a different authority incarnation never match.
	other := make_gen(2, 5, 1, {1, 2})
	testing.expect_value(t, publish_verdict(&m, attempt, true, &built, &other, false), Failure.Stale)
	generation_release(&other)
	// Versions that agree in their low 32 bits are not equal.
	wide := make_gen(1, 5 + (u64(1) << 32), 1, {1, 2})
	testing.expect_value(t, publish_verdict(&m, attempt, true, &built, &wide, false), Failure.Stale)
	generation_release(&wide)
	generation_release(&built)
}

@(test)
interrupted_attempt_never_publishes :: proc(t: ^testing.T) {
	m: Machine
	defer machine_release(&m)
	first, _ := machine_begin(&m)
	built := make_gen(1, 1, 1, {1})
	fresh := make_gen(1, 1, 1, {1})
	defer generation_release(&built)
	defer generation_release(&fresh)
	machine_interrupt(&m)
	testing.expect_value(t, publish_verdict(&m, first, true, &built, &fresh, false), Failure.Interrupted)
	second, _ := machine_begin(&m)
	testing.expect(t, second != first)
	// A late completion of the superseded attempt is stale; an incomplete or cancelled one is interrupted.
	testing.expect_value(t, publish_verdict(&m, first, true, &built, &fresh, false), Failure.Stale)
	testing.expect_value(t, publish_verdict(&m, second, false, &built, &fresh, false), Failure.Interrupted)
	testing.expect_value(t, publish_verdict(&m, second, true, &built, &fresh, true), Failure.Interrupted)
	testing.expect_value(t, publish_verdict(&m, second, true, &built, &fresh, false), Failure.None)
	m.attempt = max(u64)
	_, ok := machine_begin(&m)
	testing.expect(t, !ok)
}

@(test)
return_requires_exact_published_generation :: proc(t: ^testing.T) {
	m: Machine
	defer machine_release(&m)
	fresh := make_gen(1, 3, 1, {1})
	defer generation_release(&fresh)
	testing.expect_value(t, return_verdict(&m, &fresh), Failure.Unavailable)
	built := make_gen(1, 3, 1, {1})
	machine_commit(&m, &built)
	testing.expect_value(t, return_verdict(&m, &fresh), Failure.None)
	revoked := make_gen(1, 3, 2, {})
	testing.expect_value(t, return_verdict(&m, &revoked), Failure.Stale)
	generation_release(&revoked)
	moved := make_gen(1, 4, 1, {1})
	testing.expect_value(t, return_verdict(&m, &moved), Failure.Stale)
	generation_release(&moved)
	other_view := make_gen(1, 3, 1, {1})
	other_view.view.kinds = {.Task}
	testing.expect_value(t, return_verdict(&m, &other_view), Failure.Unavailable)
	generation_release(&other_view)
}
