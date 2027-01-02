// Pure admission, identity comparison, publication and delivery decisions for
// local manager messages (docs/migration/noko-manager-messages.md). No SQL,
// transport, filesystem, CLI or provider imports. The journal, the hosts and
// the replay runner all call these procedures.
package managerpolicy

import "core:unicode/utf8"

ID_MAX :: 128
KEY_MAX :: 256
BODY_MAX :: 4096
REASON_MAX :: 256
NODE_HEX :: 208
PAGE_MAX :: 2
// Upper bound of the canonical request encoding.
CANONICAL_MAX :: 8192

Op :: enum u8 {Send, Replay, Retry}
Status :: enum u8 {Pending, Delivered, Failed}

Code :: enum u8 {
	None,
	Scope_Insufficient,
	Invalid_Input,
	Session_Not_Found,
	Manager_Session_Mismatch,
	Idempotency_Conflict,
	Session_Terminal,
	Unavailable,
	Continuation_Failed,
}

code_name :: proc(c: Code) -> string {
	switch c {
	case .None: return ""
	case .Scope_Insufficient: return "scope_insufficient"
	case .Invalid_Input: return "INVALID_INPUT"
	case .Session_Not_Found: return "SESSION_NOT_FOUND"
	case .Manager_Session_Mismatch: return "MANAGER_SESSION_MISMATCH"
	case .Idempotency_Conflict: return "IDEMPOTENCY_CONFLICT"
	case .Session_Terminal: return "SESSION_TERMINAL"
	case .Unavailable: return "SESSION_CONTROL_UNAVAILABLE"
	case .Continuation_Failed: return "CONTINUATION_FAILED"
	}
	return ""
}

status_name :: proc(s: Status) -> string {
	switch s {
	case .Pending: return "pending"
	case .Delivered: return "delivered"
	case .Failed: return "failed"
	}
	return ""
}

op_name :: proc(op: Op) -> string {
	switch op {
	case .Send: return "send"
	case .Replay: return "replay"
	case .Retry: return "retry"
	}
	return ""
}

// One typed write request. Strings are borrowed for the call.
Request :: struct {
	op:         Op,
	run_id:     u64,
	workflow:   string, // lowercase hex committed definition digest
	manager:    string,
	revision:   u64,
	key:        string,
	body:       string, // send only
	source:     string, // replay and retry only
	reason:     Maybe(string), // replay and retry only
	node:       Maybe(string), // send only
	attachment: Maybe(u64), // send only
	wire:       Maybe(Wire), // historical GraphQL intent; absent on the local command
}

// 1 to max ASCII letters, digits, dots, underscores or hyphens.
opaque_ok :: proc(s: string, max: int) -> bool {
	if len(s) == 0 || len(s) > max { return false }
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-':
		case: return false
		}
	}
	return true
}

hex_ok :: proc(s: string, n: int) -> bool {
	if len(s) != n { return false }
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9', 'a' ..= 'f':
		case: return false
		}
	}
	return true
}

// Nonblank bounded UTF-8 without control characters.
text_ok :: proc(s: string, max: int) -> bool {
	if len(s) == 0 || len(s) > max || !utf8.valid_string(s) { return false }
	blank := true
	for r in s {
		if r < 0x20 || (r >= 0x7f && r < 0xa0) { return false }
		if r != ' ' { blank = false }
	}
	return !blank
}

// A canonical positive decimal that fits u64.
decimal :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 || len(s) > 20 || s[0] == '0' { return 0, false }
	v: u64
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' { return 0, false }
		d := u64(s[i] - '0')
		if v > (max(u64) - d) / 10 { return 0, false }
		v = v * 10 + d
	}
	return v, true
}

// Shape checks that need no durable state.
shape :: proc(r: Request) -> Code {
	if wire, legacy := r.wire.?; legacy { return wire_shape(r, wire) }
	if r.run_id == 0 || r.revision == 0 || !hex_ok(r.workflow, 64) || !opaque_ok(r.manager, ID_MAX) || !opaque_ok(r.key, KEY_MAX) {
		return .Invalid_Input
	}
	reason, has_reason := r.reason.?
	node, has_node := r.node.?
	attachment, has_attachment := r.attachment.?
	if has_reason && !text_ok(reason, REASON_MAX) { return .Invalid_Input }
	if has_node && !hex_ok(node, NODE_HEX) { return .Invalid_Input }
	if has_attachment && attachment == 0 { return .Invalid_Input }
	switch r.op {
	case .Send:
		if !text_ok(r.body, BODY_MAX) || len(r.source) != 0 || has_reason { return .Invalid_Input }
	case .Replay, .Retry:
		if !opaque_ok(r.source, ID_MAX) || len(r.body) != 0 || has_node || has_attachment { return .Invalid_Input }
	}
	return .None
}

@(private)
Writer :: struct {
	buf: []u8,
	n:   int,
	ok:  bool,
}

@(private)
put_bytes :: proc(w: ^Writer, s: string) {
	if !w.ok || len(s) > len(w.buf) - w.n - 4 {
		w.ok = false
		return
	}
	for i in 0 ..< 4 {
		w.buf[w.n + i] = u8(u32(len(s)) >> uint(8 * i))
	}
	w.n += 4
	w.n += copy(w.buf[w.n:], s)
}

@(private)
put_u64 :: proc(w: ^Writer, v: u64) {
	raw: [8]u8
	for i in 0 ..< 8 {
		raw[i] = u8(v >> uint(8 * i))
	}
	put_bytes(w, string(raw[:]))
}

// Versioned, length-framed bytes of every typed input. Two requests carry the
// same intent exactly when these bytes are equal. Optional values carry a
// presence marker, so absence and an empty value differ.
canonical :: proc(r: Request, out: []u8) -> (int, bool) {
	if wire, legacy := r.wire.?; legacy { return wire_canonical(r, wire, out) }
	w := Writer{buf = out, ok = true}
	put_bytes(&w, INTENT_COMMAND)
	put_bytes(&w, op_name(r.op))
	put_u64(&w, r.run_id)
	put_bytes(&w, r.workflow)
	put_bytes(&w, r.manager)
	put_u64(&w, r.revision)
	put_bytes(&w, r.key)
	put_bytes(&w, r.body)
	put_bytes(&w, r.source)
	reason, has_reason := r.reason.?
	put_bytes(&w, "1" if has_reason else "0")
	put_bytes(&w, reason)
	node, has_node := r.node.?
	put_bytes(&w, "1" if has_node else "0")
	put_bytes(&w, node)
	attachment, has_attachment := r.attachment.?
	put_bytes(&w, "1" if has_attachment else "0")
	put_u64(&w, attachment)
	return w.n, w.ok
}

// The relation of the manager name and the run to existing claims.
Claim :: enum u8 {Absent, Same, Other}
// The idempotency record for this manager, operation and key.
Hit :: enum u8 {Absent, Same, Changed}
// The publication named by a replay or retry.
Source :: enum u8 {Absent, Pending, Delivered, Failed_Open, Failed_Spent}

// Durable facts read under the store owner and the write transaction.
Facts :: struct {
	claim:         Claim,
	hit:           Hit,
	source:        Source,
	head_revision: u64,
	terminal:      bool,
	outstanding:   bool, // a dispatched attempt is still open
	workflow_ok:   bool,
	node_ok:       bool,
	attachment_ok: bool,
	last_order:    i64,
}

Decision :: struct {
	code:     Code,
	fresh:    bool, // publish exactly one new message
	replayed: bool, // return the recorded receipt unchanged
	order:    i64, // the order of a fresh publication
}

// The one write admission. Checks run in the reviewed order: claim, terminal
// requeue, idempotency record, then the rules for a new publication.
decide :: proc(r: Request, f: Facts) -> Decision {
	if c := shape(r); c != .None { return {code = c} }
	if !f.workflow_ok { return {code = .Session_Not_Found} }
	if f.claim == .Other || (f.claim == .Absent && r.op != .Send) { return {code = .Manager_Session_Mismatch} }
	if f.terminal && r.op != .Send { return {code = .Session_Terminal} }
	switch f.hit {
	case .Changed: return {code = .Idempotency_Conflict}
	case .Same: return {replayed = true}
	case .Absent:
	}
	if f.terminal { return {code = .Session_Terminal} }
	if f.outstanding { return {code = .Unavailable} }
	if r.revision != f.head_revision { return {code = .Idempotency_Conflict} }
	if !f.node_ok || !f.attachment_ok { return {code = .Invalid_Input} }
	switch r.op {
	case .Send:
	case .Replay:
		if f.source == .Absent { return {code = .Session_Not_Found} }
		if f.source != .Delivered { return {code = .Idempotency_Conflict} }
	case .Retry:
		if f.source != .Failed_Open { return {code = .Session_Not_Found} }
	}
	if f.last_order < 0 || f.last_order == max(i64) { return {code = .Unavailable} }
	return {fresh = true, order = f.last_order + 1}
}

// The channel of one write request. The zero value is the local command.
Channel :: enum u8 {Command, GraphQL}

// Admission by channel. GraphQL mutations on terminal work never answer with a
// receipt or an idempotency conflict. Shape, workflow and claim refusals keep
// precedence. The command keeps its read-only historical send receipt.
admit :: proc(channel: Channel, r: Request, f: Facts) -> Decision {
	d := decide(r, f)
	if channel == .GraphQL && f.terminal && (d.replayed || d.code == .Idempotency_Conflict) {
		return {code = .Session_Terminal}
	}
	return d
}

// A pending publication is dispatched only at the same live head it was
// admitted at.
due :: proc(status: Status, admitted_revision, head_revision: u64, terminal, outstanding: bool) -> bool {
	return status == .Pending && !terminal && !outstanding && admitted_revision == head_revision
}

// The delivery transition. A settled publication never changes.
settle :: proc(status: Status, refused: bool) -> Status {
	if status != .Pending { return status }
	return .Failed if refused else .Delivered
}

outcome :: proc(status: Status) -> Code {
	return .Continuation_Failed if status == .Failed else .None
}
