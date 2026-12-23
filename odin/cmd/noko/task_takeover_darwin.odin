#+build darwin
package main

// `noko task takeover`: a real client of one takeover grant. One connection to
// the literal loopback endpoint, no name lookup, proxy, redirect or retry. The
// lease token goes only to the private pipe on FD 3.

import "core:mem"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:c"
import "core:time"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import ta "../../taskattempt"
import th "../../taskhandover"
import gql "../../../vendor/odin-graphql/graphql"

TASK_REPLY_BYTES :: 64 * 1024
TASK_TAKE_DOCUMENT :: `mutation Take($input: TakeoverTaskInput!) { takeoverTask(input: $input) { hostId attemptId sessionId fence expiresAt heartbeatToken heartbeatMs packet { handoverId taskId digest reasonKind resumeStepId } errors { code message } } }`

Task_Client :: struct {
	task:     string,
	handover: string,
	port:     int,
}

task_takeover_parse :: proc(tail: []string) -> (o: Task_Client, ok: bool) {
	if len(tail) != 6 || tail[0] != "takeover" || tail[2] != "--handover-id" || tail[4] != "--endpoint" {return {}, false}
	id, id_ok := task_decimal(tail[1])
	id_ok = id_ok && id != 0 || th.task_id_ok(tail[1])
	_, handover_ok := ta.text_make(tail[3])
	url := tail[5]
	PREFIX :: "http://127.0.0.1:"
	SUFFIX :: "/graphql"
	if !id_ok || !handover_ok || !strings.has_prefix(url, PREFIX) || !strings.has_suffix(url, SUFFIX) ||
	   len(url) <= len(PREFIX) + len(SUFFIX) {
		return {}, false
	}
	port, port_ok := task_decimal(url[len(PREFIX):len(url) - len(SUFFIX)])
	if !port_ok || port < 1 || port > 65535 {return {}, false}
	return Task_Client{tail[1], tail[3], int(port)}, true
}

@(private = "file")
task_client_fail :: proc(text: string) -> int {
	_ = pdfcli.write_all(.Err, "noko: task takeover: ")
	_ = pdfcli.write_all(.Err, text)
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

@(private = "file")
task_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for ch in transmute([]u8)s {
		if ch == '"' || ch == '\\' {strings.write_byte(b, '\\')}
		strings.write_byte(b, ch)
	}
	strings.write_byte(b, '"')
}

// Send one request and read the whole reply.
@(private = "file")
task_exchange :: proc(o: Task_Client, request: []u8, reply: []u8) -> (int, bool) {
	sock, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = o.port})
	if err != nil {return 0, false}
	defer net.close(sock)
	_ = net.set_option(sock, .Receive_Timeout, 30 * time.Second)
	_ = net.set_option(sock, .Send_Timeout, 30 * time.Second)
	rest := request
	for len(rest) > 0 {
		n, serr := net.send_tcp(sock, rest)
		if serr != nil || n <= 0 {return 0, false}
		rest = rest[n:]
	}
	total := 0
	for total < len(reply) {
		n, rerr := net.recv_tcp(sock, reply[total:])
		if rerr != nil {return 0, false}
		if n == 0 {return total, true}
		total += n
	}
	return 0, false
}

task_takeover_main :: proc(tail: []string) -> int {
	o, ok := task_takeover_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, TASK_USAGE)
		return 2
	}
	flowrun.native_ignore_sigpipe()
	// Both private channels are checked before anything is sent. The pipe check
	// also precedes the socket, which could otherwise take descriptor 3.
	if !task_pipe_ok(3, true) {return task_client_fail("FD 3 must be an inherited output pipe")}
	token: [CATALOG_SERVE_TOKEN_BYTES]u8
	defer mem.zero_explicit(raw_data(token[:]), len(token))
	if !catalog_serve_secret(&token) {return task_client_fail("stdin must carry the bearer")}

	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage)
	defer mem.dynamic_arena_destroy(&storage)
	arena := mem.dynamic_arena_allocator(&storage)

	body := strings.builder_make(arena)
	strings.write_string(&body, `{"query":`)
	task_quote(&body, TASK_TAKE_DOCUMENT)
	strings.write_string(&body, `,"operationName":"Take","variables":{"input":{"taskId":`)
	task_quote(&body, o.task)
	strings.write_string(&body, `,"handoverId":`)
	task_quote(&body, o.handover)
	strings.write_string(&body, `}}}`)

	head := strings.builder_make(0, 1024, arena)
	defer mem.zero_explicit(raw_data(head.buf), len(head.buf))
	strings.write_string(&head, "POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:")
	strings.write_int(&head, o.port)
	strings.write_string(&head, "\r\nAuthorization: Bearer ")
	strings.write_string(&head, string(token[:]))
	strings.write_string(&head, "\r\nContent-Type: application/json\r\nContent-Length: ")
	strings.write_int(&head, strings.builder_len(body))
	strings.write_string(&head, "\r\nConnection: close\r\n\r\n")
	strings.write_string(&head, strings.to_string(body))

	reply: [TASK_REPLY_BYTES]u8
	defer mem.zero_explicit(raw_data(reply[:]), len(reply))
	n, sent := task_exchange(o, head.buf[:], reply[:])
	if !sent {return task_client_fail("delivery is uncertain; inspect the board and do not retry the claim")}
	text := string(reply[:n])
	split := strings.index(text, "\r\n\r\n")
	if split < 0 || !strings.has_prefix(text, "HTTP/1.1 200 OK\r\n") {return task_client_fail("the request was refused")}
	root, parsed := task_json_parse(text[split + 4:], arena)
	if !parsed {return task_client_fail("the reply is not acceptable; inspect the board")}
	return task_client_report(o, root)
}

@(private = "file")
task_client_report :: proc(o: Task_Client, root: gql.Value) -> int {
	BAD :: "the reply is not acceptable; inspect the board"
	top, payload: [1]gql.Value
	if !task_fields(root, {"data"}, top[:]) || !task_fields(top[0], {"takeoverTask"}, payload[:]) {
		return task_client_fail("the request was refused")
	}
	names := [?]string{"hostId", "attemptId", "sessionId", "fence", "expiresAt", "heartbeatToken", "heartbeatMs", "packet", "errors"}
	f: [len(names)]gql.Value
	if !task_fields(payload[0], names[:], f[:]) || f[8].kind != .List {return task_client_fail(BAD)}
	if len(f[8].items) != 0 {
		code, has := gql.value_get(f[8].items[0], "code")
		if has && code.kind == .String {
			switch code.s {
			case "not_found", "invalid_input", "conflict", "unauthorized", "internal": return task_client_fail(code.s)
			}
		}
		return task_client_fail(BAD)
	}
	host, host_ok := task_id_value(f[0])
	attempt, attempt_ok := task_id_value(f[1])
	session, session_ok := task_id_value(f[2])
	fence, fence_ok := task_int_value(f[3])
	expires, expires_ok := task_id_value(f[4])
	secret, secret_ok := task_id_value(f[5])
	beat, beat_ok := task_int_value(f[6])
	packet: [5]gql.Value
	if !host_ok || !attempt_ok || !session_ok || !fence_ok || fence == 0 || !expires_ok || !secret_ok || secret.n != TASK_TOKEN_CHARS ||
	   !beat_ok || beat != ta.HEARTBEAT_MS ||
	   !task_fields(f[7], {"handoverId", "taskId", "digest", "reasonKind", "resumeStepId"}, packet[:]) ||
	   packet[0].kind != .String || packet[0].s != o.handover || packet[1].kind != .String || packet[1].s != o.task {
		return task_client_fail(BAD)
	}
	line: [TASK_TOKEN_CHARS + 1]u8
	defer mem.zero_explicit(raw_data(line[:]), len(line))
	copy(line[:], ta.text_of(&secret))
	line[TASK_TOKEN_CHARS] = '\n'
	sent := posix.write(posix.FD(3), raw_data(line[:]), c.size_t(len(line)))
	mem.zero_explicit(&secret, size_of(secret))
	if int(sent) != len(line) {return task_client_fail("the claim committed but the token was not delivered; inspect the board")}
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	strings.write_string(&out, "host ")
	strings.write_string(&out, ta.text_of(&host))
	strings.write_string(&out, "\nattempt ")
	strings.write_string(&out, ta.text_of(&attempt))
	strings.write_string(&out, "\nsession ")
	strings.write_string(&out, ta.text_of(&session))
	strings.write_string(&out, "\nfence ")
	strings.write_u64(&out, fence)
	strings.write_string(&out, "\nexpires ")
	strings.write_string(&out, ta.text_of(&expires))
	strings.write_string(&out, "\nheartbeat-ms ")
	strings.write_u64(&out, beat)
	strings.write_string(&out, "\n")
	return 0 if pdfcli.write_all(.Out, strings.to_string(out)) else 1
}
