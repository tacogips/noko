// Offline stand-in for the capture helper, built by the voice gate only. It
// calls no audio API. It replays the script file next to its own path, which
// holds canned inventories and generated numeric PCM, and records how it was
// started.
package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

foreign import libc "system:System"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "usleep")
	c_usleep :: proc(us: c.uint) -> c.int ---
	@(private, link_name = "getpid")
	c_getpid :: proc() -> c.int ---
	@(private, link_name = "kill")
	c_kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	@(private, link_name = "waitpid")
	c_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
}

// Nothing here outlives this, even when the gate and noko both fail to end it.
// It is far longer than any wait the gate asserts on, so it cannot stand in for
// a missing kill.
LIFETIME_TICKS :: 1200 // of 100 ms
READY_MS :: 10_000

// The number of entries the parent placed after argv.
environment_count :: proc() -> int {
	n := 0
	if args, is_args := runtime.args__.([]cstring); is_args {
		argv := raw_data(args)
		if argv != nil {
			first := len(args) + 1
			for n < 4096 && argv[first + n] != nil {n += 1}
		}
	}
	return n
}

put :: proc(fd: c.int, data: []u8) {
	used := 0
	for used < len(data) {
		remaining: int = len(data) - used
		n := c_write(fd, raw_data(data[used:]), uint(remaining))
		if n <= 0 {return}
		used += n
	}
}

// True only when the whole line reached the file and it closed cleanly.
append_line :: proc(path: string, line: string) -> bool {
	fd := i32(posix.open(strings.clone_to_cstring(path), {.WRONLY, .CREAT, .APPEND}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return false}
	whole := c_write(fd, raw_data(line), uint(len(line))) == len(line)
	return c_close(fd) == 0 && whole
}

linger :: proc() {
	for _ in 0 ..< LIFETIME_TICKS {_ = c_usleep(100_000)}
}

// The member's own side: ignore TERM, say so with one byte, then keep the
// inherited pipes. `fault` makes it fail before or in the handshake.
run_member :: proc(ready: [2]posix.FD, fault: string) -> ! {
	_ = c_close(c.int(ready[0]))
	ignore := posix.SIG_IGN
	previous := posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))ignore)
	if rawptr(previous) == rawptr(posix.SIG_ERR) || fault == "exit" {os.exit(1)}
	byte := [1]u8{fault == "wrong" ? 'x' : 'r'}
	if c_write(c.int(ready[1]), raw_data(byte[:]), 1) != 1 || c_close(c.int(ready[1])) != 0 {os.exit(1)}
	linger()
	os.exit(0)
}

// Waits a bounded time for the member's one byte.
member_ready :: proc(fd: posix.FD) -> bool {
	for _ in 0 ..< 100 {
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		n := posix.poll(&pfd, 1, READY_MS)
		if n < 0 && posix.errno() == .EINTR {continue}
		if n != 1 {return false}
		got: [1]u8
		count := c_read(c.int(fd), raw_data(got[:]), 1)
		if count < 0 && posix.errno() == .EINTR {continue}
		return count == 1 && got[0] == 'r'
	}
	return false
}

// Ends a member that is still this process's own unreaped child.
stop_member :: proc(pid: c.int) {
	_ = c_kill(pid, c.int(posix.Signal.SIGKILL))
	status: c.int
	for c_waitpid(pid, &status, 0) < 0 && posix.errno() == .EINTR {}
}

// Forks a member of this group, waits until it is ready and records it.
start_member :: proc(dir, fault: string) -> bool {
	ready: [2]posix.FD
	if posix.pipe(&ready) != .OK {return false}
	pid := posix.fork()
	if pid == 0 {run_member(ready, fault)}
	// The parent's writer must not keep the read from seeing the end.
	closed := c_close(c.int(ready[1])) == 0
	if pid < 0 {
		_ = c_close(c.int(ready[0]))
		return false
	}
	ok := closed && member_ready(ready[0])
	ok = c_close(c.int(ready[0])) == 0 && ok
	ok = ok && append_line(fmt.aprintf("%s/members", dir), fmt.aprintf("%d\n", pid))
	if !ok {stop_member(c.int(pid))}
	return ok
}

// The script reader, with the faults the gate's control injects.
Fault :: enum u8 {
	None,
	Interrupted, // EINTR once, then short chunks
	Read_Error,
	Refused_Growth, // no room is left when the array has to grow
	Short_Growth, // some room is left, less than the next chunk
	Close_Error,
}

// Everything but `fault` and `grants` records what actually happened, so the
// control never infers an injection from the name of the fault it asked for.
Reader :: struct {
	fault:          Fault,
	reads, closes:  int,
	grants:         int, // allocations left, for the growth faults
	chunks:         int, // reads that returned bytes
	interrupted:    bool,
	read_failed:    bool,
	denied:         bool, // growth refused after the first allocation succeeded
	close_injected: bool,
	room, chunk:    int, // free bytes and requested bytes at the refused append
	line_kept:      bool, // a complete command was retained
}

grant_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	r := (^Reader)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if r.grants == 0 {
			r.denied = mode != .Alloc && mode != .Alloc_Non_Zeroed
			return nil, .Out_Of_Memory
		}
		r.grants -= 1
	}
	heap := runtime.heap_allocator()
	return heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, loc)
}

script_read :: proc(fd: c.int, buf: []u8, r: ^Reader) -> int {
	r.reads += 1
	want := len(buf)
	#partial switch r.fault {
	case .Interrupted:
		if r.reads == 1 {
			r.interrupted = true
			posix.errno(posix.Errno.EINTR)
			return -1
		}
		want = 7
	case .Read_Error:
		if r.reads > 1 {
			r.read_failed = true
			posix.errno(posix.Errno.EIO)
			return -1
		}
	case .Refused_Growth, .Short_Growth: want = 16
	}
	return c_read(fd, raw_data(buf), uint(want))
}

// The whole script, which the caller deletes, or nothing. Only a zero read is
// the end, and the one close counts too.
read_script :: proc(path: string, r: ^Reader) -> (data: [dynamic]u8, ok: bool) {
	name, name_err := strings.clone_to_cstring(path)
	if name_err != nil {return}
	defer delete(name)
	fd := i32(posix.open(name, {}, {}))
	if fd < 0 {return}
	allocator := runtime.heap_allocator()
	capacity := 0
	#partial switch r.fault {
	case .Refused_Growth, .Short_Growth:
		r.grants = 1
		allocator = mem.Allocator{grant_proc, r} // lifetime: r outlives the array
		capacity = r.fault == .Short_Growth ? 24 : 16
	}
	local, made := make([dynamic]u8, 0, capacity, allocator)
	whole := made == nil
	buf: [4096]u8
	for whole {
		n := script_read(fd, buf[:], r)
		if n < 0 && posix.errno() == .EINTR {continue}
		if n < 0 {whole = false}
		if n <= 0 {break}
		r.chunks += 1
		room := cap(local) - len(local)
		count, grown := append(&local, ..buf[:n])
		whole = grown == nil && count == n
		if !whole {r.room, r.chunk = room, n}
	}
	r.line_kept = strings.index_byte(string(local[:]), '\n') >= 0
	r.closes += 1
	if c_close(fd) != 0 {whole = false}
	if r.fault == .Close_Error {
		r.close_injected = true
		whole = false
	}
	if !whole {
		delete(local)
		return
	}
	return local, true
}

// Whether the requested fault really struck, judged from recorded events.
injected :: proc(r: ^Reader, ok: bool) -> bool {
	if r.closes != 1 {return false}
	switch r.fault {
	case .None: return false
	case .Interrupted: return ok && r.interrupted && r.chunks > 1
	case .Read_Error: return !ok && r.read_failed && r.line_kept
	case .Refused_Growth: return !ok && r.denied && r.room == 0 && r.chunk > 0
	case .Short_Growth: return !ok && r.denied && r.room > 0 && r.room < r.chunk
	case .Close_Error: return !ok && r.close_injected
	}
	return false
}

// The one boundary between reading and interpreting: a script that was not
// retained whole has none of its commands run. Returns the exit status. A
// control whose fault did not strike returns 99 and runs nothing.
run_script :: proc(dir, path: string, r: ^Reader, controlled: bool) -> int {
	data, ok := read_script(path, r)
	defer if ok {delete(data)}
	if controlled && !injected(r, ok) {return 99}
	if !ok && r.closes == 0 {return 91} // never opened
	if r.closes != 1 {return 97}
	if !ok {return 91}
	interpret(dir, string(data[:]), controlled)
	return 0
}

// The gate's control of the reader: `control <fault>` runs script-control.
control :: proc(dir, fault: string) -> int {
	r: Reader
	switch fault {
	case "interrupted": r.fault = .Interrupted
	case "read-error": r.fault = .Read_Error
	case "refused-growth": r.fault = .Refused_Growth
	case "short-growth": r.fault = .Short_Growth
	case "close-error": r.fault = .Close_Error
	case: return 92
	}
	return run_script(dir, fmt.aprintf("%s/script-control", dir), &r, true)
}

nibble :: proc(ch: u8) -> u8 {
	return ch <= '9' ? ch - '0' : ch - 'a' + 10
}

unhex :: proc(text: string) -> []u8 {
	out := make([]u8, len(text) / 2)
	for i in 0 ..< len(out) {out[i] = nibble(text[2 * i]) << 4 | nibble(text[2 * i + 1])}
	return out
}

main :: proc() {
	if len(os.args) < 2 {os.exit(92)}
	self := os.args[0]
	slash := strings.last_index_byte(self, '/')
	if slash < 0 {os.exit(93)}
	dir := self[:slash]
	operation := os.args[1]
	if operation == "control" && len(os.args) == 3 {os.exit(control(dir, os.args[2]))}
	if operation != "devices" && operation != "capture" {os.exit(94)}
	joined := strings.join(os.args[1:], "\x1f")
	if !append_line(fmt.aprintf("%s/calls", dir), fmt.aprintf("%d\x1e%d\x1e%s\n", c_getpid(), environment_count(), joined)) {os.exit(90)}
	r: Reader
	os.exit(run_script(dir, fmt.aprintf("%s/script-%s", dir, operation), &r, false))
}

interpret :: proc(dir, script: string, controlled: bool) {
	rest := script
	for line in strings.split_lines_iterator(&rest) {
		if len(line) == 0 {continue}
		value := len(line) > 2 ? line[2:] : ""
		switch line[0] {
		case 'O': put(1, unhex(value))
		case 'E': put(2, unhex(value))
		case 'S':
			ms, _ := strconv.parse_int(value)
			_ = c_usleep(c.uint(ms * 1000))
		case 'M':
			if !append_line(fmt.aprintf("%s/ready", dir), "ready\n") {os.exit(90)}
		case 'X':
			code, _ := strconv.parse_int(value)
			os.exit(code)
		case 'F':
			size, _ := strconv.parse_int(value)
			block: [4096]u8
			for &b in block {b = 'e'}
			for size > 0 {
				put(2, block[:min(size, len(block))])
				size -= len(block)
			}
		case 'B': linger()
		case 'C': _ = c_close(1)
		case 'I':
			ignore := posix.SIG_IGN
			posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))ignore)
		case 'G':
			// A member of this group that ignores TERM and keeps the inherited
			// pipes. The value scripts a failed start: "exit" or "wrong".
			// A control records the attempt and ends here: it must never fork.
			if controlled {
				if !append_line(fmt.aprintf("%s/attempt", dir), "G\n") {os.exit(90)}
				os.exit(96)
			}
			if !start_member(dir, value) {os.exit(98)}
		case 'D':
			// Require the exact device argument.
			found := false
			for i in 2 ..< len(os.args) - 1 {
				if os.args[i] == "--device" && os.args[i + 1] == value {found = true}
			}
			if !found {
				put(2, transmute([]u8)string("unexpected device\n"))
				os.exit(2)
			}
		case:
			os.exit(95)
		}
	}
}
