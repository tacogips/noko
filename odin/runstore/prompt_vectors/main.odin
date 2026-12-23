package main

// Print the production charge rule over the grid of
// proofs/PromptVectors.lean.in. The gate compares the two outputs byte for byte.

import "core:fmt"
import st ".."

main :: proc() {
	useds := [?]u64{0, 1, 2, 3, 4, 5, 6, 7, 8, max(u64)}
	for used in useds {
		for limit in u32(1) ..= 4 {
			for ceiling in u32(1) ..= 7 {
				bits: [81]u8
				for &bit, i in bits {
					bit = u8(st.prompt_charge_ok(used, limit, ceiling, u32(i / 9), u32(i % 9)) ? '1' : '0')
				}
				fmt.println("V", used, limit, ceiling, string(bits[:]))
			}
		}
	}
}
