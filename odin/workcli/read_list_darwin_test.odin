#+test
#+build darwin
package workcli

import wv "../workview"
import "core:testing"

Read_Probe :: struct {
	calls: int,
}

probe_consumer :: proc(ctx: rawptr, view: ^wv.View, version: u64) -> bool {
	(cast(^Read_Probe)ctx).calls += 1
	return true
}

// A refused read never reaches the consumer. The checked paths here need no
// board: an unsafe spelling, a missing directory and a missing consumer.
@(test)
read_list_refuses_without_calling_the_consumer :: proc(t: ^testing.T) {
	probe: Read_Probe
	for root in ([]string{"", "relative/board", "/", "/a/../b", "/missing-noko-read-list-probe/board"}) {
		testing.expectf(t, !read_list(root, topic("topic:ops"), &probe, probe_consumer), "%q was read", root)
	}
	testing.expect(t, !read_list("/missing-noko-read-list-probe/board", topic("topic:ops"), &probe, nil))
	testing.expect(t, !read_list("/missing-noko-read-list-probe/board", {}, &probe, probe_consumer))
	testing.expect_value(t, probe.calls, 0)
}
