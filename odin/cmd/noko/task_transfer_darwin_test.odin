#+test
#+build darwin
package main

import "core:testing"

// One dispatcher selects the two attempt forms. Numeric and t- identifiers are
// disjoint namespaces and packet launch forms never reach the attempt parser.
@(test)
task_transfer_forms_stay_disjoint :: proc(t: ^testing.T) {
	testing.expect(t, task_attempts_selected({"takeover", "t-a"}))
	testing.expect(t, task_attempts_selected({"serve", "--attempts"}))
	testing.expect(t, !task_attempts_selected({"serve", "--store", "/r", "--topic", "topic:demo"}))
	testing.expect(t, !task_attempts_selected({"handovers", "--store", "/r"}))

	tail := [24]string{
		"serve", "--attempts", "--store", "/private/store", "--topic", "topic:demo", "--task", "t-a",
		"--revision", "3", "--profile", "local", "--target", "local", "--operation", "takeoverTask",
		"--write", "--expected", "3", "--principal", "alice", "--host", "host-1", "--once",
	}
	packet, packet_ok := task_attempts_parse(tail[:])
	testing.expect(t, packet_ok && packet.packet && packet.task == 0)
	tail[7] = "2"
	board, board_ok := task_attempts_parse(tail[:])
	testing.expect(t, board_ok && !board.packet && board.task == 2)
	for bad in ([]string{"t-", "t-A", "0", "a"}) {
		tail[7] = bad
		_, ok := task_attempts_parse(tail[:])
		testing.expect(t, !ok, bad)
	}

	client, client_ok := task_takeover_parse({"takeover", "t-a", "--handover-id", "h-1", "--endpoint", "http://127.0.0.1:1/graphql"})
	testing.expect(t, client_ok && client.task == "t-a")
}
