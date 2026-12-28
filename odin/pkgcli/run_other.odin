#+build !darwin
package pkgcli

import reg "../pkgregistry"

run :: proc(args: []string, cwd, home: string, allocator := context.allocator) -> Outcome {
	return owned(1, "", "package: unsupported platform\n", allocator)
}

process_main :: proc(args: []string, service := reg.Service{}) -> int {
	return 1
}

workflow_run :: proc(args: []string, cwd: string, allocator := context.allocator) -> Workflow_Result {
	return {owned(1, "", "unsupported platform\n", allocator), .Read, .Noko}
}

workflow_process_main :: proc(args: []string, service := reg.Service{}) -> int {
	return 1
}
