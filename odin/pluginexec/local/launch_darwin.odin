#+build darwin
// One confined fixture child: fixed environment, chosen working directory,
// inherited output streams, bounded input and a deadline. No shell is added
// and no kernel sandbox profile is claimed.
package pluginexec_local

import "core:c"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private)
MAX_STDIN :: 8 * 1024 * 1024
@(private)
CHILD_DEADLINE :: 3600 * time.Second
@(private)
SIG_DFL_ABI :: uintptr(0)

@(private)
Launch :: struct {
	executable:  string,
	args:        []string,
	cwd:         string,
	plugin_root: string,
	plugin_id:   string,
	input:       posix.FD, // negative to inherit standard input
}

// Buffer standard input into an unlinked private file, so a child that never
// reads cannot block the parent. ok is false when the bound is exceeded.
@(private)
buffer_input :: proc(dir: string) -> (fd: posix.FD, ok: bool) {
	if posix.isatty(posix.STDIN_FILENO) {return -1, true}
	data := make([dynamic]u8)
	chunk: [64 * 1024]u8
	for {
		n := posix.read(posix.STDIN_FILENO, raw_data(chunk[:]), len(chunk))
		if n < 0 && pxl_errno()^ == EINTR {continue}
		if n < 0 {return -1, false}
		if n == 0 {break}
		if len(data) + int(n) > MAX_STDIN {return -1, false}
		append(&data, ..chunk[:n])
	}
	path := join(dir, ".stdin")
	_ = posix.unlink(cstr(path))
	if !create_file(path, data[:], 0o600) {return -1, false}
	fd = posix.open(cstr(path), {.NOFOLLOW, .CLOEXEC})
	_ = posix.unlink(cstr(path))
	return fd, fd >= 0
}

// code is the child's exit status. signaled covers signals and the deadline.
@(private)
run_child :: proc(launch: Launch) -> (code: int, signaled, started: bool) {
	argv := make([]cstring, len(launch.args) + 2)
	argv[0] = cstr(launch.executable)
	for arg, i in launch.args {argv[i + 1] = cstr(arg)}
	envp := [?]cstring {
		"PATH=/usr/bin:/bin",
		"HOME=/var/empty",
		"LC_ALL=C",
		cstr(strings.concatenate({"NOKO_PLUGIN_ROOT=", launch.plugin_root})),
		cstr(strings.concatenate({"NOKO_PLUGIN_ID=", launch.plugin_id})),
		nil,
	}
	cwd := cstr(launch.cwd)
	pid := posix.fork()
	if pid < 0 {return}
	if pid == 0 {
		// SIG_DFL is the ABI value zero stored in a handler slot.
		posix.signal(.SIGPIPE, transmute(proc "c" (_: posix.Signal))(SIG_DFL_ABI))
		if launch.input >= 0 {_ = posix.dup2(launch.input, posix.STDIN_FILENO)}
		for fd in 3 ..< 1024 {posix.close(posix.FD(fd))}
		if posix.chdir(cwd) != .OK {posix._exit(c.int(126))}
		_ = posix.execve(argv[0], raw_data(argv), raw_data(envp[:]))
		posix._exit(c.int(127))
	}
	deadline := time.tick_now()
	status: i32
	for {
		got := posix.waitpid(pid, &status, {.NOHANG})
		if got == pid {break}
		if got < 0 && pxl_errno()^ != EINTR {return 0, false, false}
		if time.tick_since(deadline) > CHILD_DEADLINE {
			_ = posix.kill(pid, .SIGKILL)
			_ = posix.waitpid(pid, &status, {})
			return 0, true, true
		}
		time.sleep(2 * time.Millisecond)
	}
	if !posix.WIFEXITED(status) {return 0, true, true}
	return int(posix.WEXITSTATUS(status)), false, true
}
