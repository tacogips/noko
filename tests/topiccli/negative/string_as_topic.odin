// Free text is not a typed topic ID.
package main

import tc "../../../odin/topiccli"

main :: proc() {
	req: tc.Request
	req.topic = "topic:alpha"
}
