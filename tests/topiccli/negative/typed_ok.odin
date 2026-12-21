// The typed companion of the negative cases compiles.
package main

import tc "../../../odin/topiccli"
import tp "../../../odin/topics"
import wb "../../../odin/workboard"

main :: proc() {
	req: tc.Request
	req.bot = tp.MainBot_ID(1)
	req.order = tp.Order_Version(2)
	req.expected = tp.Revision(3)
	id, ok := wb.topic_make("topic:alpha")
	if ok {req.topic = id}
	_ = req
}
