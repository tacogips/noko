// Offline stand-in for the capture helper, built by the voice gate only. It
// calls no audio API. It replays the script file next to its own path, which
// holds canned inventories and generated numeric PCM, and records how it was
// started.
package main

import "base:runtime"
import "core:c"
import "core:fmt"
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
}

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

append_line :: proc(path: string, line: string) {
	fd := i32(posix.open(strings.clone_to_cstring(path), {.WRONLY, .CREAT, .APPEND}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {os.exit(90)}
	put(fd, transmute([]u8)line)
	_ = c_close(fd)
}

read_script :: proc(path: string) -> string {
	fd := i32(posix.open(strings.clone_to_cstring(path), {}, {}))
	if fd < 0 {os.exit(91)}
	data := make([dynamic]u8)
	buf: [4096]u8
	for {
		n := c_read(fd, raw_data(buf[:]), len(buf))
		if n <= 0 {break}
		append(&data, ..buf[:n])
	}
	_ = c_close(fd)
	return string(data[:])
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
	if operation != "devices" && operation != "capture" {os.exit(94)}
	joined := strings.join(os.args[1:], "\x1f")
	append_line(fmt.aprintf("%s/calls", dir), fmt.aprintf("%d\x1e%d\x1e%s\n", c_getpid(), environment_count(), joined))
	script := read_script(fmt.aprintf("%s/script-%s", dir, operation))
	for line in strings.split_lines_iterator(&script) {
		if len(line) == 0 {continue}
		value := len(line) > 2 ? line[2:] : ""
		switch line[0] {
		case 'O': put(1, unhex(value))
		case 'E': put(2, unhex(value))
		case 'S':
			ms, _ := strconv.parse_int(value)
			_ = c_usleep(c.uint(ms * 1000))
		case 'M': append_line(fmt.aprintf("%s/ready", dir), "ready\n")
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
		case 'B':
			for {_ = c_usleep(100_000)}
		case 'C': _ = c_close(1)
		case 'I':
			ignore := posix.SIG_IGN
			posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))ignore)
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
