#+test
#+build darwin
package webcli

// The one directory count of the webcli tests. A count is given only for a
// scan that reached the end and closed.

import "core:sys/posix"
import "core:testing"

// What one scan asks of the system.
@(private)
Dir_Scan :: struct {
	user:  rawptr,
	open:  proc(user: rawptr, path: cstring) -> bool,
	clear: proc(user: rawptr), // forgets an earlier error
	// false at the end and on an error, which error then tells apart. The name
	// is borrowed until the next call.
	next:  proc(user: rawptr) -> (name: string, more: bool),
	error: proc(user: rawptr) -> posix.Errno,
	close: proc(user: rawptr) -> bool,
}

// The entries without the two links, or -1 when the scan was not complete.
@(private)
count_entries :: proc(scan: Dir_Scan, path: cstring) -> int {
	if !scan.open(scan.user, path) {return -1}
	count := 0
	complete := false
	for {
		scan.clear(scan.user)
		name, more := scan.next(scan.user)
		if !more {
			complete = scan.error(scan.user) == .NONE
			break
		}
		if name != "." && name != ".." {count += 1}
	}
	closed := scan.close(scan.user)
	return count if complete && closed else -1
}

@(private)
entry_count :: proc(path: cstring) -> int {
	dir: posix.DIR
	// lifetime: dir lives in this frame, which outlives the scan.
	return count_entries({
		user = &dir,
		open = proc(user: rawptr, path: cstring) -> bool {
			dir := (^posix.DIR)(user)
			dir^ = posix.opendir(path)
			return dir^ != nil
		},
		clear = proc(user: rawptr) {posix.errno(.NONE)},
		next = proc(user: rawptr) -> (string, bool) {
			entry := posix.readdir((^posix.DIR)(user)^)
			if entry == nil {return "", false}
			return string(cstring(raw_data(entry.d_name[:]))), true
		},
		error = proc(user: rawptr) -> posix.Errno {return posix.errno()},
		close = proc(user: rawptr) -> bool {return posix.closedir((^posix.DIR)(user)^) == .OK},
	}, path)
}

// A scripted directory. errno starts stale, and like readdir the double leaves
// it alone at a clean end.
@(private = "file")
Scanned :: struct {
	names:           []string,
	at, fail_at:     int, // fail_at names are given before the error; -1 none
	errno:           posix.Errno,
	fail_close:      bool,
	closes:          int,
}

@(private = "file")
scanned :: proc(s: ^Scanned) -> Dir_Scan {
	return {
		user = s,
		open = proc(user: rawptr, path: cstring) -> bool {return true},
		clear = proc(user: rawptr) {(^Scanned)(user).errno = .NONE},
		next = proc(user: rawptr) -> (string, bool) {
			s := (^Scanned)(user)
			if s.at == s.fail_at {
				s.errno = .EIO
				return "", false
			}
			if s.at == len(s.names) {return "", false}
			s.at += 1
			return s.names[s.at - 1], true
		},
		error = proc(user: rawptr) -> posix.Errno {return (^Scanned)(user).errno},
		close = proc(user: rawptr) -> bool {
			s := (^Scanned)(user)
			s.closes += 1
			return !s.fail_close
		},
	}
}

@(test)
directory_count_needs_a_complete_scan :: proc(t: ^testing.T) {
	names := []string{".", "..", "a", "b"}
	clean := Scanned{names = names, fail_at = -1, errno = .EBADF}
	testing.expect_value(t, count_entries(scanned(&clean), "synthetic"), 2)
	testing.expect_value(t, clean.closes, 1)

	early := Scanned{names = names, fail_at = 0}
	late := Scanned{names = names, fail_at = 4}
	unclosed := Scanned{names = names, fail_at = -1, fail_close = true}
	for row in ([?]^Scanned{&early, &late, &unclosed}) {
		testing.expect_value(t, count_entries(scanned(row), "synthetic"), -1)
		testing.expect_value(t, row.closes, 1)
	}
}
