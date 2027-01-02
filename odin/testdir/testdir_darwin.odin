#+build darwin
// Package testdir makes the private directories that tests put their stores in.
package testdir

import "core:mem"
import "core:strings"
import "core:sys/posix"

// The zero value is a failure.
Made :: enum u8 {Failed, No_Memory, Ok}

@(private)
USER_TEMP_DIR :: 65537

// A new 0700 directory "PREFIX.XXXXXXXX" below the canonical user temporary
// directory. The template is built on the stack. On Ok the path is an exact copy
// that belongs to `a`, and the caller removes the directory and deletes the path
// with `a`. Otherwise no directory and no allocation is left.
make_private :: proc(prefix: string, a: mem.Allocator) -> (dir: string, made: Made) {
	base, resolved, template: [1024]u8
	length := posix.confstr(posix.CS(USER_TEMP_DIR), raw_data(base[:]), len(base))
	if length <= 1 || length > len(base) {return}
	real := posix.realpath(cstring(raw_data(base[:])), raw_data(resolved[:]))
	if real == nil {return}
	parts := [?]string{string(cstring(real)), "/", prefix, ".XXXXXXXX"}
	n := 0
	for part in parts {
		if len(part) >= len(template) - n {return}
		n += copy(template[n:], part)
	}
	if posix.mkdtemp(raw_data(template[:])) == nil {return}
	path, err := strings.clone(string(template[:n]), a)
	if err != nil {
		posix.rmdir(cstring(raw_data(template[:])))
		return "", .No_Memory
	}
	return path, .Ok
}
