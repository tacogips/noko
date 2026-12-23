#+build !darwin
// Storage and launch are implemented for Darwin only.
package pluginexec_local

import "core:strings"

@(private)
UNSUPPORTED :: "plugin commands are not supported on this platform\n"

run_node_install :: proc(argv: []string, env: Env, allocator := context.allocator) -> Result {
	return Result{code = EXIT_FAILURE, diagnostic = strings.clone(UNSUPPORTED, allocator), allocator = allocator}
}

run_plugin :: proc(argv: []string, env: Env, allocator := context.allocator) -> Result {
	return Result{code = EXIT_FAILURE, diagnostic = strings.clone(UNSUPPORTED, allocator), allocator = allocator}
}
