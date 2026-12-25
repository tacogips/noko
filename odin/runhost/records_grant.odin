package runhost

// The state grant of records steps: `--state DIR` with `--state-allow KIND:NAME`
// (docs/migration/noko-state-steps.md section 6). Pure.

import "core:crypto/sha2"
import fr "../flowrun"
import rs "../runstate"
import statestep "../statestep"

STATE_OPTION :: "--state"
STATE_ALLOW_OPTION :: "--state-allow"
// The longest argument list after the run id that may hold the state options.
STATE_TOKENS :: 64
STATE_GRANT_TAG :: "noko-state-grant-1"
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

// false for a run mode that writes no version 4 records. Called after the
// catalog options were taken out of rest.
state_modes_ok :: proc(req: ^Request, rest: []string) -> bool {
	if req.pause_uncertain || req.progress.enabled || req.prompt != {} || req.has_snapshot ||
	   req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0 || contains_profile_flag(rest) {
		return false
	}
	for token in rest {
		if token == "--allow-model" {return false}
	}
	return true
}

// The invariants of a request with a state grant, also for typed callers.
state_request_ok :: proc(req: Request) -> bool {
	g := req.state_grant
	if !req.state {return g.dir == "" && g.n == 0}
	if (req.op != .Run && req.op != .Resume) || req.pause_uncertain || req.profile_mode || req.progress.enabled ||
	   req.has_snapshot || req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0 || req.durable_window ||
	   req.prompt != {} || len(req.allow_model) != 0 || !root_spelling_ok(g.dir) || g.n < 0 || g.n > len(g.allow) {
		return false
	}
	for k in 0 ..< g.n {
		if g.allow[k].name == "" {return false}
	}
	return true
}

@(private)
state_before :: proc(a, b: statestep.Allowance) -> bool {
	return a.kind < b.kind || a.kind == b.kind && a.name < b.name
}

@(private)
hash_length :: proc(ctx: ^sha2.Context_256, n: int) {
	bytes: [4]u8
	put_le(bytes[:], u64(u32(n)))
	sha2.update(ctx, bytes[:])
}

// Seals the directory and the allowances, in any order, around inner, the
// fingerprint the run would have without them.
state_fingerprint :: proc(grant: State_Grant, inner: [32]u8) -> [32]u8 {
	sorted := grant.allow
	count := clamp(grant.n, 0, len(sorted))
	for i in 1 ..< count {
		for k := i; k > 0 && state_before(sorted[k], sorted[k - 1]); k -= 1 {
			sorted[k], sorted[k - 1] = sorted[k - 1], sorted[k]
		}
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	tag := string(STATE_GRANT_TAG)
	sha2.update(&ctx, transmute([]u8)tag)
	hash_length(&ctx, len(grant.dir))
	sha2.update(&ctx, transmute([]u8)grant.dir)
	hash_length(&ctx, count)
	for entry in sorted[:count] {
		kind := [1]u8{u8(entry.kind)}
		sha2.update(&ctx, kind[:])
		hash_length(&ctx, len(entry.name))
		sha2.update(&ctx, transmute([]u8)entry.name)
	}
	value := inner
	sha2.update(&ctx, value[:])
	out: [32]u8
	sha2.final(&ctx, out[:])
	return out
}

// Fresh authority for a run with records steps: the same directory, allowances,
// commands directory and agent grant.
state_resume_matches :: proc(plan: ^fr.Plan, req: Request, fp: [32]u8) -> bool {
	req := req
	if !req.state || len(req.allow_model) != 0 || req.profile_mode {return false}
	if req.commands != (plan.commands > 0) || req.has_grant != (plan.agents > 0) {return false}
	if req.has_grant && !fr.grant_valid(&req.grant) {return false}
	inner := grant_fingerprint(req.has_grant, req.grant)
	if req.commands {inner = command_fingerprint(req.command_dir, req.has_grant, req.grant)}
	return state_fingerprint(req.state_grant, inner) == fp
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
