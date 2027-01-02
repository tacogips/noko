#+test
package taskhandover

import "core:strings"
import "core:testing"

@(private = "file")
live_fixture :: proc() -> Live {
	f := Fence{root_device = 1, root_inode = 2, run_id = 3, generation = 1, park_revision = 4, head_revision = 4}
	f.binding[0] = 5
	f.head_chain[0] = 6
	f.question[0] = 'a'
	return {fence = f, pending = true, sole_reserved = true, in_budget = true}
}

@(test)
request_needs_the_exact_live_fence :: proc(t: ^testing.T) {
	live := live_fixture()
	row := Row{phase = .Bound, current = true, fence = live.fence}
	testing.expect_value(t, decide_request(row, live), Decision.Apply)
	row.phase = .Requested
	testing.expect_value(t, decide_request(row, live), Decision.Replay)
	row.phase = .Sealed
	testing.expect_value(t, decide_request(row, live), Decision.Conflict)
	row.phase = .Bound
	wrong_root := live
	wrong_root.fence.root_inode += 1
	testing.expect_value(t, decide_request(row, wrong_root), Decision.Conflict)
	wrong_attempt := live
	wrong_attempt.fence.question[0] = 'b'
	testing.expect_value(t, decide_request(row, wrong_attempt), Decision.Conflict)
	stale := live
	stale.fence.head_chain[0] = 7
	testing.expect_value(t, decide_request(row, stale), Decision.Conflict)
	old := row
	old.current = false
	testing.expect_value(t, decide_request(old, live), Decision.Conflict)
	for i in 0 ..< 5 {
		bad := live
		switch i {
		case 0: bad.pending = false
		case 1: bad.sole_reserved = false
		case 2: bad.terminal = true
		case 3: bad.stopped = true
		case 4: bad.in_budget = false
		}
		testing.expect_value(t, decide_request(row, bad), Decision.Conflict)
	}
}

@(test)
seal_consumes_one_request_once :: proc(t: ^testing.T) {
	live := live_fixture()
	row := Row{phase = .Requested, current = true, fence = live.fence}
	testing.expect_value(t, decide_seal(row, live, true), Decision.Apply)
	testing.expect_value(t, decide_seal(row, live, false), Decision.Conflict)
	row.phase = .Sealed
	testing.expect_value(t, decide_seal(row, {}, true), Decision.Replay)
	row.phase = .Bound
	testing.expect_value(t, decide_seal(row, live, true), Decision.Conflict)
	testing.expect_value(t, decide_seal({}, live, true), Decision.Absent)
}

@(test)
bind_guards_generation_and_run_reuse :: proc(t: ^testing.T) {
	testing.expect_value(t, decide_bind({live = true}), Decision.Apply)
	testing.expect_value(t, decide_bind({live = true, run_used = true}), Decision.Conflict)
	testing.expect_value(t, decide_bind({live = true, expected = 1}), Decision.Conflict)
	testing.expect_value(t, decide_bind({live = true, visible_tasks = MAX_TASKS}), Decision.Conflict)
	next := Bind{has_current = true, current_terminal = true, live = true, current_generation = 1, expected = 1}
	testing.expect_value(t, decide_bind(next), Decision.Apply)
	open := next
	open.current_terminal = false
	testing.expect_value(t, decide_bind(open), Decision.Conflict)
	full := next
	full.current_generation, full.expected = MAX_GENERATIONS, MAX_GENERATIONS
	testing.expect_value(t, decide_bind(full), Decision.Conflict)
	again := Bind{has_current = true, same_attempt = true, run_used = true, current_generation = 1}
	testing.expect_value(t, decide_bind(again), Decision.Replay)
}

@(test)
awaiting_selects_the_latest_before_filtering :: proc(t: ^testing.T) {
	rows := []Candidate {
		{task_id = "t-b", handover_id = "h-2", created_at = "2", current = true},
		{task_id = "t-a", handover_id = "h-1", created_at = "2", current = true, presence = true},
		{task_id = "t-c", handover_id = "h-3", created_at = "1", current = true},
		{task_id = "t-c", handover_id = "h-4", created_at = "3", current = true, terminal = true},
		{task_id = "t-d", handover_id = "h-5", created_at = "4"},
	}
	out: [5]int
	n := select_awaiting(rows, false, nil, out[:])
	testing.expect_value(t, n, 2)
	testing.expect_value(t, out[0], 1)
	testing.expect_value(t, out[1], 0)
	n = select_awaiting(rows, true, nil, out[:])
	testing.expect_value(t, n, 1)
	testing.expect_value(t, out[0], 0)
	n = select_awaiting(rows, true, []string{"screen"}, out[:])
	testing.expect_value(t, n, 2)
	testing.expect(t, newer("1", "h-b", "1", "h-a"))
}

@(test)
answers_profiles_and_identifiers_are_closed :: proc(t: ^testing.T) {
	testing.expect(t, needs_answer(false, false, true))
	testing.expect(t, !needs_answer(false, true, false))
	testing.expect(t, !needs_answer(true, false, false))
	testing.expect(t, admit(.Request, true, true, "requestTaskHandover"))
	testing.expect(t, !admit(.Request, false, true, "requestTaskHandover"))
	testing.expect(t, !admit(.Request, true, false, "taskHandover"))
	testing.expect(t, !admit(.Packet, true, false, "tasksAwaitingHandover"))
	testing.expect(t, task_id_ok("t-a1") && !task_id_ok("t-") && !task_id_ok("t-A") && !task_id_ok("a"))
	testing.expect(t, topic_ok("topic:demo-1") && !topic_ok("topic:") && !topic_ok("topic:A"))
	testing.expect(t, trait_ok("screen") && !trait_ok("") && !trait_ok("a1"))
}

// The expected bytes are written out by hand and do not use the encoder.
@(test)
packet_bytes_are_canonical :: proc(t: ^testing.T) {
	p := Packet {
		id = "h-1", task_id = "t-a", from_attempt = "q", created_at = "c", request_id = "x-1",
		resume_step = "each", run_id = 7, generation = 2, presence = true,
	}
	out: [MAX_PACKET_BYTES]u8
	n, ok := encode_packet(p, "", out[:])
	zero := "0000000000000000000000000000000000000000000000000000000000000000"
	want := strings.concatenate(
		{
			`{"brief":"A workflow step awaits local presence.","contract":{"guardPolicy":{},"resumeStepId":"each"},`,
			`"createdAt":"c","digest":"","fromAttemptId":"q","fromSessionId":"7","generation":2,"id":"h-1",`,
			`"reason":{"kind":"userPresenceRequired","presence":{"traits":["screen"]}},"requestId":"x-1","sinks":[],`,
			`"taskId":"t-a","version":1,"workflow":{"instance":"`,
			zero,
			`","parkChain":"`,
			zero,
			`","revision":"`,
			zero,
			`"}}`,
		},
		context.temp_allocator,
	)
	testing.expect(t, ok)
	testing.expect_value(t, string(out[:n]), want)
	sealed, digest, sealed_ok := seal_packet(p, out[:])
	testing.expect(t, sealed_ok && sealed == n + 64)
	testing.expect(t, strings.contains(string(out[:sealed]), string(digest[:])))
	short: [16]u8
	_, fits := encode_packet(p, "", short[:])
	testing.expect(t, !fits)
	free_all(context.temp_allocator)
}
