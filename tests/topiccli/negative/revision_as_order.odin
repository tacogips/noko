// A revision is not an order version.
package main

import tc "../../../odin/topiccli"
import tp "../../../odin/topics"

main :: proc() {
	req: tc.Request
	req.order = tp.Revision(1)
}
