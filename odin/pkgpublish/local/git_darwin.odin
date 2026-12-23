#+build darwin
// One bounded local git process: explicit argv, no shell, hooks and prompts
// disabled, only the file transport allowed and every child reaped.
package pkgpublish_local

import "core:c"
import "core:strings"
import "core:sys/posix"
import "core:time"

foreign import git_libc "system:System"

// The same declarations as the other spawning hosts of the program.
@(default_calling_convention = "c")
foreign git_libc {
	@(private = "file", link_name = "posix_spawn")
	git_spawn :: proc(pid: ^c.int, path: cstring, actions: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_init")
	git_actions_init :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_destroy")
	git_actions_destroy :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_adddup2")
	git_actions_dup2 :: proc(actions: ^rawptr, from, to: c.int) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_addopen")
	git_actions_open :: proc(actions: ^rawptr, fd: c.int, path: cstring, flags: c.int, mode: u16) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_init")
	git_attr_init :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_destroy")
	git_attr_destroy :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_setflags")
	git_attr_flags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
	@(private = "file", link_name = "waitpid")
	git_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	@(private = "file", link_name = "kill")
	git_kill :: proc(pid: c.int, sig: c.int) -> c.int ---
}

@(private = "file")
GIT :: cstring("/usr/bin/git")
@(private = "file")
DEADLINE :: 60 * time.Second
@(private = "file")
OUTPUT_LIMIT :: 64 * 1024
@(private = "file")
SPAWN_CLOEXEC_DEFAULT :: c.short(0x4000)
@(private = "file")
SIGKILL :: c.int(9)
@(private = "file")
WNOHANG :: c.int(1)

// The committer identity and configuration location are the user's. Everything
// that could redirect the repository or reach a network stays unset.
@(private = "file")
INHERITED := [?]cstring {
	"HOME",
	"XDG_CONFIG_HOME",
	"USER",
	"LOGNAME",
	"EMAIL",
	"GIT_AUTHOR_NAME",
	"GIT_AUTHOR_EMAIL",
	"GIT_COMMITTER_NAME",
	"GIT_COMMITTER_EMAIL",
}

@(private = "file")
environment :: proc() -> []cstring {
	env := make([dynamic]cstring)
	append(&env, "PATH=/usr/bin:/bin", "LC_ALL=C", "GIT_TERMINAL_PROMPT=0", "GIT_ALLOW_PROTOCOL=file", "GIT_NO_LAZY_FETCH=1")
	for name in INHERITED {
		value := posix.getenv(name)
		if value == nil {continue}
		append(&env, strings.clone_to_cstring(strings.concatenate({string(name), "=", string(value)})))
	}
	append(&env, nil)
	return env[:]
}

@(private = "file")
reap :: proc(pid: c.int, status: ^c.int, started: time.Tick) -> bool {
	for {
		done := git_waitpid(pid, status, WNOHANG)
		if done == pid {return true}
		if done < 0 && posix.errno() != .EINTR {return false}
		if time.tick_since(started) > DEADLINE {
			_ = git_kill(pid, SIGKILL)
			for git_waitpid(pid, status, 0) < 0 && posix.errno() == .EINTR {}
			return false
		}
		time.sleep(2 * time.Millisecond)
	}
}

// ran is false when git did not start, did not finish in time, was killed or
// produced more output than is kept.
@(private)
git :: proc(root: string, args: ..string) -> (out: string, code: int, ran: bool) {
	argv := make([dynamic]cstring)
	append(&argv, GIT, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-C", strings.clone_to_cstring(root))
	for a in args {append(&argv, strings.clone_to_cstring(a))}
	append(&argv, nil)
	envp := environment()

	pipe: [2]posix.FD
	if posix.pipe(&pipe) != .OK {return "", 0, false}
	defer posix.close(pipe[0])
	pid: c.int
	spawned := false
	{
		defer posix.close(pipe[1])
		actions, attr: rawptr
		if git_actions_init(&actions) != 0 {return "", 0, false}
		defer _ = git_actions_destroy(&actions)
		if git_attr_init(&attr) != 0 {return "", 0, false}
		defer _ = git_attr_destroy(&attr)
		if git_attr_flags(&attr, SPAWN_CLOEXEC_DEFAULT) != 0 ||
		   git_actions_open(&actions, 0, "/dev/null", 0, 0) != 0 ||
		   git_actions_dup2(&actions, c.int(pipe[1]), 1) != 0 ||
		   git_actions_open(&actions, 2, "/dev/null", 1, 0) != 0 {
			return "", 0, false
		}
		spawned = git_spawn(&pid, GIT, &actions, &attr, raw_data(argv[:]), raw_data(envp)) == 0
	}
	if !spawned {return "", 0, false}

	started := time.tick_now()
	kept := strings.builder_make()
	complete := false
	chunk: [4096]u8
	for time.tick_since(started) <= DEADLINE {
		ready := [1]posix.pollfd{{fd = pipe[0], events = {.IN}}}
		polled := posix.poll(raw_data(ready[:]), 1, 20)
		if polled < 0 && posix.errno() != .EINTR {break}
		if polled <= 0 {continue}
		got := posix.read(pipe[0], raw_data(chunk[:]), c.size_t(len(chunk)))
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			break
		}
		if got == 0 {
			complete = true
			break
		}
		if strings.builder_len(kept) + int(got) > OUTPUT_LIMIT {break}
		strings.write_bytes(&kept, chunk[:int(got)])
	}
	if !complete {_ = git_kill(pid, SIGKILL)}
	status: c.int
	if !reap(pid, &status, started) || !complete || status & 0x7f != 0 {return "", 0, false}
	return strings.to_string(kept), int((status >> 8) & 0xff), true
}
