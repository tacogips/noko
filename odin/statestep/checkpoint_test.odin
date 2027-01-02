#+test
package statestep

import policy "../cachepolicy"
import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
value_of :: proc(source: string) -> policy.Value {
	value, ok := policy.parse(source, context.temp_allocator)
	assert(ok)
	return value
}

@(private = "file")
items_of :: proc(source: string) -> []Item {
	items, r := checkpoint_items(value_of(source), context.temp_allocator)
	assert(r == .None)
	return items
}

@(private = "file")
shown :: proc(c: Checkpoint, revision: u64) -> string {
	text, r := checkpoint_result(c, revision, context.temp_allocator)
	assert(r == .None)
	return text
}

@(private = "file")
record :: proc(c: Checkpoint, items, cursor: string, complete := false) -> (Checkpoint, Reason) {
	return checkpoint_apply(c, {items = items_of(items), cursor = value_of(cursor), complete = complete}, context.temp_allocator)
}

@(private = "file")
acknowledge :: proc(c: Checkpoint, items: string) -> (Checkpoint, Reason) {
	return checkpoint_apply(c, {acknowledge = true, items = items_of(items)}, context.temp_allocator)
}

@(test)
record_acknowledge_replay_and_reopen :: proc(t: ^testing.T) {
	empty := Checkpoint{cursor = {kind = .Null}}
	two := `[{"id":"1","version":"a"},{"id":"2","version":"a"}]`
	c, r := record(empty, two, `"c1"`)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, shown(c, 1), `{"when":{"always":true,"acquire":true,"process":true},"payload":{"format":1,"revision":1,"cursor":"c1","acquisitionComplete":false,"pending":[{"id":"1","version":"a"},{"id":"2","version":"a"}],"acknowledged":[],"pendingCount":2,"processingComplete":false}}`)
	c, r = acknowledge(c, `[{"id":"1","version":"a"}]`)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, shown(c, 2), `{"when":{"always":true,"acquire":true,"process":true},"payload":{"format":1,"revision":2,"cursor":"c1","acquisitionComplete":false,"pending":[{"id":"2","version":"a"}],"acknowledged":[{"id":"1","version":"a"}],"pendingCount":1,"processingComplete":false}}`)
	// A replayed page: the acknowledged and the pending item are not added again,
	// the same id with another version is a new item.
	c, r = record(c, `[{"id":"1","version":"a"},{"id":"2","version":"a"},{"id":"1","version":"b"}]`, `null`, true)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, len(c.pending), 2)
	testing.expect_value(t, c.pending[1], Item{"1", "b"})
	testing.expect_value(t, len(c.acknowledged), 1)
	// Acknowledging twice changes nothing the second time.
	c, r = acknowledge(c, `[{"id":"2","version":"a"},{"id":"1","version":"b"},{"id":"1","version":"a"}]`)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, len(c.pending), 0)
	testing.expect_value(t, len(c.acknowledged), 3)
	row, er := checkpoint_encode(&c, "k", context.temp_allocator)
	testing.expect_value(t, er, Reason.None)
	testing.expect_value(t, row, `{"format":1,"key":"k","cursor":null,"acquisitionComplete":true,"pending":[],"acknowledged":[{"id":"1","version":"a"},{"id":"2","version":"a"},{"id":"1","version":"b"}]}`)
	reopened, dr := checkpoint_decode(row, "k", context.temp_allocator)
	testing.expect_value(t, dr, Reason.None)
	testing.expect_value(t, shown(reopened, 4), shown(c, 4))
	_, r = acknowledge(reopened, `[{"id":"9","version":"a"}]`)
	testing.expect_value(t, r, Reason.Missing)
}

@(test)
rows_of_another_key_or_shape_are_corrupt :: proc(t: ^testing.T) {
	good := `{"format":1,"key":"k","cursor":null,"acquisitionComplete":false,"pending":[],"acknowledged":[]}`
	_, r := checkpoint_decode(good, "k", context.temp_allocator)
	testing.expect_value(t, r, Reason.None)
	_, r = checkpoint_decode(good, "other", context.temp_allocator)
	testing.expect_value(t, r, Reason.Corrupt)
	for bad in ([]string{
		`{}`,
		`{"format":2,"key":"k","cursor":null,"acquisitionComplete":false,"pending":[],"acknowledged":[]}`,
		`{"format":1,"key":"k","cursor":"","acquisitionComplete":false,"pending":[],"acknowledged":[]}`,
		`{"format":1,"key":"k","cursor":null,"acquisitionComplete":0,"pending":[],"acknowledged":[]}`,
		`{"format":1,"key":"k","cursor":null,"acquisitionComplete":false,"pending":[{"id":"1","version":"a"}],"acknowledged":[{"id":"1","version":"a"}]}`,
		`{"format":1,"key":"k","cursor":null,"acquisitionComplete":false,"pending":[{"id":"1"}],"acknowledged":[]}`,
	}) {
		_, br := checkpoint_decode(bad, "k", context.temp_allocator)
		testing.expectf(t, br == .Corrupt, "%s", bad)
	}
}

@(test)
items_and_cursor_are_bounded :: proc(t: ^testing.T) {
	for bad in ([]string{`{}`, `[1]`, `[{"id":"1"}]`, `[{"id":"1","version":"a","x":1}]`, `[{"id":" ","version":"a"}]`,
		`[{"id":"1","version":""}]`, `[{"id":1,"version":"a"}]`, `[{"id":"1","version":"a"},{"id":"1","version":"a"}]`}) {
		_, r := checkpoint_items(value_of(bad), context.temp_allocator)
		testing.expectf(t, r == .Value, "%s", bad)
	}
	for count in ([]int{10_000, 10_001}) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for i in 0 ..< count {
			if i > 0 {strings.write_byte(&b, ',')}
			fmt.sbprintf(&b, `{{"id":"%d","version":"a"}}`, i)
		}
		strings.write_byte(&b, ']')
		items, r := checkpoint_items(value_of(strings.to_string(b)), context.temp_allocator)
		testing.expect_value(t, r, Reason.None if count == 10_000 else Reason.Limit)
		testing.expect_value(t, len(items), 10_000 if count == 10_000 else 0)
	}
	// A string cursor of 16,382 bytes is 16,384 in compact form.
	filler := strings.repeat("c", 16_382, context.temp_allocator)
	testing.expect_value(t, cursor_valid({kind = .String, text = filler}, context.temp_allocator), Reason.None)
	longer := strings.concatenate({filler, "c"}, context.temp_allocator)
	testing.expect_value(t, cursor_valid({kind = .String, text = longer}, context.temp_allocator), Reason.Value)
	testing.expect_value(t, cursor_valid({kind = .String, text = "  "}, context.temp_allocator), Reason.Value)
}

@(private = "file")
numbered :: proc(count: int, prefix: string, width := 0) -> []Item {
	items := make([]Item, count, context.temp_allocator)
	pad := strings.repeat("x", width, context.temp_allocator)
	for &item, i in items {
		item = {fmt.tprintf("%s%04d%s", prefix, i, pad), "1"}
	}
	return items
}

@(test)
trimming_keeps_the_newest_acknowledged :: proc(t: ^testing.T) {
	c := Checkpoint{cursor = {kind = .Null}, pending = numbered(1, "p"), acknowledged = numbered(10_000, "a")}
	next, r := checkpoint_apply(c, {acknowledge = true, items = c.pending}, context.temp_allocator)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, len(next.acknowledged), 10_000)
	testing.expect_value(t, next.acknowledged[0].id, "a0001")
	testing.expect_value(t, next.acknowledged[9_999].id, "p0000")
	// One more pending item than the bound is refused.
	full := Checkpoint{cursor = {kind = .Null}, pending = numbered(10_000, "p")}
	_, r = checkpoint_apply(full, {items = numbered(1, "q"), cursor = {kind = .Null}}, context.temp_allocator)
	testing.expect_value(t, r, Reason.Limit)
}

// Each item is 1047 bytes with a 1024 byte id, and the rest of the row is 95
// bytes, so 944 items make 989,406 bytes and one more would pass 990,000.
@(test)
a_large_row_drops_the_oldest_acknowledged_only :: proc(t: ^testing.T) {
	c := Checkpoint{cursor = {kind = .Null}, acknowledged = numbered(1000, "", 1020)}
	row, r := checkpoint_encode(&c, "k", context.temp_allocator)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, len(row), 989_406)
	testing.expect_value(t, len(c.acknowledged), 944)
	testing.expect(t, strings.has_prefix(c.acknowledged[0].id, "0056x"))
	pending := Checkpoint{cursor = {kind = .Null}, pending = numbered(1000, "", 1020)}
	_, r = checkpoint_encode(&pending, "k", context.temp_allocator)
	testing.expect_value(t, r, Reason.Limit)
}
