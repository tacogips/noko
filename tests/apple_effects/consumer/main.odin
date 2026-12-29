// External consumer for focused tests of the Apple connector and its adapter.
package main

import "core:os"
import "core:time"
import apple "../../../odin/connectors/apple"

main :: proc() {
	native := apple.Native{home = os.get_env("HOME", context.temp_allocator)}
	system := apple.native_system(&native, time.to_unix_seconds(time.now()), nil, signed_effects = true)
	os.exit(apple.process_main(&system, os.args[2:]))
}
