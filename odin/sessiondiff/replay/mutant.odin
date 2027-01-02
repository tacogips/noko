package main

// Production decisions, or one defective stand-in selected at build time with
// -define:SD_MUTANT=NAME. The unmutated build forwards every call to the
// production sessiondiff procedures unchanged.
//
//   drop_pins       the final fence ignores pins, clean staging and lock identity
//   mixed_heads     the second pass is not required to match the first
//   chains_only     equality compares chain bytes, never meaning
//   ignore_result   rows differing only in their result reference compare equal
//   reverse_sides   the report swaps the operands

import sd ".."

decide :: proc(c: sd.Confirmation) -> sd.Verdict {
	evidence := c
	when MUTANT == "drop_pins" {
		evidence.pins_ok = true
	}
	when MUTANT == "mixed_heads" {
		evidence.left_stable = true
		evidence.right_stable = true
	}
	return sd.confirm(evidence)
}

mutant_left :: proc(l, r: ^sd.Projection) -> ^sd.Projection {
	out := l
	when MUTANT == "reverse_sides" {
		out = r
	}
	return out
}

mutant_right :: proc(l, r: ^sd.Projection) -> ^sd.Projection {
	out := r
	when MUTANT == "reverse_sides" {
		out = l
	}
	return out
}

mutant_equal :: proc(equal: bool, l_chain, r_chain: int) -> bool {
	out := equal
	when MUTANT == "chains_only" {
		out = l_chain == r_chain
	}
	return out
}

mutant_result :: proc(result: u8) -> u8 {
	out := result
	when MUTANT == "ignore_result" {
		out = 1
	}
	return out
}
