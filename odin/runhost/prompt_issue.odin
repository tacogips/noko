package runhost

// The one-use policy issue of a prompt turn. The launch is resolved by
// agentpolicy from the sealed grant and the frozen input, then reserved,
// dispatched and spent around the existing flowrun worker. No second worker.

import ap "../agentpolicy"
import fr "../flowrun"
import rs "../runstate"
import agent "../../vendor/miko/agent"

// These decisions are exported for the model replay and the Lean vectors. They
// are pure and grant nothing without a live pool and journal.

// Stable for the life of one attempt. The route borrows the frozen input and
// the session grant.
Prompt_Issue :: struct {
	grant: ap.Grant,
	life: ap.Lifecycle,
	ticket: ap.Ticket,
}

// Every fact the final issue of one turn needs, sampled together.
Prompt_Gate :: struct {
	acknowledged: bool, // the committed dispatch of this attempt names these bytes
	owner_ok, granted, clock_ok, input_ok: bool,
	cancelled, stopped: bool,
	start_ms, now_ms, deadline_ms: u64,
}

// The turn bound, only when every guard holds.
prompt_gate :: proc(g: Prompt_Gate) -> (turn_ms: u64, ok: bool) {
	if !g.acknowledged || !g.owner_ok || !g.granted || !g.clock_ok || !g.input_ok || g.cancelled || g.stopped {
		return 0, false
	}
	return prompt_turn_ms(g.start_ms, g.now_ms, g.deadline_ms)
}

// The remaining time of one turn under the unchanged run deadline. Equality
// with the deadline has expired.
prompt_turn_ms :: proc(start_ms, now_ms, deadline_ms: u64) -> (u64, bool) {
	if now_ms < start_ms || now_ms - start_ms >= deadline_ms {
		return 0, false
	}
	return min(deadline_ms - (now_ms - start_ms), ap.TURN_DEADLINE_MS), true
}

prompt_route :: proc(
	grant: fr.Grant, attempt: ap.Attempt, prompt: string, policy_revision, turn_ms: u64, consent: bool,
	level: agent.Access_Level = .Locked,
) -> (route: ap.Route, ok: bool) {
	vendor := agent.vendor_info(.ClaudeCode).id
	limits := ap.Limits{
		deadline_ms = turn_ms, stream_bytes = fr.MAX_STREAM_BYTES, result_bytes = fr.MAX_TEXT_BYTES, events = fr.MAX_EVENTS,
	}
	request := ap.Request{
		attempt = attempt, vendor = vendor, model = grant.model, prompt = prompt, workspace_id = attempt.run,
		operation = .Turn, output = .Text, tools = .NoTools, permission = .Deny_All,
	}
	if level != .Locked {
		request.permission, request.access = .Node_Access, level
	}
	launcher := ap.Launcher{
		id = 1, revision = 1, vendor = vendor, model = grant.model, executable = grant.executable,
		restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits,
	}
	workspace := ap.Workspace{
		id = attempt.run, revision = 1, launcher_id = 1, cwd = grant.working_dir, home = grant.home,
		isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits,
	}
	policy := ap.Policy{
		consent = consent, revision = policy_revision, request = request, launcher_id = 1, launcher_revision = 1,
		workspace_revision = 1, executable = grant.executable, cwd = grant.working_dir, home = grant.home,
		operations = {.Turn}, outputs = {.Text}, ceilings = limits,
	}
	resolved, reason := ap.resolve(request, policy, launcher, workspace, limits)
	return resolved, reason == .None
}

// Issue, reserve and dispatch once. False leaves nothing to launch.
prompt_issue_begin :: proc(issue: ^Prompt_Issue, route: ap.Route, serial: u64) -> bool {
	if ap.grant_issue(&issue.grant, route, serial) != .Ok {
		return false
	}
	if ap.grant_begin(&issue.grant, &issue.life, route, serial) != .Ok {
		return false
	}
	issue.ticket = {route.request.attempt, serial}
	return ap.lifecycle_dispatch(&issue.life, issue.ticket)
}

// Settle and spend after the launch call actually returned.
prompt_issue_finish :: proc(issue: ^Prompt_Issue, s: fr.Job_Scalars) {
	if issue.grant.state != .Held {
		return
	}
	answered := s.valid && (s.reason == .Completed || s.reason == .Provider_Refused)
	stop := ap.Stop_Class.Unknown
	#partial switch s.stop {
	case .Completed: stop = .End_Turn
	case .Truncated: stop = .Max_Tokens
	case .Refused: stop = .Refusal
	case .Tool: stop = .Tool_Use
	}
	facts := ap.Finish_Facts{
		returned = true, attempts = s.turn_ran ? 1 : 0, primary = answered ? agent.Error_Kind.None : .Process,
		unknown_outcome = !s.valid || s.unknown_outcome, stop_class = stop,
		output_valid = s.reason == .Completed, usage_valid = true,
	}
	_ = ap.grant_finish(&issue.grant, &issue.life, issue.ticket, facts)
}

prompt_attempt_of :: proc(key: rs.Key, generation, owner: u64) -> ap.Attempt {
	return {
		run = key.identity.run_id, generation = generation, owner = owner, execution = key.attempt,
		step = u64(key.ticket.step) + 1, node = u64(key.ticket.step) + 1,
	}
}
