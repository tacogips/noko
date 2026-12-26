package runhost

// The state grant of records steps: `--state DIR` with `--state-allow KIND:NAME`
// (docs/migration/noko-state-steps.md section 6). Pure.

import "core:crypto/sha2"
import rs "../runstate"
import statestep "../statestep"

STATE_OPTION :: "--state"
STATE_ALLOW_OPTION :: "--state-allow"
// The longest argument list after the run id that may hold the state options.
STATE_TOKENS :: 64
STATE_STEP_TAG :: "noko-state-step-1"

// dir and the names borrow argv or the typed caller for the whole call.
State_Grant :: struct {
	dir:   string,
	allow: [statestep.MAX_ALLOW]statestep.Allowance,
	n:     int,
}

// Removes the state options. Without either of them out is rest itself. ok is
// false for more than STATE_TOKENS tokens, a missing or malformed value, a
// second --state, a ninth or repeated allowance, or an allowance without
// --state.
strip_state :: proc(rest: []string, buf: ^[STATE_TOKENS]string) -> (out: []string, grant: State_Grant, found: bool, ok: bool) {
	for token in rest {
		if token == STATE_OPTION || token == STATE_ALLOW_OPTION {found = true}
	}
	if !found {return rest, {}, false, true}
	if len(rest) > len(buf) {return nil, {}, false, false}
	n := 0
	for i := 0; i < len(rest); i += 1 {
		token := rest[i]
		if token != STATE_OPTION && token != STATE_ALLOW_OPTION {
			buf[n] = token
			n += 1
			continue
		}
		if i + 1 >= len(rest) {return nil, {}, false, false}
		i += 1
		value := rest[i]
		if token == STATE_OPTION {
			if grant.dir != "" || !root_spelling_ok(value) {return nil, {}, false, false}
			grant.dir = value
			continue
		}
		entry, parsed := statestep.parse_allow(value)
		if !parsed || grant.n == len(grant.allow) || statestep.allowed(grant.allow[:grant.n], entry.kind, entry.name) {
			return nil, {}, false, false
		}
		grant.allow[grant.n] = entry
		grant.n += 1
	}
	if grant.dir == "" {return nil, {}, false, false}
	return buf[:n], grant, true, true
}

// The invariants of a request with a state grant, also for typed callers.
state_request_ok :: proc(req: Request) -> bool {
	g := req.state_grant
	if !req.state {return g.dir == "" && g.n == 0}
	if !step_modes_ok(req) || !root_spelling_ok(g.dir) || g.n < 0 || g.n > len(g.allow) {
		return false
	}
	// The rules parse_allow and strip_state apply to argv.
	for k in 0 ..< g.n {
		entry := g.allow[k]
		if !statestep.allow_name_valid(entry.kind, entry.name) || statestep.allowed(g.allow[:k], entry.kind, entry.name) {
			return false
		}
	}
	return true
}

@(private)
hash_length :: proc(ctx: ^sha2.Context_256, n: int) {
	bytes: [4]u8
	put_le(bytes[:], u64(u32(n)))
	sha2.update(ctx, bytes[:])
}

// The request id of a routine step: the same for every attempt of a ticket and
// different for every other step and run. Lowercase hex.
state_request_id :: proc(identity: rs.Identity, serial: u32) -> [32]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	tag := string(STATE_STEP_TAG)
	sha2.update(&ctx, transmute([]u8)tag)
	run: [8]u8
	put_le(run[:], identity.run_id)
	sha2.update(&ctx, run[:])
	id := identity
	sha2.update(&ctx, id.definition[:])
	sha2.update(&ctx, id.policy[:])
	hash_length(&ctx, int(serial))
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	out: [32]u8
	for b, i in digest[:16] {
		out[2 * i] = hex[b >> 4]
		out[2 * i + 1] = hex[b & 15]
	}
	return out
}
