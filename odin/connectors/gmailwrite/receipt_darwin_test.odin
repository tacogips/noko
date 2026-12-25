#+test
#+build darwin
package connector_gmailwrite

// Each growth of a receipt or of a draft read refused in turn: the line is
// whole or absent, and only a lost receipt of a change says Accepted_Unread.
// Nothing is sent: the answers are written here.

import "base:runtime"
import "core:strings"
import "core:testing"
import gmail "../gmail"
import transport "../transport"

@(private = "file")
Refused_At :: struct {
	backing:  runtime.Allocator,
	at, seen: int,
	hit:      bool,
}

@(private = "file")
refused_at :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	r := (^Refused_At)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			r.seen += 1
			if r.seen - 1 == r.at {
				r.hit = true
				return nil, .Out_Of_Memory
			}
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Escapes and enough bytes that the line grows several times.
@(private = "file")
SNIPPET :: `a \"quoted\" line\nand a \\ backslash, a \"quoted\" line\nand a \\ backslash, a \"quoted\" line\nand a \\ backslash`

// Each address, path and body of a write or draft read refused in turn, with a
// complete permit. The renewal refuses, so it counts what would have been sent
// and nothing ever leaves: a call that was not built renews nothing, is not
// uncertain and prints nothing.
@(private = "file")
check_unbuilt_requests :: proc(t: ^testing.T) {
	// The message of an upload is over MAX_JSON_MIME.
	large, large_err := make([]u8, MAX_JSON_MIME + 1, context.allocator)
	if !testing.expect_value(t, large_err, nil) {return}
	defer delete(large, context.allocator)
	for &b, i in large {b = '\n' if i % 70 == 69 else 'x'}
	Row :: struct {
		op:     Operation,
		upload: bool,
	}
	rows := [?]Row {
		{.Drafts_List, false}, {.Draft_Get, false}, {.Draft_Delete, false}, {.Send_Draft, false},
		{.Draft_Create, false}, {.Draft_Update, false}, {.Send_Message, false},
		{.Draft_Create, true}, {.Draft_Update, true}, {.Send_Message, true},
	}
	renewals :: proc(env: ^gmail.Env, rejected: bool) -> gmail.Status {
		(^int)(env.user)^ += 1
		return .Auth
	}
	for row in rows {
		done := false
		for at in 0 ..< 64 {
			asked := 0
			client: transport.Client
			env := gmail.Env{client = &client, renew = renewals, user = &asked}
			p := Prepared{req = {op = row.op, id = "r1", first = 25}}
			p.mail = Mail{subject = "s", text = string(large) if row.upload else "text"}
			out := strings.builder_make(context.allocator)
			defer strings.builder_destroy(&out)
			permit := Permit{asked = true, granted = true}
			refusal := Refused_At{backing = context.temp_allocator, at = at}
			r: Result
			{
				context.temp_allocator = {refused_at, &refusal}
				#partial switch row.op {
				case .Draft_Create, .Draft_Update, .Send_Message:
					r = write_message_call(&env, &p, permit, "", &out)
				case:
					r = execute(&env, &p, permit, &out)
				}
			}
			testing.expect_value(t, strings.to_string(out), "")
			testing.expectf(t, !r.unknown, "%v %v: unknown", row.op, row.upload)
			if refusal.hit {
				testing.expectf(t, r.st == .Storage && asked == 0, "%v %v allocation %d: %v after %d renewals", row.op, row.upload, at, r.st, asked)
				continue
			}
			testing.expectf(t, r.st == .Auth && asked == 1, "%v %v: %v after %d renewals", row.op, row.upload, r.st, asked)
			testing.expectf(t, at > 0, "%v %v: nothing was refused", row.op, row.upload)
			done = true
			break
		}
		testing.expectf(t, done, "%v %v: the refusals never ended", row.op, row.upload)
	}
}

@(private)
check_receipts :: proc(t: ^testing.T) {
	check_unbuilt_requests(t)
	Row :: struct {
		op:         Operation,
		body, want: string,
	}
	DRAFT :: `{"id":"r1","message":{"id":"m1","threadId":"t1","snippet":"` + SNIPPET + `"}}`
	rows := [?]Row {
		{.Send_Message, `{"id":"m1","threadId":"t1","labelIds":["SENT"]}`, `{"ok":true,"data":{"id":"m1","threadId":"t1","labelIds":["SENT"]}}`},
		{.Draft_Update, `{"id":"r1","message":{"id":"m1","threadId":"t1"}}`, `{"ok":true,"data":{"id":"r1","message":{"id":"m1","threadId":"t1"}}}`},
		{.Draft_Delete, ``, `{"ok":true,"data":null}`},
		{.Drafts_List, `{"drafts":[{"id":"r1","message":{"id":"m1","threadId":"t1"}}]}`, `{"ok":true,"data":{"drafts":[{"id":"r1","message":{"id":"m1","threadId":"t1"}}]}}`},
		{.Draft_Get, DRAFT, `{"ok":true,"data":` + DRAFT + `}`},
	}
	for row in rows {
		done := false
		for at in 0 ..< 64 {
			refusal := Refused_At{backing = context.allocator, at = at}
			env := gmail.Env{answer = {refused_at, &refusal}}
			// The delete writes its fixed line into the destination itself.
			out: strings.Builder
			if row.op == .Draft_Delete {
				out = strings.builder_make(runtime.Allocator{refused_at, &refusal})
			} else {
				out = strings.builder_make(context.allocator)
			}
			defer strings.builder_destroy(&out)
			body := transmute([]u8)row.body
			r: Result
			if mutates(row.op) {
				response := transport.Response{body = body}
				r = finish_write(&env, row.op, "r1" if row.op == .Draft_Update else "", &response, &out)
			} else {
				r = read_answer(&env, {op = row.op, id = "r1", first = 25}, body, &out)
			}
			testing.expect_value(t, env.requests, 0)
			if refusal.hit {
				testing.expectf(t, r.st != .Ok, "%v: allocation %d refused and Ok", row.op, at)
				testing.expect_value(t, r.trouble.problem, Problem.Accepted_Unread if mutates(row.op) else Problem.None)
				testing.expect_value(t, strings.to_string(out), "")
				continue
			}
			testing.expect_value(t, r.st, gmail.Status.Ok)
			testing.expectf(t, at > 0, "%v: no allocation was refused", row.op)
			testing.expect_value(t, strings.to_string(out), row.want)
			done = true
			break
		}
		testing.expectf(t, done, "%v: the refusals never ended", row.op)
	}
}
