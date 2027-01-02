#+test
package datastep

import "core:testing"

// Expected texts are written by hand: keys in byte order, no white space,
// number spellings as given.
@(test)
normalize_sorts_keys_and_keeps_numbers :: proc(t: ^testing.T) {
	out: [64]u8
	n, r := normalize(` {"b":1.50,"a":[ ]} `, .Json, out[:], context.allocator)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, string(out[:n]), `{"a":[],"b":1.50}`)

	n, r = normalize(`say "hi"`, .Text, out[:], context.allocator)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, string(out[:n]), `"say \"hi\""`)

	for bad in ([?]string{`{"a":1,"a":2}`, `1 2`, ``, `  `, `{`}) {
		n, r = normalize(bad, .Json, out[:], context.allocator)
		testing.expect_value(t, r, Reason.Input)
		testing.expect_value(t, n, 0)
	}

	// `{"a":[],"b":1.50}` is 17 bytes.
	exact: [17]u8
	n, r = normalize(`{"b":1.50,"a":[]}`, .Json, exact[:], context.allocator)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, n, 17)
	short: [16]u8
	n, r = normalize(`{"b":1.50,"a":[]}`, .Json, short[:], context.allocator)
	testing.expect_value(t, r, Reason.Limit)
	testing.expect_value(t, n, 0)
}
