#+test
package topiccli

import "core:testing"

@(test)
permission_parser_requires_the_complete_exact_scope :: proc(t: ^testing.T) {
	question: [224]u8
	for &c in question {c = '0'}
	question[len(question) - 15] = '6'
	args := [?]string{
		"answer", "--store", "/private/store", "--device", "1", "--inode", "2", "--bot", "42",
		"--topic", "topic:demo", "--task", "t-a", "--generation", "1", "--run-id", "1",
		"--question-id", string(question[:]), "--if-revision", "6", "--digest",
		"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "--profile", "local",
		"--target", "local", "--operation", "noko.topic.permission.answer", "--write", "--expected", "1",
		"--option", "false", "--authorize-launch", "--claude", "/worker", "--workdir", "/work", "--home", "/home",
	}
	req, ok := parse_permission(args[:])
	testing.expect(t, ok && req.verb == .Answer && !req.option && req.scope.park == 6)
	positions := [6]int{4, 18, 20, 22, 28, 33}
	changes := [6]string{"01", "x", "7", "a", "noko.topic.permission.recover", "yes"}
	for i, j in positions {
		invalid := args
		invalid[i] = changes[j]
		_, parsed := parse_permission(invalid[:])
		testing.expect(t, !parsed)
	}
	_, partial := parse_permission(args[:34])
	testing.expect(t, !partial)
}
