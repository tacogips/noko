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
}

@(private = "file")
Script :: struct {
	answers: []Scripted,
	sends:   int,
	lengths: [4]int,
	ranges:  [4]string, // temporary memory
}

@(private = "file")
script_send :: proc(env: ^gmail.Env, permit: Permit, c: Call) -> (resp: transport.Response, o: Outcome, st: gmail.Status, unsent: bool) {
	s := (^Script)(env.user)
	if s.sends >= len(s.answers) {return {}, .Refused, .Http, false}
	a := s.answers[s.sends]
	s.lengths[s.sends] = len(c.body)
	s.ranges[s.sends] = strings.clone(c.headers[1].value, context.temp_allocator) or_else ""
	s.sends += 1
	env.http = a.http
	resp.status = a.status
	return resp, a.outcome, .Http, false
}

// A 308 that was not read to its end does not say that Gmail holds nothing: the
// session asks instead of sending again, and a refusal then leaves the mail in
// doubt. The same 308 read whole, without a Range, is followed by the data.
@(test)
an_unread_308_is_a_lost_answer :: proc(t: ^testing.T) {
	ADDRESS :: LOCATION_PREFIX + "messages/send?uploadType=resumable&upload_id=canary-session"
	message := "abcde"
	refusal := Scripted{http = 400, status = 400, outcome = .Refused}
	for row in ([]struct {
		status, second: int, // of the first response, and the bytes the second request carries
		range:          string,
		unknown:        bool,
	}{{0, 0, "bytes */5", true}, {308, 5, "bytes 0-4/5", false}}) {
		answers := []Scripted{{http = 308, status = row.status, outcome = .Refused}, refusal}
		script := Script{answers = answers}
		env := gmail.Env{user = &script}
		budget := Upload_Budget{total = len(message)}
		opened: transport.Response
		resp, st, unknown := upload_session(&env, {asked = true, granted = true}, &opened, ADDRESS, transmute([]u8)message, true, &budget, script_send, context.allocator)
		transport.response_destroy(&resp)
		testing.expect_value(t, st, gmail.Status.Http)
		testing.expect_value(t, unknown, row.unknown)
		testing.expect_value(t, script.sends, 2)
		testing.expect_value(t, script.lengths[1], row.second)
		testing.expect_value(t, script.ranges[1], row.range)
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
