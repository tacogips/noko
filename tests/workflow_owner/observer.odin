// Compiled only into a private staged copy of the driver.
package OBSERVER_PACKAGE

import "core:fmt"
import "core:sys/posix"
import "core:time"

observer_dir :: OBSERVER_DIRECTORY

observe_event :: proc(label, fields: string) {
	pid := posix.getpid()
	pending := fmt.ctprintf("%s/.%s.%d", observer_dir, label, pid)
	final := fmt.ctprintf("%s/%s.%d", observer_dir, label, pid)
	fd := posix.open(pending, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 do posix._exit(90)
	line := fmt.tprintf("%d %d %s\n", pid, posix.getppid(), fields)
	remaining := transmute([]u8)line
	for len(remaining) > 0 {
		n := posix.write(fd, raw_data(remaining), len(remaining))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do posix._exit(91)
		remaining = remaining[n:]
	}
	if posix.close(fd) != .OK || posix.rename(pending, final) != 0 do posix._exit(92)
}

observe_hold :: proc(selector, fields: string) {
	arm := fmt.ctprintf("%s/arm", observer_dir)
	fd := posix.open(arm, {.CLOEXEC})
	if fd < 0 {
		if posix.errno() == .ENOENT do return
		posix._exit(93)
	}
	buf: [1024]u8
	n := posix.read(fd, raw_data(buf[:]), len(buf))
	if posix.close(fd) != .OK || n < 0 do posix._exit(94)
	if string(buf[:n]) != selector do return
	if posix.unlink(arm) != .OK {
		if posix.errno() == .ENOENT do return
		posix._exit(95)
	}
	observe_event("held", fmt.tprintf("%s %s", selector, fields))
	release := fmt.ctprintf("%s/release.%d", observer_dir, posix.getpid())
	start := time.tick_now()
	for time.tick_since(start) < 12 * time.Second {
		if posix.unlink(release) == .OK do return
		if posix.errno() != .ENOENT do posix._exit(96)
		time.sleep(time.Millisecond)
	}
	posix._exit(97)
}
