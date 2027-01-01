package runhost

// Immutable private pin of the canonical plan instance, stored beside
// `source`. For new bindings (Plan_1) the pin and the plan revision are
// committed into identity.policy, so every path that decodes a binding goes
// through verify_binding. A missing pin is fatal for Plan_1. A Legacy binding
// never reads the pin and keeps its original contract.

import fr "../flowrun"
import st "../runstore"
import "core:mem"

@(private)
INSTANCE_PIN_NAME :: "instance"

@(private)
write_instance_pin :: proc(host_fd: i32, device: u64, ad: ^Admitted) -> st.Reason {
	return write_immutable(host_fd, INSTANCE_PIN_NAME, ad.instance[:], device)
}

// A required pin that is missing, short or long is corrupt, never legacy.
@(private)
read_instance_pin :: proc(host_fd: i32, device: u64, checked_close := false) -> (pin: [32]u8, r: st.Reason) {
	buf: [32]u8
	n, rr := read_private_file(host_fd, INSTANCE_PIN_NAME, buf[:], 32, device, checked_close)
	if rr == .Missing {
		return {}, .Corrupt
	}
	if rr != .None {
		return {}, rr
	}
	if n != 32 {
		return {}, .Corrupt
	}
	pin = buf
	return pin, .None
}

// Decodes the binding with its explicit version, loads the pin when the
// version requires it and checks the committed policy. The result grants no
// execution right by itself.
@(private)
verify_binding :: proc(host_fd: i32, device: u64, bytes: []u8) -> (info: Binding_Info, pin: Maybe([32]u8), r: st.Reason) {
	ok: bool
	info, ok = decode_binding_info(bytes)
	if !ok {
		return {}, nil, .Corrupt
	}
	if info.version == .Plan_1 {
		p, pr := read_instance_pin(host_fd, device)
		if pr != .None {
			return {}, nil, pr
		}
		pin = p
	}
	matched: bool
	if info.rule, matched = binding_policy_rule(info, pin); !matched {
		return {}, nil, .Policy
	}
	return info, pin, .None
}

// Compares both compiler digests with the committed identity. Legacy runs
// derive their instance from the verified bytes and claim no stored one.
@(private)
check_admitted_pin :: proc(info: Binding_Info, pin: Maybe([32]u8), ad: ^Admitted) -> st.Reason {
	if info.version != .Plan_1 {
		return .None
	}
	if !plan_pin_matches(info, pin, ad.revision, ad.instance) {
		return .Corrupt
	}
	return .None
}

// Rereads the frozen source and pin and compares them with the admitted
// material. Used after hydration and at launch preflight. Any loss or
// substitution is false.
@(private)
recheck_plan_material :: proc(s: ^Session) -> bool {
	if !s.admitted.has && s.qplan == nil {
		return false
	}
	if !recheck_catalog_snapshot(s) || !effective_record_matches(s) {
		return false
	}
	buf, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {
		return false
	}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, s.a)
	}
	n, r := read_private_file(s.host_fd, "source", buf, 0, s.device)
	if r != .None {
		return false
	}
	if s.qplan != nil {
		// Question sources are legacy: the frozen source is the whole material.
		return !s.has_pin && sha256(buf[:n]) == s.identity.definition
	}
	m := Plan_Material {
		source_digest = sha256(buf[:n]),
		definition    = s.identity.definition,
		revision      = s.admitted.revision,
		instance      = s.admitted.instance,
		has_pin       = s.has_pin,
		session_pin   = s.pin,
	}
	if s.has_pin {
		pin, pr := read_instance_pin(s.host_fd, s.device)
		if pr != .None {
			return false
		}
		m.file_pin = pin
	}
	return plan_material_ok(m)
}
