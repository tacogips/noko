package serviceclient

import "core:mem"
import "core:strings"
import "core:time"
import lw "../localweb"
import wa "../webauth"

@(private)
exact_status :: proc(w: ^Wire, g: ^Read_Guard, origin, token, user: string, verified: ^bool = nil) -> Error {
	reply, err := account_exchange(w, g, .Status, "", token, "")
	defer mem.zero_explicit(&w.reply, size_of(w.reply))
	if err != .None {return err}
	return .None if reply.status == 200 && reply.cookies == 0 && decode_account_status(reply.body, origin, user, verified) else .Denied
}

@(private)
discard_session :: proc(w: ^Wire, g: ^Read_Guard, origin: string) -> Cleanup {
	if exact_status(w, g, origin, "", "") != .None {return .Unknown}
	h := &g.credentials.human
	reply, err := account_exchange(w, g, .Logout, origin, string(h.token[:]), "{}")
	defer mem.zero_explicit(&w.reply, size_of(w.reply))
	if err != .None || reply.status != 200 || reply.cookies != 1 ||
	   !status_object(reply.body, "signed-out") || !cookie_exact(reply.cookie, "", origin, true) {return .Unknown}
	return .Confirmed
}

@(private)
device_body :: proc(buf: []u8, d: ^Device_Challenge) -> string {
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, `{"deviceID":"`)
	strings.write_string(&b, string(d.id[:]))
	strings.write_string(&b, `","deviceSecret":"`)
	strings.write_string(&b, string(d.secret[:]))
	strings.write_string(&b, `"}`)
	return strings.to_string(b)
}

@(private)
cancel_device :: proc(w: ^Wire, g: ^Read_Guard, body: string, deadline: time.Tick) {
	// An explicit cancellation disables installation, but still needs the
	// original sender's profile, peer and delivery guards.
	cleanup := g^
	cleanup.live.cancelled = nil
	if cleanup.live.enter_cancel != nil {cleanup.live.enter = cleanup.live.enter_cancel}
	if live_ok(cleanup.live) {
		_, _ = account_exchange(w, &cleanup, .Cancel, "", "", body, deadline)
	}
}

@(private)
collect_device :: proc(w: ^Wire, g: ^Read_Guard, origin: string, hooks: Enrollment_IO) -> Enroll_Result {
	deadline := time.tick_add(time.tick_now(), 300 * time.Second)
	started, err := account_exchange(w, g, .Start, "", "", "{}", deadline)
	if err != .None {return {error = err}}
	challenge: Device_Challenge
	defer mem.zero_explicit(&challenge, size_of(challenge))
	ready := started.status == 200 && started.cookies == 0 && decode_device_start(started.body, g.request.auth_port, &challenge)
	mem.zero_explicit(&w.reply, size_of(w.reply))
	if !ready {return {error = .Denied}}
	if hooks.device != nil {hooks.device(hooks.data, challenge.code, deadline)}
	buf: [128]u8
	defer mem.zero_explicit(&buf, size_of(buf))
	body := device_body(buf[:], &challenge)
	next := time.tick_add(time.tick_now(), 5 * time.Second)
	for {
		if !live_ok(g.live) {
			cancel_device(w, g, body, deadline)
			return {error = .Stale}
		}
		now := time.tick_now()
		if time.tick_diff(now, deadline) >= 0 {return {error = .Denied}}
		wait := min(time.tick_diff(next, now), time.tick_diff(deadline, now))
		if wait > 0 {
			time.sleep(min(wait, 50 * time.Millisecond))
			continue
		}
		reply, fault := account_exchange(w, g, .Poll, "", "", body, deadline)
		if !live_ok(g.live) {
			pending := fault == .None && reply.status == 200 && reply.cookies == 0 && status_object(reply.body, "pending")
			if pending || !reply.attempted {cancel_device(w, g, body, deadline)}
			return {error = .Stale, cleanup = .Unknown if reply.attempted && !pending else .None}
		}
		if fault != .None {return {error = fault, cleanup = .Unknown if reply.attempted else .None}}
		if reply.cookies == 0 && ((reply.status == 410 && account_refusal(reply.body, "expired")) ||
		   (reply.status == 401 && account_refusal(reply.body, "unauthorized"))) {return {error = .Denied}}
		if reply.status == 200 && reply.cookies == 0 && status_object(reply.body, "pending") {
			mem.zero_explicit(&w.reply, size_of(w.reply))
			next = time.tick_add(time.tick_now(), 5 * time.Second)
			continue
		}
		issued := decode_issued(reply, origin, false, &g.credentials.human)
		mem.zero_explicit(&w.reply, size_of(w.reply))
		if !issued {return {error = .Denied, cleanup = .Unknown}}
		return {error = .None}
	}
}

@(private)
assertion_lengths :: proc(a: ^Assertion) -> bool {
	return a.id_n > 0 && a.id_n <= len(a.id) &&
	       a.client_n > 0 && a.client_n <= len(a.client) &&
	       a.authenticator_n >= 37 && a.authenticator_n <= len(a.authenticator) &&
	       a.signature_n > 0 && a.signature_n <= len(a.signature) &&
	       a.handle_n == len(a.handle)
}

@(private)
assertion_body :: proc(buf: []u8, ceremony: string, a: ^Assertion) -> (string, bool) {
	if !token_valid(ceremony) || !assertion_lengths(a) {return "", false}
	prefixes := [?]string {
		`{"ceremonyID":"`, `","credential":{"type":"public-key","id":"`, `","rawId":"`,
		`","response":{"clientDataJSON":"`, `","authenticatorData":"`, `","signature":"`, `","userHandle":"`,
	}
	tail :: `"}}}`
	parts := [?][]u8 {
		transmute([]u8)ceremony, a.id[:a.id_n], a.id[:a.id_n], a.client[:a.client_n],
		a.authenticator[:a.authenticator_n], a.signature[:a.signature_n], a.handle[:a.handle_n],
	}
	total := len(tail)
	for prefix, i in prefixes {
		n := len(parts[i]) if i == 0 else wa.base64url_length(len(parts[i]))
		if len(prefix) + n > min(len(buf), lw.AUTH_BODY_MAX) - total {return "", false}
		total += len(prefix) + n
	}
	at := 0
	for prefix, i in prefixes {
		at += copy(buf[at:], prefix)
		if i == 0 {
			at += copy(buf[at:], ceremony)
		} else {
			encoded, ok := wa.base64url_encode(buf[at:], parts[i])
			if !ok {return "", false}
			at += len(encoded)
		}
	}
	at += copy(buf[at:], tail)
	return string(buf[:at]), true
}

@(private)
collect_passkey :: proc(w: ^Wire, g: ^Read_Guard, origin: string, hooks: Enrollment_IO) -> Enroll_Result {
	since := time.tick_now()
	options, err := account_exchange(w, g, .Options, origin, "", "{}")
	if err != .None {return {error = err}}
	request: Passkey_Request
	ceremony: [43]u8
	assertion: Assertion
	defer {
		mem.zero_explicit(&request, size_of(request))
		mem.zero_explicit(&ceremony, size_of(ceremony))
		mem.zero_explicit(&assertion, size_of(assertion))
	}
	ready := options.status == 200 && options.cookies == 0 && decode_options(options.body, origin, since, &request, &ceremony)
	mem.zero_explicit(&w.reply, size_of(w.reply))
	if !ready {return {error = .Denied}}
	err = hooks.assertion(hooks.data, &request, &assertion)
	if err != .None {return {error = err}}
	if !assertion_lengths(&assertion) || !live_ok(g.live) || time.tick_diff(time.tick_now(), request.deadline) >= 0 {
		return {error = .Denied}
	}
	// Strict JSON parsing uses only owned, bounded scratch and the same
	// client-data rules as the consuming verifier.
	scratch, alloc := make([]u8, 512 * 1024)
	if alloc != nil {return {error = .Unavailable}}
	defer {
		mem.zero_explicit(raw_data(scratch), len(scratch))
		delete(scratch)
	}
	arena: mem.Arena
	mem.arena_init(&arena, scratch[:])
	input := wa.Assertion_Input{
		client_data_json = assertion.client[:assertion.client_n],
		origin = origin,
		challenge = request.challenge,
	}
	defer mem.zero_explicit(&input, size_of(input))
	if wa.assertion_client_data(input, mem.arena_allocator(&arena)) != .None {return {error = .Denied}}
	buf: [lw.AUTH_BODY_MAX]u8
	defer mem.zero_explicit(&buf, size_of(buf))
	body, fits := assertion_body(buf[:], string(ceremony[:]), &assertion)
	if !fits {return {error = .Usage}}
	reply, finish_err := account_exchange(w, g, .Finish, origin, "", body, request.deadline)
	defer mem.zero_explicit(&w.reply, size_of(w.reply))
	if finish_err != .None {return {error = finish_err, cleanup = .Unknown if reply.attempted else .None}}
	if reply.status != 200 {
		known := reply.cookies == 0 &&
		         ((reply.status == 400 && account_refusal(reply.body, "invalid_request")) ||
		          (reply.status == 401 && account_refusal(reply.body, "unauthorized")) ||
		          (reply.status == 410 && account_refusal(reply.body, "expired")) ||
		          (reply.status == 429 && account_refusal(reply.body, "capacity")))
		return {error = .Denied, cleanup = .None if known else .Unknown}
	}
	if !decode_issued(reply, origin, true, &g.credentials.human) {return {error = .Denied, cleanup = .Unknown}}
	return {error = .None}
}
