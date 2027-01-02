// `noko apple`: joins the reader with osascript, HOME and the text decoder.
package main

import "core:mem"
import "core:os"
import "core:time"
import apple "../../connectors/apple"
import web "../../connectors/web"

@(private = "file")
apple_decode :: proc(body: []u8, content_type: string, allocator: mem.Allocator) -> (string, bool) {
	text, _, _, st := web.decode_body(body, content_type, allocator)
	return text, st == .Ok
}

apple_main :: proc(args: []string) -> int {
	// lifetime: native outlives system, which is used only in this call.
	native := apple.Native{program = apple.SYSTEM_PROGRAM, home = os.get_env("HOME", context.temp_allocator)}
	system := apple.native_system(&native, time.to_unix_seconds(time.now()), apple_decode, signed_effects = true)
	return apple.process_main(&system, args)
}
