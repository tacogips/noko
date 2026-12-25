#+build darwin
package main

import "core:sys/posix"

import approot "../../approot"

// The private folder of the supervisor's log, ~/.noko/nokoapp/logs, made when it
// is absent. No link is followed and an existing mode is not repaired. The
// caller owns fd; it is -1 when why names the reason.
open_logs :: proc(home: string) -> (fd: posix.FD, why: string) {
	app, status, refused := approot.open_explained(home, .App, true)
	if status != .Ready {
		if status == .No_Home {return -1, "HOME is not set"}
		if refused.cause != .None {return -1, approot.cause_text(refused.cause)}
		return -1, "cannot be opened"
	}
	defer posix.close(posix.FD(app))
	mode := transmute(posix.mode_t)u16(0o700)
	made := posix.mkdirat(posix.FD(app), "logs", mode) == .OK
	if !made && posix.errno() != .EEXIST {return -1, "cannot be created"}
	// The umask may have narrowed a folder that this call made.
	if made && posix.fchmodat(posix.FD(app), "logs", mode, {.SYMLINK_NOFOLLOW}) != .OK {
		return -1, "cannot be created"
	}
	dir := posix.openat(posix.FD(app), "logs", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return -1, "is a link, is not a folder or cannot be opened"}
	st: posix.stat_t
	if posix.fstat(dir, &st) != .OK ||
	   st.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)st.st_mode) & 0o7777 != 0o700 {
		posix.close(dir)
		return -1, "must be a private folder of this user (mode 0700)"
	}
	return dir, ""
}
