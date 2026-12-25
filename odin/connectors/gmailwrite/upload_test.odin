#+test
#+build darwin
package connector_gmailwrite

import "core:mem"
import "core:strings"
import "core:testing"
import gmail "../gmail"
import transport "../transport"

@(test)
one_loss_then_done :: proc(t: ^testing.T) {
	u := Upload{total = 10, requests = 1}
	step: Upload_Step
	u, step = upload_next(u, {kind = .Lost})
	testing.expect_value(t, step, Upload_Step.Ask)
	testing.expect_value(t, u, Upload{total = 10, requests = 2, asking = true, unsure = true})
	u, step = upload_next(u, {kind = .Incomplete, have = 2})
	testing.expect_value(t, step, Upload_Step.Send)
	testing.expect_value(t, u, Upload{total = 10, offset = 2, requests = 3, unsure = true})
	u, step = upload_next(u, {kind = .Done})
	testing.expect_value(t, step, Upload_Step.Accepted)
	// A refusal after a lost answer does not show that nothing was sent, and an
	// answer outside the message is not believed.
	_, step = upload_next(u, {kind = .Refused})
	testing.expect_value(t, step, Upload_Step.Unknown)
	_, step = upload_next(u, {kind = .Incomplete, have = 1})
	testing.expect_value(t, step, Upload_Step.Unknown)
	_, step = upload_next(u, {kind = .Incomplete, have = 10})
	testing.expect_value(t, step, Upload_Step.Unknown)
}

@(test)
requests_end :: proc(t: ^testing.T) {
	lost := Upload{total = 10, requests = 1}
	step: Upload_Step
	for _ in 0 ..< 15 {
		lost, step = upload_next(lost, {kind = .Lost})
		testing.expect_value(t, step, Upload_Step.Ask)
	}
	testing.expect_value(t, lost.requests, 16)
	_, step = upload_next(lost, {kind = .Lost})
	testing.expect_value(t, step, Upload_Step.Unknown)

	unsent := Upload{total = 10, requests = 1}
	for _ in 0 ..< 15 {
		unsent, step = upload_next(unsent, {kind = .Unsent})
		testing.expect_value(t, step, Upload_Step.Send)
	}
	testing.expect_value(t, unsent.requests, 16)
	_, step = upload_next(unsent, {kind = .Unsent})
	testing.expect_value(t, step, Upload_Step.Refused)
}

// A cancel that arrives with a contradictory answer must not turn "unknown"
// into "cancelled, nothing sent".
@(test)
a_cancel_keeps_an_unknown_verdict :: proc(t: ^testing.T) {
	ends := [?]struct {
		from: Upload,
		have: int,
	} {
		// Every byte is acknowledged, yet there is no accepted answer.
		{Upload{total = 10, requests = 1}, 10},
		// The acknowledgement went backwards.
		{Upload{total = 10, offset = 5, requests = 2}, 2},
	}
	for e in ends {
		u, step := upload_next(e.from, {kind = .Incomplete, have = e.have})
		testing.expect_value(t, step, Upload_Step.Unknown)
		testing.expect(t, !u.unsure)
		cancels, _ := upload_cancel(u, step, false)
		testing.expect(t, !cancels)
	}
	// An accepted upload is reported as such.
	u, step := upload_next(Upload{total = 10, requests = 1}, {kind = .Done})
	cancels, _ := upload_cancel(u, step, false)
	testing.expect(t, !cancels)
	// An upload that would go on is cancelled, with what is known by then.
	u, step = upload_next(Upload{total = 10, requests = 1}, {kind = .Incomplete, have = 2})
	testing.expect_value(t, step, Upload_Step.Send)
	unknown: bool
	cancels, unknown = upload_cancel(u, step, false)
	testing.expect(t, cancels && !unknown)
	u, step = upload_next(Upload{total = 10, requests = 1}, {kind = .Lost})
	cancels, unknown = upload_cancel(u, step, false)
	testing.expect(t, cancels && unknown)
}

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
		resp, st, unknown := upload_session(&env, {asked = true, granted = true}, &opened, ADDRESS, transmute([]u8)message, true, wire_send, {procedure = copies_proc, data = &copies})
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
