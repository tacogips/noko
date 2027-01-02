package main

// Adds one pending proposal to a private store, for pty_check.py. The producer
// side has no command. Usage: seed ROOT ID DRONE PREVIEW AGE_SECONDS

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import workstore "../../../odin/workboard/store"

main :: proc() {
	if len(os.args) != 6 {
		fmt.eprintln("usage: seed ROOT ID DRONE PREVIEW AGE_SECONDS")
		os.exit(2)
	}
	age, ok := strconv.parse_i64(os.args[5])
	if !ok || age < 0 {
		fmt.eprintln("seed: AGE_SECONDS must be a count of seconds")
		os.exit(2)
	}
	created := time.time_to_unix(time.now()) - age
	why := workstore.proposal_seed_store(os.args[1], os.args[2], os.args[3], "digest", os.args[4], created, "local")
	if why != .None {
		fmt.eprintln("seed:", why)
		os.exit(1)
	}
}
