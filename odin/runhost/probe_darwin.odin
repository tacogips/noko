#+build darwin
package runhost

// Pass-through wrappers for every store open and lookup in this package. A
// driver build records each attempt before the call.

import "core:sys/posix"

@(private)
sys_openat :: proc "contextless" (dir: posix.FD, name: cstring, flags: posix.O_Flags, mode: posix.mode_t = {}) -> posix.FD {
	when RUNHOST_DRIVER {driver_note("open", i32(dir), name)}
	return posix.openat(dir, name, flags, mode)
}

@(private)
sys_lstatat :: proc "contextless" (dir: posix.FD, name: cstring, out: ^posix.stat_t) -> posix.result {
	when RUNHOST_DRIVER {
		driver_note("stat", i32(dir), name)
		if errno_value, hit := driver_stat_fault(name); hit {
			rh_errno()^ = errno_value
			return .FAIL
		}
	}
	return posix.fstatat(dir, name, out, {.SYMLINK_NOFOLLOW})
}

// Count a directory enumeration against the descriptor it walks.
@(private)
note_scan :: proc "contextless" (fd: i32) {
	when RUNHOST_DRIVER {driver_note("scan", fd, nil)}
}
