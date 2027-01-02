// Extra probes for the records host in the staged driver.
package statestephost

import client "../../records/client"
import "core:fmt"
import "core:strings"
import "core:sys/posix"

observe_snapshot :: proc(label: string) {
	b := strings.builder_make(context.temp_allocator)
	for fd in 0 ..< 65_536 {
		flags := posix.fcntl(posix.FD(fd), .GETFD)
		if flags >= 0 {
			st: posix.stat_t
			if posix.fstat(posix.FD(fd), &st) != .OK {
				if posix.errno() == .EBADF do continue // another runhost thread closed its file
				posix._exit(98)
			}
			path: [1024]u8
			if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(50), &path) != 0 {path[0] = 0} // F_GETPATH
			fmt.sbprintf(&b, "%d:%d:%d:%d:%s ", fd, flags, st.st_dev, st.st_ino,
			             string(cstring(raw_data(path[:]))))
		}
	}
	observe_event(label, strings.to_string(b))
}

// Change only the client-side view after the real CONFIG/READY exchange.
// These two requests must go over the socket and be denied by the owner.
observe_wire :: proc(c: ^client.Client) {
	ticket := fmt.ctprintf("%s/wire", observer_dir)
	if posix.unlink(ticket) != .OK {
		if posix.errno() == .ENOENT do return
		posix._exit(99)
	}
	saved := c.shared
	shared := [1]string{"ungranted"}
	c.shared = shared[:]
	got, scope_status := client.call(c, {op = .Get, scope = "ungranted", key = "wire"}, nil)
	client.destroy_result(&got)
	c.shared = saved
	allowed := c.allowed
	c.allowed += {.Set}
	mutation, operation_status := client.call(c, {op = .Set, key = "wire", value = "1"}, nil)
	client.destroy_result(&mutation)
	c.allowed = allowed
	observe_event("wire", fmt.tprintf("%v %v %d", scope_status, operation_status, c.last_id))
}
