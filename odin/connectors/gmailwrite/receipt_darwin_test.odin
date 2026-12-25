#+test
#+build darwin
package connector_gmailwrite

// Each growth of a receipt or of a draft read refused in turn: the line is
// whole or absent, and only a lost receipt of a change says Accepted_Unread.
// Nothing is sent: the answers are written here.

import "base:runtime"
import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import gmail "../gmail"
import registry "../registry"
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

@(private = "file", thread_local)
family_lookups: int

// An upload whose pieces cannot leave is tried again and again with one lookup
// of its family, and a missing family ends it at the first piece. The client was
// never opened, so nothing is dialed.
@(private = "file")
check_upload_lookups :: proc(t: ^testing.T) {
	counting :: proc(id: string) -> (^registry.Family, bool) {
		family_lookups += 1
		return registry.find(id)
	}
	missing :: proc(id: string) -> (^registry.Family, bool) {
		family_lookups += 1
		return nil, false
	}
	renewals :: proc(env: ^gmail.Env, rejected: bool) -> gmail.Status {
		(^int)(env.user)^ += 1
		return .Ok
	}
	mime: [128]u8
	for find, i in ([]proc(id: string) -> (^registry.Family, bool){counting, missing}) {
		asked := 0
		client: transport.Client
		env := gmail.Env{client = &client, renew = renewals, user = &asked, find_family = find}
		family_lookups = 0
		opened: transport.Response
		budget := Upload_Budget{total = len(mime)}
		_, st, unknown := upload_session(&env, {}, &opened, LOCATION_PREFIX + "upload/session", mime[:], false, &budget, mutate, context.allocator)
		testing.expect(t, !unknown)
		testing.expect_value(t, family_lookups, 1)
		if i == 0 {
			testing.expect_value(t, st, gmail.Status.Transport)
			testing.expectf(t, asked >= 2, "%d attempts", asked)
		} else {
			testing.expect_value(t, st, gmail.Status.Unimplemented)
			testing.expect_value(t, asked, 1)
		}
	}
}

// An original as Gmail holds it, and the quote that a forward adds for it.
@(private = "file")
ORIGINAL :: "From: author@example.test\r\nDate: Thu, 1 Jan 1970 00:00:00 +0000\r\nSubject: Topic\r\n\r\nQuoted original"
@(private = "file")
QUOTED :: "Text\n\n---------- Forwarded message ----------\nFrom: author@example.test\nDate: Thu, 1 Jan 1970 00:00:00 +0000\nSubject: Topic\n\n> Quoted original\n"

// The answer of size bytes for message m1, padded with a field that is not used.
@(private = "file")
raw_answer :: proc(mail: string, size: int) -> []u8 {
	encoded, err := base64.encode(transmute([]u8)mail, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	if err != nil {return nil}
	head := strings.concatenate({`{"id":"m1","raw":"`, encoded, `","pad":"`}, context.temp_allocator)
	body, berr := make([]u8, size, context.allocator)
	if berr != nil {return nil}
	for &b in body {b = 'x'}
	copy(body, head)
	copy(body[size - 2:], `"}`)
	return body
}

// A forward keeps the decoded mail and its quote, never the answer or its parsed
// form, however large the answer is.
@(private = "file")
check_forward_projection :: proc(t: ^testing.T) {
	for size in ([]int{1 << 20, MAX_RAW_ANSWER}) {
		for attached in ([]bool{false, true}) {
			body := raw_answer(ORIGINAL, size)
			if !testing.expect_value(t, len(body), size) {return}
			defer delete(body, context.allocator)
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
			defer virtual.arena_destroy(&arena)
			scratch: mem.Tracking_Allocator
			mem.tracking_allocator_init(&scratch, context.allocator)
			defer mem.tracking_allocator_destroy(&scratch)
			env := gmail.Env{token = "canary-access-0", scratch = mem.tracking_allocator(&scratch)}
			p := Prepared{req = {op = .Draft_Forward, message = "m1", as_attachment = attached}}
			p.mail = Mail{text = "Text"}
			r := project_original(&env, &p, body, virtual.arena_allocator(&arena))
			testing.expect_value(t, r.st, gmail.Status.Ok)
			testing.expect_value(t, p.mail.subject, "Fwd: Topic")
			if attached {
				if testing.expect_value(t, len(p.mail.attachments), 1) {
					testing.expect_value(t, string(p.mail.attachments[0].bytes), ORIGINAL)
				}
			} else {
				testing.expect_value(t, p.mail.text, QUOTED)
			}
			testing.expectf(t, arena.total_used < 64 * 1024, "%d bytes kept of an answer of %d", arena.total_used, size)
			// The parsed answer was held by the scratch arena, and all of it is gone.
			testing.expect(t, int(scratch.total_memory_allocated) >= size / 2)
			testing.expect_value(t, len(scratch.allocation_map), 0)
		}
	}

	// A refused answer changes nothing of the mail.
	for row in ([]struct {
		body: string,
		want: gmail.Status,
	} {
		{`{"id":"m1","raw":"!!"}`, .Bad_Response},
		{`{"id":"m2","raw":""}`, .Bad_Response},
		{`{"id":"m1","raw":"Y2FuYXJ5LWFjY2Vzcy0w"}`, .Bad_Response}, // the token
	}) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		env := gmail.Env{token = "canary-access-0"}
		p := Prepared{req = {op = .Draft_Forward, message = "m1"}}
		p.mail = Mail{text = "Text"}
		r := project_original(&env, &p, transmute([]u8)row.body, virtual.arena_allocator(&arena))
		testing.expect_value(t, r.st, row.want)
		testing.expect(t, p.mail.text == "Text" && p.mail.subject == "" && p.mail.attachments == nil)
	}
}

// The preflight of the answer records every key, and that storage goes with the
// parse: original_raw asks the caller's temporary allocator for nothing.
@(private = "file")
check_original_scratch :: proc(t: ^testing.T) {
	keys := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&keys)
	encoded, err := base64.encode(transmute([]u8)string(ORIGINAL), base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	if !testing.expect_value(t, err, nil) {return}
	fmt.sbprintf(&keys, `{{"id":"m1","raw":"%s"`, encoded)
	for i in 0 ..< 2000 {fmt.sbprintf(&keys, `,"k%d":0`, i)}
	valid := strings.concatenate({strings.to_string(keys), "}"}, context.temp_allocator)
	repeated := strings.concatenate({strings.to_string(keys), `,"k7":0}`}, context.temp_allocator)

	for body, i in ([]string{valid, repeated}) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		scratch: mem.Tracking_Allocator
		mem.tracking_allocator_init(&scratch, context.allocator)
		defer mem.tracking_allocator_destroy(&scratch)
		env := gmail.Env{token = "canary-access-0", scratch = mem.tracking_allocator(&scratch)}
		a := virtual.arena_allocator(&arena)
		// It refuses nothing and counts every request.
		outer := Refused_At{backing = context.temp_allocator, at = -1}
		raw: []u8
		r: Result
		{
			context.temp_allocator = {refused_at, &outer}
			raw, r = original_raw(&env, "m1", transmute([]u8)body, a)
		}
		testing.expect_value(t, outer.seen, 0)
		testing.expect(t, scratch.total_memory_allocated > 0)
		testing.expect_value(t, len(scratch.allocation_map), 0)
		if i == 0 {
			testing.expect_value(t, r.st, gmail.Status.Ok)
			testing.expect_value(t, string(raw), ORIGINAL)
		} else {
			testing.expect(t, r.st != .Ok && raw == nil)
		}
	}
}

@(private)
check_receipts :: proc(t: ^testing.T) {
	check_original_scratch(t)
	check_unbuilt_requests(t)
	check_upload_lookups(t)
	check_forward_projection(t)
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
