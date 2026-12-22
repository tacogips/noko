// This file must not compile. A specialist name is a validated type, not text.
package main

import wb "../../../odin/workboard"

main :: proc() {
	h: wb.Handover
	topic: wb.Topic_ID
	_ = wb.name_epoch(&h, topic, string("builder"))
}
