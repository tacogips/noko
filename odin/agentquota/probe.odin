package agentquota

// Single-threaded transition probe for deterministic interleavings. It owns
// a synthetic response-only reader and never accepts a caller's live reader.
Transition_Probe :: struct {
	reader: Reader,
	tickets: [4]Ticket,
	now: u64,
	claimed, settled: [4]bool,
	launches, commits: u64,
}

@(private)
probe_clock :: proc(ctx: rawptr) -> (u64, u64, bool) {
	return (^Transition_Probe)(ctx).now, 1000, true
}

probe_init :: proc(p: ^Transition_Probe) {
	p^ = {}
	init(&p.reader, 1)
	p.reader.serial = max(u64) - 3
}

// Drive the actual claim, receipt, decoder and settlement operations.
// Scheduling a return after revoke is legal while a slot is still owned.
probe_step :: proc(p: ^Transition_Probe, op: string, arg, tick: u64, route: Route, body: string) -> (Code, bool, bool) {
	r := &p.reader
	if tick > 2 || arg > 3 {return .Invalid, false, false}
	p.now = 10 + tick
	switch op {
	case "begin":
		if arg < 1 || arg > 2 || (route != .Gemini && route != .Antigravity) {break}
		k := Key{route, arg, 1, .Status, .Response}
		t, code := begin(r, {key = k, grant_id = 1, budget_ms = 100}, {key = k, id = 1, expiry_ms = 11}, {p, probe_clock})
		if code == .Ok {
			if t.serial <= max(u64) - 3 {break}
			p.tickets[t.serial - (max(u64) - 3)] = t
		}
		return code, false, true
	case "claim":
		_, code := claim(r, p.tickets[arg])
		if code == .Ok {
			p.launches += 1
			p.claimed[arg] = true
		}
		return code, false, true
	case "cancel": return .Invalid, cancel(r, p.tickets[arg]), true
	case "revoke": return .Invalid, revoke(r), true
	case "finish":
		if arg > 1 || !r.slots[arg].active {break}
		t := r.slots[arg].ticket
		if t.serial <= max(u64) - 3 {break}
		bytes: string
		switch body {
		case "whole": bytes = `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}`
		case "empty": bytes = `{"product":"antigravity","quota":{"gemini-5h":{"disabled":true}}}`
		case "bad": bytes = "{"
		case: return .Invalid, false, false
		}
		candidate := decode_reply(r, int(arg), t, transmute([]u8)bytes, {})
		if candidate.code != .Ok && candidate.code != .Superseded {
			latch_failure(r, int(arg), t, candidate.code)
		}
		result := finish(r, int(arg), t, candidate)
		if result.code != .Superseded {
			p.commits += 1
			p.settled[t.serial - (max(u64) - 3)] = true
		}
		return result.code, false, true
	}
	return .Invalid, false, false
}
