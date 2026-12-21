// Must not compile: a Link_ID is not a Comment_ID.
package main

import wb "../../../odin/workboard"

main :: proc() {
	link := wb.Link_ID(1)
	comment: wb.Comment_ID = link
	_ = comment
}
