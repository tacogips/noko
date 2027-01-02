#+test
package anydoc

import "core:strings"
import "core:testing"

// Work and output stay bounded for hostile shapes that the vector tests only touch in
// passing: long invalid-UTF-8 runs, tall sparse CSV, and repeated conversion.

@(private = "file")
run_bounded :: proc(f: Format, input: []u8, cap: int) -> (r: Convert_Result, b: Budget, out: string) {
	buf := make([]u8, cap, context.temp_allocator)
	r = convert_textual(f, input, buf, &b, DEFAULT_LIMITS)
	if r.failure == .None {out = string(buf[:r.length])}
	return
}

@(test)
invalid_sequences_fail_within_linear_work :: proc(t: ^testing.T) {
	n :: 1_000_000
	for f in ([?]Format{.Text, .Markdown, .Csv}) {
		for pattern in ([?]string{"\xff", "\xe6\x97", "\xed\xa0\x80", "\x00"}) {
			input := strings.repeat(pattern, n, context.temp_allocator)
			r, b, _ := run_bounded(f, transmute([]u8)input, 64)
			testing.expect_value(t, r.failure, Failure.Malformed)
			testing.expect(t, b.work <= u64(2 * len(input) + 64), "work grew superlinearly")
		}
	}
}

@(test)
tall_sparse_csv_is_bounded :: proc(t: ^testing.T) {
	input := strings.repeat("\n", 1_000_000, context.temp_allocator)
	r, b, out := run_bounded(.Csv, transmute([]u8)input, 64)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect(t, r.truncated)
	testing.expect(t, len(out) <= 64)
	testing.expect(t, b.work <= u64(2 * len(input) + 64), "work grew superlinearly")
}

@(test)
conversion_is_deterministic_and_zero_cap_is_safe :: proc(t: ^testing.T) {
	input := "名前,値\r\n\"日本\n語\",42\n"
	r1, _, o1 := run_bounded(.Csv, transmute([]u8)input, 4096)
	r2, _, o2 := run_bounded(.Csv, transmute([]u8)input, 4096)
	testing.expect_value(t, r1, r2)
	testing.expect_value(t, o1, o2)
	r3, _, o3 := run_bounded(.Csv, transmute([]u8)input, 0)
	testing.expect_value(t, r3.failure, Failure.None)
	testing.expect(t, r3.truncated)
	testing.expect_value(t, o3, "")
}
