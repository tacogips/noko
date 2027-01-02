package localweb

// Slice A of account.qnt. This guard stores only values. One host owner must
// serialize it with its request slot, sample fresh observations at each cut,
// and hold the relevant lock across a permission check, its effect, and the
// result transition. A permission is scoped to that cut and cannot be cached.

// Follow AccountPort.lean over the complete byte string. Both intermediate
// arithmetic operations fit in u16 after the room check.
account_parse_port :: proc(raw: string) -> (u16, bool) {
	if len(raw) == 0 || raw[0] == '0' {return 0, false}
	port: u16
	for i in 0 ..< len(raw) {
		byte := raw[i]
		if byte < '0' || byte > '9' {return 0, false}
		digit := u16(byte - '0')
		if port > (65535 - digit) / 10 {return 0, false}
		port = port * 10 + digit
	}
	if port == 0 || port == 80 {return 0, false}
	return port, true
}

Account_Phase :: enum u8 {
	cli, outside, mount, preflight, bind, elect, publish, announce, live, drain, close, unpublish, release, done,
}
Account_Origin :: enum u8 {none, valid}
Account_Listener :: enum u8 {
	none, exact, wrong_port, wrong_address, wrong_family, endpoint_error, nonblocking_error, conflict, listen_error,
}
// foreign_record represents the model value "foreign".
Account_Record :: enum u8 {absent, foreign_record, ours, replaced, removed}
Account_Pin_Class :: enum u8 {match, authority, cleanup_pin}
Account_Slot :: enum u8 {
	empty, frame_health, frame_document, send_health, send_document, continue_health, continue_document,
}
Account_Effect :: enum u8 {none, read_only_preflight, health_bytes, numeric_document_bytes}
Account_Result :: enum u8 {
	disabled, initialized, parsed, handoff, help, exit_2, exit_1, exit_0,
	mounted_public_only, checked, bound, elected, published, ready_numeric, changed, restored,
	authority_lost, busy, current, route_refused, selected_health, selected_numeric_document,
	invalid_head, too_many_headers, invalid_host, invalid_path, invalid_origin, invalid_csrf,
	invalid_profile, invalid_bearer, media_type, body_too_large, method_not_allowed,
	queued, invalid_frame, surplus, timeout, interrupted, complete, partial, send_error,
	stopping, drained, control_closed, removed_ours, cleanup_error, left_intact,
}

// Treat fields as read-only observations. A zero guard is cold and permits
// no effects. Use account_init for the corresponding initialized result. A
// disabled call leaves the previous result and effect intact for replay.
Account_Guard :: struct {
	phase:    Account_Phase,
	origin:   Account_Origin,
	mixed:    bool,
	listener: Account_Listener,
	control:  bool,
	record:   Account_Record,
	pins:     Account_Pin_Class,
	lost:     bool,
	failed:   bool,
	slot:     Account_Slot,
	result:   Account_Result,
	effect:   Account_Effect,
	port:     u16,
}

Account_Entry :: enum u8 {refused, candidate, help, ordinary, client, quota, nonleading}
Account_Mount :: enum u8 {
	store, grant, writer, workers, settings, configuration, editor, ordinary_console, ordinary_auth, device, graphql, process_read,
}
Account_Mounts :: bit_set[Account_Mount; u16]
Account_Preflight :: enum u8 {refused, existing, absent, home_initially_absent}
Account_Election :: enum u8 {refused, acquired}
Account_Publish :: enum u8 {write_error, lock_error, commit}
Account_Announce :: enum u8 {write_error, sent}
Account_Pin :: enum u8 {
	control_directory, control_lock, control_socket, control_authority,
	state_directory, publication_lock, published_file, publication_live,
}
Account_Pin_Failures :: bit_set[Account_Pin; u8]
Account_Record_Observation :: enum u8 {unknown, missing, other, exact}
Account_Observer :: enum u8 {poll, control, route_lock, frame_lock, send_lock}
Account_Lock :: enum u8 {busy, checked}
Account_Head_Status :: enum u8 {invalid_head, too_many_headers, parsed}
Account_Head :: struct {
	status:        Account_Head_Status,
	method:        string,
	target:        string,
	headers:       []Header,
	announced:     u64,
	peer_loopback: bool,
	csrf:          string,
}
Account_Frame :: enum u8 {invalid_frame, complete_zero, complete_empty_chunked, body_too_large, surplus, timeout, interrupted}
Account_Send :: enum u8 {send_error, complete, partial, timeout}
Account_Unpublish :: enum u8 {lock_error, unlink_error, checked}

account_init :: proc() -> Account_Guard {
	return {result = .initialized}
}

@(private = "file")
account_note :: proc(g: ^Account_Guard, result: Account_Result, effect: Account_Effect = .none) -> Account_Result {
	g.result, g.effect = result, effect
	return result
}

account_parse :: proc(g: ^Account_Guard, entry: Account_Entry, raw_port: string = "", raw_origin: string = "") -> Account_Result {
	if g.phase != .cli {return .disabled}
	switch entry {
	case .candidate:
		port, ok := account_parse_port(raw_port)
		if ok && names_port(raw_origin, "http://localhost:", port) {
			g.phase, g.origin, g.port = .mount, .valid, port
			return account_note(g, .parsed)
		}
	case .ordinary, .client, .quota, .nonleading:
		g.phase = .outside
		return account_note(g, .handoff)
	case .help:
		g.phase = .done
		return account_note(g, .help)
	case .refused:
	}
	g.phase = .done
	return account_note(g, .exit_2)
}

account_mount :: proc(g: ^Account_Guard, conflicts: Account_Mounts) -> Account_Result {
	if g.phase != .mount {return .disabled}
	if conflicts != {} {
		g.phase = .done
		return account_note(g, .exit_2)
	}
	g.phase = .preflight
	return account_note(g, .mounted_public_only)
}

// The host supplies the outcome of read-only checks. An absent image still
// requires an existing, validated auth root.
account_preflight :: proc(g: ^Account_Guard, outcome: Account_Preflight) -> Account_Result {
	if g.phase != .preflight {return .disabled}
	switch outcome {
	case .existing, .absent, .home_initially_absent:
		g.phase = .bind
		return account_note(g, .checked, .read_only_preflight)
	case .refused:
		g.phase = .done
		return account_note(g, .exit_1)
	}
	return .disabled
}

@(private = "file")
account_enter_drain :: proc(g: ^Account_Guard) {
	g.phase, g.slot = .drain, .empty
}

@(private = "file")
account_startup_failure :: proc(g: ^Account_Guard) -> Account_Result {
	account_enter_drain(g)
	g.failed = true
	return account_note(g, .exit_1)
}

@(private = "file")
account_lose_authority :: proc(g: ^Account_Guard, result: Account_Result) -> Account_Result {
	g.failed = g.failed || g.phase != .live
	g.lost = true
	account_enter_drain(g)
	return account_note(g, result)
}

// Use exact for an observed nonblocking IPv4 127.0.0.1 socket; the guard
// compares its observed port. Conflict/listen_error mean no socket to close.
account_bind :: proc(g: ^Account_Guard, listener: Account_Listener, observed_port: u16 = 0) -> Account_Result {
	if g.phase != .bind {return .disabled}
	switch listener {
	case .none, .conflict, .listen_error:
		g.phase = .done
		return account_note(g, .exit_1)
	case .exact:
		if observed_port == g.port {
			g.phase, g.listener = .elect, .exact
			return account_note(g, .bound)
		}
		g.listener = .wrong_port
	case .wrong_port, .wrong_address, .wrong_family, .endpoint_error, .nonblocking_error:
		g.listener = listener
	}
	return account_startup_failure(g)
}

// A refused election includes any unwind of partially acquired control.
account_elect :: proc(g: ^Account_Guard, outcome: Account_Election) -> Account_Result {
	if g.phase != .elect {return .disabled}
	if outcome != .acquired {return account_startup_failure(g)}
	g.phase, g.control = .publish, true
	return account_note(g, .elected)
}

account_publish_allowed :: proc(g: Account_Guard) -> bool {
	return g.phase == .publish && g.pins == .match && g.record == .absent
}

// Check account_publish_allowed under the publication lock before writing.
// Report commit only after the record has been published and pinned.
account_publish :: proc(g: ^Account_Guard, outcome: Account_Publish) -> Account_Result {
	if g.phase != .publish {return .disabled}
	if g.pins != .match {return account_lose_authority(g, .exit_1)}
	if !account_publish_allowed(g^) || outcome != .commit {return account_startup_failure(g)}
	g.phase, g.record = .announce, .ours
	return account_note(g, .published)
}

@(private = "file")
account_current :: proc(g: Account_Guard) -> bool {
	return !g.lost && g.record == .ours && g.pins == .match
}

account_announce_allowed :: proc(g: Account_Guard) -> bool {
	return g.phase == .announce && account_current(g)
}

account_announce :: proc(g: ^Account_Guard, outcome: Account_Announce) -> Account_Result {
	if g.phase != .announce {return .disabled}
	if !account_announce_allowed(g^) {return account_lose_authority(g, .exit_1)}
	if outcome != .sent {return account_startup_failure(g)}
	g.phase = .live
	return account_note(g, .ready_numeric)
}

// Feed current name/identity observations before the guarded cut. An exact
// match means the original pinned identity and record. .unknown means no
// record comparison took place. Report failed authority checks via account_pins.
// These record changes never latch loss by themselves.
account_record_observed :: proc(g: ^Account_Guard, observed: Account_Record_Observation) -> Account_Result {
	switch g.phase {
	case .publish, .announce, .live, .drain, .close, .unpublish:
	case .cli, .outside, .mount, .preflight, .bind, .elect, .release, .done:
		return .disabled
	}
	switch observed {
	case .unknown:
	case .other:
		switch g.record {
		case .absent:
			if g.phase == .publish || g.phase == .drain || g.phase == .unpublish {
				g.record = .foreign_record
				return account_note(g, .changed)
			}
		case .ours, .replaced, .removed:
			g.record = .replaced
			return account_note(g, .changed)
		case .foreign_record:
		}
	case .missing:
		switch g.record {
		case .foreign_record:
			g.record = .absent
			return account_note(g, .changed)
		case .ours, .replaced, .removed:
			g.record = .removed
			return account_note(g, .changed)
		case .absent:
		}
	case .exact:
		if g.record == .replaced || g.record == .removed {
			g.record = .ours
			return account_note(g, .restored)
		}
	}
	return .disabled
}

account_pins :: proc(g: ^Account_Guard, failures: Account_Pin_Failures) -> Account_Result {
	switch g.phase {
	case .publish, .announce, .live, .drain, .close, .unpublish:
	case .cli, .outside, .mount, .preflight, .bind, .elect, .release, .done:
		return .disabled
	}
	cleanup: Account_Pin_Failures = {.state_directory, .publication_lock, .published_file}
	g.pins = .match
	if failures != {} {g.pins = .authority}
	if (failures & cleanup) != {} {g.pins = .cleanup_pin}
	return account_note(g, .changed)
}

@(private = "file")
account_framing :: proc(slot: Account_Slot) -> bool {
	return slot == .frame_health || slot == .frame_document
}

@(private = "file")
account_sending :: proc(slot: Account_Slot) -> bool {
	switch slot {
	case .send_health, .send_document, .continue_health, .continue_document: return true
	case .empty, .frame_health, .frame_document: return false
	}
	return false
}

// Report a busy try-lock at the actual request stage. Poll and private
// control may observe loss independently of the request slot.
account_observe :: proc(g: ^Account_Guard, observer: Account_Observer, lock: Account_Lock) -> Account_Result {
	if g.phase != .live {return .disabled}
	switch observer {
	case .poll, .control:
	case .route_lock:
		if g.slot != .empty {return .disabled}
	case .frame_lock:
		if !account_framing(g.slot) {return .disabled}
	case .send_lock:
		if !account_sending(g.slot) {return .disabled}
	}
	if g.pins != .match {return account_lose_authority(g, .authority_lost)}
	if lock == .busy {
		if observer == .frame_lock || observer == .send_lock {g.slot = .empty}
		return account_note(g, .busy)
	}
	if !account_current(g^) {return account_lose_authority(g, .authority_lost)}
	return account_note(g, .current)
}

@(private = "file")
account_head_refusal :: proc(refusal: Reject) -> Account_Result {
	switch refusal {
	case .None: return .disabled
	case .Not_Found: return .route_refused
	case .Invalid_Host: return .invalid_host
	case .Invalid_Path: return .invalid_path
	case .Invalid_Origin: return .invalid_origin
	case .Invalid_Csrf: return .invalid_csrf
	case .Invalid_Profile: return .invalid_profile
	case .Invalid_Bearer: return .invalid_bearer
	case .Media_Type: return .media_type
	case .Body_Too_Large: return .body_too_large
	case .Method_Not_Allowed: return .method_not_allowed
	}
	return .route_refused
}

// Closed A selector. The caller handles transport parsing before this cut
// and framing after it, with a zero-byte cap for either selected route. The
// head and scratch are borrowed for this call. No reply may begin here.
account_route :: proc(g: ^Account_Guard, head: Account_Head, document_mounted: bool, scratch: []u8) -> Account_Result {
	if g.phase != .live || g.slot != .empty {return .disabled}
	if !account_current(g^) {return account_lose_authority(g, .authority_lost)}
	switch head.status {
	case .invalid_head: return account_note(g, .invalid_head)
	case .too_many_headers: return account_note(g, .too_many_headers)
	case .parsed:
	}
	gate := Gate{port = g.port, peer_loopback = head.peer_loopback, csrf = head.csrf}
	admitted, reject := admit(gate, head.method, head.target, head.headers, head.announced, scratch)
	if reject != .None {return account_note(g, account_head_refusal(reject))}
	if admitted.action == .Health {
		g.slot = .frame_health
		return account_note(g, .selected_health)
	}
	if select_document(gate, admitted, head.method, head.target, head.headers, document_mounted) {
		g.slot = .frame_document
		return account_note(g, .selected_numeric_document)
	}
	return account_note(g, .route_refused)
}

account_frame :: proc(g: ^Account_Guard, frame: Account_Frame) -> Account_Result {
	if g.phase != .live || !account_framing(g.slot) {return .disabled}
	if !account_current(g^) {return account_lose_authority(g, .authority_lost)}
	switch frame {
	case .complete_zero, .complete_empty_chunked:
		g.slot = .send_health if g.slot == .frame_health else .send_document
		return account_note(g, .queued)
	case .invalid_frame: g.result = .invalid_frame
	case .body_too_large: g.result = .body_too_large
	case .surplus: g.result = .surplus
	case .timeout: g.result = .timeout
	case .interrupted: g.result = .interrupted
	}
	g.slot, g.effect = .empty, .none
	return g.result
}

// Sample on every attempted write, including continuations. The returned
// effect identifies which queued bytes may be sent under the current lock.
account_send_permission :: proc(g: Account_Guard) -> Account_Effect {
	if g.phase != .live || !account_current(g) {return .none}
	switch g.slot {
	case .send_health, .continue_health: return .health_bytes
	case .send_document, .continue_document: return .numeric_document_bytes
	case .empty, .frame_health, .frame_document: return .none
	}
	return .none
}

account_send :: proc(g: ^Account_Guard, outcome: Account_Send) -> Account_Result {
	if g.phase != .live || !account_sending(g.slot) {return .disabled}
	effect := account_send_permission(g^)
	if effect == .none {return account_lose_authority(g, .authority_lost)}
	g.slot = .empty
	switch outcome {
	case .complete: return account_note(g, .complete, effect)
	case .partial:
		g.slot = .continue_health if effect == .health_bytes else .continue_document
		return account_note(g, .partial, effect)
	case .timeout: return account_note(g, .timeout)
	case .send_error: return account_note(g, .send_error)
	}
	return .disabled
}

account_stop :: proc(g: ^Account_Guard) -> Account_Result {
	if g.phase != .announce && g.phase != .live {return .disabled}
	account_enter_drain(g)
	return account_note(g, .stopping)
}

account_drain :: proc(g: ^Account_Guard) -> Account_Result {
	if g.phase != .drain {return .disabled}
	g.phase = .close
	return account_note(g, .drained)
}

account_close_control :: proc(g: ^Account_Guard) -> Account_Result {
	if g.phase != .close {return .disabled}
	g.phase, g.control = .unpublish, false
	return account_note(g, .control_closed)
}

account_cleanup_lock_needed :: proc(g: Account_Guard) -> bool {
	return g.phase == .unpublish && (g.record == .ours || g.record == .replaced || g.record == .removed)
}

// Call only after locking and refreshing record identity and cleanup pins.
account_unlink_allowed :: proc(g: Account_Guard) -> bool {
	return g.phase == .unpublish && g.record == .ours && g.pins != .cleanup_pin
}

account_unpublish :: proc(g: ^Account_Guard, outcome: Account_Unpublish) -> Account_Result {
	if g.phase != .unpublish {return .disabled}
	owns_record := account_unlink_allowed(g^)
	failed := account_cleanup_lock_needed(g^) && (outcome == .lock_error || (owns_record && outcome == .unlink_error))
	g.phase = .release
	if failed {
		g.failed = true
		return account_note(g, .cleanup_error)
	}
	if owns_record {
		g.record = .absent
		return account_note(g, .removed_ours)
	}
	return account_note(g, .left_intact)
}

account_release :: proc(g: ^Account_Guard) -> Account_Result {
	if g.phase != .release {return .disabled}
	g.phase, g.listener = .done, .none
	return account_note(g, .exit_1 if g.failed else .exit_0)
}

account_terminal :: proc(g: ^Account_Guard) -> Account_Result {
	if g.phase != .outside && g.phase != .done {return .disabled}
	return account_note(g, g.result)
}
