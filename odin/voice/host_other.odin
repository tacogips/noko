#+build !darwin
package voice

// Platforms without the capture helper refuse both operations.

import "core:fmt"

@(private)
prepare_process :: proc() {}

@(private)
emit_output :: proc(text: string) -> bool {
	fmt.print(text)
	return true
}

@(private)
emit_error :: proc(text: string) {
	fmt.eprint(text)
}

@(private)
run_platform :: proc(req: Request) -> int {
	platform := Platform.Other
	when ODIN_OS == .Linux {platform = .Linux}
	fmt.eprintfln("voice %s is unavailable: %s", operation_name(req.op), unavailable_reason(platform))
	return 1
}
