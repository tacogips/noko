package runhost

import fr "../flowrun"
import rs "../runstate"
import "core:mem"

// Durable boolean question sources (fanoutDecl.question) are outside the typed
// flowplan grammar, which rejects the member. They keep their original
// contract: the legacy durable compiler, a Legacy binding and no instance pin.
// The typed source is tried first. Only an invalid_plan refusal that the
// legacy compiler turns into a plan with a question falls back. Anything else
// keeps the typed refusal.
@(private)
admit_or_question :: proc(source: []u8, agent: bool, a: mem.Allocator) -> (ad: Admitted, qplan: ^fr.Plan, code: string) {
	ad, code = admit_source(source, agent, a)
	if code != "invalid_plan" {
		return ad, nil, code
	}
	p, pc := fr.plan_compile_durable(source, a)
	if pc != .None {
		return {}, nil, code
	}
	for i in 0 ..< int(p.n_steps) {
		if _, _, has := fr.plan_question(p, u32(i)); has {
			return {}, p, ""
		}
	}
	fr.plan_release(&p)
	return {}, nil, code
}

@(private)
question_release :: proc(qplan: ^^fr.Plan) {
	if qplan^ != nil {
		fr.plan_release(qplan)
	}
}

// Policy version and binding kind for durable file plans. Legacy bindings
// (NOKOHST1 to 3) keep their original policy digest. New bindings
// (NOKOPLN1 to 3) commit the plan revision and instance into identity.policy
// and always need the private instance pin. The version is decided from the
// magic alone and is never inferred from file presence.

BINDING_MAGIC_PLAN :: "NOKOPLN1"
BINDING_MAGIC_PLAN_MODEL :: "NOKOPLN2"
BINDING_MAGIC_PLAN_PROFILE :: "NOKOPLN3"
PLAN_POLICY_TAG :: "noko-durable-plan-1"

Policy_Version :: enum u8 {
	Invalid,
	Legacy,
	Plan_1,
}

Binding_Kind :: enum u8 {
	Invalid,
	Ordinary,
	Model,
	Profile,
	Monitored, // NOKOHST4 only: legacy policy contract, never a plan binding
}

Binding_Info :: struct {
	header:      rs.Header,
	boot:        [16]u8,
	fingerprint: [32]u8,
	kind:        Binding_Kind,
	version:     Policy_Version,
}

// Classifies the eight magic bytes. Anything else is invalid.
binding_class :: proc(bytes: []u8) -> (kind: Binding_Kind, version: Policy_Version) {
	if len(bytes) != BINDING_BYTES {
		return .Invalid, .Invalid
	}
	switch string(bytes[:8]) {
	case BINDING_MAGIC:
		return .Ordinary, .Legacy
	case BINDING_MAGIC_V2:
		return .Model, .Legacy
	case BINDING_MAGIC_V3:
		return .Profile, .Legacy
	case BINDING_MAGIC_V4:
		return .Monitored, .Legacy
	case BINDING_MAGIC_PLAN:
		return .Ordinary, .Plan_1
	case BINDING_MAGIC_PLAN_MODEL:
		return .Model, .Plan_1
	case BINDING_MAGIC_PLAN_PROFILE:
		return .Profile, .Plan_1
	}
	return .Invalid, .Invalid
}

@(private)
plan_magic :: proc(kind: Binding_Kind) -> string {
	#partial switch kind {
	case .Ordinary: return BINDING_MAGIC_PLAN
	case .Model: return BINDING_MAGIC_PLAN_MODEL
	case .Profile: return BINDING_MAGIC_PLAN_PROFILE
	}
	return ""
}

// SHA-256 over the ASCII tag, the eight-byte magic, revision, instance and the
// legacy policy digest, in that order. Exactly 19 + 8 + 96 bytes.
plan_policy_digest :: proc(kind: Binding_Kind, revision, instance, base: [32]u8) -> (out: [32]u8, ok: bool) {
	magic := plan_magic(kind)
	if len(magic) != 8 {
		return {}, false
	}
	rv, iv, bv := revision, instance, base
	buf: [len(PLAN_POLICY_TAG) + 8 + 96]u8
	n := copy(buf[:], PLAN_POLICY_TAG)
	n += copy(buf[n:], magic)
	n += copy(buf[n:], rv[:])
	n += copy(buf[n:], iv[:])
	copy(buf[n:], bv[:])
	return sha256(buf[:]), true
}

// Builds a new-version binding. The header policy must already be the
// committed plan policy.
build_binding_plan :: proc(kind: Binding_Kind, header: rs.Header, boot: [16]u8, fingerprint: [32]u8) -> ([BINDING_BYTES]u8, bool) {
	magic := plan_magic(kind)
	if len(magic) != 8 {
		return {}, false
	}
	return build_binding_magic(magic, header, boot, fingerprint)
}

// Decodes the envelope and records the explicit kind and policy version.
decode_binding_info :: proc(bytes: []u8) -> (info: Binding_Info, ok: bool) {
	kind, version := binding_class(bytes)
	if kind == .Invalid {
		return {}, false
	}
	h, boot, fp, dok := decode_binding(bytes)
	if !dok {
		return {}, false
	}
	if (kind == .Monitored) != h.monitored {
		return {}, false
	}
	return {header = h, boot = boot, fingerprint = fp, kind = kind, version = version}, true
}

// Checks the stored policy for the explicit version. A Legacy binding uses
// the old digest and ignores the pin. A Plan_1 binding needs the pin and
// binds revision (the definition) and instance into the digest.
binding_policy_ok :: proc(info: Binding_Info, pin: Maybe([32]u8)) -> bool {
	h := info.header
	base := policy_digest(info.fingerprint, info.boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	switch info.version {
	case .Legacy:
		return base == h.identity.policy
	case .Plan_1:
		instance, has := pin.?
		if !has {
			return false
		}
		want, ok := plan_policy_digest(info.kind, h.identity.definition, instance, base)
		return ok && want == h.identity.policy
	case .Invalid:
	}
	return false
}
