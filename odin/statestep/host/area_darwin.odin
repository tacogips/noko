#+build darwin
package statestephost

import statestep ".."
import "core:strings"
import "core:sys/posix"

@(private)
private_directory :: proc(fd: posix.FD) -> bool {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return false}
	return u32(transmute(posix._mode_t)st.st_mode) == 0o040700 && st.st_uid == posix.geteuid()
}

// DIR/sub, made with mode 0700 when absent. DIR and sub must be real private
// directories of this user. The path belongs to the work arena.
@(private)
area :: proc(w: ^Work, sub: string) -> (path: string, reason: statestep.Reason) {
	dir, derr := strings.clone_to_cstring(w.r.dir, w.a)
	name, nerr := strings.clone_to_cstring(sub, w.a)
	full, ferr := strings.concatenate({w.r.dir, "/", sub}, w.a)
	if derr != nil || nerr != nil || ferr != nil {return "", .Out_Of_Memory}
	root := posix.open(dir, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if root < 0 {return "", .Unsafe}
	defer posix.close(root)
	if !private_directory(root) {return "", .Unsafe}
	if posix.mkdirat(root, name, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return "", .Storage}
	child := posix.openat(root, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if child < 0 {return "", .Unsafe}
	defer posix.close(child)
	if !private_directory(child) {return "", .Unsafe}
	return full, .None
}
