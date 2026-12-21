package negative

import tp "../../../odin/topics"
import wb "../../../odin/workboard"

// The typed companion compiles.
main :: proc() {
	id, ok := wb.topic_make("topic:alpha")
	assert(ok)
	key := tp.Key{tp.MainBot_ID(1), id, tp.Revision(1)}
	_ = key
	_ = tp.Request_ID(2)
}
