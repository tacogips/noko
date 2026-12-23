#+build darwin
// `noko node install`.
package main

import plugrun "../../pluginexec/local"
import "core:sys/posix"

// args follows `node install`.
node_install_main :: proc(args: []string) -> int {
	buffer: [posix.PATH_MAX + 1]u8
	env := plugin_exec_env(buffer[:])
	defer delete(env.executable)
	result := plugrun.run_node_install(args, env)
	defer plugrun.destroy_result(&result)
	return plugin_exec_report(result)
}
