#+build !darwin
package workcli

// Delegation needs the verified private stores of Darwin and fails closed
// elsewhere.
delegation_main :: proc(group: string, args: []string, ctx: rawptr, runner: Literal_Runner) -> int {
	return 1
}
