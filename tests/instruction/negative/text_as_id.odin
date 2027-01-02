// This file must not compile. A drone identifier is validated bytes, not text.
package main

import instruction "../../../odin/instruction"

main :: proc() {
	out: [36]u8
	_ = instruction.id_format(string("01890a5d-ac96-774b-bcce-b302099a8057"), &out)
}
