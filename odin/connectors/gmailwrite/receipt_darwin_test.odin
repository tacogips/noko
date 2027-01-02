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
import ga "../gmail/spec"
import intent "intent"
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

// The families asked for: how many, and whether any was not the writing one.
@(private = "file", thread_local)
family_lookups, other_families: int

// An upload whose pieces cannot leave is tried again and again with one lookup
// of its family, and a missing family ends it at the first piece. The client was
// never opened, so nothing is dialed.
@(private = "file")
check_upload_lookups :: proc(t: ^testing.T) {
	note :: proc(id: string) {
		family_lookups += 1
		if id != "gmail-write" {other_families += 1}
	}
	// What the check refuses: the reading family at the same count.
	family_lookups, other_families = 0, 0
	note("gmail")
	testing.expect(t, family_lookups == 1 && other_families == 1)

	counting :: proc(id: string) -> (^registry.Family, bool) {
		family_lookups += 1
		if id != "gmail-write" {other_families += 1}
		return registry.find(id)
	}
	missing :: proc(id: string) -> (^registry.Family, bool) {
		family_lookups += 1
		if id != "gmail-write" {other_families += 1}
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
		family_lookups, other_families = 0, 0
		opened: transport.Response
		budget := Upload_Budget{total = len(mime)}
		_, st, unknown := upload_session(&env, {}, &opened, LOCATION_PREFIX + "upload/session", mime[:], false, &budget, mutate, context.allocator)
		testing.expect(t, !unknown)
		testing.expect_value(t, family_lookups, 1)
		testing.expect_value(t, other_families, 0)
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

// The memory a mail keeps, remembered block by block and never reused.
@(private = "file")
Kept :: struct {
	backing: mem.Allocator,
	blocks:  [dynamic][]u8,
}

@(private = "file")
kept :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	k := (^Kept)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		block, err := k.backing.procedure(k.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err != nil {return nil, err}
		if _, aerr := append(&k.blocks, block); aerr != nil {return nil, .Out_Of_Memory}
		return block, nil
	case .Free:
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

// Scratch memory that looks at each block of a known size as it comes back.
@(private = "file")
Watched :: struct {
	backing:          mem.Allocator,
	needle:           string,
	returned, leaked: int,
}

@(private = "file")
watched :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	w := (^Watched)(data)
	if mode == .Free && old_memory != nil && old_size > 0 {
		w.returned += 1
		if strings.contains(string(([^]u8)(old_memory)[:old_size]), w.needle) {w.leaked += 1}
	}
	return w.backing.procedure(w.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A refused forward leaves the mail as it was and nothing readable of what it
// made: the token is quoted out of a body, a header word or the raw mail itself,
// or the scan of the quote has no memory. A near miss is quoted exactly.
@(private = "file")
check_refused_forwards :: proc(t: ^testing.T) {
	HEAD :: "From: author@example.test\r\nDate: today\r\n"
	ENCODED :: "Content-Transfer-Encoding: base64\r\n\r\n"
	// The quote of the body `a\b`, whose backslash makes the scan copy it.
	SCANNED :: "Text\n\n---------- Forwarded message ----------\nFrom: author@example.test\nDate: today\nSubject: Topic\n\n> a\\b\n"
	NEAR :: "Text\n\n---------- Forwarded message ----------\nFrom: author@example.test\nDate: today\nSubject: Topic\n\n> canary_access-0\n"
	rows := [?]struct {
		name, mail, needle: string,
		refuse:             int,
		want:               gmail.Status,
	} {
		{"body", HEAD + "Subject: Topic\r\n" + ENCODED + "Y2FuYXJ5LWFjY2Vzcy0w", "canary-access-0", 0, .Bad_Response},
		{"header", HEAD + "Subject: =?utf-8?B?Y2FuYXJ5LWFjY2Vzcy0w?=\r\n\r\nBody", "canary-access-0", 0, .Bad_Response},
		{"raw", HEAD + "Subject: Topic\r\n\r\ncanary-access-0", "canary-access-0", 0, .Bad_Response},
		{"scan", HEAD + "Subject: Topic\r\n" + ENCODED + "YVxi", `a\b`, len(SCANNED), .Storage},
		{"near", HEAD + "Subject: Topic\r\n" + ENCODED + "Y2FuYXJ5X2FjY2Vzcy0w", "canary-access-0", 0, .Ok},
	}
	for row in rows {
		encoded, err := base64.encode(transmute([]u8)row.mail, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
		if !testing.expect_value(t, err, nil) {return}
		body := strings.concatenate({`{"id":"m1","raw":"`, encoded, `"}`}, context.temp_allocator)
		keep := Kept{backing = context.temp_allocator, blocks = make([dynamic][]u8, context.temp_allocator)}
		scratch := Watched{backing = context.allocator, needle = row.needle}
		env := gmail.Env{token = "canary-access-0", scratch = {watched, &scratch}}
		p := Prepared{req = {op = .Draft_Forward, message = "m1"}}
		p.mail = Mail{text = "Text"}
		// Only the echo scan asks the context for memory here.
		scan := Flat_Refusal{backing = context.allocator, size = row.refuse}
		r: Result
		{
			// A context set inside an if block ends with that block.
			context.allocator = row.refuse > 0 ? mem.Allocator{flat_refusal, &scan} : context.allocator
			r = project_original(&env, &p, transmute([]u8)body, {kept, &keep})
		}
		testing.expectf(t, r.st == row.want, "%s: %v", row.name, r.st)
		testing.expectf(t, scan.refused == (row.refuse > 0 ? 1 : 0), "%s: %d refusals", row.name, scan.refused)
		testing.expectf(t, scratch.leaked == 0, "%s: %d blocks left readable", row.name, scratch.leaked)
		testing.expectf(t, len(keep.blocks) > 0, "%s: nothing was made", row.name)
		if row.want == .Ok {
			testing.expect_value(t, p.mail.text, NEAR)
			testing.expect_value(t, p.mail.subject, "Fwd: Topic")
			testing.expect(t, scratch.returned > 0)
			continue
		}
		testing.expectf(t, p.mail.text == "Text" && p.mail.subject == "" && p.mail.attachments == nil, "%s: the mail changed", row.name)
		for block in keep.blocks {
			for b in block {
				if b == 0 {continue}
				testing.expectf(t, false, "%s: a kept block of %d bytes was not zeroed", row.name, len(block))
				break
			}
		}
	}
}

// Refuses every request of size bytes.
@(private = "file")
Flat_Refusal :: struct {
	backing:       mem.Allocator,
	size, refused: int,
}

@(private = "file")
flat_refusal :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Flat_Refusal)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == f.size {
		f.refused += 1
		return nil, .Out_Of_Memory
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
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

// A nil environment marks the point where preparation would read the original.
@(private = "file")
expect_saved_mail_trial :: proc(t: ^testing.T, op: ga.ID, input: []u8, status: gmail.Status, problem := Problem.None, detail := "", match_hash := true) {
	a := context.allocator
	scratch := Scrub{backing = a}
	defer scrub_destroy(&scratch)
	work := scrub_allocator(&scratch)
	context.temp_allocator = work
	plan := Saved_Plan{allocator = a}
	defer saved_plan_destroy(&plan)
	summary, err := strings.builder_make(a)
	if !testing.expect_value(t, err, nil) {return}
	defer {
		if len(summary.buf) != 0 {mem.zero_explicit(raw_data(summary.buf), len(summary.buf))}
		strings.builder_destroy(&summary)
	}
	digest := saved_hash(input if match_hash else nil)
	hex: [64]u8
	req := Saved_Request{operation = op, account = "reader"}
	if op == .Draft_Update {req.selection.values[.Id] = "d1"}
	if ga.get(op).reader != "" {req.selection.values[.Message] = "m1"}
	req.selection.values[.Mail_Hash] = intent.hex_encode(digest[:], hex[:])

	result := saved_prepare_mail(req, input, nil, &plan, &summary, work)
	testing.expectf(t, result.st == status && result.trouble.problem == problem && result.trouble.detail == detail,
		"%v with %d input bytes: got %v, want %v/%v %q", op, len(input), result, status, problem, detail)
	testing.expect(t, plan.original == {} && plan.body == nil && plan.upload == nil)
	testing.expect_value(t, len(summary.buf), 0)
}

@(private = "file")
check_saved_mail_trials :: proc(t: ^testing.T) {
	MAIL :: `{"from":"sender@example.test","to":["recipient@example.test"],"text":"Text"`
	OMITTED :: MAIL + `}`
	CONTROL :: MAIL + `,"subject":"one\ntwo"}`
	SUBJECT_START :: MAIL + `,"subject":"`
	SUBJECT_END :: `"}`
	long_subject: [len(SUBJECT_START) + 901 + len(SUBJECT_END)]u8
	copy(long_subject[:], SUBJECT_START)
	for &c in long_subject[len(SUBJECT_START):][:901] {c = 'x'}
	copy(long_subject[len(SUBJECT_START) + 901:], SUBJECT_END)
	for op in ([4]ga.ID{.Draft_Reply, .Send_Reply, .Draft_Forward, .Send_Forward}) {
		expect_saved_mail_trial(t, op, transmute([]u8)string(OMITTED), .Denied)
		expect_saved_mail_trial(t, op, long_subject[:], .Denied)
	}
	for op in ([3]ga.ID{.Draft_Create_Mail, .Draft_Update, .Send_Message}) {
		expect_saved_mail_trial(t, op, transmute([]u8)string(OMITTED), .Invalid, .Mail_Field, "subject")
		expect_saved_mail_trial(t, op, long_subject[:], .Invalid, .Mail_Field, "subject")
	}
	expect_saved_mail_trial(t, .Draft_Reply, transmute([]u8)string(CONTROL), .Invalid, .Mail_Field, "subject")
	expect_saved_mail_trial(t, .Draft_Reply, long_subject[:], .Invalid, match_hash = false)

	// As in size_limit_is_exact, the text encodes to 25,542,072 bytes plus
	// 336,080 CRLF pairs. Five sender bytes replace "Hello" in the 168 header bytes.
	// The empty trial subject fits at 26,214,400 bytes. "X" would add one byte.
	AT_LIMIT :: `{"from":"senderxxxxx@example.test" ,"to":["recipient@example.test"],"subject":"X","text":"`
	OVER_LIMIT :: `{"from":"senderxxxxxx@example.test","to":["recipient@example.test"],"subject":"X","text":"`
	TEXT_BYTES :: 19_156_554
	if !testing.expect_value(t, len(AT_LIMIT), len(OVER_LIMIT)) {return}
	a := context.allocator
	input, err := make([]u8, len(AT_LIMIT) + TEXT_BYTES + len(SUBJECT_END), a)
	if !testing.expect_value(t, err, nil) {return}
	defer {
		mem.zero_explicit(raw_data(input), len(input))
		delete(input, a)
	}
	copy(input, AT_LIMIT)
	for &c in input[len(AT_LIMIT):][:TEXT_BYTES] {c = 'x'}
	copy(input[len(AT_LIMIT) + TEXT_BYTES:], SUBJECT_END)
	expect_saved_mail_trial(t, .Draft_Reply, input, .Denied)
	// Spend the JSON whitespace on one more sender byte in the same buffer.
	copy(input, OVER_LIMIT)
	expect_saved_mail_trial(t, .Draft_Reply, input, .Invalid, .Too_Large)
}

@(private)
check_receipts :: proc(t: ^testing.T) {
	check_saved_mail_trials(t)
	check_original_scratch(t)
	check_unbuilt_requests(t)
	check_upload_lookups(t)
	check_forward_projection(t)
	check_refused_forwards(t)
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
