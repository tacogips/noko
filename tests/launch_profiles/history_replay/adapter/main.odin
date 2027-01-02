package main

// Test-only Raven runner for the random history batch. It replaces itself with
// the colocated scheduler and passes the trace argv through unchanged. `python`
// is the pinned interpreter of the mise environment that runs the check.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

SCHEDULER :: #directory + "/../scheduler.py"

main :: proc() {
	argv := make([dynamic]cstring)
	append(&argv, "python", "-I", "-B", SCHEDULER)
	for arg in os.args[1:] {
		append(&argv, strings.clone_to_cstring(arg))
	}
	append(&argv, nil)
	posix.execvp("python", raw_data(argv))
	fmt.eprintln("history scheduler adapter: cannot execute python")
	os.exit(1)
}
