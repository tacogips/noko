#+build darwin
package tui

// The processes that a topic or Needs You screen starts: `noko send` and
// `noko workflow continue`. A child owns its turn, so it goes on after the
// screen is gone. There is no thread: its error stream is read between keys.
// Contract: docs/migration/noko-tui-topics.md

import "core:c"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

// The length of the kept line.
@(private)
CHILD_LINE :: 160
@(private)
CHILD_ARGS :: 128
// Reads of one poll, so a child that writes without end cannot hold the loop.
@(private)
CHILD_READS :: 64
// Darwin values.
@(private)
SPAWN_SETPGROUP :: c.short(0x0002)
@(private)
CHILD_NONBLOCK :: c.int(0x0004)

foreign import child_system "system:System"

@(default_calling_convention = "c")
foreign child_system {
	// The signature matches the declaration of odin/voice.
	@(private, link_name = "posix_spawnattr_setpgroup")
	attr_group :: proc(attr: ^rawptr, pgroup: c.int) -> c.int ---
	@(private, link_name = "_NSGetEnviron")
	environ_address :: proc() -> ^[^]cstring ---
}

Child :: struct {
	pid:       posix.pid_t,
	err:       posix.FD, // read end of its stderr, non-blocking
	live:      bool,
	line:      [CHILD_LINE]u8, // its last complete, non-empty stderr line
	used:      int,
	// The bytes of the line being read.
	partial:   [CHILD_LINE]u8,
	partial_n: int,
}

// Start program, or this program when it is nil, with args. args[0] is the first
// word after the program name. c is published only after the spawn.
// lifetime: program is borrowed for the call.
child_start :: proc(args: []string, child: ^Child, program: cstring = nil) -> bool {
	if child.live || len(args) == 0 || len(args) > CHILD_ARGS {return false}
	path: [4096]u8
	name := program
	if name == nil {
		size := u32(len(path))
		if executable_path(raw_data(path[:]), &size) != 0 {return false}
		name = cstring(&path[0])
	}
	// The program path, the arguments and the closing nil.
	argv: [CHILD_ARGS + 2]cstring
	argv[0] = name
	// argv[0] borrows path or program. Every other entry is a heap copy made below.
	defer for copied in argv[1:] {delete(copied)}
	for arg, i in args {
		if strings.index_byte(arg, 0) >= 0 {return false}
		copied, err := strings.clone_to_cstring(arg)
		if err != nil {return false}
		argv[i + 1] = copied
	}

	ends := [2]posix.FD{-1, -1}
	source := posix.FD(-1) // a copy of the write end above the standard streams
	published := false
	defer {
		close_fd(ends[1])
		close_fd(source)
		if !published {close_fd(ends[0])}
	}
	if posix.pipe(&ends) != .OK {return false}
	for fd in ends {
		if posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) < 0 {return false}
	}
	flags := posix.fcntl(ends[0], .GETFL)
	if flags < 0 || posix.fcntl(ends[0], .SETFL, flags | CHILD_NONBLOCK) < 0 {return false}
	source = posix.FD(posix.fcntl(ends[1], .DUPFD_CLOEXEC, c.int(3)))
	if source < 0 {return false}

	actions, attr: rawptr
	if actions_init(&actions) != 0 {return false}
	defer actions_destroy(&actions)
	if attr_init(&attr) != 0 {return false}
	defer attr_destroy(&attr)
	// Its own process group: closing the terminal does not signal it.
	if attr_flags(&attr, SPAWN_CLOEXEC_DEFAULT | SPAWN_SETPGROUP) != 0 ||
	   attr_group(&attr, 0) != 0 ||
	   actions_open(&actions, 0, "/dev/null", NULL_READ, 0) != 0 ||
	   actions_open(&actions, 1, "/dev/null", NULL_WRITE, 0) != 0 ||
	   actions_dup2(&actions, c.int(source), 2) != 0 {
		return false
	}
	environment := environ_address()
	if environment == nil {return false}
	pid: c.int
	if spawn(&pid, name, &actions, &attr, raw_data(argv[:]), environment^) != 0 || pid <= 0 {return false}
	child^ = {pid = posix.pid_t(pid), err = ends[0], live = true}
	published = true
	return true
}

@(private)
child_byte :: proc(child: ^Child, b: u8) {
	switch b {
	case '\n':
		child_end_line(child)
	case '\r':
	case:
		if child.partial_n < len(child.partial) {
			child.partial[child.partial_n] = b
			child.partial_n += 1
		}
	}
}

@(private)
child_end_line :: proc(child: ^Child) {
	if child.partial_n == 0 {return}
	child.used = copy(child.line[:], child.partial[:child.partial_n])
	child.partial_n = 0
	// A cut line may end inside a character, and a row must be valid text.
	for child.used > 0 && !utf8.valid_string(string(child.line[:child.used])) {child.used -= 1}
}

// Take what the child has written, without waiting.
@(private)
child_drain :: proc(child: ^Child) {
	buf: [512]u8
	for _ in 0 ..< CHILD_READS {
		n := posix.read(child.err, raw_data(buf[:]), c.size_t(len(buf)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return}
		for b in buf[:int(n)] {child_byte(child, b)}
	}
}

// Read stderr without waiting and reap. ended is true once. A signal gives
// 128 plus its number, and a child that cannot be waited for gives -1.
child_poll :: proc(child: ^Child) -> (ended: bool, code: int) {
	// Zero or a negative pid would wait for a whole process group.
	if !child.live || child.pid <= 0 {return}
	child_drain(child)
	status: c.int
	code = -1
	for {
		waited := posix.waitpid(child.pid, &status, {.NOHANG})
		if waited == child.pid {
			if posix.WIFEXITED(status) {
				code = int(posix.WEXITSTATUS(status))
			} else if posix.WIFSIGNALED(status) {
				code = 128 + int(posix.WTERMSIG(status))
			}
			break
		}
		if waited == 0 {return false, 0}
		if posix.errno() != .EINTR {break}
	}
	// What it wrote just before it ended.
	child_drain(child)
	child_end_line(child)
	child_leave(child)
	return true, code
}

// Close the pipe and leave the process running.
child_leave :: proc(child: ^Child) {
	if !child.live {return}
	_ = close_fd(child.err)
	child.err, child.live = -1, false
}
