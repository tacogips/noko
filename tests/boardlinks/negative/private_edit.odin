// Must not compile: the unchecked edit is private. Callers use apply.
package main

import wb "../../../odin/workboard"

main :: proc() {
	state := wb.state_init()
	defer wb.state_release(&state)
	result: wb.Result
	wb.do_external(&state, wb.Add_External{}, &result)
}
