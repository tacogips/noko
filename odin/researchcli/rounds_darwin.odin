#+build darwin
package researchcli

// The answer turns of one question and the read-only drones between them
// (docs/migration/noko-research-mesh.md, section 5).

import delegate "../delegate"
import delegateagent "../delegate/agent"
import delegatehost "../delegate/host"
import rs "../research"
import wb "../workboard"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private)
UNAVAILABLE :: "research drone execution is unavailable"
@(private)
DRONE_POLL :: 100 * time.Millisecond

// The drones already run for one question, oldest first.
@(private)
Drone_Trail :: struct {
	ids:     [rs.MAX_DRONES]string, // owned
	outputs: [rs.MAX_DRONES]string, // owned, redacted and cut
	count:   int,
}

@(private)
trail_release :: proc(d: ^Drone_Trail) {
	for i in 0 ..< d.count {
		delete(d.ids[i])
		delete(d.outputs[i])
	}
	d^ = {}
}

// Redact the whole answer, then cut it at a character boundary. The result is
// owned. False when the text is refused.
@(private)
drone_output :: proc(answer: string) -> (string, bool) {
	clean, ok := redacted(answer)
	if !ok {return "", false}
	defer delete(clean)
	kept, _ := delegate.cut_answer(clean, rs.MAX_DRONE_BYTES)
	out, err := strings.clone(kept)
	if err != nil {return "", false}
	return out, true
}

// Run one recorded read-only drone to its end and add its answer to the trail.
// A problem may borrow the temporary allocator, which nothing here resets.
@(private)
run_drone :: proc(b: ^Binding, host: ^delegatehost.Host, topic: wb.Topic_ID, plan: string, trail: ^Drone_Trail) -> (problem: string) {
	topic_id := topic
	spec := delegatehost.Spec {
		text        = plan,
		executable  = b.agent,
		home        = b.dirs[.Agent_Home].path,
		working_dir = b.dirs[.Agent_Cwd].path,
		model       = b.model,
		topic       = wb.topic_string(&topic_id),
		agent       = .Claude_Code,
		access      = {.Read_Only, .Stated},
		deadline_ms = delegate.DEFAULT_DEADLINE_MS,
	}
	if delegateagent.check(spec.agent, spec.access.level, spec.executable, spec.working_dir, spec.home) != .Ok {
		return UNAVAILABLE
	}
	buffer: [36]u8
	id := delegatehost.new_id(&buffer)
	// lifetime: the slot lives in this frame; every path below ticks until the worker is joined
	slot: delegatehost.Slot
	if why := attempt_problem(b); why != "" {return why}
	if !policy_admit(b, topic) {return "research topic is not available"}
	if delegatehost.start(host, &slot, id, spec) == .Not_Recorded {return UNAVAILABLE}
	defer delegatehost.slot_release(host, &slot)
	_ = write_fd(2, "Drone: ")
	_ = write_fd(2, id)
	_ = write_fd(2, "\n")
	problem = ""
	for {
		if problem == "" {problem = attempt_problem(b)}
		if delegatehost.tick(host, &slot, problem != "") {break}
		time.sleep(DRONE_POLL)
	}
	if problem != "" {return problem}
	if why := attempt_problem(b); why != "" {return why}
	return accept_drone(slot.outcome, id, trail)
}

// Hand a joined drone's answer to the next turn. It is used only when the drone
// completed and the host recorded that outcome. outcome and id are borrowed.
@(private)
accept_drone :: proc(outcome: delegatehost.Outcome, id: string, trail: ^Drone_Trail) -> (problem: string) {
	if outcome.state != .Completed {
		if outcome.reason == "" {
			return fmt.tprintf("research drone failed: %s", delegate.state_name(outcome.state))
		}
		return fmt.tprintf("research drone failed: %s: %s", delegate.state_name(outcome.state), outcome.reason)
	}
	if !outcome.stored {return "research drone failed: its outcome could not be stored"}
	output, ok := drone_output(outcome.answer)
	if !ok {return "research drone failed: invalid_output"}
	if trail.count >= rs.MAX_DRONES {
		delete(output)
		return "research round limit exceeded"
	}
	own, err := strings.clone(id)
	if err != nil {
		delete(output)
		return "research drone failed: out_of_memory"
	}
	trail.ids[trail.count] = own
	trail.outputs[trail.count] = output
	trail.count += 1
	return ""
}

// Answer turns until one answers, a drone fails or the limit is reached. The
// returned answer is owned by the caller.
@(private)
answer_rounds :: proc(
	b: ^Binding,
	request_id, question: string,
	topic: wb.Topic_ID,
	sources: []Source,
	trail: ^Drone_Trail,
) -> (out: Answer, problem: string) {
	host: delegatehost.Host
	defer delegatehost.close(&host)
	for round := 0;; round += 1 {
		answer, plan, failed := run_agent(b, request_id, round, topic, question, sources, trail.outputs[:trail.count])
		if failed != "" {return {}, failed}
		defer delete(plan)
		if b.run != nil {
			key := string(b.run.key[:b.run.key_size])
			if plan == "" && rs.run_publication_allowed(true, true, true, key, answer.cited) {return answer, ""}
			answer_release(&answer)
			return {}, "research agent returned an invalid answer"
		}
		switch rs.decide_round(round, trail.count, plan != "") {
		case .Answer:
			return answer, ""
		case .Limit:
			answer_release(&answer)
			return {}, "research round limit exceeded"
		case .Launch:
		}
		answer_release(&answer)
		if why := attempt_problem(b); why != "" {return {}, why}
		if !policy_admit(b, topic) {return {}, "research topic is not available"}
		clean, ok := redacted(plan)
		if !ok {return {}, "research agent returned an invalid answer"}
		defer delete(clean)
		// HOME is read only when the first drone is needed: `noko drone` must
		// find the drone in its own folder.
		if !host.ready {
			home := posix.getenv("HOME")
			if home == nil || delegatehost.open_home(&host, string(home), context.allocator) != .Ok {
				return {}, UNAVAILABLE
			}
		}
		if why := run_drone(b, &host, topic, clean, trail); why != "" {
			return {}, why
		}
	}
}
