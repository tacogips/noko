#+build darwin
package main

// Independent public consumer of the confirmed scan and the renderer.

import runhost "../../../odin/runhost"
import "core:fmt"
import "core:os"

main :: proc() {
	if len(os.args) != 2 {os.exit(2)}
	owner, reason := runhost.session_report_scan(os.args[1], false, "", context.allocator)
	defer runhost.session_report_release(&owner)
	if reason != .None {os.exit(1)}
	text, ok := runhost.session_report_render({action = .Monitor}, owner.runs[:], 0, context.allocator)
	defer delete(text)
	if !ok {os.exit(1)}
	fmt.print(string(text))
}
