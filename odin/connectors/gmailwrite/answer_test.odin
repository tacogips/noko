#+test
package connector_gmailwrite

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import gmail "../gmail"
import transport "../transport"

@(test)
outcomes :: proc(t: ^testing.T) {
	Case :: struct {
		code:   transport.Code,
		status: int,
		d:      transport.Delivery,
		want:   Outcome,
	}
	cases := [?]Case {
		{.Connect, 0, .Not_Sent, .Refused},
		{.Cancelled, 0, .Not_Sent, .Refused},
		{.Io, 0, .Unknown, .Unknown},
		// A successful exchange carries no delivery.
		{.None, 200, .Not_Sent, .Accepted},
		{.None, 204, .Not_Sent, .Accepted},
		{.Io, 200, .Answered, .Accepted},
		{.None, 500, .Not_Sent, .Unknown},
		{.None, 503, .Not_Sent, .Unknown},
		{.Io, 502, .Answered, .Unknown},
		{.None, 308, .Not_Sent, .Refused},
		{.None, 401, .Not_Sent, .Refused},
		{.None, 429, .Not_Sent, .Refused},
	}
	for c in cases {
		testing.expectf(t, outcome_of(c.code, c.status, c.d) == c.want, "%v %d %v", c.code, c.status, c.d)
	}
}

@(private = "file")
Route :: enum {
	Drafts,
	Draft,
	Changed,
	Sent,
}

@(private = "file")
project :: proc(route: Route, body: string, out: ^strings.Builder) -> gmail.Status {
	bytes := transmute([]u8)body
	switch route {
	case .Drafts:  return project_drafts(bytes, 25, out)
	case .Draft:   return project_draft(bytes, "r1", out)
	case .Changed: return project_change(bytes, true, out)
	case .Sent:    return project_change(bytes, false, out)
	}
	return .Missing
}

// Refuses one growth of the id set: the at-th request that gmail.add_id makes
// through this allocator.
@(private = "file")
Set_Refusal :: struct {
	backing:  mem.Allocator,
	at, seen: int,
}

@(private = "file")
set_refusal_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Set_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if loc.procedure == "add_id" {
			f.seen += 1
			if f.seen - 1 == f.at {return nil, .Out_Of_Memory}
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A set of draft ids that cannot grow is Storage with nothing written, with
// unique ids and with the first one repeated at the end.
@(private = "file")
check_draft_id_set :: proc(t: ^testing.T) {
	for repeat in ([]bool{false, true}) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"drafts":[`)
		for i in 0 ..< (21 if repeat else 20) {
			if i > 0 {strings.write_byte(&b, ',')}
			fmt.sbprintf(&b, `{{"id":"r%d"}}`, i % 20)
		}
		strings.write_string(&b, "]}")
		body := transmute([]u8)strings.to_string(b)
		refused := 0
		for at in 0 ..< 16 {
			out := strings.builder_make(context.temp_allocator)
			f := Set_Refusal{backing = context.temp_allocator, at = at}
			st: gmail.Status
			{
				context.temp_allocator = {set_refusal_proc, &f}
				st = project_drafts(body, 25, &out)
			}
			if f.seen <= at {
				testing.expectf(t, st == (repeat ? gmail.Status.Bad_Response : gmail.Status.Ok), "%v: %v", repeat, st)
				break
			}
			refused += 1
			testing.expectf(t, st == .Storage && strings.builder_len(out) == 0, "%v growth %d: %v", repeat, at, st)
		}
		testing.expectf(t, refused >= 2, "%v: %d growths were refused", repeat, refused)
	}
}

@(test)
answers_are_projected :: proc(t: ^testing.T) {
	check_draft_id_set(t)
	Case :: struct {
		route:      Route,
		body, want: string,
	}
	listed := `{"drafts":[{"id":"r1","message":{"id":"m1","threadId":"t1"}}],"nextPageToken":"n","resultSizeEstimate":1}`
	cases := [?]Case {
		{.Drafts, listed, listed},
		{.Drafts, `{}`, `{"drafts":[]}`},
		{
			.Draft,
			`{"id":"r1","message":{"id":"m1","threadId":"t1","labelIds":["DRAFT"],"snippet":"s","historyId":"3",` +
			`"payload":{"headers":[{"name":"X-Other","value":"no"},{"name":"subject","value":"S"},{"name":"To","value":"a@b"}]}}}`,
			`{"id":"r1","message":{"id":"m1","threadId":"t1","labelIds":["DRAFT"],"snippet":"s",` +
			`"payload":{"headers":[{"name":"subject","value":"S"},{"name":"To","value":"a@b"}]}}}`,
		},
		{.Draft, `{"id":"r1"}`, `{"id":"r1"}`},
		{.Changed, `{"id":"r1","message":{"id":"m1","threadId":"t1","labelIds":["DRAFT"]}}`, `{"id":"r1","message":{"id":"m1","threadId":"t1","labelIds":["DRAFT"]}}`},
		{.Changed, `{"id":"r1"}`, `{"id":"r1"}`},
		{.Sent, `{"id":"m1","threadId":"t1","labelIds":["SENT"],"snippet":"no","extra":1}`, `{"id":"m1","threadId":"t1","labelIds":["SENT"]}`},
		{.Sent, `{"id":"m1"}`, `{"id":"m1"}`},
	}
	for c in cases {
		out := strings.builder_make(context.temp_allocator)
		st := project(c.route, c.body, &out)
		testing.expectf(t, st == .Ok, "%s: %v", c.body, st)
		testing.expect_value(t, strings.to_string(out), c.want)
	}
	// A page token that could not be given back as --after is a bad response.
	for body in ([]string{`{"nextPageToken":""}`, `{"nextPageToken":"a\nb"}`, `{"nextPageToken":"a` + "\\" + `u007fb"}`, `{"nextPageToken":"a` + "\\" + `u0000b"}`, `{"nextPageToken":7}`}) {
		out := strings.builder_make(context.temp_allocator)
		testing.expectf(t, project(.Drafts, body, &out) == .Bad_Response && strings.builder_len(out) == 0, "%s", body)
	}
	over := strings.concatenate({`{"nextPageToken":"`, strings.repeat("a", gmail.MAX_TEXT + 1, context.temp_allocator), `"}`}, context.temp_allocator)
	refused := strings.builder_make(context.temp_allocator)
	testing.expect_value(t, project(.Drafts, over, &refused), gmail.Status.Bad_Response)
	// An update is answered for the draft that it named, or not at all.
	for body, row in ([]string{`{"id":"d1"}`, `{"id":"r1"}`, `{"message":{"id":"m1"}}`}) {
		out := strings.builder_make(context.temp_allocator)
		st := project_change(transmute([]u8)body, true, &out, "d1")
		testing.expectf(t, st == (row == 0 ? gmail.Status.Ok : gmail.Status.Bad_Response), "%s: %v", body, st)
		testing.expect_value(t, strings.to_string(out), row == 0 ? `{"id":"d1"}` : "")
	}
}

@(test)
bad_answers_are_refused :: proc(t: ^testing.T) {
	Case :: struct {
		route: Route,
		body:  string,
	}
	cases := [?]Case {
		{.Draft, `{"id":"r2"}`},
		{.Draft, `{"id":"r1","id":"r1"}`},
		{.Draft, `{"id":"r1","message":{"id":"m1","labelIds":["a/b"]}}`},
		{.Draft, `{"id":"r1","message":{"id":"m1","payload":{"headers":[{"name":"To"}]}}}`},
		{.Drafts, `{"drafts":[{"id":"r1"},{"id":"r1"}]}`},
		{.Drafts, `{"drafts":{}}`},
		{.Changed, `{"message":{"id":"m1"}}`},
		{.Sent, `{"id":"m1","threadId":"a b"}`},
		{.Sent, `not json`},
		{.Sent, ``},
	}
	for c in cases {
		out := strings.builder_make(context.temp_allocator)
		st := project(c.route, c.body, &out)
		testing.expectf(t, st == .Bad_Response, "%s: %v", c.body, st)
		testing.expect_value(t, strings.builder_len(out), 0)
	}
}
