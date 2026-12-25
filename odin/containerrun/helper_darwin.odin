#+build darwin
package containerrun

// The helper between the guard and the engine client. The guard passes no extra
// descriptor, so the helper writes the step's variables to an unnamed file on
// descriptor 3 and becomes the client (section 7.3). It prints nothing.

import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"

@(private)
HELPER_FAILED :: 125
@(private)
ENV_FD :: 3
@(private)
CLOSE_LIMIT :: 1024

// Decimal digits of at most MAX_NAMES.
@(private)
parse_count :: proc(text: string) -> (int, bool) {
	if len(text) < 1 || len(text) > 2 {return 0, false}
	n := 0
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' {return 0, false}
		n = n * 10 + int(text[i] - '0')
	}
	return n, n <= MAX_NAMES
}

// NAME=VALUE lines from this process's own environment. false for a missing
// variable or a value that would break the line format.
@(private)
environment_lines :: proc(names: []string) -> (data: []u8, ok: bool) {
	values: [MAX_NAMES]string
	size := 0
	for name, i in names {
		if len(name) == 0 || strings.index_byte(name, '=') >= 0 {return nil, false}
		key, err := strings.clone_to_cstring(name, context.allocator)
		if err != nil {return nil, false}
		value := posix.getenv(key)
		delete(key)
		if value == nil {return nil, false}
		values[i] = string(value)
		if strings.index_byte(values[i], '\n') >= 0 || strings.index_byte(values[i], '\r') >= 0 {return nil, false}
		size += len(name) + 1 + len(values[i]) + 1
	}
	buf, err := make([]u8, max(size, 1))
	if err != nil {return nil, false}
	at := 0
	for name, i in names {
		at += copy(buf[at:], name)
		buf[at] = '='
		at += 1
		at += copy(buf[at:], values[i])
		buf[at] = '\n'
		at += 1
	}
	return buf[:size], true
}

// The file has no name while it holds data, so a crash leaves nothing readable.
@(private)
unnamed_file :: proc(dir: string, data: []u8) -> (posix.FD, bool) {
	TAIL :: "/env-XXXXXX"
	template: [1200]u8
	if len(dir) + len(TAIL) >= len(template) {return -1, false}
	n := copy(template[:], dir)
	copy(template[n:], TAIL)
	fd := posix.mkstemp(cstring(raw_data(template[:])))
	if fd < 0 {return -1, false}
	if posix.unlink(cstring(raw_data(template[:]))) != .OK {
		posix.close(fd)
		return -1, false
	}
	done := 0
	for done < len(data) {
		left := len(data) - done
		wrote := posix.write(fd, raw_data(data[done:]), c.size_t(left))
		if wrote < 0 && posix.errno() == .EINTR {continue}
		if wrote <= 0 {
			posix.close(fd)
			return -1, false
		}
		done += int(wrote)
	}
	if posix.lseek(fd, 0, .SET) != 0 {
		posix.close(fd)
		return -1, false
	}
	return fd, true
}

// args are CONFIG_DIR COUNT NAME... RUNNER <engine arguments>. Returns only on
// failure. The process ends with the return, so its allocations are not freed.
client_main :: proc(args: []string) -> int {
	if len(args) < 3 || len(args[0]) == 0 || args[0][0] != '/' {return HELPER_FAILED}
	count, counted := parse_count(args[1])
	if !counted || len(args) < 2 + count + 1 || len(args) - (2 + count) > MAX_ARGV {return HELPER_FAILED}
	rest := args[2 + count:]
	if len(rest[0]) == 0 || rest[0][0] != '/' {return HELPER_FAILED}
	argv: [MAX_ARGV + 1]cstring
	for arg, i in rest {
		text, err := strings.clone_to_cstring(arg, context.allocator)
		if err != nil {return HELPER_FAILED}
		argv[i] = text
	}
	data, ok := environment_lines(args[2:2 + count])
	if !ok {return HELPER_FAILED}
	fd, made := unnamed_file(args[0], data)
	if len(data) > 0 {mem.zero_explicit(raw_data(data), len(data))}
	if !made {return HELPER_FAILED}
	if fd != ENV_FD {
		if posix.dup2(fd, ENV_FD) != ENV_FD {return HELPER_FAILED}
	} else if posix.fcntl(fd, .SETFD, c.int(0)) != 0 {
		return HELPER_FAILED
	}
	for other in ENV_FD + 1 ..< CLOSE_LIMIT {posix.close(posix.FD(other))}
	envp := [1]cstring{nil}
	_ = posix.execve(argv[0], raw_data(argv[:]), raw_data(envp[:]))
	return HELPER_FAILED
}
