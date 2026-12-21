// A request identifier is not a MainBot identifier.
package main

import tc "../../../odin/topiccli"
import tp "../../../odin/topics"

main :: proc() {
	req: tc.Request
	req.bot = tp.Request_ID(1)
}
