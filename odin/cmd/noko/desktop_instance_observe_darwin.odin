#+build darwin
package main

import "core:sys/posix"
import desk "../../desktopjobs"
import host "../../instancehost"
import wh "../../workerhost"

DESKTOP_ADMISSION_FIXTURE :: #config(DESKTOP_ADMISSION_FIXTURE, false)

// The fixture observes a real boundary without changing its result. Release
// can only resume the original checked child path under its original deadline.
@(private)
desktop_fixture_hold :: proc(child: ^desk.Child, arm, seen: cstring) {
	when DESKTOP_ADMISSION_FIXTURE {
		desktop_fixture_wait(child, arm, seen)
	}
}

@(private = "file")
desktop_fixture_wait :: proc(child: ^desk.Child, arm, seen: cstring) {
	dir := posix.FD(child.run_dir)
	armed := posix.openat(dir, arm, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if armed < 0 {return}
	st: posix.stat_t
	valid := posix.fstat(armed, &st) == .OK && posix.S_ISREG(st.st_mode) &&
		st.st_uid == posix.geteuid() && st.st_nlink == 1 && st.st_size == 0
	if posix.close(armed) != .OK || !valid {return}
	report := posix.openat(dir, seen, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if report < 0 {return}
	if posix.close(report) != .OK {return}
	start := wh.now_ms()
	for wh.now_ms() - start < 8000 && desk.child_live(child) {
		release := posix.openat(dir, "desktop-test-release", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if release >= 0 {_ = posix.close(release); return}
		wh.desktop_sleep()
	}
}

@(private)
desktop_fixture_before :: proc(user: rawptr, stage: host.Stage) {
	when DESKTOP_ADMISSION_FIXTURE {
		child := (^desk.Child)(user)
		#partial switch stage {
		case .Start:
			desktop_fixture_hold(child, "desktop-test-mkdir", "desktop-observed-mkdir")
		case .Engine:
			desktop_fixture_hold(child, "desktop-test-start", "desktop-observed-start")
		case .Terminal:
			desktop_fixture_hold(child, "desktop-test-terminal", "desktop-observed-terminal")
		}
	}
}
