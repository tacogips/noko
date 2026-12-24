package runhost

// Reader arm for catalog bindings (NOKOCAT1 to 3). It dispatches by magic
// alone and opens no catalog, SQLite or network resource. The private
// `snapshot`, `instance` and `source` files plus the binding checksum are the
// whole durable material. Verification grants no execution right by itself.

import st "../runstore"

@(private)
SNAPSHOT_FILE_NAME :: "snapshot"

// Reads the private snapshot file. Missing or oversize is corrupt, never a
// downgrade to a plan or legacy binding.
@(private)
read_snapshot_file :: proc(host_fd: i32, device: u64, buf: ^[CATALOG_SNAPSHOT_MAX]u8) -> (n: int, r: st.Reason) {
	got, rr := read_private_file(host_fd, SNAPSHOT_FILE_NAME, buf[:], 0, device)
	if rr == .Missing || rr == .Bad_Result {
		return 0, .Corrupt
	}
	if rr != .None {
		return 0, rr
	}
	return got, .None
}

// Decodes the catalog binding, loads the instance pin and the snapshot token
// and recomputes the committed policy. Binding_Info carries the Plan_1 pin
// semantics, so the shared pin and ceiling checks apply unchanged.
@(private)
verify_catalog_binding :: proc(s: ^Session, host_fd: i32, device: u64, bytes: []u8) -> (info: Binding_Info, pin: Maybe([32]u8), r: st.Reason) {
	kind := catalog_binding_kind(bytes)
	if kind == .Invalid {
		return {}, nil, .Corrupt
	}
	h, boot, fp, ok := decode_binding_body(bytes)
	if !ok {
		return {}, nil, .Corrupt
	}
	instance, pr := read_instance_pin(host_fd, device)
	if pr != .None {
		return {}, nil, pr
	}
	snap: [CATALOG_SNAPSHOT_MAX]u8
	n, sr := read_snapshot_file(host_fd, device, &snap)
	if sr != .None {
		return {}, nil, sr
	}
	rule, matched := catalog_binding_policy_rule(bytes, snap[:n], h.identity.definition, instance)
	if !matched {
		return {}, nil, .Policy
	}
	s.is_catalog = true
	copy(s.cat_snap[:], snap[:n])
	s.cat_snap_n = n
	pin = instance
	info = {header = h, boot = boot, fingerprint = fp, kind = kind, version = .Plan_1, rule = rule}
	return info, pin, .None
}

// Recheck after hydration and before launch rights. The snapshot file must
// still equal the verified token byte for byte.
@(private)
recheck_catalog_snapshot :: proc(s: ^Session) -> bool {
	if !s.is_catalog {
		return true
	}
	snap: [CATALOG_SNAPSHOT_MAX]u8
	n, r := read_snapshot_file(s.host_fd, s.device, &snap)
	if r != .None || n != s.cat_snap_n {
		return false
	}
	for i in 0 ..< n {
		if snap[i] != s.cat_snap[i] {
			return false
		}
	}
	return true
}

// Reopen compares the freshly compiled plan with the committed pair, the
// original ID from the token and the definition. Zero catalog reads happen.
@(private)
catalog_reopen_matches :: proc(s: ^Session) -> bool {
	c, ok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
	if !ok {
		return false
	}
	return admitted_id_is(&s.admitted, c.id) && s.admitted.revision == s.identity.definition &&
		s.has_pin && s.admitted.instance == s.pin
}
