#+test
#+build darwin
package meshcli

import "core:sys/posix"
import "core:testing"

@(test)
serve_without_a_private_root_is_refused_before_storage :: proc(t: ^testing.T) {
	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	defer posix.close(fds[0])
	code := run({"serve"}, Streams{out_fd = -1, err_fd = i32(fds[1])}, "")
	posix.close(fds[1])
	testing.expect_value(t, code, 1)
	buf: [256]u8
	n := posix.read(fds[0], raw_data(buf[:]), len(buf))
	testing.expect(t, n > 0)
	if n > 0 {testing.expect_value(t, string(buf[:n]), ROOT_ERROR)}
}
