// Pure decisions of the Timeline screen: the time bar of a step. proofs/Bar.lean
// proves the arithmetic over Nat. No imports, no IO.
package rundecide

// Test only. Empty in every shipped build.
MUTANT :: #config(RUNDECIDE_MUTANT, "")

// Lengths are whole 1/64 points, times are milliseconds from the start.
MIN_BAR :: i64(128) // 2 points
MAX_TRACK :: i64(1) << 20 // 16384 points
MAX_TIME :: u64(1) << 40 // about 34 years

// The bar of [start, end) on a track of this width that shows [0, total).
// Times are cut to MAX_TIME. A total of 0 counts as 1. A track below MIN_BAR or
// above MAX_TRACK gives 0, 0.
bar :: proc "contextless" (start, end, total: u64, track: i64) -> (left, right: i64) {
	if track < MIN_BAR || track > MAX_TRACK {return 0, 0}
	whole := max(min(total, MAX_TIME), 1)
	// whole <= 2^40 and track <= 2^20, so the product stays below 2^63.
	a := i64(min(min(start, MAX_TIME), whole)) * track / i64(whole)
	b := i64(min(min(end, MAX_TIME), whole)) * track / i64(whole)
	left = min(a, track - MIN_BAR)
	when MUTANT == "bar_overflow" {
		left = a
	}
	right = max(b, left + MIN_BAR)
	return
}
