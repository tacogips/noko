#+test
package pdfwrite

import "core:testing"

@(private = "file")
resolve_list :: proc(spec: string, count: u32, want: []u32) -> (Status, bool) {
	out: [dynamic]u32
	defer delete(out)
	f := list_resolve(spec, count, &out)
	if f != nil {
		return status_of(f), false
	}
	if len(out) != len(want) {
		return .Ok, false
	}
	for v, i in out {
		if v != want[i] {
			return .Ok, false
		}
	}
	return .Ok, true
}

@(test)
test_list_grammar :: proc(t: ^testing.T) {
	Case :: struct {
		spec: string,
		want: []u32,
	}
	for c in ([]Case{{"3,1", {2, 0}}, {"1-", {0, 1, 2}}, {"2-2", {1}}}) {
		status, same := resolve_list(c.spec, 3, c.want)
		testing.expect(t, status == .Ok && same, c.spec)
	}
	for spec in ([]string{"", "0", "01", "1,,2", "1,", "3-1", "4", "1-2,2", "-1", "1-2-3", " 1", "100001"}) {
		status, _ := resolve_list(spec, 3, nil)
		testing.expectf(t, status == .Usage, "%q gave %v", spec, status)
	}
	testing.expect(t, list_syntax("100000"))
}

@(test)
test_rotation_vectors :: proc(t: ^testing.T) {
	Case :: struct {
		old:   i64,
		delta: i32,
		want:  i64,
	}
	for c in ([]Case{{0, 90, 90}, {270, 90, 0}, {0, -90, 270}, {-90, -90, 180}, {450, 180, 270}, {min(i64) + 8, 90, 90}}) {
		got, ok := turn(c.old, c.delta)
		testing.expectf(t, ok && got == c.want, "turn(%d, %d) = %d", c.old, c.delta, got)
	}
	_, ok := turn(45, 90)
	testing.expect(t, !ok)
}

@(test)
test_padding_vectors :: proc(t: ^testing.T) {
	for c in ([][2]int{{0, 16}, {1, 16}, {15, 16}, {16, 32}, {17, 32}}) {
		testing.expect_value(t, padded_len(c[0]), c[1])
	}
}
