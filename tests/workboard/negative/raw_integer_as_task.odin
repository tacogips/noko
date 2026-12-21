// Must not compile: a raw integer is not a Task_ID.
package main

import wb "../../../odin/workboard"

main :: proc() {
	raw: u64 = 7
	task: wb.Task_ID = raw
	_ = task
}
