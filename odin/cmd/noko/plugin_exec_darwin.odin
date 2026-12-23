#+build darwin
// `noko plugin download|action|exec`: process roots, streams and exit codes.
// The child inherits the process streams; only our own text is written here.
package main

import plugrun "../../pluginexec/local"
import "core:os"
import "core:sys/posix"
import pdfcli "../../pdfcli"

// Roots of one invocation. cwd borrows buffer and executable is owned by allocator.
@(private)
plugin_exec_env :: proc(buffer: []u8, allocator := context.allocator) -> plugrun.Env {
	env := plugrun.Env {
		home            = string(posix.getenv("HOME")),
		xdg_config_home = string(posix.getenv("XDG_CONFIG_HOME")),
	}
	if got := posix.getcwd(raw_data(buffer), len(buffer)); got != nil {
		env.cwd = string(cstring(got))
	}
	if path, err := os.get_executable_path(allocator); err == nil {
		env.executable = path
	}
	return env
}

@(private)
plugin_exec_report :: proc(result: plugrun.Result) -> int {
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))posix.SIG_IGN)
	if result.diagnostic != "" {_ = pdfcli.write_all(.Err, result.diagnostic)}
	if result.out != "" && !pdfcli.write_all(.Out, result.out) {
		_ = pdfcli.write_all(.Err, "writing the result failed\n")
		return plugrun.EXIT_FAILURE
	}
	return result.code
}

// args starts at download, action or exec.
plugin_exec_main :: proc(args: []string) -> int {
	buffer: [posix.PATH_MAX + 1]u8
	env := plugin_exec_env(buffer[:])
	defer delete(env.executable)
	result := plugrun.run_plugin(args, env)
	defer plugrun.destroy_result(&result)
	return plugin_exec_report(result)
}
