// Must compile: the same shapes with explicit, typed conversions.
package main

import wb "../../../odin/workboard"

main :: proc() {
	comment := wb.Comment_ID(1)
	raw: u64 = 7
	task := wb.Task_ID(raw)
	link := wb.Link_ID(u64(comment))
	topic, ok := wb.topic_make("topic:general")
	_, _, _, _ = task, link, topic, ok
}
