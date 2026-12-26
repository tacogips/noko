package runstate

import "core:crypto/sha2"
import fc "../flowcore"

SEED_DOMAIN :: "noko.runstate.derived-seed.v1"
POLICY_DOMAIN :: "noko.runstate.derived-policy.v1"
// Children of runs that execute agents at their stated or default level.
POLICY_DOMAIN_V2 :: "noko.runstate.derived-policy.v2"

// Ready starts one ordinary step with verified input and base_used 0.
// Wave starts the whole worker wave of a fanout step and reserves serial 1
// as the unissued wave context, so base_used is 1.
Seed_Kind :: enum u8 {Ready, Wave}

// Borrowed for the duration of one call. Wave carries no input because the
// workers read the sealed items of the trigger step. The manifest and grant
// digests are verified by the host and only bound here.
Seed :: struct {
	kind: Seed_Kind,
	step: u32,
	input: []u8,
	manifest, grant: [32]u8,
	// Selects the policy domain. False is the record generation of old runs.
	node_access: bool,
}

seed_base :: proc "contextless" (kind: Seed_Kind) -> u32 {
	return 1 if kind == .Wave else 0
}

// The commitment covers the run, definition, kind, step, base and input.
// The host records it in the manifest, so a changed seed changes the policy.
seed_commitment :: proc(identity: Identity, seed: Seed) -> (digest: [32]u8, ok: bool) {
	if identity.run_id == 0 || u8(seed.kind) > u8(Seed_Kind.Wave) || len(seed.input) > fc.MAX_JOINED_BYTES {
		return {}, false
	}
	ref := result_ref(seed.input)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string(SEED_DOMAIN))
	number: [8]u8
	put_number(number[:], identity.run_id)
	sha2.update(&ctx, number[:])
	definition := identity.definition
	sha2.update(&ctx, definition[:])
	small: [4]u8
	kind := [1]u8{u8(seed.kind)}
	sha2.update(&ctx, kind[:])
	put_number(small[:], u64(seed.step))
	sha2.update(&ctx, small[:])
	put_number(small[:], u64(seed_base(seed.kind)))
	sha2.update(&ctx, small[:])
	put_number(small[:], u64(ref.size))
	sha2.update(&ctx, small[:])
	hash := ref.hash
	sha2.update(&ctx, hash[:])
	sha2.final(&ctx, digest[:])
	return digest, true
}

// The only policy a derived journal accepts. It is domain separated and
// covers the manifest digest, the grant commitment and the seed commitment.
derived_policy :: proc(manifest, grant, commitment: [32]u8, node_access := false) -> [32]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	domain: string = POLICY_DOMAIN_V2 if node_access else POLICY_DOMAIN
	sha2.update(&ctx, transmute([]u8)domain)
	m, g, c := manifest, grant, commitment
	sha2.update(&ctx, m[:])
	sha2.update(&ctx, g[:])
	sha2.update(&ctx, c[:])
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	return digest
}

@(private)
put_number :: proc "contextless" (dst: []u8, value: u64) {
	for i in 0..<len(dst) {dst[i] = u8((value >> uint(8*i)) & 255)}
}

// Shape and binding checks. No state is touched.
seed_valid :: proc(plan: ^fc.Plan, header: Header, seed: Seed) -> bool {
	if plan == nil || !plan.admitted || !header_valid(header) || header.prompt_retry || header.commands || u8(seed.kind) > u8(Seed_Kind.Wave) {
		return false
	}
	zero: [32]u8
	manifest, grant := seed.manifest, seed.grant
	if manifest == zero || grant == zero || int(seed.step) >= plan.n_steps ||
	   len(seed.input) > fc.MAX_JOINED_BYTES || seed_base(seed.kind) >= header.limit {
		return false
	}
	step := &plan.steps[seed.step]
	switch seed.kind {
	case .Ready:
		if step.role == .Worker {return false}
	case .Wave:
		if step.succ != .Fanout || len(seed.input) != 0 {return false}
		route := fc.plan_route(plan, seed.step, nil)
		if route.kind != .Fanout || route.c < 1 || route.c > fc.MAX_CONCURRENCY ||
		   route.c > route.n || route.n > fc.MAX_ITEMS {return false}
	}
	commitment, ok := seed_commitment(header.identity, seed)
	return ok && header.identity.policy == derived_policy(seed.manifest, seed.grant, commitment, seed.node_access)
}

// Checked derived initializer. Only ready state and verified input are seeded.
// The scheduler stays the sole authority. Nothing is active and no attempt
// exists. On refusal the output is untouched.
create_derived :: proc(out: ^Workspace, plan: ^fc.Plan, header: Header, seed: Seed) -> bool {
	if out == nil || !seed_valid(plan, header, seed) || !create(out, plan, header) {return false}
	switch seed.kind {
	case .Ready:
		out.scheduler.ready = seed.step
		if len(seed.input) != 0 {
			copy(out.text[:], seed.input)
			out.input = result_ref(seed.input)
		}
	case .Wave:
		route := fc.plan_route(plan, seed.step, nil)
		s := &out.scheduler
		s.has_ready = false
		s.ready = 0
		s.has_wave = true
		s.wave = fc.Wave{id = 1, worker = route.worker, join = route.join, n = route.n, c = route.c}
		s.used = 1
		out.source_step = seed.step
	}
	return true
}
