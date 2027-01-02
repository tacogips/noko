#+build darwin
package runhost

// IO of the historical profile observation. The evidence is local to one read.
// It never fills the session grant, manifest or model fields. Nothing here
// creates, repairs or rewrites a file.

import ms "../modelswitch"
import rs "../runstate"
import st "../runstore"

// The sealed bytes and the catalog that decodes the selection history.
@(private)
History_Evidence :: struct {
	bytes:   [PROFILE_MANIFEST_MAX]u8,
	n:       int,
	catalog: ms.Catalog,
}

// An absent owner lock is never created for a historical or unreadable profile
// manifest. Every other record keeps the ordinary acquisition, which reports
// its own errors. This preliminary read authorizes nothing.
@(private)
history_lock_absent :: proc(s: ^Session) -> (reason: st.Reason, phase: st.Phase, refuse: bool) {
	idname := id_hex(s.req.run_id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	host_fd, hreason := open_named_dir(s.root_fd, string(hname_arr[:]))
	if hreason != .None {return .None, .Read, false}
	defer close_fd(host_fd)
	binding: [BINDING_BYTES]u8
	n, breason := read_private_file(host_fd, "binding", binding[:], BINDING_BYTES, s.device)
	if breason != .None || n != BINDING_BYTES {return .None, .Read, false}
	if !history_binding(binding_class(binding[:])) {return .None, .Read, false}
	manifest: [PROFILE_MANIFEST_MAX]u8
	mn, mreason := read_private_file(host_fd, MODEL_MANIFEST_NAME, manifest[:], 0, s.device)
	if mreason != .None {return mreason, .Validate, true}
	parsed, ok := profile_manifest_inspect(manifest[:mn])
	if !ok {return .Corrupt, .Validate, true}
	for old in parsed.historical {
		if old {return .Missing, .Acquire, true}
	}
	return .None, .Read, false
}

// Classify the private manifest of a pre-plan profile binding under ownership.
// `historical` is false for a current catalog, which the strict open handles.
// The commitment covers the original bytes.
@(private)
history_open :: proc(s: ^Session, commitment: [32]u8, ev: ^History_Evidence) -> (historical: bool, reason: st.Reason) {
	n, r := read_private_file(s.host_fd, MODEL_MANIFEST_NAME, ev.bytes[:], 0, s.device)
	if r != .None {return false, r}
	parsed, ok := profile_manifest_inspect(ev.bytes[:n])
	if !ok {return false, .Corrupt}
	for old in parsed.historical {historical = historical || old}
	if !historical {return false, .None}
	if profile_manifest_commitment(ev.bytes[:n]) != commitment {return false, .Corrupt}
	fd, lr := open_lock_file(s.host_fd, MODEL_LOCK_NAME, s.device)
	if lr != .None {return false, lr}
	s.lock_fd = fd
	ev.n = n
	ev.catalog = parsed.manifest.catalog
	return true, .None
}

// The lock, manifest and history still name the bytes that were validated.
@(private)
history_unchanged :: proc(s: ^Session, ev: ^History_Evidence, history: []u8) -> bool {
	if !file_binding_ok(s.host_fd, MODEL_LOCK_NAME, s.lock_fd, s.device) {return false}
	manifest: [PROFILE_MANIFEST_MAX]u8
	mn, mreason := read_private_file(s.host_fd, MODEL_MANIFEST_NAME, manifest[:], 0, s.device)
	if mreason != .None || string(manifest[:mn]) != string(ev.bytes[:ev.n]) {return false}
	now: [HISTORY_MAX]u8
	hn, hreason := read_private_file(s.host_fd, MODEL_HISTORY_NAME, now[:], 0, s.device)
	return hreason == .None && string(now[:hn]) == string(history)
}

// The existing receipt must be exactly the confirmed receipt of this head. A
// repairable ancestor is refused here and never replaced.
@(private)
history_receipt_exact :: proc(s: ^Session) -> bool {
	run_id, terminal, viewed := receipt_view(s)
	if !viewed {return false}
	want, ok := encode_receipt({binding = s.binding_bytes, revision = s.stamp.revision,
		chain = s.stamp.digest, run_id = run_id, terminal = terminal})
	if !ok || !getpath_equals(s.root_fd, s.req.root) || !receipt_recheck_binding(s) {return false}
	hold := Receipt_Hold{fd = -1}
	defer if hold.fd >= 0 {close_fd(hold.fd)}
	missing, reason := observe_receipt(s, &hold)
	return reason == .None && !missing && hold.bytes == want && revalidate_receipt(s, &hold)
}

// The head is already rebuilt from the validated journal and results. This
// either fills the final view or reports one bounded error.
@(private)
history_view :: proc(s: ^Session, out: ^Report, ev: ^History_Evidence, selected: st.Summary) {
	facts := History_Facts{cli = s.observer, guarded = s.guard != nil, op = s.req.op,
		kind = .Profile, version = .Legacy, catalog = .Historical}
	term := s.head.terminal
	facts.terminal = term.cause != rs.Cause.None && selected.terminal == term &&
		selected.revision == s.head.revision && selected.digest == s.stamp.digest &&
		s.head.header.identity == s.identity
	if !facts.terminal {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	if r := lock_short(s.lock_fd, 100); r != .None {
		set_store_error(out, r, .Acquire)
		return
	}
	s.locked = true
	history: [HISTORY_MAX]u8
	_, hn, committed_terminal, r := model_history_read(s, ev.catalog, history[:])
	if r != .None {
		set_store_error(out, r, .Validate)
		return
	}
	if committed_terminal != term {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	facts.receipt = history_receipt_exact(s)
	facts.integrity = history_unchanged(s, ev, history[:hn])
	if history_decide(facts) != .Final_View {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	fill_view(s, out)
}
