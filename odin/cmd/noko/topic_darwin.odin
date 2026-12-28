#+build darwin
package main

// Trusted lookups of the local topic defaults: the store under HOME, the
// invocation directory and one bounded local git probe. Nothing here runs until
// a repository topic command asks. No profile file is read and nothing is
// cloned, fetched or sent anywhere.

import topiccli "../../topiccli"
import topics "../../topics"
import "core:c"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

foreign import topic_libc "system:System"

// The same declarations as the other spawning hosts of this program.
@(default_calling_convention = "c")
foreign topic_libc {
	@(private = "file", link_name = "posix_spawn")
	topic_spawn :: proc(pid: ^c.int, path: cstring, actions: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_init")
	topic_actions_init :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_destroy")
	topic_actions_destroy :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_adddup2")
	topic_actions_dup2 :: proc(actions: ^rawptr, from, to: c.int) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_addopen")
	topic_actions_open :: proc(actions: ^rawptr, fd: c.int, path: cstring, flags: c.int, mode: u16) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_addfchdir_np")
	topic_actions_fchdir :: proc(actions: ^rawptr, fd: c.int) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_init")
	topic_attr_init :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_destroy")
	topic_attr_destroy :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_setflags")
	topic_attr_flags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
	@(private = "file", link_name = "waitpid")
	topic_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	@(private = "file", link_name = "kill")
	topic_kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	@(private = "file", link_name = "mkdirat")
	topic_mkdirat :: proc(fd: c.int, path: cstring, mode: u16) -> c.int ---
}

TOPIC_GIT :: cstring("/usr/bin/git")
@(private = "file")
TOPIC_GIT_DEADLINE :: 30 * time.Second
@(private = "file")
TOPIC_GIT_POLL :: 2 * time.Millisecond
@(private = "file")
TOPIC_SPAWN_CLOEXEC_DEFAULT :: c.short(0x4000)
@(private)
TOPIC_WNOHANG :: c.int(1)
@(private = "file")
TOPIC_SIGKILL :: c.int(9)
@(private = "file")
TOPIC_PATH_MAX :: 4096
// Directories below HOME. The last one is the store itself.
@(private = "file")
TOPIC_STORE_PARTS := [3]cstring{".noko", "nokoapp", "topics"}

@(init)
topic_host_install :: proc "contextless" () {
	topiccli.host_install({open_default = topic_open_default, absolute = topic_absolute, repository_root = topic_repository_root, permission = topic_permission})
}

// A directory owned by this user that others cannot write.
@(private = "file")
topic_owned_dir :: proc(fd: i32) -> bool {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !posix.S_ISDIR(st.st_mode) {return false}
	mode := transmute(u16)st.st_mode
	return st.st_uid == posix.geteuid() && mode & 0o022 == 0
}

// Open the default store below an absolute HOME without following links,
// creating missing directories with mode 0700. The store package then enforces
// the private mode and ACL of the final directory.
topic_open_default :: proc(data: rawptr) -> (fd: i32, ok: bool) {
	home := posix.getenv("HOME")
	if home == nil {return -1, false}
	text := string(home)
	if len(text) < 1 || text[0] != '/' {return -1, false}
	fd = i32(posix.open(home, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {return -1, false}
	if !topic_owned_dir(fd) {
		posix.close(posix.FD(fd))
		return -1, false
	}
	for part in TOPIC_STORE_PARTS {
		// An existing entry is judged by the open that follows.
		_ = topic_mkdirat(c.int(fd), part, 0o700)
		next := i32(posix.openat(posix.FD(fd), part, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		posix.close(posix.FD(fd))
		if next < 0 {return -1, false}
		fd = next
		if !topic_owned_dir(fd) {
			posix.close(posix.FD(fd))
			return -1, false
		}
	}
	return fd, true
}

topic_absolute :: proc(data: rawptr, path: string, out: []u8) -> (n: int, ok: bool) {
	if len(path) == 0 {return 0, false}
	if path[0] != '/' {
		cwd: [TOPIC_PATH_MAX]u8
		if posix.getcwd(([^]c.char)(raw_data(cwd[:])), c.size_t(len(cwd))) == nil {return 0, false}
		base := string(cstring(raw_data(cwd[:])))
		if len(base) + 1 + len(path) > len(out) {return 0, false}
		n = copy(out, base)
		if base != "/" {n += copy(out[n:], "/")}
	}
	if n + len(path) > len(out) {return 0, false}
	n += copy(out[n:], path)
	return n, true
}

// The worktree root that local git reports for a directory, with hooks, prompts,
// global and system configuration, inherited overrides and transports disabled.
topic_repository_root :: proc(data: rawptr, path: string, out: []u8) -> (n: int, ok: bool) {
	full: [TOPIC_PATH_MAX]u8
	size, resolved := topic_absolute(data, path, full[:len(full) - 1])
	if !resolved || size == 0 {return 0, false}
	for i in 0 ..< size {
		if full[i] == 0 {return 0, false}
	}
	dir := i32(posix.open(cstring(raw_data(full[:])), {.DIRECTORY, .CLOEXEC}, {}))
	if dir < 0 {return 0, false}
	defer posix.close(posix.FD(dir))

	// Room for the newline and one byte that proves an overlong answer.
	answer: [topics.MAX_ROOT + 2]u8
	used := topic_git_toplevel(dir, answer[:]) or_return
	if used < 2 || used > topics.MAX_ROOT + 1 || answer[used - 1] != '\n' {return 0, false}
	root := string(answer[:used - 1])
	if len(root) > len(out) || root[0] != '/' || !utf8.valid_string(root) {return 0, false}
	for b in transmute([]u8)root {
		if b == 0 || b == '\n' {return 0, false}
	}
	return copy(out, root), true
}

// The process operations on one spawned child. ctx is borrowed for the call.
@(private)
Topic_Child :: struct {
	ctx:     rawptr,
	wait:    proc(ctx: rawptr, pid: c.int, status: ^c.int, options: c.int) -> (done: c.int, error: posix.Errno),
	kill:    proc(ctx: rawptr, pid: c.int) -> bool,
	expired: proc(ctx: rawptr) -> bool,
	pause:   proc(ctx: rawptr),
}

// The zero value is the worst case.
@(private)
Topic_Collect :: enum u8 {
	Failed, // the child could not be stopped or collected, or is not ours
	Exited, // it ended by itself and status holds how
	Timed_Out, // it passed the deadline, was killed and collected
}

// Polls allowed for a child that could not be signalled. The count is its own
// budget, since the probe deadline has already passed.
@(private)
TOPIC_CLEANUP_POLLS :: 8

// Collects the one child this caller owns. It is signalled only while still
// uncollected, so its identity cannot name another process. A wait that says
// the child is not ours ends without a signal.
@(private)
topic_collect :: proc(child: Topic_Child, pid: c.int, status: ^c.int) -> Topic_Collect {
	for {
		done, error := child.wait(child.ctx, pid, status, TOPIC_WNOHANG)
		if done == pid {return .Exited}
		if done < 0 && error != .EINTR {return .Failed}
		if child.expired(child.ctx) {break}
		child.pause(child.ctx)
	}
	// Without a delivered SIGKILL a blocking wait could last for ever. The child
	// may have ended since the last poll, so it is polled for, never waited for
	// or signalled again. The probe stays failed even if that collects it.
	if !child.kill(child.ctx, pid) {
		for _ in 0 ..< TOPIC_CLEANUP_POLLS {
			done, error := child.wait(child.ctx, pid, status, TOPIC_WNOHANG)
			if done == pid || (done < 0 && error != .EINTR) {break}
			if done == 0 {child.pause(child.ctx)}
		}
		return .Failed
	}
	for {
		done, error := child.wait(child.ctx, pid, status, 0)
		if done == pid {return .Timed_Out}
		if done >= 0 || error != .EINTR {return .Failed}
	}
}

@(private = "file")
topic_child_wait :: proc(ctx: rawptr, pid: c.int, status: ^c.int, options: c.int) -> (done: c.int, error: posix.Errno) {
	done = topic_waitpid(pid, status, options)
	if done < 0 {error = posix.errno()}
	return
}

@(private = "file")
topic_child_kill :: proc(ctx: rawptr, pid: c.int) -> bool {
	return topic_kill(pid, TOPIC_SIGKILL) == 0
}

@(private = "file")
topic_child_expired :: proc(ctx: rawptr) -> bool {
	return time.tick_since((^time.Tick)(ctx)^) > TOPIC_GIT_DEADLINE
}

@(private = "file")
topic_child_pause :: proc(ctx: rawptr) {
	time.sleep(TOPIC_GIT_POLL)
}

@(private = "file")
topic_git_toplevel :: proc(dir: i32, answer: []u8) -> (used: int, ok: bool) {
	pipe: [2]posix.FD
	if posix.pipe(&pipe) != .OK {return 0, false}
	defer posix.close(pipe[0])
	pid: c.int
	spawned := false
	{
		defer posix.close(pipe[1])
		actions, attr: rawptr
		if topic_actions_init(&actions) != 0 {return 0, false}
		defer _ = topic_actions_destroy(&actions)
		if topic_attr_init(&attr) != 0 {return 0, false}
		defer _ = topic_attr_destroy(&attr)
		if topic_attr_flags(&attr, TOPIC_SPAWN_CLOEXEC_DEFAULT) != 0 ||
		   topic_actions_fchdir(&actions, c.int(dir)) != 0 ||
		   topic_actions_open(&actions, 0, "/dev/null", 0, 0) != 0 ||
		   topic_actions_dup2(&actions, c.int(pipe[1]), 1) != 0 ||
		   topic_actions_open(&actions, 2, "/dev/null", 1, 0) != 0 {
			return 0, false
		}
		argv := [?]cstring{TOPIC_GIT, "-c", "core.hooksPath=/dev/null", "rev-parse", "--show-toplevel", nil}
		envp := [?]cstring {
			"PATH=/usr/bin:/bin",
			"LC_ALL=C",
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_SYSTEM=/dev/null",
			"GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_TERMINAL_PROMPT=0",
			"GIT_ALLOW_PROTOCOL=",
			"GIT_NO_LAZY_FETCH=1",
			nil,
		}
		spawned = topic_spawn(&pid, TOPIC_GIT, &actions, &attr, raw_data(argv[:]), raw_data(envp[:])) == 0
	}
	if !spawned {return 0, false}

	// One path fits the pipe, so the child can finish before it is read.
	status: c.int
	start := time.tick_now()
	child := Topic_Child{&start, topic_child_wait, topic_child_kill, topic_child_expired, topic_child_pause}
	if topic_collect(child, pid, &status) != .Exited {return 0, false}
	// A normal exit with status zero.
	if status != 0 {return 0, false}
	for used < len(answer) {
		// Typed first so the conversion cannot retype `len` as unsigned.
		room: int = len(answer) - used
		got := posix.read(pipe[0], raw_data(answer[used:]), c.size_t(room))
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return 0, false
		}
		if got == 0 {break}
		used += int(got)
	}
	return used, true
}
