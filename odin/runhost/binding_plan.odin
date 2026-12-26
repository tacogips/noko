package runhost

import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"
import "core:mem"

// One compiler decision per captured source. The version is .Invalid on create
// and the verified binding version on reopen. The choice comes from that
// version and the positive source form. It never comes from a diagnostic or a
// second compile.
//
//   typed source, any version but Legacy  strict pinned admission
//   Legacy binding with a typed question  refused
//   exact older local question            older durable compiler, no pin
//   Plan_1 with that older source         strict admission, which refuses it
@(private)
admit_or_question :: proc(source: []u8, agent: bool, a: mem.Allocator, version := Policy_Version.Invalid, command := false, workflow := false) -> (ad: Admitted, qplan: ^fr.Plan, code: string) {
	form := fpl.source_form(source, a)
	switch form {
	case .Out_Of_Memory:
		return {}, nil, "out_of_memory"
	case .Old_Wait:
		if version != .Plan_1 {
			qplan, code = admit_old_wait(source, agent, a)
			return {}, qplan, code
		}
	case .Other:
	}
	ad, code = admit_source(source, agent, a, command, workflow)
	if len(code) != 0 {
		return {}, nil, code
	}
	if version == .Legacy && plan_has_question(admitted_plan(&ad)) {
		admitted_release(&ad)
		return {}, nil, "invalid_plan"
	}
	return ad, nil, ""
}

@(private)
admit_old_wait :: proc(source: []u8, agent: bool, a: mem.Allocator) -> (plan: ^fr.Plan, code: string) {
	p, pc := fr.plan_compile_durable(source, a)
	#partial switch pc {
	case .None:
	case .Out_Of_Memory:
		return nil, "out_of_memory"
	case .Limit:
		return nil, "limit"
	case:
		return nil, "invalid_plan"
	}
	if !plan_has_question(p) {
		fr.plan_release(&p)
		return nil, "invalid_plan"
	}
	// The older compiler grants nothing either. Agent consent still applies.
	if p.agents > 0 && !agent {
		fr.plan_release(&p)
		return nil, "denied"
	}
	return p, ""
}

// The actual question check, whichever compiler produced the plan.
@(private)
plan_has_question :: proc(plan: ^fr.Plan) -> bool {
	if plan == nil {
		return false
	}
	for i in 0 ..< int(plan.n_steps) {
		if _, _, has := fr.plan_question(plan, u32(i)); has {
			return true
		}
	}
	return false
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
	// Typed HTTP turns (NOKOHTP1, http_manifest.odin). A distinct domain.
	Http,
}

Binding_Info :: struct {
	header:      rs.Header,
	boot:        [16]u8,
	fingerprint: [32]u8,
	kind:        Binding_Kind,
	version:     Policy_Version,
	// Which policy generation the committed digest matched.
	rule:        Access_Rule,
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
		// A model binding embeds a version one header. Around a version two header
		// it is the binding of a dynamic fan-out run (build_binding_command).
		if string(bytes[8:16]) == "NOKORUN2" {
			return .Ordinary, .Plan_1
		}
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
	case BINDING_MAGIC_HTTP:
		return .Http, .Plan_1
	}
	return .Invalid, .Invalid
}

@(private)
plan_magic :: proc(kind: Binding_Kind) -> string {
	#partial switch kind {
	case .Ordinary: return BINDING_MAGIC_PLAN
	case .Model: return BINDING_MAGIC_PLAN_MODEL
	case .Profile: return BINDING_MAGIC_PLAN_PROFILE
	case .Http: return BINDING_MAGIC_HTTP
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

// The binding of a command run: NOKOPLN1 around the version two header of the
// same run without the command flag. A dynamic fan-out run uses the otherwise
// unused pair NOKOHST2 with that header, which older binaries refuse with
// policy_validate before they read the journal. The policy is the ordinary plan
// policy in both.
build_binding_command :: proc(header: rs.Header, boot: [16]u8, fingerprint: [32]u8) -> ([BINDING_BYTES]u8, bool) {
	if !header.commands {
		return {}, false
	}
	plain := header
	plain.commands, plain.dynamic_items = false, false
	magic := BINDING_MAGIC_V2 if header.dynamic_items else BINDING_MAGIC_PLAN
	return build_binding_magic(magic, plain, boot, fingerprint, .V2)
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
	_, ok := binding_policy_rule(info, pin)
	return ok
}

// The same check, also reporting which policy generation matched. A policy that
// matches neither is refused.
binding_policy_rule :: proc(info: Binding_Info, pin: Maybe([32]u8)) -> (Access_Rule, bool) {
	h := info.header
	for rule in ([2]Access_Rule{.Node_Access_V2, .Locked_V1}) {
		base := policy_digest(info.fingerprint, info.boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms, rule)
		switch info.version {
		case .Legacy:
			if base == h.identity.policy {
				return rule, true
			}
		case .Plan_1:
			instance, has := pin.?
			if !has {
				return {}, false
			}
			want, ok := plan_policy_digest(info.kind, h.identity.definition, instance, base)
			if ok && want == h.identity.policy {
				return rule, true
			}
		case .Invalid:
		}
	}
	return {}, false
}
