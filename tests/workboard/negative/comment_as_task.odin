// Must not compile: a Comment_ID is not a Task_ID.
package main

import wb "../../../odin/workboard"

main :: proc() {
	comment := wb.Comment_ID(1)
	task: wb.Task_ID = comment
	_ = task
}
