#+build darwin
#+test
package main

import topics "../../topics"
import "core:testing"

@(test)
topic_paths_resolve_against_the_invocation_directory :: proc(t: ^testing.T) {
	out: [topics.MAX_ROOT]u8
	n, ok := topic_absolute(nil, "/synthetic/child", out[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(out[:n]), "/synthetic/child")
	n, ok = topic_absolute(nil, "child", out[:])
	testing.expect(t, ok && n > len("/child") && out[0] == '/')
	testing.expect_value(t, string(out[n - len("/child"):n]), "/child")
	_, ok = topic_absolute(nil, "", out[:])
	testing.expect(t, !ok)
	small: [4]u8
	_, ok = topic_absolute(nil, "/too-long", small[:])
	testing.expect(t, !ok)
}

@(test)
topic_probe_refuses_missing_and_non_repository_roots :: proc(t: ^testing.T) {
	out: [topics.MAX_ROOT]u8
	for path in ([]string{"/", "/synthetic-missing-topic-root", "/dev/null", "/a\x00b"}) {
		_, ok := topic_repository_root(nil, path, out[:])
		testing.expectf(t, !ok, "%q must be refused", path)
	}
}
