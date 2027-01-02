package connector_eventchat

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import evs "../../eventsserve"
import secret "../secret"
import transport "../transport"
import http "../../../vendor/odin-http-client/odin/http"

Body_Limit :: 4 * 1024 * 1024
Poll_Interval_MS :: 1000
Max_Reply_Bytes :: 4096

// Additional source help for the CLI owner to include with its serve options.
HELP :: `Remote chat inputs:
  telegram  getUpdates for one exclusive bot, filtered by granted chat IDs
  discord   channel.messages for one configured channel
  slack     conversations.history for one configured channel
  matrix    sync for an account, filtered by granted joined rooms
  The first fetch sets a silent starting position.
  Replies require --chat-replies and a separate exact grant.
  Telegram, Discord and Slack replies use the original channel and message.
`

// Stable storage owned by the serve slot. Only its worker mutates polling
// state. Immutable descriptor, token and transport configuration also serve
// a separately authorized reply. Close only once all borrowers have joined.
Client :: struct {
	allocator: runtime.Allocator,
	descriptor: evs.Remote_Descriptor,
	base, authority: string,
	hosts: [1]string,
	host_bytes: [253]u8,
	token: secret.Secret,
	transport_client: transport.Client,
	binding: evs.Digest,
	continuation: Continuation,
	slack: ^Slack_State,
}

@(private)
Continuation :: struct {
	ticket: evs.Remote_Ticket,
	token: [evs.MAX_SOURCE_TOKEN]u8, // owned comparison storage
	retries: int,
}

@(private)
alnum :: proc(b: u8) -> bool {
	return b >= '0' && b <= '9' || b >= 'A' && b <= 'Z' || b >= 'a' && b <= 'z'
}

valid_token :: proc(s: string) -> bool {
	if s == "" || len(s) > evs.MAX_SOURCE_TOKEN || !utf8.valid_string(s) do return false
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7f do return false
	}
	return true
}

@(private)
cut_on :: proc(text, delimiter: string) -> (string, string, bool) {
	head, separator, tail := strings.partition(text, delimiter)
	return head, tail, separator != ""
}

@(private)
base_parts :: proc(s: string) -> (base, authority, host: string, ok: bool) {
	if len(s) > evs.MAX_ENVELOPE_BYTES || !strings.has_prefix(s, "https://") do return
	rest := s[len("https://"):]
	domain, path, _ := cut_on(rest, "/")
	host = strings.trim_suffix(domain, ":443")
	if !http.valid_dns_name(host) do return "", "", "", false
	// The fixed prefix may have one trailing slash. Every interior segment is
	// unescaped and nonempty so no intermediary can reinterpret its structure.
	for remaining := strings.trim_suffix(path, "/"); remaining != ""; {
		part, tail, has_slash := cut_on(remaining, "/")
		if part == "" || part == "." || part == ".." || (has_slash && tail == "") do return "", "", "", false
		for i in 0 ..< len(part) {
			if !unreserved(part[i]) do return "", "", "", false
		}
		remaining = tail
	}
	if strings.contains(rest, "//") do return "", "", "", false
	// Check the authority with the same grammar the transport will apply.
	probe: [266]u8
	n := copy(probe[:], s[:len("https://")+len(domain)])
	probe[n] = '/'
	target, err := http.parse_uri(string(probe[:n+1]), false)
	if err != .None || target.kind != .Dns do return "", "", "", false
	return strings.trim_suffix(s, "/"), domain, host, true
}

@(private)
u64_value :: proc(s: string) -> (n: u64, ok: bool) {
	if s == "" do return 0, false
	for i in 0 ..< len(s) {
		b := s[i]
		if b < '0' || b > '9' do return 0, false
		digit := u64(b - '0')
		if n > (max(u64) - digit) / 10 do return 0, false
		n = n * 10 + digit
	}
	return n, true
}

@(private)
identifier :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 do return false
	for i in 0 ..< len(s) {
		if !alnum(s[i]) && s[i] != '.' && s[i] != '-' && s[i] != '_' do return false
	}
	return true
}

// Principal number for the owner's cross-root exclusive Telegram lock.
telegram_principal :: proc(token: string) -> (u64, bool) {
	number, key, separated := cut_on(token, ":")
	id, valid := u64_value(number)
	if !separated || !valid || id == 0 || key == "" || len(token) > secret.MAX_BYTES do return 0, false
	for i in 0 ..< len(key) {
		if !alnum(key[i]) && key[i] != '_' && key[i] != '-' do return 0, false
	}
	return id, true
}

descriptor_valid :: proc(d: evs.Remote_Descriptor) -> bool {
	_, _, _, endpoint_ok := base_parts(d.binding.endpoint)
	if !endpoint_ok || !valid_token(d.binding.id) || !valid_token(d.binding.account) ||
	   len(d.channels) == 0 || len(d.channels) > evs.MAX_SOURCE_MESSAGES {
		return false
	}
	for channel, i in d.channels {
		if !valid_token(channel) do return false
		for other in d.channels[:i] {
			if channel == other do return false
		}
	}
	b := d.binding
	#partial switch d.operation {
	case .Telegram_Updates:
		if b.adapter != .Telegram || b.channel != "" do return false
		for channel in d.channels {
			if !telegram_id(channel) do return false
		}
	case .Discord_Messages:
		if b.adapter != .Discord || len(d.channels) != 1 || b.channel != d.channels[0] ||
		   !discord_id(b.channel) || ((b.ignore_self || b.require_mention || b.bot != "") && !discord_id(b.bot)) {
		return false
	}
	case .Slack_History:
		if b.adapter != .Slack || len(d.channels) != 1 || b.channel != d.channels[0] do return false
	case .Matrix_Sync:
		if b.adapter != .Matrix || b.channel != "" do return false
		for room in d.channels {
			if room == "!" || room[0] != '!' || strings.contains_any(room, " \t\r\n") do return false
		}
	case:
		return false
	}
	return true
}

// desc and test configuration borrow immutable serve-slot storage through
// close. token is copied into wipeable storage. Open is purely local.
// allocator must support freeing and cross-thread allocation.
open :: proc(c: ^Client, desc: evs.Remote_Descriptor, binding: evs.Digest, token: string,
             a: runtime.Allocator, test: ^transport.Test_Setup = nil) -> bool {
	c^ = {}
	if !descriptor_valid(desc) || binding == {} || a.procedure == nil || len(token) == 0 || len(token) > secret.MAX_BYTES ||
	   !secret.visible(token) {
		return false
	}
	if desc.operation == .Telegram_Updates {
		if _, valid := telegram_principal(token); !valid do return false
	}
	c.allocator, c.descriptor, c.binding = a, desc, binding
	base, authority, host, _ := base_parts(desc.binding.endpoint)
	c.base, c.authority = base, authority
	n := copy(c.host_bytes[:], host)
	for &b in c.host_bytes[:n] {
		if b >= 'A' && b <= 'Z' do b += 'a' - 'A'
	}
	c.hosts[0] = string(c.host_bytes[:n])
	ok: bool
	c.token, ok = secret.make_secret(token, a)
	published := false
	defer if !published { close(c) }
	if !ok do return false
	if transport.client_open(&c.transport_client, {hosts = c.hosts[:], test = test}, a) != .None do return false
	if desc.operation == .Slack_History {
		err: runtime.Allocator_Error
		c.slack, err = new(Slack_State, a)
		if err != nil do return false
	}
	published = true
	return true
}

close :: proc(c: ^Client) {
	if c.slack != nil {
		slack_clear(c)
		free(c.slack, c.allocator)
	}
	transport.client_close(&c.transport_client)
	secret.destroy(&c.token)
	c^ = {}
}

channel_allowed :: proc(c: ^Client, channel: string) -> bool {
	for allowed in c.descriptor.channels {
		if channel == allowed do return true
	}
	return false
}

// Also usable by the durable owner before accepting a recovered position.
position_valid :: proc(operation: evs.Remote_Operation, pos: evs.Remote_Position) -> bool {
	if pos.batch == 0 {
		#partial switch operation {
		case .Telegram_Updates, .Discord_Messages, .Slack_History, .Matrix_Sync:
			return pos.token == ""
		}
		return false
	}
	if pos.batch < 0 || !valid_token(pos.token) do return false
	#partial switch operation {
	case .Telegram_Updates, .Discord_Messages:
		_, good := u64_value(pos.token)
		return good
	case .Slack_History:
		_, good := slack_timestamp(pos.token)
		return good
	case .Matrix_Sync:
		return true
	}
	return false
}

request_valid :: proc(c: ^Client, r: evs.Remote_Request, operation: evs.Remote_Operation) -> bool {
	return c != nil && c.token != nil && c.descriptor.operation == operation && r.descriptor.operation == operation &&
		r.descriptor.binding == c.descriptor.binding && r.ticket.binding == c.binding &&
		r.ticket.attempt != 0 && r.ticket.generation != 0 && position_valid(operation, r.ticket.predecessor) &&
		r.allocator.procedure != nil && r.cancelled != nil
}

request_cancelled :: proc(r: ^evs.Remote_Request) -> bool {
	return r.cancelled != nil && r.cancelled(r.cancel_user)
}

@(private)
live :: proc(ctx: rawptr) -> bool {
	return !request_cancelled((^evs.Remote_Request)(ctx))
}

@(private)
unreserved :: proc(b: u8) -> bool {
	return alnum(b) || b == '-' || b == '.' || b == '_' || b == '~'
}

Param :: struct { name, value: string }

// One copy of the target is constructed with sufficient capacity before any
// bytes are written. The caller wipes the allocation, including Telegram auth.
@(private)
target :: proc(c: ^Client, path: string, params: []Param) -> (out: evs.Writer, ok: bool) {
	token := secret.expose(c.token) if c.descriptor.operation == .Telegram_Updates else ""
	capacity := len(c.base) + len(path) + 1
	if token != "" do capacity += len(token) + len("bot/")
	for param in params {
		capacity += 2 + len(param.name)
		for i in 0 ..< len(param.value) {
			capacity += 1 if unreserved(param.value[i]) else 3
		}
	}
	bytes, failed := make([dynamic]u8, 0, capacity, c.transport_client.allocator)
	if failed != nil do return {}, false
	w := evs.Writer{bytes = bytes, limit = capacity}
	evs.put(&w, c.base)
	evs.put(&w, "/")
	if token != "" {
		evs.put(&w, "bot")
		evs.put(&w, token)
		evs.put(&w, "/")
	}
	evs.put(&w, path)
	for param, i in params {
		evs.put(&w, "?" if i == 0 else "&")
		evs.put(&w, param.name)
		evs.put(&w, "=")
		hex := "0123456789ABCDEF"
		for j in 0 ..< len(param.value) {
			b := param.value[j]
			single := [1]u8{b}
			escape := [3]u8{'%', hex[b >> 4], hex[b & 15]}
			evs.put(&w, string(single[:]) if unreserved(b) else string(escape[:]))
		}
	}
	return w, !w.failed
}

@(private)
perform :: proc(c: ^Client, r: ^evs.Remote_Request, path: string, params: []Param, method: http.Method,
                 body: []u8, body_limit: u64) -> (transport.Response, transport.Failure) {
	if request_cancelled(r) do return {}, {code = .Cancelled}
	url, built := target(c, path, params)
	defer delete(url.bytes)
	if !built do return {}, {code = .Memory}
	headers := [?]http.Field{{"Accept", "application/json"}, {"Content-Type", "application/json"}}
	limits := transport.default_limits()
	limits.body, limits.error_body = body_limit, body_limit
	limits.head, limits.idle, limits.total = 35 * time.Second, 35 * time.Second, 35 * time.Second
	req := transport.Request{
		admission = {r, live}, url = string(url.bytes[:]), method = method,
		limits = limits, headers = headers[:1],
	}
	if c.descriptor.operation != .Telegram_Updates {
		prefix := "Bot " if c.descriptor.operation == .Discord_Messages else "Bearer "
		req.credential = transport.Credential{c.authority, "Authorization", prefix, c.token}
	}
	if method == .POST {
		req.headers, req.body = headers[:], body
	}
	return transport.perform(&c.transport_client, req)
}

// Scratch uses the same backing allocator as HTTP and retained Slack pages.
// The owner can enforce a shared credit budget through that allocator.
scratch_open :: proc(c: ^Client, arena: ^mem.Dynamic_Arena) -> runtime.Allocator {
	mem.dynamic_arena_init(arena, c.allocator, c.allocator)
	return mem.dynamic_arena_allocator(arena)
}

// Fixed method and bearer authority for the separate Matrix consumer.
matrix_get :: proc(c: ^Client, r: ^evs.Remote_Request) -> (transport.Response, transport.Failure) {
	if !request_valid(c, r^, .Matrix_Sync) do return {}, {code = .Invalid_Request}
	params := [?]Param{{"timeout", "30000"}, {"since", r.ticket.predecessor.token}}
	count := 1 if params[1].value == "" else 2
	return perform(c, r, "_matrix/client/v3/sync", params[:count], .GET, nil, 1024 * 1024)
}

transport_result :: proc(status: int, failure: transport.Failure) -> evs.Remote_Result {
	if status == 401 || status == 403 || failure.status == 401 || failure.status == 403 do return .Denied
	#partial switch failure.code {
	case .Cancelled, .Stopped:
		return .Unknown
	case .None:
		if status >= 200 && status < 300 do return .Page
		if status == 429 || (status >= 500 && status <= 599) do return .Transient
	case .Connect, .Io, .Timeout, .Resolution, .Memory, .Rate_Limited:
		return .Transient
	}
	return .Invalid
}

@(private)
retryable_http :: proc(status: int) -> bool {
	return status == 429 || (status >= 500 && status <= 599)
}

@(private)
continue_from :: proc(c: ^Client, ticket: evs.Remote_Ticket) -> bool {
	last := c.continuation.ticket
	return last.attempt != 0 && ticket.attempt > last.attempt && ticket.binding == last.binding &&
		ticket.generation == last.generation && ticket.predecessor == last.predecessor
}

@(private)
clear_poll :: proc(c: ^Client) {
	c.continuation = {}
	if c.slack != nil do slack_clear(c)
}

// Clears a discarded continuation after worker completion. A separate owner
// admission must precede every subsequent exchange, including a retry.
reset :: proc(c: ^Client) { clear_poll(c) }

// Fits Ees_Remote_Driver.exchange for the three chat read slots.
exchange :: proc(_: rawptr, r: evs.Remote_Request) -> evs.Remote_Observation {
	c := (^Client)(r.state)
	out := evs.Remote_Observation{ticket = r.ticket, result = .Invalid}
	if !request_valid(c, r, r.descriptor.operation) || r.descriptor.operation == .Matrix_Sync do return out
	req := r
	if !continue_from(c, req.ticket) do clear_poll(c)
	keep := false
	defer if !keep { clear_poll(c) }
	if request_cancelled(&req) {
		out.result = .Unknown
		return out
	}
	scratch: mem.Dynamic_Arena
	a := scratch_open(c, &scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	initial := req.ticket.predecessor.token == ""
	prior := req.ticket.predecessor.token
	path: string
	params: [5]Param
	n: int
	#partial switch c.descriptor.operation {
	case .Telegram_Updates:
		path, params[0], params[1], params[2], n = telegram_request(prior)
	case .Discord_Messages:
		path, params[0], params[1], n = discord_request(c.descriptor.binding.channel, prior, a)
	case .Slack_History:
		path, n = "conversations.history", slack_request(c, prior, &params, a)
	}
	if path == "" || n == 0 do return out
	resp, failure := perform(c, &req, path, params[:n], .GET, nil, Body_Limit)
	defer transport.response_destroy(&resp)
	if request_cancelled(&req) {
		out.result = .Unknown
		return out
	}
	result := transport_result(resp.status, failure)
	status := resp.status if resp.status != 0 else failure.status
	switch {
	case result == .Transient && retryable_http(status) && c.continuation.retries < 2:
		delay := 100 * (1 + c.continuation.retries)
		if value, count := transport.header_counted(&resp, "Retry-After"); count == 1 {
			after := transport.parse_retry_after(value, r.now)
			if after >= 0 do delay = max(delay, int(min(after, 60)) * 1000)
		}
		c.continuation.retries += 1
		out.result, out.delay_ms = .Continue, delay
	case result != .Page:
		out.result = result
	case:
		c.continuation.retries = 0
		doc, parsed := evs.parse(resp.body, a, evs.MAX_CONFIG_DEPTH)
		if !parsed do return out
		defer evs.destroy(&doc)
		if c.descriptor.operation != .Discord_Messages {
			if ok := api_ok(&doc); ok != .Page {
				out.result = ok
				return out
			}
		}
		#partial switch c.descriptor.operation {
		case .Telegram_Updates:
			out = telegram_page(c, req, &doc, initial, a)
		case .Discord_Messages:
			out = discord_page(c, req, &doc, initial, a)
		case .Slack_History:
			out = slack_page(c, req, &doc, initial, a)
		}
	}
	if request_cancelled(&req) do return {ticket = r.ticket, result = .Unknown}
	if out.result == .Page || out.result == .Idle || out.result == .Transient do out.delay_ms = Poll_Interval_MS
	if out.result == .Continue {
		c.continuation.ticket = r.ticket
		copied := copy(c.continuation.token[:], prior)
		c.continuation.ticket.predecessor.token = string(c.continuation.token[:copied])
		keep = true
	}
	return out
}

@(private)
api_ok :: proc(d: ^evs.Doc) -> evs.Remote_Result {
	if _, yes := evs.member_of_kind(d, 0, "ok", .True); yes do return .Page
	if _, no := evs.member_of_kind(d, 0, "ok", .False); no {
		code := evs.source_text(d, 0, "error")
		switch code {
		case "not_authed", "invalid_auth", "account_inactive", "token_revoked", "token_expired",
		     "no_permission", "missing_scope", "not_in_channel", "channel_not_found":
			return .Denied
		}
		if n, found := evs.member_of_kind(d, 0, "error_code", .Number); found {
			if d.nodes[n].text == "401" || d.nodes[n].text == "403" do return .Denied
		}
	}
	return .Invalid
}

@(private)
number :: proc(d: ^evs.Doc, row: int, key: string) -> string {
	n, found := evs.member_of_kind(d, row, key, .Number)
	return d.nodes[n].text if found else ""
}

@(private)
optional_kind :: proc(d: ^evs.Doc, row: int, key: string, kind: evs.Kind) -> (int, bool) {
	n, found := evs.member(d, row, key)
	return n, !found || d.nodes[n].kind == kind
}

@(private)
optional_bool :: proc(d: ^evs.Doc, row: int, key: string) -> (bool, bool) {
	n, found := evs.member(d, row, key)
	if !found do return false, true
	return d.nodes[n].kind == .True, d.nodes[n].kind == .True || d.nodes[n].kind == .False
}

@(private)
channel_consistent :: proc(d: ^evs.Doc, row: int, key, expected: string) -> bool {
	node, found := evs.member(d, row, key)
	return !found || (d.nodes[node].kind == .String && d.nodes[node].text == expected)
}

Chat_Message :: struct {
	channel, id, author, text: string,
	bot: bool,
	mentions: []string,
}

// Produces the same seven-field normalized payload used by recording_page.
normalize_chat :: proc(b: evs.Source_Binding, m: Chat_Message, qualify: bool, now: i64,
                       a: runtime.Allocator) -> (evs.Remote_Event, bool) {
	payload := evs.writer(a, evs.MAX_ENVELOPE_BYTES)
	evs.put(&payload, `{"author_id":`)
	evs.put_quoted(&payload, m.author)
	evs.put(&payload, `,"author_is_bot":`)
	evs.put(&payload, "true" if m.bot else "false")
	evs.put(&payload, `,"channel":`)
	evs.put_quoted(&payload, m.channel)
	evs.put(&payload, `,"mentions":[`)
	for mention, i in m.mentions {
		if i != 0 do evs.put(&payload, ",")
		evs.put_quoted(&payload, mention)
	}
	evs.put(&payload, `],"message_id":`)
	evs.put_quoted(&payload, m.id)
	evs.put(&payload, `,"platform":`)
	evs.put_quoted(&payload, evs.SOURCE_NAMES[b.adapter])
	evs.put(&payload, `,"text":`)
	evs.put_quoted(&payload, m.text)
	evs.put(&payload, "}")
	if payload.failed do return {}, false
	hash := evs.digest_text(evs.digest_fields({m.channel, m.id})) if qualify else [64]u8{}
	id, err := strings.concatenate({b.id, ":", string(hash[:]) if qualify else m.id}, a)
	if err != nil do return {}, false
	envelope, written := evs.source_envelope(b.id, id, now, string(payload.bytes[:]), a)
	if !written do return {}, false
	return {envelope, {m.channel, m.id}}, true
}

// Publication copies all observed fields out of scratch or connector storage.
// The request allocator is an owner-managed arena, discarded on any failure.
page :: proc(r: evs.Remote_Request, next: string, events: []evs.Remote_Event) -> evs.Remote_Observation {
	out := evs.Remote_Observation{ticket = r.ticket, result = .Invalid}
	if !valid_token(next) do return out
	remaining := evs.MAX_SOURCE_RECORD - len(next)
	for e in events {
		if len(e.envelope) > evs.MAX_ENVELOPE_BYTES ||
		   len(e.envelope) + len(e.route.channel) + len(e.route.message_id) > remaining {
			return out
		}
		remaining -= len(e.envelope) + len(e.route.channel) + len(e.route.message_id)
	}
	if next == r.ticket.predecessor.token {
		if len(events) == 0 do out.result = .Idle
		return out
	}
	token, err := strings.clone(next, r.allocator)
	if err != nil do return out
	rows, alloc_err := make([]evs.Remote_Event, len(events), r.allocator)
	if alloc_err != nil do return out
	for e, i in events {
		if rows[i].envelope, err = strings.clone(e.envelope, r.allocator); err != nil do return out
		if rows[i].route.channel, err = strings.clone(e.route.channel, r.allocator); err != nil do return out
		if rows[i].route.message_id, err = strings.clone(e.route.message_id, r.allocator); err != nil do return out
	}
	return {ticket = r.ticket, result = .Page, token = token, events = rows}
}

Reply_Outcome :: enum u8 { None, Confirmed, Rejected, Unknown }

Reply_Request :: struct {
	// Caller owns the durable exact-attempt fence. This ticket must be for the
	// admitted reader and current generation, with the effect attempt number.
	ticket: evs.Remote_Ticket,
	route: evs.Remote_Route,
	text: string,
	cancelled: proc(rawptr) -> bool, // may run on the transport guard thread
	cancel_user: rawptr, // borrowed until reply returns
}

Reply_Result :: struct {
	ticket: evs.Remote_Ticket,
	outcome: Reply_Outcome,
}

// Performs exactly one POST. The session owner is responsible for allowing
// only its exact, durably fenced effect to invoke this operation.
reply :: proc(c: ^Client, call: Reply_Request) -> Reply_Result {
	out := Reply_Result{call.ticket, .Rejected}
	if c == nil || c.token == nil || call.ticket.binding != c.binding ||
	   call.ticket.attempt == 0 || call.ticket.generation == 0 ||
	   call.cancelled == nil || call.cancelled(call.cancel_user) ||
	   !identifier(call.route.channel) || !identifier(call.route.message_id) ||
	   !channel_allowed(c, call.route.channel) || len(call.text) > Max_Reply_Bytes ||
	   !utf8.valid_string(call.text) || strings.trim_space(call.text) == "" ||
	   strings.index_byte(call.text, 0) >= 0 {
		return out
	}
	chars := utf8.rune_count_in_string(call.text)
	scratch: mem.Dynamic_Arena
	a := scratch_open(c, &scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	body := evs.writer(a, 6 * Max_Reply_Bytes + 512)
	path: string
	#partial switch c.descriptor.operation {
	case .Telegram_Updates:
		if chars > 4096 || !telegram_id(call.route.message_id) do return out
		path = "sendMessage"
		evs.put(&body, `{"chat_id":`)
		evs.put_quoted(&body, call.route.channel)
		evs.put(&body, `,"reply_to_message_id":`)
		evs.put(&body, call.route.message_id)
		evs.put(&body, `,"text":`)
		evs.put_quoted(&body, call.text)
		evs.put(&body, "}")
	case .Discord_Messages:
		if chars > 2000 || !discord_id(call.route.message_id) do return out
		built, err := strings.concatenate({"channels/", call.route.channel, "/messages"}, a)
		if err != nil do return out
		path = built
		evs.put(&body, `{"content":`)
		evs.put_quoted(&body, call.text)
		evs.put(&body, `,"message_reference":{"message_id":`)
		evs.put_quoted(&body, call.route.message_id)
		evs.put(&body, "}}")
	case .Slack_History:
		if chars > 40000 do return out
		if _, valid := slack_timestamp(call.route.message_id); !valid do return out
		path = "chat.postMessage"
		evs.put(&body, `{"channel":`)
		evs.put_quoted(&body, call.route.channel)
		evs.put(&body, `,"thread_ts":`)
		evs.put_quoted(&body, call.route.message_id)
		evs.put(&body, `,"text":`)
		evs.put_quoted(&body, call.text)
		evs.put(&body, "}")
	case:
		return out
	}
	if body.failed || path == "" do return out
	req := evs.Remote_Request{cancelled = call.cancelled, cancel_user = call.cancel_user}
	resp, failure := perform(c, &req, path, nil, .POST, body.bytes[:], Body_Limit)
	defer transport.response_destroy(&resp)
	if failure.code != .None {
		if failure.delivery != .Not_Sent do out.outcome = .Unknown
		return out
	}
	success := resp.status >= 200 && resp.status < 300
	if resp.status >= 400 && resp.status < 500 && resp.status != 408 && resp.status != 425 do return out
	out.outcome = .Unknown
	if c.descriptor.operation == .Discord_Messages {
		if success do out.outcome = .Confirmed
		return out
	}
	doc, valid := evs.parse(resp.body, a, evs.MAX_CONFIG_DEPTH)
	if !valid do return out
	defer evs.destroy(&doc)
	if _, yes := evs.member_of_kind(&doc, 0, "ok", .True); success && yes do out.outcome = .Confirmed
	if _, no := evs.member_of_kind(&doc, 0, "ok", .False); no do out.outcome = .Rejected
	return out
}
