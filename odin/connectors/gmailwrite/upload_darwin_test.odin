#+test
#+build darwin
package connector_gmailwrite

// The session address of an upload. The pure upload decisions are tested on
// every platform in upload_test.odin.

import "core:mem"
import "core:strings"
import "core:testing"
import gmail "../gmail"
import transport "../transport"

// What the pieces of a session saw, and how the next one is answered.
@(private = "file")
Wire :: struct {
	answer:        Outcome,
	cancel:        bool, // the cancel arrives while the piece is out
	sends:         int,
	url:           string, // temporary memory
	body:          []u8, // borrowed from the message of the test
	verb:          Verb,
	right_headers: bool,
}

@(private = "file")
wire_send :: proc(env: ^gmail.Env, permit: Permit, c: Call) -> (resp: transport.Response, o: Outcome, st: gmail.Status, unsent: bool) {
	w := (^Wire)(env.user)
	w.sends += 1
	w.url = strings.clone(c.url, context.temp_allocator) or_else ""
	w.body, w.verb = c.body, c.verb
	w.right_headers = len(c.headers) == 2 && c.headers[0] == Field{"Content-Type", "message/rfc822"} &&
	                  c.headers[1] == Field{"Content-Range", "bytes 0-4/5"}
	if w.cancel {transport.cancel(env.cancel)}
	switch w.answer {
	case .Accepted: return {}, .Accepted, .Ok, false
	case .Refused:
		env.http = 400
		return {}, .Refused, .Http, false
	case .Unknown:
	}
	return {}, .Unknown, .Transport, false
}

// The allocator of the session address: what it gave, and whether what came back was zero.
@(private = "file")
Copies :: struct {
	backing:       mem.Allocator,
	refuse:        bool,
	made:          int,
	freed, zeroed: int,
}

@(private = "file")
copies_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Copies)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if c.refuse {return nil, .Out_Of_Memory}
		c.made += 1
	case .Free:
		c.freed += 1
		zero := old_size > 0
		for b in ([^]u8)(old_memory)[:old_size] {zero &&= b == 0}
		if zero {c.zeroed += 1}
	}
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
the_session_address_is_wiped_when_released :: proc(t: ^testing.T) {
	ADDRESS :: LOCATION_PREFIX + "messages/send?uploadType=resumable&upload_id=canary-session"
	message := "abcde"
	rows := [?]struct {
		name:           string,
		answer:         Outcome,
		before, during: bool, // when the cancel arrives
		refuse:         bool, // no memory for the copy
		status:         gmail.Status,
		unknown:        bool,
		sends:          int,
	} {
		{name = "accepted", answer = .Accepted, status = .Ok, sends = 1},
		{name = "refused", answer = .Refused, status = .Http, sends = 1},
		{name = "cancelled before the piece", answer = .Accepted, before = true, status = .Cancelled, sends = 0},
		{name = "cancelled with the piece out", answer = .Unknown, during = true, status = .Cancelled, unknown = true, sends = 1},
		{name = "no memory", answer = .Accepted, refuse = true, status = .Storage, sends = 0},
	}
	for row in rows {
		cancel: transport.Cancel
		if row.before {transport.cancel(&cancel)}
		wire := Wire{answer = row.answer, cancel = row.during}
		env := gmail.Env{user = &wire, cancel = &cancel}
		copies := Copies{backing = context.allocator, refuse = row.refuse}
		opened: transport.Response
		budget := Upload_Budget{total = len(message)}
		resp, st, unknown := upload_session(&env, {asked = true, granted = true}, &opened, ADDRESS, transmute([]u8)message, true, &budget, wire_send, {procedure = copies_proc, data = &copies})
		transport.response_destroy(&resp)
		testing.expectf(t, st == row.status && unknown == row.unknown, "%s: %v %v", row.name, st, unknown)
		testing.expectf(t, wire.sends == row.sends, "%s: %d sends", row.name, wire.sends)
		made := row.refuse ? 0 : 1
		testing.expectf(t, copies.made == made && copies.freed == made && copies.zeroed == made, "%s: %d made, %d freed, %d zero", row.name, copies.made, copies.freed, copies.zeroed)
		if row.sends > 0 {
			testing.expectf(t, wire.url == ADDRESS, "%s: another address", row.name)
			testing.expectf(t, wire.verb == .Put && wire.right_headers && string(wire.body) == message, "%s: other bytes", row.name)
		}
	}
}

// What a scripted wire answers to one request of a session.
@(private = "file")
Scripted :: struct {
	http, status: int, // the status Gmail stated, and that of the response: 0 when it was not read to its end
	outcome:      Outcome,
	pst:          gmail.Status,
}

@(private = "file")
Script :: struct {
	answers:    []Scripted,
	address:    string, // the expected address literal
	want_body:  []string,
	want_range: []string,
	sends:      int,
	lengths:    [4]int,
	ranges:     [4]string, // temporary memory
	matches:    [4]bool,
}

@(private = "file")
script_send :: proc(env: ^gmail.Env, permit: Permit, c: Call) -> (resp: transport.Response, o: Outcome, st: gmail.Status, unsent: bool) {
	s := (^Script)(env.user)
	i := s.sends
	s.sends += 1
	if i >= len(s.answers) || i >= len(s.lengths) {return {}, .Refused, .Http, false}
	a := s.answers[i]
	s.lengths[i] = len(c.body)
	if len(c.headers) == 2 && i < len(s.want_body) && i < len(s.want_range) {
		s.ranges[i] = strings.clone(c.headers[1].value, context.temp_allocator) or_else ""
		s.matches[i] = string(c.body) == s.want_body[i] && c.url == s.address &&
		               c.verb == .Put && c.upload && c.sending && c.mime == len(s.want_body[i]) &&
		               c.headers[0] == Field{"Content-Type", "message/rfc822"} &&
		               c.headers[1] == Field{"Content-Range", s.want_range[i]}
	}
	env.http = a.http
	resp.status = a.status
	return resp, a.outcome, a.pst, false
}

// A 308 that was not read to its end does not say that Gmail holds nothing: the
// session asks instead of sending again, and a refusal then leaves the mail in
// doubt. The same 308 read whole, without a Range, is followed by the data.
@(test)
an_unread_308_is_a_lost_answer :: proc(t: ^testing.T) {
	ADDRESS :: LOCATION_PREFIX + "messages/send?uploadType=resumable&upload_id=canary-session"
	MESSAGE :: string("abcde")
	DATA :: "bytes 0-4/5"
	QUESTION :: "bytes */5"
	bad_request := Scripted{http = 400, status = 400, outcome = .Refused, pst = .Http}
	timeout := Scripted{outcome = outcome_of(.Timeout, 0, .Unknown), pst = .Timeout}
	io_loss := Scripted{outcome = outcome_of(.Io, 0, .Unknown), pst = .Transport}
	unavailable := Scripted{http = 503, status = 503, outcome = outcome_of(.None, 503, .Answered), pst = .Http}
	missing := Scripted{http = 404, status = 404, outcome = outcome_of(.None, 404, .Answered), pst = .Http}
	accepted := Scripted{http = 200, status = 200, outcome = outcome_of(.None, 200, .Answered), pst = .Ok}
	rows := [?]struct {
		name:         string,
		answers:      []Scripted,
		body, range:  []string,
		st:           gmail.Status,
		unknown:      bool,
		http, status: int,
	}{
		{"unread 308", {{http = 308, status = 0, outcome = .Refused, pst = .Http}, bad_request},
		 {MESSAGE, ""}, {DATA, QUESTION}, .Http, true, 400, 0},
		{"complete 308 without Range", {{http = 308, status = 308, outcome = .Refused, pst = .Http}, bad_request},
		 {MESSAGE, MESSAGE}, {DATA, DATA}, .Http, false, 400, 0},
		{"timeout then HTTP question loss", {timeout, unavailable, missing},
		 {MESSAGE, "", ""}, {DATA, QUESTION, QUESTION}, .Http, true, 404, 0},
		{"timeout then I/O question loss", {timeout, io_loss, missing},
		 {MESSAGE, "", ""}, {DATA, QUESTION, QUESTION}, .Http, true, 404, 0},
		{"HTTP data loss then accepted question", {unavailable, accepted},
		 {MESSAGE, ""}, {DATA, QUESTION}, .Ok, false, 200, 200},
	}
	for row in rows {
		script := Script{answers = row.answers, address = ADDRESS, want_body = row.body, want_range = row.range}
		n := len(row.body)
		if !testing.expectf(t, n == len(row.answers) && n == len(row.range) && n <= len(script.lengths),
		                   "%s: invalid script length", row.name) {continue}
		// lifetime: upload_session calls script_send synchronously while script and its rows are live.
		env := gmail.Env{user = &script}
		budget := Upload_Budget{total = len(MESSAGE)}
		opened: transport.Response
		resp, st, unknown := upload_session(&env, {asked = true, granted = true}, &opened, ADDRESS, transmute([]u8)MESSAGE, true, &budget, script_send, context.allocator)
		testing.expectf(t, resp.status == row.status && len(resp.body) == 0 && resp.count == 0,
		                "%s: response status %d", row.name, resp.status)
		transport.response_destroy(&resp)
		testing.expectf(t, st == row.st && unknown == row.unknown, "%s: %v %v", row.name, st, unknown)
		testing.expectf(t, env.http == row.http, "%s: HTTP %d", row.name, env.http)
		testing.expectf(t, script.sends == n, "%s: %d sends", row.name, script.sends)
		for i in 0 ..< n {
			testing.expectf(t, script.matches[i] && script.lengths[i] == len(row.body[i]) &&
			                 script.ranges[i] == row.range[i], "%s: request %d differs", row.name, i + 1)
		}
	}
}

// A spent budget ends the session before a request leaves, certain unless an
// answer was lost before.
@(test)
a_spent_budget_sends_nothing :: proc(t: ^testing.T) {
	ADDRESS :: LOCATION_PREFIX + "messages/send?uploadType=resumable&upload_id=canary-session"
	message := "abcde"
	script: Script
	env := gmail.Env{user = &script}
	budget := Upload_Budget{requests = MAX_UPLOAD_REQUESTS, total = len(message)}
	opened: transport.Response
	resp, st, unknown := upload_session(&env, {asked = true, granted = true}, &opened, ADDRESS, transmute([]u8)message, true, &budget, script_send, context.allocator)
	transport.response_destroy(&resp)
	testing.expect_value(t, st, gmail.Status.Transport)
	testing.expect(t, !unknown)
	testing.expect_value(t, script.sends, 0)
}
