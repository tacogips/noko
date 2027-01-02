package serviceclient

import "core:mem"
import "core:time"
import au "../authusers"
import cli "../cliargs"
import wa "../webauth"

// Live borrows a controller for the duration of the synchronous operation.
// Enter checks the generation and holds it stable until Leave. Neither is
// called while waiting on a socket or authenticator.
Live :: struct {
	data: rawptr,
	current, cancelled, enter: proc(rawptr) -> bool,
	leave: proc(rawptr),
	enter_cancel: proc(rawptr) -> bool,
}

@(private)
cancelled :: proc(l: Live) -> bool {
	return l.cancelled != nil && l.cancelled(l.data)
}

@(private)
live_ok :: proc(l: Live) -> bool {
	return !cancelled(l) && (l.current == nil || l.current(l.data))
}

@(private)
live_enter :: proc(l: Live) -> bool {
	if l.enter != nil {return l.enter(l.data)}
	return live_ok(l)
}

@(private)
live_leave :: proc(l: Live) {
	if l.leave != nil {l.leave(l.data)}
}

Entry :: struct {
	name: Name,
	selected: bool,
	port: u16,
	instance: Identifier,
	generation, run: u64,
}

Result :: struct {
	observed: bool,
	revision: u64,
	count: int,
	entries: [32]Entry,
	facts: Facts,
	profile, lock: File_ID,
	incarnation: [16]u8,
}

@(private)
entry_view :: proc(b: ^Binding, selected: Name) -> Entry {
	return {b.name, b.name != {} && b.name == selected, b.direct.port, b.direct.instance, b.direct.generation, b.direct.run}
}

@(private)
take_view :: proc(out: ^Result, p: ^Profile) {
	out.observed = true
	out.revision, out.profile, out.lock, out.incarnation = p.view.revision, p.id, p.lock_id, p.view.incarnation
}

@(private)
matches_view :: proc(out: ^Result, p: ^Profile) -> bool {
	return out.observed && out.revision == p.view.revision && out.profile == p.id && out.lock == p.lock_id && out.incarnation == p.view.incarnation
}

name_from_text :: proc(text: string) -> (name: Name, ok: bool) {
	if cli.remote_name_check(text) != .None {return {}, false}
	copy(name[:], text)
	return name, true
}

name_text_native :: proc(name: ^Name) -> string {return name_text(name)}

direct_from_fields :: proc(endpoint, instance, generation, reference, run: string) -> (Direct, Error) {
	return direct_args({"--endpoint", endpoint, "--instance", instance, "--generation", generation, "--ref", reference, "--run-id", run})
}

peer_fields :: proc(r: ^Request, auth, pid, auth_pid, user: string) -> bool {
	p, ok := decimal(pid, u64(max(i32)))
	a, auth_ok := decimal(auth_pid, u64(max(i32)))
	port := port_number(auth, "")
	if !ok || !auth_ok || !au.valid_name(user) || port == 0 || port == r.direct.port {return false}
	r.auth_port, r.pid, r.auth_pid, r.user = port, i32(p), i32(a), user
	return true
}

canonical_origin :: proc(origin: string) -> bool {
	if len(origin) > len(au.Origin{}.buf) {return false}
	parsed, ok := au.parse_origin(origin)
	return ok && au.origin_text(&parsed) == origin
}

@(private)
valid_direct :: proc(d: Direct) -> bool {
	d := d
	return d.port != 0 && d.generation != 0 && d.run != 0 &&
	       identifier(string(d.instance[:])) && identifier(string(d.reference[:]))
}

// Inspect and mutate the private selection index. Mutations use the revision
// and incarnation returned by a prior read. Use checks both peers before
// taking the writer, then checks the identical ticket under that writer.
native_remote :: proc(r: Request, origin: string, live: Live, out: ^Result, expected: ^Result = nil) -> Error {
	out^ = {}
	if !valid_path(r.profile) || r.verb == .Enroll {return .Usage}
	if r.verb == .Use || r.verb == .Show || r.verb == .Remove || r.verb == .Save || (r.verb == .Status && r.selector == .Named) {
		name := r.name
		canonical, ok := name_from_text(name_text(&name))
		if !ok || canonical != name {return .Usage}
	}
	if (r.verb == .Save || (r.verb == .Status && r.selector == .Direct)) && !valid_direct(r.direct) {return .Usage}
	pinned_choice := r.verb == .Use || r.verb == .Show || r.verb == .Remove || r.verb == .Save ||
	                 (r.verb == .Status && r.selector != .Direct)
	if pinned_choice && (expected == nil || !expected.observed) {return .Stale}
	if r.verb == .Use || r.verb == .Status {
		if !canonical_origin(origin) || !au.valid_name(r.user) {return .Usage}
		status_request := r
		status_request.verb = .Status
		if r.verb == .Use {status_request.selector = .Named}
		return read_status(status_request, out, origin, r.user, live, r.verb == .Use, expected)
	}
	if !live_ok(live) {return .Stale}
	p: Profile
	err := load_profile(&p, r.profile, false)
	if err == .None && !live_enter(live) {err = .Stale}
	if err == .None {
		if pinned_choice && (expected == nil || !matches_view(expected, &p)) {
			err = .Stale
		} else {
			err = recover_pending(&p)
			if err == .None {err = manage(&p, r, out)}
			if err == .None {take_view(out, &p)}
		}
		live_leave(live)
	}
	return close_profile(&p, err)
}

Enrollment :: enum {Device, Passkey}
Cleanup :: enum {None, Confirmed, Unknown}
Enroll_Result :: struct {
	error: Error,
	cleanup: Cleanup,
	result: Result,
}

// The broker copies the original signed bytes and never exposes them to a
// scene, action or data snapshot. Outputs are caller-owned and wiped on exit.
Assertion :: struct {
	id: [au.MAX_CREDENTIAL_ID_BYTES]u8,
	client: [wa.MAX_CLIENT_DATA_BYTES]u8,
	authenticator: [wa.MAX_AUTHENTICATOR_BYTES]u8,
	signature: [wa.MAX_SIGNATURE_BYTES]u8,
	handle: [size_of(au.Id)]u8,
	id_n, client_n, authenticator_n, signature_n, handle_n: int,
}

Passkey_Request :: struct {
	origin: au.Origin,
	challenge: [wa.CHALLENGE_BYTES]u8,
	deadline: time.Tick,
}

Enrollment_IO :: struct {
	data: rawptr,
	device: proc(rawptr, [8]u8, time.Tick),
	assertion: proc(rawptr, ^Passkey_Request, ^Assertion) -> Error,
}

@(private)
bound_human_status :: proc(w: ^Wire, g: ^Read_Guard, origin: string, verified: ^bool = nil) -> Error {
	if origin == "" {return human_status(w, g)}
	h := &g.credentials.human
	return exact_status(w, g, origin, string(h.token[:]), human_user(h), verified)
}

native_enroll :: proc(r: Request, origin: string, method: Enrollment, live: Live, hooks: Enrollment_IO) -> Enroll_Result {
	if r.verb != .Enroll || !valid_path(r.profile) || !valid_direct(r.direct) || !canonical_origin(origin) ||
	   r.pid <= 0 || r.auth_pid <= 0 || r.auth_port == 0 || r.auth_port == r.direct.port ||
	   !au.valid_name(r.user) {return {error = .Usage}}
	if method == .Passkey && hooks.assertion == nil {return {error = .Unavailable}}
	if !live_ok(live) {return {error = .Stale}}
	credentials: Credentials
	wire: Wire
	defer {
		mem.zero_explicit(&credentials, size_of(credentials))
		mem.zero_explicit(&wire, size_of(wire))
	}
	p: Profile
	err := load_profile(&p, r.profile, true)
	t: Ticket
	if err == .None && !live_enter(live) {err = .Stale}
	if err == .None {
		err = recover_pending(&p)
		if err == .None {t, err = prepare_enroll(&p, r, &credentials.delivery)}
		live_leave(live)
	}
	err = close_profile(&p, err)
	if err != .None {return {error = err}}
	g := Read_Guard{request = r, ticket = t, credentials = &credentials, live = live}
	err = exact_status(&wire, &g, origin, "", "")
	if err != .None {return {error = err}}
	issued: Enroll_Result
	switch method {
	case .Device: issued = collect_device(&wire, &g, origin, hooks)
	case .Passkey: issued = collect_passkey(&wire, &g, origin, hooks)
	}
	if issued.error != .None {return issued}
	cleanup := Cleanup.Unknown
	if human_user(&credentials.human) != r.user {
		cleanup = discard_session(&wire, &g, origin)
		return {error = .Denied, cleanup = cleanup}
	}
	verified: bool
	err = bound_human_status(&wire, &g, origin, &verified)
	if err != .None {
		if verified {cleanup = discard_session(&wire, &g, origin)}
		return {error = err, cleanup = cleanup}
	}
	facts, managed_err := managed_status(&wire, &g)
	if managed_err != .None {
		return {error = managed_err, cleanup = discard_session(&wire, &g, origin)}
	}
	verified = false
	err = bound_human_status(&wire, &g, origin, &verified)
	if err != .None {
		if verified {cleanup = discard_session(&wire, &g, origin)}
		return {error = err, cleanup = cleanup}
	}
	err = load_profile(&p, r.profile, false)
	result: Result
	began: bool
	if err == .None && !live_enter(live) {err = .Stale}
	if err == .None {
		// From this call onward a failure could leave a pending publication.
		err = install_enrollment(&p, &g, &began)
		if err == .None {
			result = {count = 1, facts = facts}
			result.entries[0] = entry_view(&p.view.bindings[p.view.count-1], p.view.selected)
			take_view(&result, &p)
		}
		live_leave(live)
	}
	err = close_profile(&p, err)
	if err != .None {
		if !began {cleanup = discard_session(&wire, &g, origin)}
		return {error = err, cleanup = cleanup}
	}
	return {error = .None, result = result}
}
