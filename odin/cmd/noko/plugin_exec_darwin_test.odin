#+test
#+build darwin
package main

import "core:sys/posix"
import "core:testing"

@(test)
plugin_exec_env_names_this_process :: proc(t: ^testing.T) {
	buffer: [posix.PATH_MAX + 1]u8
	env := plugin_exec_env(buffer[:])
	defer delete(env.executable)
	testing.expect(t, len(env.cwd) > 0 && env.cwd[0] == '/')
	testing.expect(t, len(env.executable) > 0 && env.executable[0] == '/')
}

@(test)
plugin_exec_usage_exits_two :: proc(t: ^testing.T) {
	testing.expect_value(t, plugin_exec_main({"exec", "--sandbox", "off", "hello"}), 2)
}
