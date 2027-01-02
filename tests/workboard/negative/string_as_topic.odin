// Must not compile: a topic is validated through topic_make, never a raw string.
package main

import wb "../../../odin/workboard"

main :: proc() {
	text := "topic:general"
	topic: wb.Topic_ID = text
	_ = topic
}
