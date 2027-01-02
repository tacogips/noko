#+build darwin
// Workflow side of the private records channel.
//
// A Client owns one inherited socket and one trusted binding. The binding
// holds the workflow scope, the shared scopes and the permitted operations.
// The trusted host fixes it from launch state, never from workflow files or
// requests. The client refuses a call outside the binding before it sends a
// byte, and the owner checks the same grant again against its own table.
//
// Integration for the followup cmd/noko workflow.
//
//   Host, once per private principal store.
//     1. Choose the canonical private directory and the principal.
//     2. For each local client make a pair with pair(). Set close on exec on
//        the host end with set_cloexec. Leave the other end inheritable.
//     3. Start one child for the store and pass it the child ends in channel
//        order, together with the same channel table that built each binding.
//   Service child.
//     1. Call close_all_except with the passed ends, then owner.open with one
//        channel entry per end in the same order, then service.serve.
//     2. serve owns the ends and closes them. The child then calls owner.close
//        and exits. A stop request or the close of every client ends serve.
//   Workflow process.
//     1. Call open with the inherited end and the binding of that channel.
//     2. Call dispatch for each bound workflow node, with the field names and
//        scope text decoded from the input and config. Release each result
//        with destroy_result. Call close at exit.
//
// A result is allocated by the allocator given to the call and has one
// destroy. A failed call returns an empty result, except Conflict and
// Overflow, which carry the stream head. After Unknown_Outcome, Timeout,
// Broken or Protocol the channel is closed and the caller reconciles a
// mutation by a scoped read through a new channel. Never resend it.
package recordsclient

import records ".."
import "base:intrinsics"
import "core:mem"
import "core:sys/posix"
import "core:unicode/utf8"

MAX_SHARED :: 64

Permission :: enum u8 {
	Get,
	List,
	Query,
	Set,
	Delete,
	Page,
}

Permissions :: bit_set[Permission;u8]

// The trusted grant of one channel. open copies every string.
Binding :: struct {
	workflow: string, // default scope
	shared:   []string,
	allowed:  Permissions,
}

// A caller flips this from any thread. The client sends one Cancel frame
// for the call in flight. The owner may still finish or commit first, and
// the reply says which.
Cancel :: struct {
	flag: u32,
}

request_cancel :: proc(c: ^Cancel) {
	if c != nil {
		intrinsics.atomic_store(&c.flag, 1)
	}
}

// One open channel. One call is outstanding at a time. Use from one thread.
Client :: struct {
	allocator:  mem.Allocator,
	link:       Link,
	workflow:   string,
	shared:     []string,
	allowed:    Permissions,
	timeout_ms: int,
	last_id:    u32,
	broken:     bool,
}

valid_text :: proc(s: string) -> bool {
	return utf8.valid_string(s)
}

// Adopt an inherited socket with its binding. open takes the descriptor
// whatever the outcome. timeout_ms bounds each wait, zero means the default.
open :: proc(fd: posix.FD, b: Binding, timeout_ms := 0, allocator := context.allocator) -> (c: ^Client, st: Status) {
	// Refuse a bad binding first: open owns the descriptor either way, and a
	// socket whose peer already left cannot take SO_NOSIGPIPE on darwin.
	if timeout_ms < 0 || timeout_ms > MAX_TIMEOUT_MS || !valid_binding(b) {
		if fd >= 3 {
			posix.close(fd)
		}
		return nil, .Invalid
	}
	link, lst := link_open(fd)
	if lst != .None {
		return nil, lst
	}
	fresh, err := new(Client, allocator)
	if err != nil {
		link_close(&link)
		return nil, .Resource
	}
	fresh.allocator = allocator
	fresh.link = link
	fresh.allowed = b.allowed
	fresh.timeout_ms = timeout_ms if timeout_ms > 0 else DEFAULT_TIMEOUT_MS
	if !copy_binding(fresh, b) {
		close(fresh)
		return nil, .Resource
	}
	return fresh, .None
}

@(private)
valid_binding :: proc(b: Binding) -> bool {
	if !records.valid_scope(b.workflow) || !valid_text(b.workflow) || len(b.shared) > MAX_SHARED {
		return false
	}
	for s in b.shared {
		if !records.valid_scope(s) || !valid_text(s) {
			return false
		}
	}
	return true
}

@(private)
dup :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	buf, err := make([]u8, len(s), allocator)
	if err != nil {
		return "", false
	}
	copy(buf, s)
	return string(buf), true
}

@(private)
copy_binding :: proc(c: ^Client, b: Binding) -> bool {
	ok: bool
	c.workflow, ok = dup(b.workflow, c.allocator)
	if !ok {
		return false
	}
	shared, err := make([]string, len(b.shared), c.allocator)
	if err != nil {
		return false
	}
	c.shared = shared
	for s, i in b.shared {
		c.shared[i], ok = dup(s, c.allocator)
		if !ok {
			return false
		}
	}
	return true
}

// Release the channel. The descriptor closes and the copies are freed. Safe
// after a failed open and on nil.
close :: proc(c: ^Client) {
	if c == nil {
		return
	}
	link_close(&c.link)
	delete(c.workflow, c.allocator)
	for s in c.shared {
		delete(s, c.allocator)
	}
	delete(c.shared, c.allocator)
	free(c, c.allocator)
}

// True once the channel can no longer be used.
broken :: proc(c: ^Client) -> bool {
	return c == nil || c.broken || !c.link.open
}

@(private)
need_of :: proc(op: Op) -> Permission {
	switch op {
	case .Get, .Head:
		return .Get
	case .List:
		return .List
	case .Query:
		return .Query
	case .Set:
		return .Set
	case .Delete:
		return .Delete
	}
	return .Get
}

@(private)
scope_granted :: proc(c: ^Client, scope: string) -> bool {
	if scope == c.workflow {
		return true
	}
	for s in c.shared {
		if s == scope {
			return true
		}
	}
	return false
}

// The grant check. An empty scope means the workflow scope.
@(private)
authorize :: proc(c: ^Client, req: Request) -> Status {
	if need_of(req.op) not_in c.allowed || (req.kind == .Internal && .Page not_in c.allowed) {
		return .Denied
	}
	if len(req.scope) == 0 {
		return .None
	}
	if !records.valid_scope(req.scope) || !valid_text(req.scope) {
		return .Bad_Scope
	}
	if !scope_granted(c, req.scope) {
		return .Denied
	}
	return .None
}

// Shape and size checks that need no stored state. The owner repeats them.
@(private)
admit :: proc(req: Request) -> Status {
	if req.limit < 0 || req.limit > MAX_INT32 || req.offset < 0 || req.offset > MAX_INT32 {
		return .Bad_Page
	}
	switch req.op {
	case .Get, .Head, .Set, .Delete:
		if req.kind == .Internal {
			if req.op == .Delete {
				return .Bad_Page
			}
			if e := records.admit_page_key(req.key); e != .None {
				return status_of_records(e)
			}
		} else if e := records.admit_key(req.key); e != .None {
			return status_of_records(e)
		}
		if !valid_text(req.key) {
			return .Bad_Key
		}
		if req.op == .Set {
			if len(req.value) > records.MAX_JSON {
				return .Too_Large
			}
			if !valid_text(req.value) {
				return .Bad_Value
			}
		}
	case .List:
		if req.kind != .Ordinary {
			return .Invalid
		}
		if len(req.prefix) > records.MAX_KEY || !valid_text(req.prefix) {
			return .Bad_Key
		}
		if _, _, e := records.admit_page(req.limit, req.offset); e != .None {
			return status_of_records(e)
		}
	case .Query:
		if req.kind != .Ordinary || !valid_text(req.pattern) {
			return .Invalid
		}
	}
	return .None
}

@(private)
mutation :: proc(op: Op) -> bool {
	return op == .Set || op == .Delete
}

// A lost reply to a mutation has an unknown outcome. A read just failed.
@(private)
lost :: proc(op: Op, st: Status) -> Status {
	if mutation(op) {
		return .Unknown_Outcome
	}
	return st
}

@(private)
Wait_State :: struct {
	c:      ^Client,
	cancel: ^Cancel,
	id:     u32,
	sent:   bool,
}

// Send the one Cancel frame when the caller asks for it during the wait.
@(private)
idle_cancel :: proc(data: rawptr) -> Status {
	w := (^Wait_State)(data)
	if w.sent || w.cancel == nil || intrinsics.atomic_load(&w.cancel.flag) == 0 {
		return .None
	}
	w.sent = true
	return write_frame(&w.c.link, .Cancel, w.id, nil, w.c.timeout_ms)
}

// One typed call. The call is checked against the binding first and nothing
// is sent when it is denied or malformed. The wait for the reply is bounded
// by the timeout. A flipped cancel sends one Cancel frame and the call still
// waits for the owner reply, because the change may already have committed.
call :: proc(c: ^Client, req: Request, cancel: ^Cancel = nil, allocator := context.allocator) -> (res: Result, st: Status) {
	if broken(c) {
		return {}, .Closed
	}
	if st = authorize(c, req); st != .None {
		return {}, st
	}
	if st = admit(req); st != .None {
		return {}, st
	}
	size := request_size(req)
	if size > MAX_REQUEST_BODY {
		return {}, .Too_Large
	}
	if cancel != nil && intrinsics.atomic_load(&cancel.flag) != 0 {
		return {}, .Cancelled
	}
	if c.last_id == max(u32) {
		c.broken = true
		return {}, .Closed
	}
	buf, err := make([]u8, HEADER_SIZE + size, allocator)
	if err != nil {
		return {}, .Resource
	}
	defer delete(buf, allocator)
	id := c.last_id + 1
	c.last_id = id
	encode_header(buf, .Request, id, size)
	encode_request(req, buf[HEADER_SIZE:])
	// A frame that did not leave whole is never executed by the service.
	if st = link_write(&c.link, buf, c.timeout_ms); st != .None {
		c.broken = true
		return {}, st
	}
	wait := Wait_State {
		c      = c,
		cancel = cancel,
		id     = id,
	}
	f, rst := read_frame(&c.link, {.Reply}, c.timeout_ms, Idle{call = idle_cancel, data = &wait}, allocator)
	if rst != .None {
		c.broken = true
		return {}, lost(req.op, rst)
	}
	defer destroy_frame(&f, allocator)
	if f.id != id {
		c.broken = true
		return {}, lost(req.op, .Protocol)
	}
	status, decoded, fail := decode_reply(f.body, allocator)
	if fail != .None {
		c.broken = fail == .Protocol
		return {}, lost(req.op, fail)
	}
	return decoded, status
}

// Field names that carry host authority. A workflow never supplies them.
@(private)
authority_field :: proc(name: string) -> bool {
	return name == "kvRoot" || name == "storeId" || name == "owner"
}

// What the host decoded from one authored object, the workflow input or its
// config. fields lists every top level name that was present. scope is the
// text of the scope field when has_scope is true.
Authored :: struct {
	fields:    []string,
	scope:     string,
	has_scope: bool,
}

// One bound workflow node call. The typed fields were checked by the node
// handler. Nothing here names a channel, principal, path or grant.
Workflow_Call :: struct {
	op:       Op,
	kind:     records.Kind,
	key:      string,
	prefix:   string,
	pattern:  string,
	value:    string,
	expected: u64,
	limit:    int,
	offset:   int,
	input:    Authored,
	config:   Authored,
}

@(private)
check_authored :: proc(c: ^Client, a: Authored) -> Status {
	for name in a.fields {
		if authority_field(name) {
			return .Denied
		}
	}
	if !a.has_scope {
		return .None
	}
	if !records.valid_scope(a.scope) || !valid_text(a.scope) {
		return .Bad_Scope
	}
	if !scope_granted(c, a.scope) {
		return .Denied
	}
	return .None
}

// Run one workflow node call. Both the input and the config are checked, in
// full, even when one shadows the other. Authority fields and ungranted
// scopes are Denied. A config scope takes precedence over an input scope.
// Ungranted work is Denied here and never reaches the socket.
dispatch :: proc(c: ^Client, w: Workflow_Call, cancel: ^Cancel = nil, allocator := context.allocator) -> (res: Result, st: Status) {
	if broken(c) {
		return {}, .Closed
	}
	for a in ([2]Authored{w.input, w.config}) {
		for name in a.fields {
			if authority_field(name) {
				return {}, .Denied
			}
		}
	}
	for a in ([2]Authored{w.input, w.config}) {
		if st = check_authored(c, a); st != .None {
			return {}, st
		}
	}
	scope := ""
	if w.config.has_scope {
		scope = w.config.scope
	} else if w.input.has_scope {
		scope = w.input.scope
	}
	req := Request {
		op       = w.op,
		kind     = w.kind,
		scope    = scope,
		key      = w.key,
		prefix   = w.prefix,
		pattern  = w.pattern,
		value    = w.value,
		expected = w.expected,
		limit    = w.limit,
		offset   = w.offset,
	}
	return call(c, req, cancel, allocator)
}
