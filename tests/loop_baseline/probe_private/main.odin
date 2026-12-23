// Must not compile. Every name is internal to the store or the CLI adapter.
// Each refusal names the import, so the aliases repeat the package names.
package main

import loopbaselinestore "../../../odin/loopbaseline/store"
import loopbaselinecli "../../../odin/loopbaselinecli"

main :: proc() {
	_ = loopbaselinestore.connect
	_ = loopbaselinestore.build_file
	_ = loopbaselinestore.row_digest
	_ = loopbaselinestore.encode_payload
	_ = loopbaselinecli.execute
	_ = loopbaselinecli.commit_change
}
