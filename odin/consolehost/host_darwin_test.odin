#+test
#+build darwin
package consolehost

import "core:c"
import "core:sys/posix"
import "core:testing"

@(test)
inventory_descriptor_must_be_a_separate_read_pipe :: proc(t: ^testing.T) {
	input, output, replies: [2]posix.FD
	testing.expect_value(t, posix.pipe(&input), posix.result.OK)
	testing.expect_value(t, posix.pipe(&output), posix.result.OK)
	testing.expect_value(t, posix.pipe(&replies), posix.result.OK)
	alias := posix.dup(input[0])
	testing.expect(t, alias >= 0)
	defer for fd in ([7]posix.FD{input[0], input[1], output[0], output[1], replies[0], replies[1], alias}) {
		posix.close(fd)
	}
	control_in, control_out := c.int(input[0]), c.int(output[1])
	testing.expect(t, inventory_pipe_ok(c.int(replies[0]), control_in, control_out))
	testing.expect(t, !inventory_pipe_ok(c.int(replies[1]), control_in, control_out))
	testing.expect(t, !inventory_pipe_ok(control_in, control_in, control_out))
	testing.expect(t, !inventory_pipe_ok(control_out, control_in, control_out))
	testing.expect(t, !inventory_pipe_ok(c.int(alias), control_in, control_out))
}
