package main

// An independent consumer of the public records packages, as a later host
// would be. It imports the pure layer, the client and the workflow dispatch,
// never the owner, SQLite or a command. Exits 0 and prints one line on
// success. Any failure prints the reason to stderr and exits 1.

import "core:fmt"
import "core:os"
import records "../../../odin/records"
import client "../../../odin/records/client"
import workflow "../../../odin/records/client/workflow"

fail :: proc(reason: string) -> ! {
	fmt.eprintln("consumer failed:", reason)
	os.exit(1)
}

main :: proc() {
	if records.admit_key("a/b") != .None {
		fail("an ordinary key was refused")
	}
	if records.admit_key("noko/page-state/x") != .Reserved_Key {
		fail("a reserved page key was admitted")
	}
	if records.admit_key("noko/gateway/x") != .Reserved_Key {
		fail("a reserved gateway key was admitted")
	}
	if records.admit_key(" ") != .Bad_Key {
		fail("a blank key was admitted")
	}
	if !records.valid_scope("w") || records.valid_scope("") {
		fail("scope admission is wrong")
	}
	binding := client.Binding {
		workflow = "w",
		allowed  = {.Get, .Set},
	}
	if .Delete in binding.allowed || len(binding.shared) != 0 {
		fail("the binding grants more than it was given")
	}
	call := workflow.execute
	if call == nil {
		fail("the workflow dispatch is missing")
	}
	fmt.println("service records consumer ok")
}
