// Must not compile: a raw integer is not a Note_ID.
package main

import knowledgecli "../../../odin/knowledgecli"

main :: proc() {
	req: knowledgecli.Request
	raw: u64 = 7
	req.id = raw
	_ = req
}
