package main

// Must not compile. Each line reaches for a private name.

import agenthook "../../../odin/agenthook"
import hookcli "../../../odin/hookcli"

main :: proc() {
	_ = agenthook.scan_payload
	_ = agenthook.context_complete
	_ = hookcli.append_with
	_ = hookcli.open_root
	_ = hookcli.open_input
	_ = hookcli.run
}
