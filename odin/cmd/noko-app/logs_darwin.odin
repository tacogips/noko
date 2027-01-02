#+build darwin
package main

import "core:sys/posix"

import approot "../../approot"
import appservice "../../appservice"

// The private folder of the supervisor's log, ~/.noko/nokoapp/logs, made when it
// is absent. No link is followed and an existing mode is not repaired. The
// caller owns fd; it is -1 when why names the reason. unreleased is true when a
// folder that was closed here reported an error, whatever else happened.
open_logs :: proc(home: string, close := appservice.close_descriptor) -> (fd: posix.FD, why: string, unreleased: bool) {
	app, status, refused := approot.open_explained(home, .App, true)
	if status != .Ready {
		if status == .No_Home {return -1, "HOME is not set", false}
		if refused.cause != .None {return -1, approot.cause_text(refused.cause), false}
		return -1, "cannot be opened", false
	}
	dir: posix.FD
	dir, why = open_folder(posix.FD(app))
	// The parent is released before the folder is handed on: after a failure
	// here the caller gets none, and the folder is released once.
	if !close(posix.FD(app)) {
		unreleased = true
		if why == "" {why = "its parent folder could not be closed"}
	}
	if why != "" {
		if dir >= 0 && !close(dir) {unreleased = true}
		return -1, why, unreleased
	}
	return dir, "", false
}

// logs below app, checked. dir is open whenever it is not negative, also when
// why refuses it.
@(private = "file")
open_folder :: proc(app: posix.FD) -> (dir: posix.FD, why: string) {
	mode := transmute(posix.mode_t)u16(0o700)
	made := posix.mkdirat(app, "logs", mode) == .OK
	if !made && posix.errno() != .EEXIST {return -1, "cannot be created"}
	// The umask may have narrowed a folder that this call made.
	if made && posix.fchmodat(app, "logs", mode, {.SYMLINK_NOFOLLOW}) != .OK {
		return -1, "cannot be created"
	}
	dir = posix.openat(app, "logs", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return -1, "is a link, is not a folder or cannot be opened"}
	st: posix.stat_t
	if posix.fstat(dir, &st) != .OK ||
	   st.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)st.st_mode) & 0o7777 != 0o700 {
		return dir, "must be a private folder of this user (mode 0700)"
	}
	return dir, ""
}
