// Must not compile: a comment ID is not an item ID.
package main

import wp "../../../odin/workplan"
import wb "../../../odin/workboard"

main :: proc() {
	comment := wb.Comment_ID(1)
	link := wp.External_Link_Req{task = comment}
	_ = link
}
