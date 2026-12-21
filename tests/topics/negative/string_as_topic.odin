package negative

import tp "../../../odin/topics"

// A topic is never a bare string: it needs workboard.topic_make.
main :: proc() {
	key := tp.Key{topic = "topic:alpha"}
	_ = key
}
