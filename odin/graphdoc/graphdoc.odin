#+build darwin
package graphdoc

// Local execution of one typed GraphQL document over one explicit grant. No
// listener, token, header, environment or configuration is read. The engine,
// schema, limits and resolvers are those of the one-shot loopback routes.

import "core:mem"
import "core:unicode/utf8"
import flowapi "../flowapi"
import rs "../runtimesession"
import rts "runtimestatus"
import gql "../../vendor/odin-graphql/graphql"

// The strict `workflow serve --once --file` snapshot of one local file.
File_Target :: struct {
	path: string,
}

// One confirmed status of one saved session. The reader is required and owns
// the truth of its data. odin/graphdoc/local supplies the production reader.
Runtime_Target :: struct {
	root:       string,
	session_id: u64,
	read:       rts.Runtime_Read_Proc,
	read_ctx:   rawptr,
}

Target :: union {
	File_Target,
	Runtime_Target,
}

// Borrowed for the call only. An empty `variables` means an empty object.
Request :: struct {
	document:       string,
	operation_name: Maybe(string),
	variables:      string,
}

Local_Error :: enum u8 {
	None,
	Invalid_Target,
	Invalid_Request,
	Input_Unavailable,
	Input_Limit,
	Input_Rejected,
	Attempt_Spent,
	Out_Of_Memory,
	Internal,
}

Grant :: enum u8 {
	Invalid,
	File,
	Runtime,
}

// Exactly one grant: a file alone, or a session together with its store.
grant_decide :: proc "contextless" (has_file, has_runtime, has_store: bool) -> Grant {
	if has_file && !has_runtime && !has_store { return .File }
	if !has_file && has_runtime && has_store { return .Runtime }
	return .Invalid
}

// One attempt over one grant. Keep it at a stable address between call_open
// and call_close. The target is borrowed for that same span.
Call :: struct {
	allocator: mem.Allocator,
	grant:     Grant,
	file:      flowapi.Service,
	server:    rts.Runtime_Server,
	submitted: bool,
	closed:    bool,
	final:     flowapi.Session, // file session as it ended
}

Observation :: struct {
	admitted:   bool,
	attempts:   u64,
	dispatches: int,
	phase:      flowapi.Phase,
}

// Admit the grant: prepare, bind, begin and identify. A file grant reads its
// file here. A runtime grant reads nothing until a resolver dispatches.
call_open :: proc(call: ^Call, target: Target, allocator: mem.Allocator) -> Local_Error {
	call^ = {}
	call.allocator = allocator
	context.allocator = allocator
	switch t in target {
	case File_Target:
		service, err := flowapi.local_open(t.path, allocator)
		switch err {
		case .None:
		case .Path:          return .Invalid_Target
		case .Io:            return .Input_Unavailable
		case .Limit:         return .Input_Limit
		case .Rejected:      return .Input_Rejected
		case .Out_Of_Memory: return .Out_Of_Memory
		case .Internal:      return .Internal
		}
		call.file = service
		call.grant = .File
	case Runtime_Target:
		if !rts.runtime_server_init(&call.server, t.root, t.session_id, t.read, t.read_ctx) { return .Invalid_Target }
		// The schema is static, so a failed mount is an allocation failure.
		if !rts.runtime_server_mount_ok(&call.server) { return .Out_Of_Memory }
		s := &call.server.session
		if !(rs.rs_prepare(s, true) && rs.rs_bind(s, true) && rs.rs_begin(s) && rs.rs_identify(s, true)) { return .Internal }
		call.grant = .Runtime
	case:
		return .Invalid_Target
	}
	return .None
}

// Consume the one attempt. The caller destroys a returned response once with
// gql.destroy_response and the allocator given to call_open.
call_submit :: proc(call: ^Call, request: Request) -> (gql.Response, Local_Error) {
	if call.grant == .Invalid { return {}, .Invalid_Target }
	if call.submitted || call.closed { return {}, .Attempt_Spent }
	call.submitted = true
	if err := request_check(request); err != .None { return {}, err }
	allocator := call.allocator
	context.allocator = allocator

	response: gql.Response
	name, _ := request.operation_name.?
	bound := rts.runtime_limits().body_bytes
	if len(request.document) > bound || len(name) > bound || len(request.variables) > bound {
		// The engine's answer for an oversized body, without encoding it.
		response = gql.error_response(.Resource_Limit, .Body_Bytes, allocator)
	} else {
		body, ok := encode_envelope(request, allocator)
		if !ok { return {}, .Out_Of_Memory }
		defer delete(body, allocator)
		#partial switch call.grant {
		case .File:
			status: flowapi.Exec_Status
			response, status = flowapi.local_submit(call.file, body, allocator)
			if status == .Out_Of_Memory { return {}, .Out_Of_Memory }
			if status != .Ok { return {}, .Internal }
		case .Runtime:
			err: gql.Exec_Error
			response, err = rts.runtime_server_execute_proc(rawptr(&call.server), rts.runtime_principal(&call.server), body, rts.runtime_limits(), allocator)
			if err == .Out_Of_Memory { return {}, .Out_Of_Memory }
			if err != .None { return {}, .Internal }
		}
	}
	// Every envelope has bytes. An empty one is a failed allocation.
	if len(response.body) == 0 {
		gql.destroy_response(&response, allocator)
		return {}, .Out_Of_Memory
	}
	return response, .None
}

// Settle, finish, stop and release. Safe to repeat.
call_close :: proc(call: ^Call) {
	if call.closed { return }
	call.closed = true
	switch call.grant {
	case .Invalid:
	case .File:
		// local_close finishes before it releases.
		call.final = flowapi.local_session(call.file)
		_ = flowapi.session_finish(&call.final, true)
		_ = flowapi.session_stop(&call.final)
		for flowapi.session_release(&call.final) {}
		flowapi.local_close(&call.file)
	case .Runtime:
		s := &call.server.session
		if s.read == .Granted { _ = rs.rs_settle(s, false) }
		_ = rs.rs_finish(s, true)
		_ = rs.rs_stop(s)
		for rs.rs_release(s) {}
		call.server.schema = {}
	}
}

call_observe :: proc(call: ^Call) -> Observation {
	session: flowapi.Session
	switch call.grant {
	case .Invalid:
	case .File:    session = call.final if call.closed else flowapi.local_session(call.file)
	case .Runtime: session = call.server.session.base
	}
	return {session.admitted, session.used, session.dispatches, session.phase}
}

// Execute one document. A local failure returns no response. Otherwise the
// caller owns the response and destroys it once with gql.destroy_response and
// `allocator`. No caller slice is retained.
execute_graphql_document :: proc(target: Target, request: Request, allocator := context.allocator) -> (gql.Response, Local_Error) {
	// Refuse an unusable request before the grant is touched.
	if err := request_check(request); err != .None { return {}, err }
	call: Call
	if err := call_open(&call, target, allocator); err != .None { return {}, err }
	defer call_close(&call)
	return call_submit(&call, request)
}

// `text` is one brace-delimited value with only JSON space around it. The
// engine validates its contents, including duplicate keys at every depth. This
// check only keeps the text from adding members to the envelope.
variables_object_ok :: proc "contextless" (text: string) -> bool {
	space :: proc "contextless" (c: u8) -> bool { return c == ' ' || c == '\t' || c == '\n' || c == '\r' }
	start, end := 0, len(text)
	for start < end && space(text[start]) { start += 1 }
	for end > start && space(text[end - 1]) { end -= 1 }
	if start == end || text[start] != '{' { return false }
	depth := 0
	quoted, escaped := false, false
	for i in start ..< end {
		c := text[i]
		if quoted {
			if escaped { escaped = false } else if c == '\\' { escaped = true } else if c == '"' { quoted = false }
			continue
		}
		switch c {
		case '"':      quoted = true
		case '{', '[': depth += 1
		case '}', ']':
			depth -= 1
			if depth == 0 { return i == end - 1 }
		}
	}
	return false
}

@(private)
request_check :: proc(request: Request) -> Local_Error {
	if !utf8.valid_string(request.document) || !utf8.valid_string(request.variables) { return .Invalid_Request }
	if name, ok := request.operation_name.?; ok && (len(name) == 0 || !utf8.valid_string(name)) { return .Invalid_Request }
	if len(request.variables) != 0 && !variables_object_ok(request.variables) { return .Invalid_Request }
	return .None
}

// Writes into `buf` when it is set and always counts.
@(private)
Sink :: struct {
	buf: []u8,
	n:   int,
}

@(private)
sink_put :: proc "contextless" (s: ^Sink, text: string) {
	if s.buf != nil { copy(s.buf[s.n:], text) }
	s.n += len(text)
}

@(private)
sink_json_string :: proc "contextless" (s: ^Sink, text: string) {
	hex := "0123456789abcdef"
	sink_put(s, "\"")
	for i in 0 ..< len(text) {
		c := text[i]
		switch {
		case c == '"':  sink_put(s, "\\\"")
		case c == '\\': sink_put(s, "\\\\")
		case c < 0x20:
			escape := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
			sink_put(s, string(escape[:]))
		case:
			sink_put(s, text[i:i + 1])
		}
	}
	sink_put(s, "\"")
}

// Variables are spliced verbatim and last, so their types are preserved.
@(private)
envelope_write :: proc "contextless" (s: ^Sink, request: Request) {
	sink_put(s, `{"query":`)
	sink_json_string(s, request.document)
	if name, ok := request.operation_name.?; ok {
		sink_put(s, `,"operationName":`)
		sink_json_string(s, name)
	}
	if len(request.variables) != 0 {
		sink_put(s, `,"variables":`)
		sink_put(s, request.variables)
	}
	sink_put(s, "}")
}

@(private)
encode_envelope :: proc(request: Request, allocator: mem.Allocator) -> ([]u8, bool) {
	count: Sink
	envelope_write(&count, request)
	buf, err := make([]u8, count.n, allocator)
	if err != nil { return nil, false }
	out := Sink{buf = buf}
	envelope_write(&out, request)
	return buf, true
}
