#+test
package loopviews

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:testing"

@(private = "file")
make_session :: proc(t: ^testing.T, s: ^Session, id: u64, status: Status, rows: []Closed) {
	testing.expect(t, project(s, id, 3, Contract{}, status, status == .Succeeded, rows))
}

@(test)
projection_keeps_rejections_and_never_promotes_a_pass :: proc(t: ^testing.T) {
	rows := []Closed{
		{.Verify, 1, 1, .Success, .Passed},
		{.Review, 2, 2, .Success, .Rejected},
		{.Repair, 3, 3, .Success, .Repaired},
		{.Review, 2, 4, .Success, .Passed},
		{.Accept, 4, 5, .Failure, .None},
	}
	s: Session
	make_session(t, &s, 7, .Failed, rows)
	testing.expect_value(t, s.n_rows, 5)
	testing.expect_value(t, s.n_gates, 2)
	testing.expect_value(t, s.gates[0], Gate_Row{.Rejected, 2, 2})
	testing.expect_value(t, s.gates[1], Gate_Row{.Passed, 2, 4})
	// An acceptance without the successful terminal or the replayed gate is refused.
	accept := []Closed{{.Accept, 4, 1, .Success, .Accepted}}
	testing.expect(t, !project(&s, 7, 3, Contract{}, .Failed, true, accept))
	testing.expect(t, !project(&s, 7, 3, Contract{}, .Succeeded, false, accept))
	testing.expect_value(t, s.n_gates, 0)
	testing.expect(t, !project(&s, 7, 3, Contract{}, .Succeeded, true, nil))
	testing.expect(t, !project(&s, 7, 3, Contract{}, .Failed, false, []Closed{{.Review, 2, 1, .Success, .Accepted}}))
}

@(test)
projection_bounds_rows :: proc(t: ^testing.T) {
	rows: [MAX_ROWS + 1]Closed
	for &row, i in rows { row = {.Review, 2, u32(i) + 1, .Success, .Rejected} }
	s: Session
	testing.expect(t, project(&s, 1, 1, Contract{}, .Failed, false, rows[:MAX_ROWS]))
	testing.expect_value(t, s.n_gates, MAX_GATES)
	testing.expect(t, !project(&s, 1, 1, Contract{}, .Failed, false, rows[:]))
}

@(test)
page_filters_before_limiting_and_keeps_all_gates :: proc(t: ^testing.T) {
	a, b: Session
	make_session(t, &a, 2, .Failed, []Closed{{.Review, 2, 1, .Success, .Rejected}, {.Review, 2, 2, .Success, .Passed}})
	make_session(t, &b, 10, .Succeeded, []Closed{{.Review, 2, 1, .Success, .Passed}, {.Accept, 4, 2, .Success, .Accepted}})
	all := []^Session{&a, &b}
	out: [MAX_RUNS]int
	n, ok := page(all, {limit = 50}, &out)
	count, gates, counted := totals(all, out[:n])
	testing.expect(t, ok && counted && count == 2 && gates == 4)
	n, ok = page(all, {limit = 1}, &out)
	testing.expect(t, ok && n == 1 && out[0] == 0)
	n, ok = page(all, {limit = 1, status = .Succeeded}, &out)
	testing.expect(t, ok && n == 1 && out[0] == 1)
	n, ok = page(all, {limit = 50, status = .Succeeded, decision = .Rejected}, &out)
	testing.expect(t, ok && n == 0)
	_, ok = page(all, {limit = 0}, &out)
	testing.expect(t, !ok)
	_, ok = page(all, {limit = PAGE_MAX + 1}, &out)
	testing.expect(t, !ok)
	_, ok = page([]^Session{&b, &a}, {limit = 5}, &out)
	testing.expect(t, !ok)
}

@(test)
diff_walks_numeric_indices_and_escapes_keys :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	left, right: [11]Node
	for i in 0 ..< 11 { left[i], right[i] = {kind = .Int, num = i64(i)}, {kind = .Int, num = i64(i)} }
	right[2].num, right[10].num = 20, 100
	changes, err := diff({kind = .Array, items = left[:]}, {kind = .Array, items = right[:]}, a)
	testing.expect(t, err == .None && len(changes) == 2)
	testing.expect_value(t, changes[0].path, "/2")
	testing.expect_value(t, changes[1].path, "/10")
	testing.expect_value(t, changes[1].before, "10")
	testing.expect_value(t, changes[1].after, "100")

	values := []Node{{kind = .String, text = "x\n\""}}
	left_object := Node{kind = .Object, keys = []string{"a~/b"}, items = values}
	changes, err = diff(left_object, {kind = .Object}, a)
	testing.expect(t, err == .None && len(changes) == 1)
	testing.expect_value(t, changes[0].path, "/a~0~1b")
	testing.expect_value(t, changes[0].before, `"x\u000a\""`)
	testing.expect(t, changes[0].has_before && !changes[0].has_after)
	// Canonical objects sort their keys.
	pair := []Node{{kind = .Int, num = -1}, {kind = .Int, num = 2}}
	text, cerr := canonical({kind = .Object, keys = []string{"z", "b"}, items = pair}, a)
	testing.expect(t, cerr == .None && text == `{"b":2,"z":-1}`)
}

@(test)
diff_refuses_overflow_and_allocation_failure_without_a_prefix :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	items: [MAX_CHANGES + 1]Node
	changes, err := diff({kind = .Array}, {kind = .Array, items = items[:MAX_CHANGES]}, a)
	testing.expect(t, err == .None && len(changes) == MAX_CHANGES)
	changes, err = diff({kind = .Array}, {kind = .Array, items = items[:]}, a)
	testing.expect(t, err == .Limit && changes == nil)
	changes, err = diff({kind = .Array}, {kind = .Array, items = items[:1]}, mem.nil_allocator())
	testing.expect(t, err != .None && changes == nil)
}

@(private = "file")
pairs :: proc(text: string, ids, revisions: ^[MAX_RUNS]u64) -> int {
	rest := text
	n := 0
	for part in strings.split_iterator(&rest, ",") {
		at := strings.index_byte(part, ':')
		ids[n], _ = strconv.parse_u64_of_base(part[:at], 10)
		revisions[n], _ = strconv.parse_u64_of_base(part[at + 1:], 10)
		n += 1
	}
	return n
}

// The same table is evaluated by the Lean model in check.py.
@(test)
publication_matches_the_shared_vectors :: proc(t: ^testing.T) {
	text := #load("proofs/vectors.txt", string)
	count := 0
	for line in strings.split_lines_iterator(&text) {
		fields := strings.split(line, "|", context.temp_allocator)
		testing.expect_value(t, len(fields), 6)
		ids, revisions, demanded, observed: [MAX_RUNS]u64
		n := pairs(fields[1], &ids, &revisions)
		m := pairs(fields[2], &demanded, &observed)
		b: Batch
		testing.expect(t, batch_init(&b, ids[:n], revisions[:n]))
		testing.expect(t, batch_open(&b))
		for i in 0 ..< m {
			slot, _, ok := batch_demand(&b, demanded[i])
			if ok { _ = batch_confirm(&b, slot, observed[i]) }
		}
		_ = batch_fence(&b, fields[3] == "held")
		_ = batch_settle(&b, fields[4] == "settled")
		testing.expectf(t, batch_publish(&b) == (fields[5] == "publish"), "vector %s", fields[0])
		testing.expect(t, !batch_publish(&b))
		count += 1
	}
	testing.expect_value(t, count, 7)
}

@(test)
batch_is_bounded_and_poison_is_absorbing :: proc(t: ^testing.T) {
	b: Batch
	testing.expect(t, !batch_init(&b, nil, nil))
	testing.expect(t, !batch_init(&b, []u64{1, 1}, []u64{1, 1}))
	testing.expect(t, !batch_init(&b, []u64{1}, []u64{4097}))
	testing.expect(t, !batch_init(&b, []u64{1, 2, 3, 4, 5, 6, 7, 8, 9}, []u64{1, 1, 1, 1, 1, 1, 1, 1, 1}))
	testing.expect(t, batch_init(&b, []u64{1, 2}, []u64{5, 7}))
	testing.expect(t, batch_publishable(&b))
	testing.expect(t, batch_open(&b) && !batch_open(&b))
	slot, load, ok := batch_demand(&b, 1)
	testing.expect(t, ok && load && batch_confirm(&b, slot, 5))
	_, load, ok = batch_demand(&b, 1)
	testing.expect(t, ok && !load)
	batch_poison(&b)
	_, _, ok = batch_demand(&b, 2)
	testing.expect(t, !ok && !batch_fence(&b, true) && !batch_settle(&b, true) && !batch_publish(&b))
}
