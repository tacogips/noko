// A small stand-in for noko in the package checks. It prints the version line of
// the catalog. FIXTURE_MODE: 1 sleeps for 60 seconds, 2 exits 3, 3 adds a line.
package main

import "core:fmt"
import "core:os"
import "core:time"

VERSION :: #config(FIXTURE_VERSION, "0.0.0-dev")
MODE :: #config(FIXTURE_MODE, 0)

main :: proc() {
	if MODE == 1 {
		time.sleep(60 * time.Second)
	}
	if len(os.args) != 2 || os.args[1] != "--version" {
		os.exit(64)
	}
	fmt.println("noko", VERSION, "(odin)")
	if MODE == 3 {
		fmt.println("one extra line")
	}
	if MODE == 2 {
		os.exit(3)
	}
}
