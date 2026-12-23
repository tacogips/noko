package runhost

// Binding version 4 for monitored runs (R3-F1). The layout is the shared
// 232-byte binding. Its fingerprint field commits the original grant
// fingerprint, the canonical recovery policy digest and the sealed revision
// bound, and the header identity commits that field with boot, limit, start,
// deadline and the nonzero resolved stall. The sealed manifest file carries
// the same values and is checked against both on every open. Versions 1
// through 3 and standalone runs are unchanged.

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import sv "../sessionview"

BINDING_MAGIC_V4 :: "NOKOHST4"
PROGRESS_PREFIX :: "noko-progress-v1/runhost-1/recovery-policy"
PROGRESS_MANIFEST_NAME :: "monitor"
PROGRESS_NAME_BYTES :: 80

#assert(st.MONITOR_IMAGE_MAX == rc.IMAGE_MAX)
#assert(st.MONITOR_MAX_REPLACEMENTS == rc.MAX_CAP)
#assert(st.MONITOR_MAX_REVISION <= rs.MAX_REVISION)

// Owned by the session for monitored runs only. The two engines and both
// image buffers are allocated once, wiped and freed with the supplying
// allocator on every exit. No prompt, response or credential is kept here.
@(private)
Progress_State :: struct {
	manifest:       st.Monitor_Manifest,
	commit:         st.Digest, // manifest commitment, the chain anchor
	policy:         rc.Policy,
	chain:          st.Chain,
	cur, next:      rc.Engine,
	image, scratch: [rc.IMAGE_MAX]u8,
	key:            rs.Key, // logical key of the last accepted entry
	pending:        st.Evidence,
	pending_commit: st.Digest,
	has_pending:    bool,
	pending_record: rs.Record, // the Replace_Reserve record that owns pending
	pending_replace: bool,
	// Observation bytes of the record being published, kept for its retry.
	frozen:         bool,
	frozen_digest:  st.Digest,
	frozen_time:    sv.Event_Time,
	attach:        Attach, // the engine decision that rides on the next record
	live:           Live,
	ring:           Evidence_Ring,
	// RC3 receipts. The paired engine and image are bounded session scratch.
	report:         Monitor_Claim,
	paired:         rc.Engine,
	usage_image:    [rc.IMAGE_MAX]u8,
	pending_usage:  st.Usage_Step,
	pending_paired: bool,
	// Event batch frozen with the record being published, kept for its retry.
	events_frozen:  bool,
	events_digest:  st.Digest,
	events:         Event_Batch,
}

// Monitored run binding. Commitment comes from progress_commitment.
build_binding_v4 :: proc(header: rs.Header, boot: [16]u8, commitment: [32]u8) -> ([BINDING_BYTES]u8, bool) {
	return build_binding_magic(BINDING_MAGIC_V4, header, boot, commitment)
}

binding_is_v4 :: proc(bytes: []u8) -> bool {
	return len(bytes) == BINDING_BYTES && string(bytes[:8]) == BINDING_MAGIC_V4
}

// Domain-separated commitment over the grant fingerprint, the recovery policy
// digest and the revision bound. It replaces the bare grant fingerprint in
// the binding, so a changed policy or bound changes the header identity.
progress_commitment :: proc(grant: [32]u8, policy: [32]u8, max_revision: u32) -> [32]u8 {
	g := grant
	p := policy
	buf: [len(PROGRESS_PREFIX) + 68]u8
	n := copy(buf[:], PROGRESS_PREFIX)
	copy(buf[n:n + 32], g[:])
	n += 32
	copy(buf[n:n + 32], p[:])
	n += 32
	put_le(buf[n:n + 4], u64(max_revision))
	return sha256(buf[:])
}

// Values sealed in the manifest for one resolved recovery policy.
progress_policy :: proc(p: rc.Policy, grant: [32]u8) -> st.Monitor_Policy {
	return {
		policy = rc.policy_digest(p), grant = grant,
		check_ms = p.check_ms, stall_ms = p.stall_ms, grace_ms = p.grace_ms,
		max_replacements = p.max_replacements, max_revision = st.MONITOR_MAX_REVISION,
	}
}

// The binding fingerprint field of a monitored run.
progress_binding_field :: proc(p: rc.Policy, grant: [32]u8) -> [32]u8 {
	return progress_commitment(grant, rc.policy_digest(p), st.MONITOR_MAX_REVISION)
}

// Typed validation shared with argv parsing. The pair is Run only, needs a
// grant and excludes model switching and profiles. Without the pair nothing
// else may be set.
progress_request_valid :: proc(req: Request) -> bool {
	if !req.progress.enabled {
		return req.progress == Progress_Request{}
	}
	if req.op != .Run || !req.has_grant || req.profile_mode || len(req.allow_model) != 0 {
		return false
	}
	// Protocol and standalone routes cannot carry the start and evidence sinks.
	if fr.grant_protocol_route(req.grant.route) || req.grant.standalone.active {
		return false
	}
	_, status := rp.request_policy(req.progress.stall_s, req.progress.replacements, req.deadline_ms)
	return status == .Ok
}

// A monitored run drives exactly one agent turn at a time. A plan with no agent
// step, several agent steps, a fanout or any worker or join role is unsupported
// and refused before anything durable exists. The plan is acyclic, so the one
// agent step cannot be reserved twice.
progress_plan_ok :: proc(plan: ^fr.Plan) -> bool {
	if plan == nil || plan.agents != 1 {
		return false
	}
	for i in 0 ..< plan.n_steps {
		step := &plan.steps[i]
		if step.succ == .Fanout || step.role != .Ordinary {
			return false
		}
	}
	return true
}

// The binding version and the sealed header mode must agree. A monitored header
// under a legacy binding, or the reverse, never opens.
progress_mode_ok :: proc(binding: []u8, header: rs.Header) -> bool {
	return binding_is_v4(binding) == header.monitored
}

// Resolve the request pair into the policy that the header and manifest seal.
progress_request_policy :: proc(req: Request) -> (rc.Policy, bool) {
	p, status := rp.request_policy(req.progress.stall_s, req.progress.replacements, req.deadline_ms)
	return p, status == .Ok
}

// Seal the manifest for a header whose stall window is already resolved.
progress_seal :: proc(
	header: rs.Header, p: rc.Policy, grant: [32]u8,
) -> (m: st.Monitor_Manifest, bytes: [st.MONITOR_MANIFEST_BYTES]u8, ok: bool) {
	m, ok = st.monitor_manifest(header, progress_policy(p, grant))
	if !ok {
		return
	}
	bytes = st.monitor_encode(m)
	return
}

// A reopened manifest must reproduce the binding field exactly.
progress_manifest_binds :: proc(m: st.Monitor_Manifest, field: [32]u8) -> bool {
	return progress_commitment(m.grant, m.policy, m.max_revision) == field
}

@(private)
progress_image_name :: proc(buf: ^[PROGRESS_NAME_BYTES]u8, image: st.Digest) -> string {
	d := image
	copy(buf[:2], "i-")
	n := 2 + hex_lower(buf[2:], d[:])
	return string(buf[:n])
}

// The entry name is fixed by the revision and the journal digest of the
// record that owns it, so selection never depends on a directory listing.
@(private)
progress_evidence_name :: proc(buf: ^[PROGRESS_NAME_BYTES]u8, revision: u64, digest: st.Digest) -> string {
	d := digest
	rev: [2]u8
	rev[0] = u8(revision >> 8)
	rev[1] = u8(revision)
	copy(buf[:2], "e-")
	n := 2 + hex_lower(buf[2:6], rev[:])
	buf[n] = '-'
	n += 1
	n += hex_lower(buf[n:], d[:])
	return string(buf[:n])
}
