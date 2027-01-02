#+test
package mediacustody

import "core:testing"

@(private)
EXAMPLE_SCOPE :: Context{
	device = 3, inode = 5, run_id = 7,
	owner = {0 = 1}, revision = {0 = 2}, instance = {0 = 3}, configuration = {0 = 4},
}
@(private)
EXAMPLE_INPUTS :: [3]Input{
	{node = "frames", role = .Video, size = 12, digest = {0 = 1}},
	{node = "speech", role = .Audio, size = 31, digest = {0 = 2}},
	{node = "speech", role = .Audio, index = 1, size = 57, digest = {0 = 3}},
}

@(test)
manifest_round_trip_rejects_truncation_and_trailing_bytes :: proc(t: ^testing.T) {
	want := EXAMPLE_INPUTS
	bytes, changed: [MAX_MANIFEST_SIZE]u8
	n, encoded := encode(EXAMPLE_SCOPE, want[:], bytes[:])
	if !testing.expect(t, encoded && n < len(bytes)) {return}
	m, ok := decode(bytes[:n])
	testing.expect(t, ok && m.scope == EXAMPLE_SCOPE && m.count == len(want))
	for row, i in want {testing.expect_value(t, m.rows[i], row)}
	for truncated in 0 ..< n {
		_, decoded := decode(bytes[:truncated])
		testing.expect_value(t, decoded, false)
	}
	_, trailing := decode(bytes[:n + 1])
	testing.expect_value(t, trailing, false)
	for at in ([9]int{0, 160, 161, 162, 163, 164, 168, 200, 248}) {
		copy(changed[:], bytes[:n])
		changed[at] ~= 0xff
		_, decoded := decode(changed[:n])
		testing.expectf(t, !decoded || digest(changed[:n]) != digest(bytes[:n]), "unchanged commitment at %d", at)
	}
}

@(test)
manifest_rows_are_canonical :: proc(t: ^testing.T) {
	rows := EXAMPLE_INPUTS
	testing.expect(t, valid_inputs(rows[:]))
	for i in 0 ..< 3 {
		invalid := rows
		invalid[i].index += 1
		testing.expect(t, !valid_inputs(invalid[:]))
		invalid = rows
		invalid[i].role = .Invalid
		testing.expect(t, !valid_inputs(invalid[:]))
		invalid = rows
		invalid[i].size = MAX_INPUT_SIZE + 1
		testing.expect(t, !valid_inputs(invalid[:]))
	}
	rows[1], rows[2] = rows[2], rows[1]
	testing.expect(t, !valid_inputs(rows[:]))
	for leaf in ([9]string{"", ".", "..", "a/b", "a\\b", "a\x00", "/a", "../a", "a/.."}) {
		testing.expect(t, !valid_leaf(leaf))
	}
}
