#+build darwin
// One confined fixture child: fixed environment, chosen working directory,
// inherited output streams, bounded input and a deadline. No shell is added
// and no kernel sandbox profile is claimed.
package pluginexec_local

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../childfds"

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

// What buffering standard input came to. Only Ready admits a launch.
@(private)
Input_Status :: enum u8 {
	Unbuffered, // the private copy could not be made or filled
	Unreadable, // standard input failed
	Too_Large,
	Ready,
}

// A new file below dir under a name that mkstemp claims, so no other launch of
// this or another process can be holding it. leaf ends in eight X. The
// descriptor closes on exec and is the caller's, as is the name.
// lifetime: path lives in context.allocator and has a NUL after it, which
// claimed_name relies on. Every cleanup uses that C name, so none allocates.
@(private)
claim_file :: proc(dir, leaf: string, fault: ^Faults = nil) -> (path: string, fd: posix.FD, ok: bool) {
	template, error := strings.concatenate({dir, leaf, "\x00"})
	if error != nil || len(template) != len(dir) + len(leaf) + 1 {return "", -1, false}
	// safety: mkstemp rewrites the random part of this owned, terminated buffer.
	name := cstring(raw_data(transmute([]u8)template))
	held := posix.mkstemp(name)
	if held < 0 {return "", -1, false}
	if posix.fcntl(held, .SETFD, c.int(posix.FD_CLOEXEC)) < 0 {
		_ = posix.unlink(name)
		posix.close(held)
		return "", -1, false
	}
	reached(fault, .Claimed)
	return template[:len(template) - 1], held, true
}

// The C name of a path that claim_file returned, borrowed from it.
@(private)
claimed_name :: proc(path: string) -> cstring {
	// safety: claim_file leaves a NUL in the same buffer, right after path.
	return cstring(raw_data(path))
}

// A file of this call alone, unlinked at once. The caller closes it.
@(private)
private_input :: proc(dir: string, fault: ^Faults = nil) -> (fd: posix.FD, ok: bool) {
	path, held := claim_file(dir, "/.stdin.XXXXXXXX", fault) or_return
	if posix.unlink(claimed_name(path)) != .OK {
		posix.close(held)
		return -1, false
	}
	return held, true
}

// The executable copy of one launch: data, mode 0700, synced and closed. owned
// says which file it is. A copy that could not be completed is removed; left
// means that this removal failed. path is as claim_file returns it.
@(private)
private_copy :: proc(dir: string, data: []u8, fault: ^Faults = nil) -> (path: string, owned: Object_Id, ok: bool, left: bool) {
	claimed, fd, held := claim_file(dir, "/.pinned.XXXXXXXX", fault)
	if !held {return}
	info: posix.stat_t
	identified := posix.fstat(fd, &info) == .OK
	written := identified && posix.fchmod(fd, transmute(posix.mode_t)u16(0o700)) == .OK &&
		write_fd(fd, data) && full_sync(fd)
	if fault != nil && fault.copy_write {written = false}
	if posix.close(fd) != .OK {written = false}
	if !written {
		name := claimed_name(claimed)
		// Without an identity only the exclusive claim says that it is ours.
		removed := discard_copy(name, object_id(info)) if identified else posix.unlink(name) == .OK
		return "", {}, false, !removed
	}
	return claimed, object_id(info), true, false
}

// Removes the copy only while its name still holds the file this launch made;
// another file stays. false means that the look or the removal failed, so that
// the copy may still be there. Allocates nothing.
@(private)
discard_copy :: proc(name: cstring, owned: Object_Id) -> bool {
	now: posix.stat_t
	if posix.lstat(name, &now) != .OK {return pxl_errno()^ == ENOENT}
	if object_id(now) != owned {return true}
	return posix.unlink(name) == .OK || pxl_errno()^ == ENOENT
}

// Copy source into a private file, so a child that never reads cannot block
// the parent. Ready with a negative fd means source is a terminal, which the
// child inherits. Otherwise a Ready fd is rewound and the caller's to close. A
// source that is not open is refused before the private file exists, which
// would otherwise take its number and be read as an empty input.
@(private)
buffer_input :: proc(dir: string, source := posix.FD(posix.STDIN_FILENO), fault: ^Faults = nil) -> (fd: posix.FD, status: Input_Status) {
	if posix.isatty(source) {return -1, .Ready}
	if posix.fcntl(source, .GETFD) < 0 {return -1, .Unreadable}
	held, made := private_input(dir, fault)
	if !made {return -1, .Unbuffered}
	reached(fault, .Stdin_Created)
	status = fill_input(held, source, fault)
	if status != .Ready {
		posix.close(held)
		return -1, status
	}
	return held, .Ready
}

@(private)
fill_input :: proc(held, source: posix.FD, fault: ^Faults) -> Input_Status {
	chunk: [64 * 1024]u8
	total := 0
	for {
		n := posix.read(source, raw_data(chunk[:]), len(chunk))
		if n < 0 && pxl_errno()^ == EINTR {continue}
		if n < 0 {return .Unreadable}
		if n == 0 {break}
		total += int(n)
		if total > MAX_STDIN {return .Too_Large}
		if fault != nil && fault.stdin_write {
			// A short write, then the failure.
			_ = write_fd(held, chunk[:n / 2])
			return .Unbuffered
		}
		if !write_fd(held, chunk[:n]) {return .Unbuffered}
	}
	if posix.lseek(held, 0, .SET) != 0 {return .Unbuffered}
	return .Ready
}

// Everything a child is started with, built and checked before the fork.
// lifetime: the slice and every string live in the allocator of
// prepare_launch, which outlives the start. observe_data and close_data are the
// caller's and stay valid for the call of run_child.
@(private)
Prepared :: struct {
	argv:     []cstring, // ends in nil
	envp:     [6]cstring, // ends in nil
	cwd:      cstring,
	input:    posix.FD,
	deadline: time.Duration,
	// Test only, and unset by every command. observe runs in the parent with the
	// child started and not yet waited for; close stands in for the closing of
	// inherited descriptors in the child.
	observe:      proc(data: rawptr, pid: posix.pid_t),
	observe_data: rawptr,
	close:        childfds.Close,
	close_data:   rawptr,
}

// The parts joined and terminated, or nothing: a lost, cut or NUL-bearing text
// would otherwise end an argument list or change a word.
@(private)
launch_text :: proc(allocator: runtime.Allocator, parts: []string) -> (cstring, bool) {
	size := 1
	for part in parts {
		if strings.index_byte(part, 0) >= 0 {return nil, false}
		size += len(part)
	}
	text, error := make([]u8, size, allocator)
	if error != nil || len(text) != size {return nil, false}
	at := 0
	for part in parts {at += copy(text[at:], part)}
	return cstring(raw_data(text)), true
}

@(private)
prepare_launch :: proc(launch: Launch, allocator := context.allocator) -> (out: Prepared, ok: bool) {
	argv, error := make([]cstring, len(launch.args) + 2, allocator)
	if error != nil {return}
	argv[0] = launch_text(allocator, {launch.executable}) or_return
	for arg, i in launch.args {argv[i + 1] = launch_text(allocator, {arg}) or_return}
	built := Prepared{argv = argv, input = launch.input, deadline = CHILD_DEADLINE}
	built.envp = {"PATH=/usr/bin:/bin", "HOME=/var/empty", "LC_ALL=C", nil, nil, nil}
	built.envp[3] = launch_text(allocator, {"NOKO_PLUGIN_ROOT=", launch.plugin_root}) or_return
	built.envp[4] = launch_text(allocator, {"NOKO_PLUGIN_ID=", launch.plugin_id}) or_return
	built.cwd = launch_text(allocator, {launch.cwd}) or_return
	return built, true
}

// Start the prepared child and wait for it. started is false when it could not
// be forked, and code and end then say nothing. A child whose streams,
// descriptors or directory cannot be set up exits 126 without exec.
@(private)
run_child :: proc(prepared: Prepared) -> (code: int, end: Child_End, started: bool) {
	p := prepared
	pid := posix.fork()
	if pid < 0 {return}
	if pid == 0 {
		// Only async signal safe calls from here.
		// SIG_DFL is the ABI value zero stored in a handler slot.
		posix.signal(.SIGPIPE, transmute(proc "c" (_: posix.Signal))(SIG_DFL_ABI))
		if p.input == posix.STDIN_FILENO {
			if posix.fcntl(p.input, .SETFD, c.int(0)) < 0 {posix._exit(c.int(126))}
		} else if p.input >= 0 && posix.dup2(p.input, posix.STDIN_FILENO) != posix.STDIN_FILENO {
			posix._exit(c.int(126))
		}
		if !childfds.close_inherited(p.close, p.close_data) {posix._exit(c.int(126))}
		if posix.chdir(p.cwd) != .OK {posix._exit(c.int(126))}
		_ = posix.execve(p.argv[0], raw_data(p.argv), raw_data(p.envp[:]))
		posix._exit(c.int(127))
	}
	if p.observe != nil {p.observe(p.observe_data, pid)}
	code, end = await_child(pid, p.deadline)
	return code, end, true
}

// How a started child ended. Only Exited carries its exit status.
@(private)
Child_End :: enum u8 {
	Lost, // the wait failed: the child may no longer be ours and is not signalled
	Exited,
	Signaled, // by a signal, or killed at the deadline
}

// The wait and the kill of one child, which a test scripts.
@(private)
Child_Ops :: struct {
	data: rawptr, // lifetime: owned by the caller of await_child for the call
	wait: proc(data: rawptr, pid: posix.pid_t, status: ^c.int, options: posix.Wait_Flags) -> (posix.pid_t, i32),
	kill: proc(data: rawptr, pid: posix.pid_t),
}

@(private)
os_wait :: proc(_: rawptr, pid: posix.pid_t, status: ^c.int, options: posix.Wait_Flags) -> (posix.pid_t, i32) {
	got := posix.waitpid(pid, status, options)
	return got, got < 0 ? pxl_errno()^ : 0
}

@(private)
os_kill :: proc(_: rawptr, pid: posix.pid_t) {
	_ = posix.kill(pid, .SIGKILL)
}

@(private)
OS_CHILD :: Child_Ops{nil, os_wait, os_kill}

// Wait for the child of this process until the deadline, then kill and reap it.
// An interrupted wait is retried; any other failure ends the ownership.
@(private)
await_child :: proc(pid: posix.pid_t, deadline: time.Duration, ops := OS_CHILD) -> (code: int, end: Child_End) {
	started := time.tick_now()
	status: c.int
	for {
		got, failure := ops.wait(ops.data, pid, &status, {.NOHANG})
		if got == pid {break}
		if got < 0 && failure != EINTR {return 0, .Lost}
		if time.tick_since(started) >= deadline {
			ops.kill(ops.data, pid)
			for {
				got, failure = ops.wait(ops.data, pid, &status, {})
				if got == pid {return 0, .Signaled}
				if got >= 0 || failure != EINTR {return 0, .Lost}
			}
		}
		time.sleep(2 * time.Millisecond)
	}
	if !posix.WIFEXITED(status) {return 0, .Signaled}
	return int(posix.WEXITSTATUS(status)), .Exited
}
