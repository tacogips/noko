// Must not compile: a reference kind is not a raw byte.
package main

import wb "../../../odin/workboard"

main :: proc() {
	raw: u8 = 1
	command := wb.Add_External{kind = raw}
	_ = command
}
