#+test
package gmail

import "core:testing"

@(test)
an_echoed_token_is_found_as_written_or_escaped :: proc(t: ^testing.T) {
	TOKEN :: "ya29.a/b-c"
	cases := [?]struct {
		data:  string,
		found: bool,
	} {
		{`{"s":"Bearer ya29.a/b-c"}`, true},
		{`{"s":"ya29.a\/b-c"}`, true},
		{`{"s":"ya29\u002ea\u002Fb\u002dc"}`, true},
		{`{"ya29.a\/b-c":1}`, true},
		{`ya29.a/b-c`, true},
		// An escaped backslash does not start a second escape.
		{`{"s":"ya29.a\\/b-c"}`, false},
		{`{"s":"ya29.a\nb-c"}`, false},
		{`{"s":"ya29.a\/b_c"}`, false},
		{`{"s":"ya29.a\u00e9b-c"}`, false},
		{`{"s":"\u00"}`, false},
		// A backslash before a byte that JSON does not escape is kept.
		{`{"s":"ya29\.a/b-c"}`, false},
		{`ya29.a/b\-c`, false},
		{`ya29.a/b\u-c`, false},
		{``, false},
	}
	for c in cases {
		found, ok := echoed(transmute([]u8)c.data, TOKEN)
		testing.expectf(t, ok && found == c.found, "%s: %v %v", c.data, found, ok)
	}
	found, ok := echoed(transmute([]u8)string(`{"s":"x"}`), "")
	testing.expect(t, ok && !found)
	// Without memory for the decoded copy nothing is known.
	f := Flaky{backing = context.allocator, fail_at = 1}
	found, ok = echoed(transmute([]u8)string(`{"s":"ya29.a\/b-c"}`), TOKEN, flaky_allocator(&f))
	testing.expect(t, !ok && !found)
}
