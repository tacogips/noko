package main

// The handler switch is package private. A caller cannot reach a handler without the
// host's admission. odin check must fail on run_handler.
import host "../../../odin/connectors/host"

main :: proc() {
	_ = host.run_handler
}
