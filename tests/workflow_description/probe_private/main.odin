// Must not compile: the JSON tree and patch helpers stay private.
package main

import wd "../../../odin/workflowdescription"

main :: proc() {
	_ = wd.parse_document
	_ = wd.apply_patch
	_ = wd.collect_payloads
}
