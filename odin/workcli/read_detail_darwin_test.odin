#+test
#+build darwin
package workcli

import "core:testing"

// A refused detail or lanes read never reaches the consumer. The checked paths
// here need no board: unsafe spellings, a missing directory, a missing consumer,
// a zero task and an empty topic.
@(test)
read_detail_and_lanes_refuse_without_calling_the_consumer :: proc(t: ^testing.T) {
	probe: Read_Probe
	for root in ([]string{"", "relative/board", "/", "/a/../b", "/missing-noko-read-detail-probe/board"}) {
		testing.expectf(t, !read_show(root, topic("topic:ops"), 1, Guard{}, &probe, probe_consumer), "%q was shown", root)
		testing.expectf(t, !read_lanes(root, topic("topic:ops"), Guard{}, &probe, probe_consumer), "%q was read", root)
		testing.expectf(t, !read_lanes(root, topic("topic:ops"), Guard{present = true, version = 3}, &probe, probe_consumer), "%q was read", root)
	}
	missing := "/missing-noko-read-detail-probe/board"
	testing.expect(t, !read_show(missing, topic("topic:ops"), 0, Guard{}, &probe, probe_consumer))
	testing.expect(t, !read_show(missing, topic("topic:ops"), 1, Guard{}, &probe, nil))
	testing.expect(t, !read_lanes(missing, topic("topic:ops"), Guard{}, &probe, nil))
	testing.expect(t, !read_show(missing, {}, 1, Guard{}, &probe, probe_consumer))
	testing.expect(t, !read_lanes(missing, {}, Guard{}, &probe, probe_consumer))
	testing.expect_value(t, probe.calls, 0)
}
