#+build !darwin
package sendcli

// The private inbox needs the Darwin store boundaries. Other targets refuse.

import workcli "../workcli"
import "core:fmt"

process_main :: proc(args: []string, ctx: rawptr, runner: workcli.Literal_Runner) -> int {
	fmt.eprintln("noko: send: unsupported_platform")
	return 1
}
