// Must not compile: a digest is parsed into a Content_ID, never assigned text.
package main

import knowledgecli "../../../odin/knowledgecli"

main :: proc() {
	req: knowledgecli.Request
	req.digest = "0123"
	_ = req
}
