#+build darwin
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import auth "../../../odin/connectors/auth"
import gmailcli "../../../odin/connectors/gmailcli"
import gmailwrite "../../../odin/connectors/gmailwrite"
import google "../../../odin/connectors/google"
import secret "../../../odin/connectors/secret"
import transport "../../../odin/connectors/transport"

MAILBOX_REFRESH :: "canary-mailbox-refresh"
MAILBOX_RENEWED :: "canary-mailbox-renewed"

mailbox_trace :: proc(record: $T) {
	if config.mailbox_trace == "" {die("mailbox trace missing")}
	text, err := json.marshal(record, allocator = context.temp_allocator)
	if err != nil {die("mailbox trace encoding")}
	file, st := os.open(config.mailbox_trace, os.O_WRONLY + os.O_APPEND)
	if st != nil {die("mailbox trace open")}
	n, wst := os.write(file, text)
	m, lst := os.write(file, []u8{'\n'})
	closed := os.close(file)
	if n != len(text) || m != 1 || wst != nil || lst != nil || closed != nil {die("mailbox trace write")}
}

mailbox_refresh :: proc(_: ^google.Env, url: string, form: []u8) -> google.Post_Result {
	record := struct {
		kind, url: string,
		refresh_matches: bool,
	}{
		"refresh", url,
		strings.contains(transmute(string)form, "refresh_token=" + MAILBOX_REFRESH + "&") ||
		strings.has_suffix(transmute(string)form, "refresh_token=" + MAILBOX_REFRESH),
	}
	mailbox_trace(record)
	return {status = 200, body = transmute([]u8)string("{\"access_token\":\"" + MAILBOX_RENEWED + "\",\"expires_in\":3600,\"token_type\":\"Bearer\"}")}
}

mailbox_exchange :: proc(_: ^transport.Client, req: transport.Request) -> (transport.Response, transport.Failure) {
	credential, has := req.credential.?
	body, bytes := req.body.([]u8)
	if !bytes && req.body != nil {die("mailbox body is not bytes")}
	record := struct {
		kind, method, url, body: string,
		headers: []transport.Field,
		host, header, prefix: string,
		bearer_matches, has_cancel, repeatable, repeat_refused: bool,
		limits: transport.Limits,
	}{
		kind = "mailbox", method = fmt.tprintf("%v", req.method), url = req.url,
		body = transmute(string)body, headers = req.headers,
		host = credential.host, header = credential.header, prefix = credential.prefix,
		bearer_matches = has && secret.expose(credential.value) == config.mailbox_bearer,
		has_cancel = req.cancel == &cancel, repeatable = req.repeatable, repeat_refused = req.repeat_refused,
		limits = req.limits,
	}
	mailbox_trace(record)
	switch config.mailbox_fault {
	case "cancel-inside":
		transport.cancel(req.cancel)
		return {}, {code = .Cancelled, delivery = .Unknown}
	case "unsent-cancel":
		transport.cancel(req.cancel)
		return {}, {code = .Cancelled, delivery = .Not_Sent}
	case "disconnect": return {}, {code = .Io, delivery = .Unknown}
	case "timeout": return {}, {code = .Timeout, delivery = .Unknown}
	case "503": return {status = 503}, {}
	case "401": return {status = 401}, {}
	case "", "cancel-before":
	case: die("unknown mailbox fault")
	}
	return {status = 200, body = transmute([]u8)config.mailbox_reply}, {}
}

run_mailbox_fixture :: proc() -> int {
	p: gmailwrite.Mailbox_Prepared
	defer gmailwrite.mailbox_destroy(&p)
	out, err := strings.builder_make(), strings.builder_make()
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	if st := gmailcli.prepare_mailbox(config.args, &p); st != .Ok {
		code := gmailcli.mailbox_refused(st, &out, &err)
		return gmailcli.print(&out, &err, code)
	}
	local, st := auth.open(config.root, false)
	#partial switch st {
	case .Ok, .Absent:
	case: die(auth.status_text(st))
	}
	defer auth.close(&local)
	if config.mailbox_fault == "cancel-before" {transport.cancel(&cancel)}
	env := google.Env{
		store = &local, cancel = &cancel, now = proc(_: rawptr) -> i64 {return 1000},
		post = mailbox_refresh,
	}
	host := gmailcli.Host{google = &env, client = &mail_client, invocation = 10 * time.Minute, request = 30 * time.Second}
	code := gmailcli.run_mailbox(&host, &p, &out, &err, mailbox_exchange)
	return gmailcli.print(&out, &err, code, code == 0)
}

// Positive controls through the same selector, alongside direct legacy
// parser refusals for every mailbox operation.
mailbox_parse_fixture :: proc() -> int {
	_, read := gmailcli.request_of(config.args)
	_, write := gmailcli.write_request_of(config.args)
	switch gmailcli.route(config.args) {
	case .Read: if read == .Ok && write != .Ok {return 0}
	case .Write: if read != .Ok && write == .Ok {return 0}
	case .Mailbox:
		if read != .Denied || write != .Missing {return 2}
		p: gmailwrite.Mailbox_Prepared
		defer gmailwrite.mailbox_destroy(&p)
		if gmailcli.prepare_mailbox(config.args, &p) == .Ok {return 0}
	}
	return 2
}
