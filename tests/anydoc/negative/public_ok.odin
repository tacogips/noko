// Must compile: the same package boundary through its public API only.
package main

import anydoc "../../../odin/anydoc"
import local "../../../odin/anydoc/local"

main :: proc() {
	names := []string{"a.csv"}
	req := anydoc.Request {
		operation = .Convert,
		policy    = .Stop,
		limits    = anydoc.DEFAULT_LIMITS,
		names     = names,
	}
	grant := local.Grant {
		dir  = -1,
		read = true,
	}
	batch, reject := local.run(&req, &grant, nil)
	defer anydoc.batch_release(&batch)
	_ = reject
}
