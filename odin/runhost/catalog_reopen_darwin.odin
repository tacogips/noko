package runhost

// Reader arm for catalog bindings (NOKOCAT1 to 3). It dispatches by magic
// alone and opens no catalog, SQLite or network resource. The private
// `snapshot`, `instance` and `source` files plus the binding checksum are the
// whole durable material. Verification grants no execution right by itself.

import fr "../flowrun"
import st "../runstore"
import "core:mem"

@(private)
SNAPSHOT_FILE_NAME :: "snapshot"

// Reads the private snapshot file. Missing or oversize is corrupt, never a
// downgrade to a plan or legacy binding.
@(private)
read_snapshot_file :: proc(host_fd: i32, device: u64, buf: ^[CATALOG_SNAPSHOT_MAX]u8, checked_close := false) -> (n: int, r: st.Reason) {
	got, rr := read_private_file(host_fd, SNAPSHOT_FILE_NAME, buf[:], 0, device, checked_close)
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
read_catalog_binding :: proc(host_fd: i32, device: u64, bytes: []u8, snap: ^[CATALOG_SNAPSHOT_MAX]u8, checked_close := false) -> (info: Binding_Info, pin: [32]u8, n: int, r: st.Reason) {
	kind := catalog_binding_kind(bytes)
	if kind == .Invalid {
		return {}, {}, 0, .Corrupt
	}
	h, boot, fp, ok := decode_binding_catalog(bytes)
	if !ok {
		return {}, {}, 0, .Corrupt
	}
	instance, pr := read_instance_pin(host_fd, device, checked_close)
	if pr != .None {
		return {}, {}, 0, pr
	}
	used, sr := read_snapshot_file(host_fd, device, snap, checked_close)
	if sr != .None {
		return {}, {}, 0, sr
	}
	rule, matched := catalog_binding_policy_rule(bytes, snap[:used], h.identity.definition, instance)
	if !matched {
		return {}, {}, 0, .Policy
	}
	return {header = h, boot = boot, fingerprint = fp, kind = kind, version = .Plan_1, rule = rule}, instance, used, .None
}

@(private)
verify_catalog_binding :: proc(s: ^Session, host_fd: i32, device: u64, bytes: []u8) -> (Binding_Info, Maybe([32]u8), st.Reason) {
	snap: [CATALOG_SNAPSHOT_MAX]u8
	info, pin, n, r := read_catalog_binding(host_fd, device, bytes, &snap)
	if r != .None {
		return {}, nil, r
	}
	s.is_catalog = true
	s.is_native = catalog_native_binding(bytes)
	copy(s.cat_snap[:], snap[:n])
	s.cat_snap_n = n
	return info, pin, .None
}

// A busy reader can only signal the run whose journal and frozen host agree.
// It keeps the verified bytes local so owner acquisition starts with a fresh read.
@(private)
verify_catalog_cancel_target :: proc(s: ^Session, hname: string, binding: ^[BINDING_BYTES]u8, info: Binding_Info, pin: [32]u8, snapshot: []u8) -> st.Status {
	header, summary, status := st.committed(s.root_fd, s.req.run_id)
	if status.reason != .None {
		return status
	}
	if header != info.header || summary.identity != info.header.identity || summary.contract != .V1 {
		return {reason = .Identity_Mismatch, phase = .Validate}
	}
	source, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {
		return {reason = .Limit, phase = .Validate}
	}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, s.a)
	}
	n, r := read_cancel_material(s, "source", source, 0)
	if r != .None {
		return {reason = r, phase = .Validate}
	}
	if sha256(source[:n]) != header.identity.definition {
		return {reason = .Corrupt, phase = .Validate}
	}

	if catalog_native_binding(binding[:]) {
		ad, code := admit_catalog_source(source[:n], {}, false, true, s.a)
		defer admitted_release(&ad)
		coord, ok := catalog_snapshot_decode(snapshot)
		if code != "" || !ok || ad.natives == 0 || ad.instance != pin || !admitted_id_is(&ad, coord.id) {
			return {reason = .Corrupt, phase = .Validate}
		}
	}

	seen_binding: [BINDING_BYTES]u8
	if r = recheck_cancel_material(s, "binding", seen_binding[:], binding[:]); r != .None {
		return {reason = r, phase = .Validate}
	}
	seen_pin: [32]u8
	pin_bytes := pin
	if r = recheck_cancel_material(s, INSTANCE_PIN_NAME, seen_pin[:], pin_bytes[:]); r != .None {
		return {reason = r, phase = .Validate}
	}
	seen_snapshot: [CATALOG_SNAPSHOT_MAX]u8
	if r = recheck_cancel_material(s, SNAPSHOT_FILE_NAME, seen_snapshot[:], snapshot); r != .None {
		return {reason = r, phase = .Validate}
	}
	if !host_dir_ok(s.root_fd, s.host_fd, hname, s.device) {
		return {reason = .Ownership_Lost, phase = .Validate}
	}
	return {}
}

@(private = "file")
read_cancel_material :: proc(s: ^Session, name: string, dst: []u8, size: int) -> (int, st.Reason) {
	fd, n, r := open_private_file(s.host_fd, name, dst, size, s.device)
	if r != .None {
		return 0, r
	}
	if !release_fd(s.platform.release_probe, fd) {
		return 0, .IO
	}
	return n, .None
}

@(private = "file")
recheck_cancel_material :: proc(s: ^Session, name: string, dst, original: []u8) -> st.Reason {
	n, r := read_cancel_material(s, name, dst, len(original))
	if r == .Missing || r == .Bad_Result {
		return .Corrupt
	}
	if r != .None {
		return r
	}
	if string(dst[:n]) != string(original) {
		return .Corrupt
	}
	return .None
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

// Use the same runstore owner, verified journal and durable cancellation
// marker as public Cancel, with the additional desktop origin fence.
desktop_catalog_cancel :: proc(root: string, number: u64, pin: Desktop_Catalog_Pin, a: mem.Allocator) -> Pinned_Cancel {
	pin := pin
	if _, verified := desktop_catalog_receipt(root, number, pin); !verified {return .Unavailable}
	req := Request{op = .Cancel, verb = operation_name(.Cancel), root = root, run_id = number, selected = pin.plan}
	out: Report
	_ = execute_with_host(req, native_platform(), nil, a, &out, nil, desktop_cancel = &pin)
	#partial switch out.kind {
	case .Pending_Cancel: return .Requested
	case .View_Report: return .Settled if out.view.has_terminal else .Failed
	}
	return .Failed
}

@(private)
desktop_cancel_binding :: proc(s: ^Session, host_fd: i32, binding: []u8) -> bool {
	pin := s.desktop_cancel
	if pin == nil {return true}
	snap: [CATALOG_SNAPSHOT_MAX]u8
	info, instance, n, why := read_catalog_binding(host_fd, s.device, binding, &snap)
	if why != .None || instance != pin.plan.instance || info.header.identity.definition != pin.plan.revision ||
	   info.header.identity.run_id != s.req.run_id {return false}
	key, ok := catalog_snapshot_decode(snap[:n])
	return ok && key == pin.key
}
