#+test
#+build darwin
package connector_gmailcli

import "core:strings"
import "core:testing"
import gmail "../gmail"
import gmailwrite "../gmailwrite"
import google "../google"

@(test)
each_write_has_its_need :: proc(t: ^testing.T) {
	for op in gmailwrite.Operation {
		if op == .None {continue}
		sender := op == .Send_Message || op == .Send_Reply || op == .Send_Forward || op == .Send_Draft
		testing.expect_value(t, write_need(op), google.Need{.Gmail, .Sender if sender else .Draft})
		read := op == .Drafts_List || op == .Draft_Get
		testing.expect_value(t, gmailwrite.mutates(op), !read)
	}
}

@(test)
writes_use_the_default_account :: proc(t: ^testing.T) {
	req, st := write_request_of({"draft", "get", "--id", "d1"})
	testing.expect_value(t, st, gmail.Status.Ok)
	testing.expect_value(t, req.account, "google-personal")
	named, nst := write_request_of({"draft", "get", "--id", "d1", "--account", "work"})
	testing.expect_value(t, nst, gmail.Status.Ok)
	testing.expect_value(t, named.account, "work")
	_, refused := write_request_of({"draft", "get", "--id", "d1", "--account", "Work"})
	testing.expect_value(t, refused, gmail.Status.Invalid)
}

@(test)
each_failure_has_one_line :: proc(t: ^testing.T) {
	check_mailbox_finalizer(t)
	check_write_finalizer(t)
	Case :: struct {
		result: gmailwrite.Result,
		op:     gmailwrite.Operation,
		signin: google.Status,
		http:   int,
		reason: gmail.Reason,
		want:   string,
	}
	field := gmailwrite.Result{st = .Invalid, trouble = {.Mail_Field, "bcc"}}
	lost := gmailwrite.Result{st = .Transport, unknown = true}
	cases := [?]Case {
		{{st = .Denied, trouble = {.No_Permission, ""}}, .Send_Message, .Ok, 0, .None, "noko gmail: Sending needs your permission. Add --allow-send, or make a draft with: noko gmail draft create.\n"},
		{lost, .Send_Message, .Ok, 0, .None, "noko gmail: The answer of Gmail was lost, so the mail may have been sent. Look in Sent before you try again.\n"},
		{lost, .Draft_Create, .Not_Signed_In, 0, .Rate, "noko gmail: The answer of Gmail was lost, so the draft may have been changed. Look in Drafts before you try again.\n"},
		{{st = .Bad_Response, trouble = {.Accepted_Unread, ""}}, .Send_Draft, .Ok, 200, .None, "noko gmail: Gmail accepted the request, but its answer could not be read. Do not repeat it.\n"},
		{{st = .Invalid, trouble = {.Mail_File, "a\nb"}}, .Draft_Create, .Ok, 0, .None, "noko gmail: \"a\\nb\" could not be read.\n"},
		{{st = .Invalid, trouble = {.Attachment_File, "/x/\u009b"}}, .Draft_Create, .Ok, 0, .None, "noko gmail: \"/x/\\u009b\" could not be read.\n"},
		{{st = .Invalid, trouble = {.Mail_Json, ""}}, .Draft_Create, .Ok, 0, .None, "noko gmail: The mail file is not one JSON object.\n"},
		{field, .Draft_Create, .Ok, 0, .None, "noko gmail: The mail field \"bcc\" is missing, unknown or not usable.\n"},
		{{st = .Invalid, trouble = {.Attachment_Name, "a/b"}}, .Draft_Create, .Ok, 0, .None, "noko gmail: The attachment name \"a/b\" is not usable.\n"},
		{{st = .Invalid, trouble = {.Attachment_Type, "x"}}, .Draft_Create, .Ok, 0, .None, "noko gmail: The attachment type \"x\" is not usable.\n"},
		{{st = .Invalid, trouble = {.Too_Large, ""}}, .Draft_Create, .Ok, 0, .None, "noko gmail: The mail is larger than 25 MiB.\n"},
		{{st = .Invalid, trouble = {.Original_Id, ""}}, .Draft_Reply, .Ok, 200, .None, "noko gmail: The message has no usable Message-ID, so it cannot be answered in its thread.\n"},
		{{st = .Invalid, trouble = {.Original_Text, ""}}, .Draft_Forward, .Ok, 200, .None, "noko gmail: The message has no plain text that can be quoted. Use --as-attachment.\n"},
		{{st = .Bad_Response, trouble = {.Original_Raw, ""}}, .Draft_Forward, .Ok, 200, .None, "noko gmail: The original message could not be read.\n"},
		{{st = .Http}, .Send_Message, .Ok, 429, .Rate, "noko gmail: Gmail limits the requests right now. Nothing was changed. Try again later.\n"},
		{{st = .Auth}, .Send_Message, .Ok, 403, .Scope, "noko gmail: The sign-in of \"work\" does not allow this. Run: noko google auth login --account work --service gmail:sender\n"},
		{{st = .Auth}, .Draft_Create, .Ok, 401, .None, "noko gmail: Gmail refused the sign-in of \"work\". Run: noko google auth login --account work --service gmail:draft\n"},
		{{st = .Auth}, .Draft_Create, .Ok, 403, .Api_Disabled, "noko gmail: The Gmail API is not enabled in your Google Cloud project. Enable it in the console, then try again.\n"},
		{{st = .Storage}, .Draft_Get, .Ok, 200, .Answer_Lost, "noko gmail: The answer could not be put together. Nothing was changed.\n"},
		{{st = .Http}, .Draft_Create, .Ok, 400, .None, ""},
		{{st = .Ok}, .Draft_Create, .Ok, 200, .None, ""},
	}
	for c in cases {
		b := strings.builder_make(context.temp_allocator)
		explain_write(&b, c.result, c.signin, {op = c.op, account = "work"}, c.http, c.reason)
		testing.expect_value(t, strings.to_string(b), c.want)
	}
	signin := strings.builder_make(context.temp_allocator)
	explain_write(&signin, {st = .Denied}, .Scope_Missing, {op = .Send_Draft, account = "work"}, 0, .None)
	testing.expect_value(
		t,
		strings.to_string(signin),
		"noko gmail: The Google account \"work\" has not allowed gmail:sender. Run: noko google auth login --account work --service gmail:sender\n",
	)
}

@(test)
help_for_the_write_words :: proc(t: ^testing.T) {
	for word in ([]string{"draft", "drafts", "send"}) {
		testing.expect(t, is_help({word, "--help"}))
		testing.expect(t, !is_help({word}))
	}
	testing.expect(t, !is_help({"draft", "create"}))
	testing.expect(t, !is_help({"profile", "--help"}))
	testing.expect(t, strings.contains(USAGE, "noko gmail send draft --id ID --allow-send"))
}

// The newline of a receipt and its publication refused in turn, at the code
// that run_write ends with. Only an accepted change is warned about.
@(private = "file")
check_write_finalizer :: proc(t: ^testing.T) {
	UNREAD :: "noko gmail: Gmail accepted the request, but its answer could not be read. Do not repeat it.\n"
	ACCEPTED :: "kept|{\"ok\":false,\"status\":\"bad_response\"}\n"
	NOTHING :: "noko gmail: The answer could not be put together. Nothing was changed.\n"
	STORAGE :: "kept|{\"ok\":false,\"status\":\"storage\"}\n"
	Row :: struct {
		op:                gmailwrite.Operation,
		body, failed, said: string,
	}
	for row in ([]Row{
		{.Send_Message, `{"ok":true,"data":{"id":"m1","threadId":"t1","labelIds":["SENT"]}}`, ACCEPTED, UNREAD},
		{.Draft_Update, `{"ok":true,"data":{"id":"r1","message":{"id":"m1","threadId":"t1"}}}`, ACCEPTED, UNREAD},
		{.Draft_Delete, `{"ok":true,"data":null}`, ACCEPTED, UNREAD},
		{.Drafts_List, `{"ok":true,"data":{"drafts":[{"id":"r1","message":{"id":"m1","threadId":"t1"}}]}}`, STORAGE, NOTHING},
		{.Draft_Get, `{"ok":true,"data":{"id":"r1","message":{"id":"m1","threadId":"t1","snippet":"a\\\"b"}}}`, STORAGE, NOTHING},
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
			testing.expect(t, cap(out.buf) - len(out.buf) <= len(row.body))
			held.armed, sink.armed = fault == 0, fault == 1
			code := finish_write_line(&line, {st = .Ok}, {op = row.op, account = "work"}, .Ok, 200, .None, &out, &err)
			testing.expect_value(t, held.hits, fault == 0 ? 1 : 0)
			testing.expect_value(t, sink.hits, fault == 1 ? 1 : 0)
			if fault == 2 {
				testing.expect_value(t, code, 0)
				testing.expect_value(t, strings.to_string(out), strings.concatenate({"kept|", row.body, "\n"}, context.temp_allocator))
				testing.expect_value(t, strings.to_string(err), "")
			} else {
				testing.expect_value(t, code, 5)
				testing.expect_value(t, strings.to_string(out), row.failed)
				testing.expect_value(t, strings.to_string(err), row.said)
			}
		}
	}
	// An unknown outcome stays what it is.
	line: gmail.Output
	testing.expect(t, gmail.output_init(&line))
	defer gmail.output_destroy(&line)
	out := strings.builder_make(context.temp_allocator)
	err := strings.builder_make(context.temp_allocator)
	code := finish_write_line(&line, {st = .Transport, unknown = true}, {op = .Send_Message, account = "work"}, .Ok, 0, .None, &out, &err)
	testing.expect_value(t, code, 5)
	testing.expect_value(t, strings.to_string(out), "{\"ok\":false,\"status\":\"outcome_unknown\"}\n")
	testing.expect_value(t, strings.to_string(err), "noko gmail: The answer of Gmail was lost, so the mail may have been sent. Look in Sent before you try again.\n")
}

@(private = "file")
check_mailbox_finalizer :: proc(t: ^testing.T) {
	for fault in 0 ..< 3 {
		held := One_Refusal{backing = context.allocator}
		sink := One_Refusal{backing = context.allocator}
		line: gmail.Output
		if !testing.expect(t, gmail.output_init(&line, one_refusal(&held))) {return}
		defer gmail.output_destroy(&line)
		out := strings.builder_make(one_refusal(&sink))
		defer strings.builder_destroy(&out)
		err := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&err)
		body := `{"ok":true,"data":{"id":"message-1234567890"}}`
		if !stage_full(t, &line, body) {return}
		held.armed, sink.armed = fault == 0, fault == 1
		code := finish_mailbox_line(&line, nil, {st = .Ok}, .Ok, &out, &err)
		testing.expect_value(t, held.hits, int(fault == 0))
		testing.expect_value(t, sink.hits, int(fault == 1))
		if fault < 2 {
			testing.expect_value(t, code, 5)
			testing.expect_value(t, strings.to_string(out), "{\"ok\":false,\"status\":\"bad_response\"}\n")
			testing.expect(t, strings.contains(strings.to_string(err), "Do not repeat it."))
		} else {
			testing.expect_value(t, code, 0)
			testing.expect(t, strings.contains(strings.to_string(out), body))
			testing.expect_value(t, strings.to_string(err), "")
		}
	}
}
