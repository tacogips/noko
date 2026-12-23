#+build darwin
package prompt_receipt_consumer

// Shared fixture of an external consumer. Only public APIs of runhost, runstore
// and runstate are used. Every run lives in a private directory below the
// .raven directory of the current working directory.

import fr "../../odin/flowrun"
import host "../../odin/runhost"
import rp "../../odin/runprogress"
import rs "../../odin/runstate"
import st "../../odin/runstore"
import "core:sys/posix"
import "core:testing"

PLAN :: `{"format":"noko-local-v1","id":"repair","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

RUN_ID :: 7
RUN_DIR :: "0000000000000007"
HOST_DIR :: "h-0000000000000007"
LIMIT_B :: 200
// Parent sizes around B. The repaired input "ok" frames smaller than both.
FITTING_PARENT :: 100
OVERSIZE_PARENT :: 400

Run :: struct {
	root: [1100]u8,
	root_len: int,
	now: u64,
	h: ^host.Prompt_Host,
	parent: rs.Key,
}

boot_id :: proc() -> [16]u8 {return {0 = 1}}

grant_of :: proc() -> fr.Grant {
	return {executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home", model = "m"}
}

config :: proc(max_steps: u32 = 4, ceiling: u32 = 6) -> host.Prompt_Config {
	return {
		stall_s = 5, max_replacements = 1, max_steps = max_steps, step_ceiling = ceiling,
		deadline_ms = 600000, prompt_limit = LIMIT_B,
	}
}

root_of :: proc(r: ^Run) -> string {return string(r.root[:r.root_len])}

// Join parts into buf with a terminating zero.
path_of :: proc(buf: []u8, parts: ..string) -> cstring {
	n := 0
	for part, i in parts {
		if i > 0 {
			buf[n] = '/'
			n += 1
		}
		n += copy(buf[n:], part)
	}
	buf[n] = 0
	return cstring(raw_data(buf))
}

make_root :: proc(t: ^testing.T, r: ^Run) -> bool {
	tmpl := [20]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'p', 'r', 'c', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0, 0, 0}
	if posix.mkdtemp(&tmpl[0]) == nil {return testing.expect(t, false, "mkdtemp")}
	cwd: [1024]u8
	if posix.getcwd(&cwd[0], len(cwd)) == nil {return testing.expect(t, false, "getcwd")}
	n := copy(r.root[:], string(cstring(&cwd[0])))
	r.root[n] = '/'
	n += 1
	n += copy(r.root[n:], string(cstring(&tmpl[0])))
	r.root_len = n
	r.now = 1000
	return true
}

tick :: proc(r: ^Run) -> u64 {
	r.now += 10
	return r.now
}

start_run :: proc(t: ^testing.T, r: ^Run, max_steps: u32 = 4, ceiling: u32 = 6, a := context.allocator) -> bool {
	make_root(t, r) or_return
	source := string(PLAN)
	h, reason := host.prompt_host_create(root_of(r), transmute([]u8)source, RUN_ID, boot_id(), r.now, grant_of(), config(max_steps, ceiling), a)
	r.h = h
	return testing.expect_value(t, reason, st.Reason.None) && testing.expect(t, h != nil)
}

close_run :: proc(r: ^Run) {
	if r.h != nil {host.prompt_host_close(r.h)}
	r.h = nil
}

reopen :: proc(t: ^testing.T, r: ^Run) -> bool {
	close_run(r)
	grant := grant_of()
	h, reason := host.prompt_host_open(root_of(r), RUN_ID, context.allocator, &grant)
	if !testing.expect_value(t, reason, st.Reason.None) {return false}
	r.h = h
	return true
}

open_reason :: proc(r: ^Run) -> st.Reason {
	close_run(r)
	grant := grant_of()
	h, reason := host.prompt_host_open(root_of(r), RUN_ID, context.allocator, &grant)
	if reason == .None {host.prompt_host_close(h)}
	return reason
}

step :: proc(r: ^Run, event: rs.Event, facts: st.Prompt_Observed = {}, payload := "", cancel := false) -> host.Prompt_Result {
	command := rs.Command{event = event, payload = transmute([]u8)payload}
	return host.prompt_host_step(r.h, command, tick(r), cancel, facts)
}

committed :: proc(t: ^testing.T, out: host.Prompt_Result, loc := #caller_location) -> bool {
	return testing.expect_value(t, out.reason, st.Reason.None, loc = loc) &&
	       testing.expect_value(t, out.status, rs.Status.Prepared, loc = loc) &&
	       testing.expect_value(t, out.deny, host.Prompt_Deny.None, loc = loc)
}

// A string of n copies of c, borrowed from dst.
filled :: proc(dst: []u8, n: int, c: u8) -> string {
	for i in 0 ..< n {dst[i] = c}
	return string(dst[:n])
}

measure :: proc(t: ^testing.T, rejection: rp.Rejection, text: string) -> (f: st.Prompt_Observed, ok: bool) {
	dst: [1024]u8
	f, _, ok = host.prompt_measure(rejection, text, dst[:])
	testing.expect(t, ok, "measure")
	return
}

// Seed, reserve and dispatch the sole agent attempt with the given input.
dispatched :: proc(t: ^testing.T, r: ^Run, input: string) -> bool {
	seed := step(r, {op = .Reserve})
	committed(t, seed) or_return
	key := seed.record.issued[0]
	committed(t, step(r, {op = .Dispatch, key = key})) or_return
	committed(t, step(r, {op = .Complete, key = key, outcome = .Success})) or_return
	agent := step(r, {op = .Reserve})
	committed(t, agent) or_return
	r.parent = agent.record.issued[0]
	facts := measure(t, .None, input) or_return
	return committed(t, step(r, {op = .Dispatch, key = r.parent}, facts))
}

refusal_facts :: proc() -> st.Prompt_Observed {
	return {
		stop_refused = true, terminal_evidence = true, exited = true, joined = true,
		retired = true, cleanup_done = true, effects = st.PROMPT_EFFECTS_NONE,
	}
}

parked_refusal :: proc(t: ^testing.T, r: ^Run) -> bool {
	text: [FITTING_PARENT]u8
	dispatched(t, r, filled(text[:], FITTING_PARENT, 'p')) or_return
	committed(t, step(r, {op = .Progress, key = r.parent})) or_return
	return committed(t, step(r, {op = .Prompt_Reject, key = r.parent}, refusal_facts()))
}

parked_overflow :: proc(t: ^testing.T, r: ^Run) -> bool {
	text: [OVERSIZE_PARENT]u8
	dispatched(t, r, filled(text[:], OVERSIZE_PARENT, 'x')) or_return
	return committed(t, step(r, {op = .Prompt_Reject, key = r.parent}))
}

repair_request :: proc(r: ^Run, text: string = "ok", id: u64 = 1) -> host.Prompt_Repair {
	view := host.prompt_host_view(r.h)
	return {
		id = id, head = view.revision, text = text, consent = true, boot = boot_id(),
		now_ms = tick(r), grant = grant_of(),
	}
}

same_history :: proc(a, b: host.Prompt_View) -> bool {
	x, y := a, b
	// blocked and unknown describe the handle, not the selected history.
	x.blocked, y.blocked = false, false
	x.unknown, y.unknown = false, false
	return x == y
}
