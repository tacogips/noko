package connector_web

import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"
import registry "../registry"
import transport "../transport"

MAX_REQUEST_BODY :: 65_536

Verb :: enum u8 { Invalid, Get, Post, Put, Patch, Delete }

verb_name :: proc(verb: Verb) -> string {
	switch verb {
	case .Invalid: return ""
	case .Get: return "GET"
	case .Post: return "POST"
	case .Put: return "PUT"
	case .Patch: return "PATCH"
	case .Delete: return "DELETE"
	}
	return ""
}

@(private)
parse_verb :: proc(name: string) -> Verb {
	if name != "" {
		for verb in Verb {
			if verb_name(verb) == name {return verb}
		}
	}
	return .Invalid
}

@(private)
Rest_Plan :: struct {
	method, intent: Verb,
	body: string,
	has_body, fail_http: bool,
	max_bytes: int,
	timeout: time.Duration,
}

@(private)
Rest_Flag :: enum { Method, Body, Max_Bytes, Timeout, Fail_Http, Intent }

@(private)
parse_rest :: proc(args: []string) -> (Command, bool) {
	if len(args) < 2 || args[1] == "" || strings.has_prefix(args[1], "-") {return {}, false}
	o := default_options()
	p := Rest_Plan{method = .Get, max_bytes = o.max_bytes, timeout = o.timeout}
	seen: bit_set[Rest_Flag]
	for i := 2; i < len(args); i += 1 {
		flag: Rest_Flag
		switch args[i] {
		case "--method": flag = .Method
		case "--body": flag = .Body
		case "--max-bytes": flag = .Max_Bytes
		case "--timeout": flag = .Timeout
		case "--fail-on-http-error": flag = .Fail_Http
		case "--approve-mutation": flag = .Intent
		case: return {}, false
		}
		if flag in seen {return {}, false}
		seen += {flag}
		if flag == .Fail_Http {
			p.fail_http = true
			continue
		}
		i += 1
		if i == len(args) {return {}, false}
		value := args[i]
		ok := true
		#partial switch flag {
		case .Method:
			p.method = parse_verb(value)
			ok = p.method != .Invalid
		case .Intent:
			p.intent = parse_verb(value)
			ok = p.intent != .Invalid && p.intent != .Get
		case .Body:
			p.body, p.has_body = value, true
			ok = len(value) <= MAX_REQUEST_BODY && utf8.valid_string(value)
		case .Max_Bytes:
			p.max_bytes, ok = bounded(value, 1, MAX_BYTES)
		case .Timeout:
			seconds: int
			seconds, ok = bounded(value, 1, MAX_TIMEOUT_SECONDS)
			p.timeout = time.Duration(seconds) * time.Second
		}
		if !ok {return {}, false}
	}
	if (p.has_body && (p.method == .Get || p.method == .Delete)) ||
	   (p.intent != .Invalid && p.method == .Get) {return {}, false}
	return {url = args[1], rest = p}, true
}

@(private)
cancelled :: proc(cancel: ^transport.Cancel) -> bool {
	return cancel != nil && sync.atomic_load(&cancel.flag) != 0
}

@(private)
explicit_https :: proc(raw: string) -> bool {
	return len(raw) >= 8 && strings.equal_fold(raw[:8], "https://") &&
	       strings.index_byte(raw, '#') < 0
}

@(private)
canonical_https :: proc(raw: string) -> (string, Status) {
	if !explicit_https(raw) {return "", .Refused_Url}
	admitted, st := admit_url(raw)
	if st != .Ok {return "", st}
	defer delete(admitted)
	buffer: [MAX_URL]u8 = ---
	normalized, joined := join_into(buffer[:], admitted, admitted)
	if joined != .Ok {return "", .Refused_Url}
	owned, err := strings.clone(normalized)
	if err != nil {return "", .Memory}
	return owned, .Ok
}

@(private)
execute_rest :: proc(client: ^transport.Client, c: Command, out: ^strings.Builder, host: Host) -> (Status, int) {
	p := c.rest
	mutation := p.method != .Get
	if mutation && (p.intent != p.method || cancelled(host.cancel)) {return .Permission_Denied, 0}
	op := "rest_get"
	effect := registry.Effect.Read
	scope := "public_web"
	if mutation {
		op, effect, scope = "rest_write", .Write, "web_mutate"
		if p.method == .Delete {op, effect = "rest_delete", .Delete}
	}
	if !registered_operation(op, effect, scope) {return .Unsupported, 0}
	url, st := canonical_https(c.url)
	if st != .Ok {return st, 0}
	defer delete(url)
	client_local: transport.Client
	active := client
	if active == nil {
		if !open_web_client(&client_local) {return .Unsupported, 0}
		active = &client_local
	}
	defer if client == nil {transport.client_close(&client_local)}

	if mutation {
		when MUTANT != "rest_ignore_grant" {
			if host.mutation == nil || !host.mutation(host.data, {p.method, url, p.body}, host.cancel) ||
			   cancelled(host.cancel) {return .Permission_Denied, 0}
		}
	}
	Headers :: type_of(transport.Request{}.headers)
	headers := Headers{{"User-Agent", AGENT}, {"Accept-Encoding", "identity"}, {"Content-Type", "text/plain; charset=utf-8"}}
	r := transport.Request{
		url = url, headers = headers[:2], cancel = host.cancel,
		limits = {
			body = u64(p.max_bytes), error_body = u64(min(p.max_bytes, ERROR_BODY)),
			connect = min(10 * time.Second, p.timeout), head = p.timeout,
			idle = p.timeout, total = p.timeout, attempts = 1,
		},
	}
	switch p.method {
	case .Invalid: return .Usage, 0
	case .Get: r.method = .GET
	case .Post: r.method = .POST
	case .Put: r.method = .PUT
	case .Patch: r.method = .PATCH
	case .Delete: r.method = .DELETE
	}
	if p.has_body {
		r.headers = headers
		r.body = transmute([]u8)p.body
	}
	resp, failure := transport.perform(active, r)
	defer transport.response_destroy(&resp)
	if failure.status >= 300 && failure.status < 400 {return .Bad_Redirect, 0}
	if failure.code != .None {
		incomplete := failure.code == .Io || failure.code == .Protocol || failure.code == .Timeout ||
		              failure.code == .Cancelled || failure.code == .Stopped
		if mutation && (failure.delivery == .Unknown || (incomplete && failure.delivery == .Answered)) {
			return .Uncertain, 0
		}
		if failure.code == .Too_Large {return .Too_Large, 0}
		return status_of(failure), 0
	}
	if cancelled(host.cancel) {return .Timeout, 0}
	body := string(resp.body)
	if !utf8.valid_string(body) {return .Encoding, 0}
	payload := Rest_Output{resp.status, body, true, NOTICE}
	if rendered := render_data(out, payload); rendered != .Ok {return rendered, 0}
	return .Ok, 5 if p.fail_http && resp.status >= 400 else 0
}

@(private)
Rest_Output :: struct {
	status: int,
	body: string,
	untrusted: bool,
	notice: string,
}
