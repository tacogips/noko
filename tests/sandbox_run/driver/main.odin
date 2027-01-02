// The command without the rest of noko, and the library used as the plugin
// launcher would use it.
//
// usage: driver <words after `sandbox run`>...
//        driver plugin <app root> <home> <plugin root> <project> <program> <input file>
package main

import "core:fmt"
import "core:os"
import "core:sys/posix"
import sandbox "../../../odin/sandbox"
import sandboxcli "../../../odin/sandbox/cli"

plugin :: proc(args: []string) -> int {
	if len(args) != 6 {
		fmt.eprintln("usage: driver plugin <app root> <home> <plugin root> <project> <program> <input>")
		return 2
	}
	app_root, home, root, project, program, input := args[0], args[1], args[2], args[3], args[4], args[5]
	name := make([]u8, len(input) + 1)
	defer delete(name)
	copy(name, input)
	fd := posix.open(cstring(raw_data(name)), {.CLOEXEC})
	if fd < 0 {
		fmt.eprintln("no input file")
		return 2
	}
	defer posix.close(fd)

	reads := []string{root}
	writes := []string{project}
	env := []sandbox.Env_Entry{{"NOKO_PLUGIN_ROOT", root}}
	request := sandbox.Request {
		program = program,
		working_dir = project,
		reads = reads,
		writes = writes,
		host_env = env,
		timeout_ms = 60_000,
	}
	plan: sandbox.Plan
	refusal := sandbox.prepare(&plan, &request, {app_root = app_root, owner_home = home})
	if refusal.reason != .None {
		fmt.eprintfln("refused: %s: %s", sandbox.reason_text(refusal.reason), refusal.path)
		return 125
	}
	// The duties of a caller of run.
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	reap := posix.SIG_DFL
	posix.signal(.SIGCHLD, cast(proc "c" (posix.Signal))reap)
	result := sandbox.run(&plan, {input = i32(fd), output = 1, errors = 2}, nil)
	removed := sandbox.destroy(&plan)
	if result.outcome != .Exited || !removed {
		fmt.eprintfln("outcome %v, removed %v", result.outcome, removed)
		return 125
	}
	return result.code
}

main :: proc() {
	args := os.args[1:]
	if len(args) > 0 && args[0] == "plugin" {os.exit(plugin(args[1:]))}
	os.exit(sandboxcli.process_main(args))
}
