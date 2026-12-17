package main

import "core:os"
import runhost "../.."

main :: proc() {
	args := os.args
	if len(args) < 2 {
		os.exit(2)
	}
	os.exit(runhost.process_main(args[1], args[2:]))
}
