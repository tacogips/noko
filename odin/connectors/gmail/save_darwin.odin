#+build darwin
package gmail

// `attachment get --save`: one new private file with exactly the given bytes, or
// no file. O_EXCL on the final name is used instead of a rename because some
// disks support no exclusive rename, so a kill or a power loss during the write
// can leave a short file.

import "core:strings"
import "core:sys/posix"

// False when anything, a link included, already has the name. An early check so
// that nothing is downloaded in vain; save_new refuses it again atomically.
save_absent :: proc(path: string) -> bool {
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return false}
	info: posix.stat_t
	return posix.lstat(cpath, &info) != .OK
}

// Creates path with mode 0600 and never replaces anything.
save_new :: proc(path: string, data: []u8) -> (st: Status, reason: Reason) {
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return .Storage, .File_Failed}
	flags := posix.O_Flags{.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}
	when MUTANT == "save_replaces" {
		flags = posix.O_Flags{.WRONLY, .CREAT, .TRUNC, .NOFOLLOW, .CLOEXEC}
	}
	fd := posix.open(cpath, flags, posix.mode_t{.IRUSR, .IWUSR})
	if fd < 0 {
		if posix.errno() == .EEXIST {return .Invalid, .File_Exists}
		return .Storage, .File_Failed
	}
	// The mode is set again against a narrow umask.
	good := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK
	done := 0
	for good && done < len(data) {
		rest := len(data) - done
		n := posix.write(fd, raw_data(data[done:]), uint(rest))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {
			good = false
			break
		}
		done += int(n)
	}
	if good {good = posix.fsync(fd) == .OK}
	// A failed close can lose the data too.
	if posix.close(fd) != .OK {good = false}
	if !good {
		// This call created the file, so it may remove it.
		posix.unlink(cpath)
		return .Storage, .File_Failed
	}
	return .Ok, .None
}
