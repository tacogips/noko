package runstate

import "core:crypto/sha2"
import fc "../flowcore"

SEED_DOMAIN :: "noko.runstate.derived-seed.v1"
SEED_DOMAIN_V2 :: "noko.runstate.derived-seed.v2"
DERIVED_PREFIX_MAX :: 3

Derived_Mode :: enum u8 {Invalid, Fresh, Preserve}

// Each row authenticates a prior closure. It carries no child execution right.
Imported_Closure :: struct {
	key: Key,
	output: Ref,
	issue_revision, dispatch_revision, close_revision, head_revision: u64,
	head_chain, publisher: [32]u8,
	receiving_step: u32,
}

imported_closure_valid :: proc "contextless" (row: Imported_Closure) -> bool {
	k, t := row.key, row.key.ticket
	return k.identity.run_id != 0 && k.identity.definition != ([32]u8{}) &&
		k.identity.policy != ([32]u8{}) && k.identity.run_id == t.run_id &&
		k.attempt != 0 && t.serial != 0 && t.step < fc.MAX_STEPS && t.wave == 0 && t.item == 0 &&
		row.output.size > 0 && row.output.size <= fc.MAX_TEXT_BYTES && row.output.hash != ([32]u8{}) &&
		row.issue_revision > 1 && row.issue_revision < row.dispatch_revision &&
		row.dispatch_revision < row.close_revision && row.close_revision <= row.head_revision &&
		row.head_revision <= MAX_REVISION && row.head_chain != ([32]u8{}) && row.publisher != ([32]u8{}) &&
		row.receiving_step < fc.MAX_STEPS && row.receiving_step != t.step
}

// Derive the bounded path and exact shared output from the admitted plan.
// The returned text borrows the plan. Every step must be on the one path.
derived_pure_path :: proc(plan: ^fc.Plan, target: u32) -> (path: [DERIVED_PREFIX_MAX]u32, count: int, text: string, ok: bool) {
	if plan == nil || !plan.admitted || plan.n_steps < 2 || plan.n_steps > DERIVED_PREFIX_MAX + 1 ||
	   plan.n_nodes < 2 || plan.n_nodes > len(plan.nodes) {
		return {}, 0, "", false
	}
	for node in plan.nodes[:plan.n_nodes] {
		if node.kind != .Literal && node.kind != .Pass {return {}, 0, "", false}
	}
	used_nodes: [fc.MAX_NODES]bool
	step := plan.entry
	for i in 0 ..< plan.n_steps {
		if step >= u32(plan.n_steps) {return {}, 0, "", false}
		s := &plan.steps[step]
		if s.node >= u32(plan.n_nodes) {return {}, 0, "", false}
		used_nodes[s.node] = true
		kind := fc.plan_node_kind(plan, step)
		if s.role != .Ordinary || s.has_q || s.dynamic_source || s.dynamic_worker ||
		   kind != (.Literal if i == 0 else .Pass) {
			return {}, 0, "", false
		}
		if i == plan.n_steps - 1 {
			if s.succ != .Finish || step != target {return {}, 0, "", false}
			break
		}
		if s.succ != .Local || step == target {return {}, 0, "", false}
		for j in 0 ..< i {
			if step == path[j] {return {}, 0, "", false}
		}
		path[i] = step
		step = s.a
	}
	for used in used_nodes[:plan.n_nodes] {if !used {return {}, 0, "", false}}
	text = fc.plan_literal(plan, plan.entry)
	if len(text) == 0 || len(text) > fc.MAX_TEXT_BYTES {return {}, 0, "", false}
	return path, plan.n_steps - 1, text, true
}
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
	version: u8, // zero keeps the legacy commitment byte for byte
	mode: Derived_Mode,
	history: []Imported_Closure,
	provenance: [32]u8,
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
	legacy := seed.version == 0
	if legacy {
		if seed.mode != .Invalid || len(seed.history) != 0 || seed.provenance != ([32]u8{}) {return {}, false}
	} else {
		if seed.version != 2 || seed.kind != .Ready || seed.provenance == ([32]u8{}) ||
		   (seed.mode != .Fresh && seed.mode != .Preserve) || len(seed.input) == 0 ||
		   len(seed.history) > DERIVED_PREFIX_MAX || (len(seed.history) == 0) != (seed.mode == .Fresh) {
			return {}, false
		}
	}
	ref := result_ref(seed.input)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	domain := string(SEED_DOMAIN) if legacy else string(SEED_DOMAIN_V2)
	sha2.update(&ctx, transmute([]u8)domain)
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
	if !legacy {
		mode_count := [2]u8{u8(seed.mode), u8(len(seed.history))}
		provenance := seed.provenance
		sha2.update(&ctx, mode_count[:])
		sha2.update(&ctx, provenance[:])
		for row, i in seed.history {
			k, t := row.key, row.key.ticket
			if !imported_closure_valid(row) || k.identity.run_id == identity.run_id ||
			   k.identity.definition != identity.definition || row.output != ref {
				return {}, false
			}
			if i > 0 {
				prev := seed.history[i - 1]
				if prev.receiving_step != t.step || prev.close_revision >= row.issue_revision ||
				   prev.key.identity != k.identity || prev.head_revision != row.head_revision ||
				   prev.head_chain != row.head_chain || prev.publisher != row.publisher {
					return {}, false
				}
			}
			digests := [4][32]u8{k.identity.definition, k.identity.policy, row.head_chain, row.publisher}
			for &field in digests {sha2.update(&ctx, field[:])}
			for value in ([?]u64{k.identity.run_id, t.run_id, k.attempt, row.issue_revision,
				row.dispatch_revision, row.close_revision, row.head_revision}) {
				put_number(number[:], value)
				sha2.update(&ctx, number[:])
			}
			for value in ([?]u32{t.serial, t.step, t.wave, t.item, row.receiving_step}) {
				put_number(small[:], u64(value))
				sha2.update(&ctx, small[:])
			}
		}
	}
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
	if seed.version == 2 {
		path, count, text, pure := derived_pure_path(plan, seed.step)
		if !pure || header.monitored || header.stall_ms != 0 || string(seed.input) != text {return false}
		if seed.mode == .Preserve {
			if len(seed.history) != count {return false}
			for row, i in seed.history {
				next := seed.step if i + 1 == count else path[i + 1]
				if row.key.ticket.step != path[i] || row.receiving_step != next {return false}
			}
		}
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
