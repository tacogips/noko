package main

// The public runhost surface of the directory compiles from outside.

import runhost "../../../odin/runhost"
import sd "../../../odin/sessiondirectory"

main :: proc() {
	_, _ = runhost.session_directory("/nonexistent/noko-probe", sd.Request{op = .Latest}, context.allocator)
}
