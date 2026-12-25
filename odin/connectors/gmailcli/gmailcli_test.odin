#+test
#+build darwin
package connector_gmailcli

import "core:mem"
import "core:strings"
import "core:testing"
import gmail "../gmail"
import google "../google"

@(test)
every_sign_in_status_has_its_exit :: proc(t: ^testing.T) {
	check_emit(t)
	check_lost_answer_lines(t)
	check_read_finalizer(t)
	// Section 6.1 of the design, written out. A new status does not compile.
	want := [google.Status]gmail.Status {
		.Ok                = .Ok,
		.Store_Failed      = .Storage,
		.Unsaved           = .Storage,
		.Changed           = .Storage,
		.Memory            = .Storage,
		.Unsupported       = .Storage,
		.No_Client         = .Storage,
		.Client_Unsafe     = .Storage,
		.Client_Invalid    = .Storage,
		.Client_Redirect   = .Storage,
		.Client_Refused    = .Auth,
		.Listen_Failed     = .Storage,
		.Browser_Failed    = .Storage,
		.Not_Signed_In     = .Denied,
		.Sign_In_Again     = .Denied,
		.Revoked           = .Denied,
		.Scope_Missing     = .Denied,
		.Denied            = .Storage,
		.Consent_Failed    = .Storage,
		.Nothing_Granted   = .Storage,
		.Code_Refused      = .Storage,
		.Network           = .Transport,
		.Service_Failed    = .Transport,
		.Bad_Response      = .Transport,
		.Timed_Out         = .Transport,
		.Busy              = .Transport,
		.Too_Many_Answers  = .Storage,
		.Revoke_Failed     = .Storage,
		.Partial           = .Storage,
		.Cancelled         = .Cancelled,
		.Replaced          = .Denied,
	}
	for expected, st in want {
		testing.expectf(t, status_of(st) == expected, "%v gave %v, want %v", st, status_of(st), expected)
	}
}

@(test)
the_default_account_never_overrides_a_given_one :: proc(t: ^testing.T) {
	req, st := request_of({"profile"})
	testing.expect_value(t, st, gmail.Status.Ok)
	testing.expect_value(t, req.account, "google-personal")
	req, st = request_of({"profile", "--account", "work"})
	testing.expect_value(t, st, gmail.Status.Ok)
	testing.expect_value(t, req.account, "work")
	_, st = request_of({"profile", "--account", "work", "--account", "work"})
	testing.expect_value(t, st, gmail.Status.Invalid)
	// A value that looks like the flag is a value.
	req, st = request_of({"messages", "search", "--q", "--account"})
	testing.expect_value(t, st, gmail.Status.Ok)
	testing.expect_value(t, req.q, "--account")
	testing.expect_value(t, req.account, "google-personal")
	// An ignored query is refused also when the account is the default one.
	for c in ([][]string{{"profile"}, {"labels"}, {"message", "get", "--id", "m1"}, {"thread", "get", "--id", "t1"}, {"attachment", "get", "--message", "m1", "--id", "a1"}}) {
		line := make([dynamic]string, context.temp_allocator)
		append(&line, ..c)
		append(&line, "--q", "x")
		_, got := request_of(line[:])
		testing.expectf(t, got == .Invalid, "%v: %v", c, got)
	}
	// The credential store refuses upper case, so the parser's answer is not enough.
	_, st = request_of({"profile", "--account", "Work"})
	testing.expect_value(t, st, gmail.Status.Invalid)
	// Other refusals stay what they were.
	_, st = request_of({"send"})
	testing.expect_value(t, st, gmail.Status.Denied)
	_, st = request_of({})
	testing.expect_value(t, st, gmail.Status.Missing)
	_, st = request_of({"message", "get"})
	testing.expect_value(t, st, gmail.Status.Invalid)
}

@(test)
each_failure_has_at_most_one_line :: proc(t: ^testing.T) {
	line :: proc(st: gmail.Status, signin: google.Status, req: gmail.Request, http: int, reason: gmail.Reason) -> string {
		b := strings.builder_make(context.temp_allocator)
		explain(&b, st, signin, req, http, reason)
		return strings.to_string(b)
	}
	read := gmail.Request{op = .Profile, account = "work"}
	collect := gmail.Request{op = .Collect, account = "work"}
	save := gmail.Request{op = .Attachment_Get, account = "work", save = "a\nb"}
	login :: "Run: noko google auth login --account work --service gmail:reader"
	cases := [?]struct {
		st:     gmail.Status,
		signin: google.Status,
		req:    gmail.Request,
		http:   int,
		reason: gmail.Reason,
		want:   string,
	} {
		{.Denied, .Not_Signed_In, read, 0, .None, "noko gmail: There is no Google sign-in for \"work\". " + login + "\n"},
		{.Auth, .Ok, read, 401, .None, "noko gmail: Gmail refused the sign-in of \"work\". " + login + "\n"},
		{.Auth, .Ok, read, 403, .Scope, "noko gmail: The sign-in of \"work\" does not allow reading mail. " + login + "\n"},
		{.Auth, .Ok, read, 403, .Api_Disabled, "noko gmail: The Gmail API is not enabled in your Google Cloud project. Enable it in the console, then try again.\n"},
		{.Http, .Ok, read, 429, .Rate, "noko gmail: Gmail limits the requests right now. Try again later.\n"},
		{.Http, .Ok, collect, 403, .Rate, "noko gmail: Gmail limits the requests right now. Try again later. Use resume to continue.\n"},
		{.Denied, .Ok, collect, 200, .Other_Mailbox, "noko gmail: \"work\" now signs in to another mailbox than the one collected before. Sign in to the earlier one, then use resume, or use another --account.\n"},
		{.Invalid, .Ok, collect, 0, .Already_Collected, "noko gmail: This search was collected before. Use resume or digest, or change --q, for example with after:2026/12/01.\n"},
		{.Invalid, .Ok, collect, 0, .Not_Collected, "noko gmail: This search was not collected yet. Use collect.\n"},
		{.Invalid, .Ok, save, 0, .File_Exists, "noko gmail: \"a\\nb\" exists already. Nothing was changed.\n"},
		{.Storage, .Ok, save, 200, .File_Failed, "noko gmail: \"a\\nb\" could not be written.\n"},
		{.Cancelled, .Ok, collect, 0, .None, "noko gmail: The pages that finished are kept. Use resume to continue.\n"},
		{.Timeout, .Ok, collect, 0, .None, "noko gmail: The pages that finished are kept. Use resume to continue.\n"},
		{.Transport, .Ok, collect, 0, .None, "noko gmail: The pages that finished are kept. Use resume to continue.\n"},
		{.Limit, .Ok, collect, 0, .None, "noko gmail: The pages that finished are kept. Use a narrower --q.\n"},
		// Nothing to explain.
		{.Cancelled, .Ok, read, 0, .None, ""},
		{.Auth, .Ok, read, 403, .None, ""},
		{.Http, .Ok, read, 500, .None, ""},
		{.Ok, .Ok, read, 200, .None, ""},
	}
	for c in cases {
		got := line(c.st, c.signin, c.req, c.http, c.reason)
		testing.expectf(t, got == c.want, "%v %v %v: got %q, want %q", c.st, c.signin, c.reason, got, c.want)
		testing.expect(t, strings.count(got, "\n") <= 1)
	}
	// A C1 control of a valid save path is shown, never sent to the terminal.
	// Quotes, backslashes and other text of several bytes stay readable.
	parsed, st := request_of({"attachment", "get", "--message", "m1", "--id", "a1", "--save", "a\u009bb\"c\\d\u00e9\u5c71"})
	testing.expect_value(t, st, gmail.Status.Ok)
	saves := [?]struct {
		reason: gmail.Reason,
		want:   string,
	} {
		{.File_Exists, `noko gmail: "a\u009bb\"c\\dé山" exists already. Nothing was changed.`},
		{.File_Failed, `noko gmail: "a\u009bb\"c\\dé山" could not be written.`},
		{.File_Unsynced, `noko gmail: "a\u009bb\"c\\dé山" was written, but its folder could not be synced to disk.`},
	}
	for row in saves {
		got := line(.Invalid, .Ok, parsed, 0, row.reason)
		testing.expectf(t, got == strings.concatenate({row.want, "\n"}, context.temp_allocator), "%v: %q", row.reason, got)
		testing.expect(t, strings.count(got, "\n") == 1 && !strings.contains_rune(got, 0x9b))
	}
	// The argument parser refuses DEL, so it is checked at the renderer.
	shown := strings.builder_make(context.temp_allocator)
	write_quoted(&shown, "a\x7fb")
	testing.expect_value(t, strings.to_string(shown), `"a\u007fb"`)
}

// A stream that takes three bytes, is interrupted, and then does what ends says
// (0: takes the rest).
@(private = "file")
Stream :: struct {
	ends:  gmail.Write_Result,
	stall: bool, // takes nothing and reports no error
	calls: int,
	taken: [256]u8,
	len:   int,
}

@(private = "file")
stream_write :: proc(ctx: rawptr, data: []u8) -> (int, gmail.Write_Result) {
	s := (^Stream)(ctx)
	s.calls += 1
	n := len(data)
	switch s.calls {
	case 1: n = min(n, 3)
	case 2: return 0, .Interrupted
	case:
		if s.stall {return 0, .Wrote}
		if s.ends != .Wrote {return 0, s.ends}
	}
	s.len += copy(s.taken[s.len:], data[:n])
	return n, .Wrote
}

// Lost output ends nonzero and keeps an earlier failure; only an accepted change
// is warned about, on the stream that still works.
@(private = "file")
check_emit :: proc(t: ^testing.T) {
	LINE :: "{\"ok\":true}\n"
	WARNING :: "noko gmail: Gmail accepted the request, but its receipt could not be written. Do not repeat it.\n"
	Row :: struct {
		out, err: Stream,
		code:     int,
		accepted: bool,
		want:     int,
		printed:  string,
		said:     string,
	}
	for row in ([]Row{
		{code = 0, accepted = true, want = 0, printed = LINE},
		{out = {ends = .Failed}, want = 5, printed = "{\"o"},
		{out = {stall = true}, want = 5, printed = "{\"o"},
		{out = {ends = .Failed}, accepted = true, want = 5, printed = "{\"o", said = WARNING},
		{out = {ends = .Failed}, code = 3, want = 3, printed = "{\"o"},
	}) {
		out, err := row.out, row.err
		code := emit(LINE, "", row.code, row.accepted, {stream_write, &out}, {stream_write, &err})
		testing.expect_value(t, code, row.want)
		testing.expect_value(t, string(out.taken[:out.len]), row.printed)
		testing.expect_value(t, string(err.taken[:err.len]), row.said)
	}
	// Only the explaining line is lost.
	out := Stream{}
	err := Stream{ends = .Failed}
	testing.expect_value(t, emit(LINE, "noko gmail: x\n", 0, false, {stream_write, &out}, {stream_write, &err}), 5)
	testing.expect_value(t, string(out.taken[:out.len]), LINE)
}

@(private = "file")
check_lost_answer_lines :: proc(t: ^testing.T) {
	Row :: struct {
		req:  gmail.Request,
		want: string,
	}
	for row in ([]Row{
		{{op = .Attachment_Get, save = "/x/a"}, "noko gmail: \"/x/a\" was written, but the answer could not be put together.\n"},
		{{op = .Collect}, "noko gmail: The collection finished and is kept, but its report was lost. Use digest.\n"},
		{{op = .Messages_List}, "noko gmail: The answer could not be put together. Nothing was changed.\n"},
	}) {
		b := strings.builder_make(context.temp_allocator)
		explain(&b, .Storage, .Ok, row.req, 200, .Answer_Lost)
		testing.expect_value(t, strings.to_string(b), row.want)
	}
}

// Refuses the next growth once armed, and passes everything else on.
@(private)
One_Refusal :: struct {
	backing: mem.Allocator,
	armed:   bool,
	hits:    int,
}

@(private)
one_refusal :: proc(r: ^One_Refusal) -> mem.Allocator {
	return {one_refusal_proc, r}
}

@(private = "file")
one_refusal_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^One_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if r.armed && size > 0 {
			r.armed = false
			r.hits += 1
			return nil, .Out_Of_Memory
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Fills the line so that it is exactly full: its newline needs more memory.
@(private)
stage_full :: proc(t: ^testing.T, line: ^gmail.Output, body: string) -> bool {
	err := reserve(&line.text.buf, len(body))
	strings.write_string(&line.text, body)
	return testing.expect(t, err == nil && !line.short && len(line.text.buf) == len(body) && cap(line.text.buf) == len(body), "the line is not exactly full")
}

// The newline of a read answer and its publication refused in turn, at the
// code that run ends with. Then the clean line.
@(private = "file")
check_read_finalizer :: proc(t: ^testing.T) {
	Row :: struct {
		req:        gmail.Request,
		body, said: string,
	}
	for row in ([]Row{
		{{op = .Messages_List}, `{"ok":true,"data":{"messages":[{"id":"a\\\"b","threadId":"t\\n"}]}}`, "noko gmail: The answer could not be put together. Nothing was changed.\n"},
		{{op = .Digest}, `{"ok":true,"data":{"threads":0,"messages":0,"complete":true,"items":[]}}`, "noko gmail: The answer could not be put together. Nothing was changed.\n"},
		{{op = .Attachment_Get, save = "/x/a"}, `{"ok":true,"data":{"messageId":"m1","id":"a1","size":3,"path":"/x/a"}}`, "noko gmail: \"/x/a\" was written, but the answer could not be put together.\n"},
		{{op = .Collect}, `{"ok":true,"data":{"pages":1,"messages":1,"complete":true}}`, "noko gmail: The collection finished and is kept, but its report was lost. Use digest.\n"},
	}) {
		// 0: the newline, 1: the destination, 2: nothing.
		for fault in 0 ..< 3 {
			held := One_Refusal{backing = context.allocator}
			sink := One_Refusal{backing = context.allocator}
			line: gmail.Output
			testing.expect(t, gmail.output_init(&line, one_refusal(&held)))
			defer gmail.output_destroy(&line)
			out := strings.builder_make(one_refusal(&sink))
			defer strings.builder_destroy(&out)
			err := strings.builder_make(context.allocator)
			defer strings.builder_destroy(&err)
			strings.write_string(&out, "kept|")
			if !stage_full(t, &line, row.body) {return}
			// The destination has to grow to take the line.
			testing.expect(t, cap(out.buf) - len(out.buf) <= len(row.body))
			held.armed, sink.armed = fault == 0, fault == 1
			code := finish_line(&line, .Ok, row.req, .Ok, 200, .None, false, &out, &err)
			testing.expect_value(t, held.hits, fault == 0 ? 1 : 0)
			testing.expect_value(t, sink.hits, fault == 1 ? 1 : 0)
			if fault == 2 {
				testing.expect_value(t, code, 0)
				testing.expect_value(t, strings.to_string(out), strings.concatenate({"kept|", row.body, "\n"}, context.temp_allocator))
				testing.expect_value(t, strings.to_string(err), "")
			} else {
				testing.expect_value(t, code, 5)
				testing.expect_value(t, strings.to_string(out), "kept|{\"ok\":false,\"status\":\"storage\"}\n")
				testing.expect_value(t, strings.to_string(err), row.said)
			}
		}
	}
}
