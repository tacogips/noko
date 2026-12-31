#+build darwin
#+test
package runhost

import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"

@(private = "file")
failure_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	source :: `{"format":"noko-local-v1","id":"failure","entryStepId":"start",
		"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"reject","kind":"fail"}],
		"steps":[{"id":"start","nodeId":"seed"},{"id":"end","nodeId":"reject"}],
		"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"end"}}]}`
	bytes, err := make([]u8, len(source), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(bytes, transmute([]u8)string(source))
	return {status = .Ok, bytes = bytes, backing = bytes}
}

@(test)
durable_failure_publishes_completion_only_on_live_run :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-failure-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	p := Platform{
		snapshot = failure_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
	req, parsed := parse_request("run", {"--store", root, "--run-id", "1", "failure.json"})
	if !testing.expect_value(t, parsed, Parse_Kind.Ok) {return}
	out: Report
	testing.expect_value(t, execute(req, p, context.allocator, &out), 1)
	if !testing.expect(t, out.kind == .View_Report && out.view.has_terminal && out.view.receipt_count == 2) {return}
	terminal := out.view.terminal
	failure := out.view.receipts[1]
	testing.expect(t, out.fresh_terminal && !out.cleanup_failed)
	testing.expect(t, terminal.cause == .Failed && terminal.sink == {} && terminal.uncertain_count == 0)
	testing.expect(t, failure.disposition == .Failure && failure.failure == .Failed && failure.output == {})
	testing.expect(t, failure.ticket == terminal.decisive.ticket && failure.attempt == terminal.decisive.attempt)

	verbs := [?]string{"status", "resume"}
	for verb in verbs {
		reopen, kind := parse_request(verb, {"--store", root, "--run-id", "1"})
		if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
		again: Report
		testing.expect_value(t, execute(reopen, p, context.allocator, &again), 0 if verb == "status" else 1)
		testing.expect(t, again.kind == .View_Report && again.view.has_terminal && again.view.terminal == terminal)
		testing.expect(t, !again.fresh_terminal && !again.cleanup_failed)
	}
}
