// An independent consumer of the public publication rules.
package main

import "core:fmt"
import "core:os"
import publish "../../../odin/pkgpublish"

main :: proc() {
	context.allocator = context.temp_allocator
	attempt := publish.pending_attempt({yes = true})
	admitted := publish.decide_commit(attempt)
	attempt.dirty_checkout = true
	refused := publish.decide_commit(attempt)
	record := publish.make_record("sample", "local", "sha256:00")
	if admitted != .Commit || refused != .Dirty_Checkout || record.source_path != "packages/sample" {
		fmt.eprintln("unexpected publication rules")
		os.exit(1)
	}
}
