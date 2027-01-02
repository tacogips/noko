// Compiles: the typed forms of the same assignments.
package main

import kn "../../../odin/knowledge"
import knowledgecli "../../../odin/knowledgecli"

main :: proc() {
	req: knowledgecli.Request
	req.id = kn.Note_ID(7)
	req.digest = kn.content_id_of(nil)
	_ = req
}
