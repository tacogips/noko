#+test
package accounting

import "core:testing"

@(test)
decimal_wire_checks :: proc(t: ^testing.T) {
	for text in ([]string{"", "+1", "-1", "00", "1e1", "1.0", " 1", "18446744073709551616"}) {
		_, ok := decimal(text)
		testing.expectf(t, !ok, "accepted %q", text)
	}
	n, ok := decimal("18446744073709551615")
	testing.expect(t, ok)
	testing.expect_value(t, n, max(u64))
}

@(test)
native_accounting_witnesses :: proc(t: ^testing.T) {
	// Exercise the same decoder and public production calls as the vectors
	// subcommand, with independently supplied expected observations.
	for row in ([]struct{id: string, input, output: []u64}{
		{"saturating-meter", {0, 2, 1, 0, 2, 1, 1, 0, 1, 1, 1, max(u64), 0,
			1, 0, 2, 1, 1, 0, 1, 1, 1, 1, 0}, {1, max(u64), 1, 0}},
		{"admission-lower-bound", {1, 0, 4, 0, 2, 1, 1}, {14, 0, 4, 0, 2}},
		{"retry-saturates", {2, 1, 1, 1, max(u64), 1, max(u64)}, {1, 1, max(u64), 1, 0}},
		{"unknown-then-proven", {3, 1, 1, 1, 1, 1, 3, 1, 2, 1, 1, 1, 1, 1, 0,
			2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1},
			{3, 2, 1, 1, 0, 1, 1, 3, 1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1}},
		{"fresh-no-output", {4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 2, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0}, {0}},
		{"historical-output", {4, 0, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 2, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0}, {1}},
		{"bound-and-unbound-proposals", {6, 2, 0, 3, 2, 0, 2}, {0, 2}},
	}) {
		testing.expect_value(t, check_vector(row.id, {1, row.input, row.output}), 0)
	}
}

@(test)
abstract_projection_transitions :: proc(t: ^testing.T) {
	input := []u64{5, 2, 1, 0, 1, 1, 0, 0, 3,
		1, 1, 1, 1, 1, 2, 1, 1, 0, 0, 1, 1, 1, 0, 0,
		3, 3, 1, 0, 0, 3, 1, 3, 6, 1, 6}
	// Use a non-gate token violation, with the gate violation repeated and
	// unordered missing facts. The settlement must still request a stop.
	expected := []u64{3, 1, 3, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0, 1, 1, 1, 0, 0, 2, 0, 0, 3, 1, 2, 1, 6}
	testing.expect_value(t, check_vector("projection-commit", {1, input, expected}), 0)
	unchanged := []u64{0, 0, 0, 0, 0}
	input[1] = 1
	testing.expect_value(t, check_vector("projection-rollback", {1, input, unchanged}), 0)
	input[1] = 0
	testing.expect_value(t, check_vector("projection-denial", {1, input, unchanged}), 0)
}
