#+build darwin
package main

// Local manager messages (docs/migration/noko-manager-messages.md):
//
//   noko workflow manager ACTION --store ROOT --run-id ID --manager-session-id M [OPTIONS]
//
// The CLI and the loopback host share one use case. manager_perform borrows
// committed run evidence under the store owner and calls the one journal, and
// manager_value is the one projection of its reply.

import "core:fmt"
import "core:mem"
import "core:strings"
import mj "../../managerjournal"
import mp "../../managerpolicy"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import gql "../../../vendor/odin-graphql/graphql"

MANAGER_USAGE :: "usage: noko workflow manager ACTION --store ROOT --run-id ID --manager-session-id M [OPTIONS]\n"
MANAGER_HELP :: `usage: noko workflow manager ACTION --store ROOT --run-id ID --manager-session-id M [OPTIONS]
ACTION  manager-session [--after-order N] [--limit 1|2]
        send-manager-message WRITE --message TEXT [--attachment-revision R] [--manager-node-exec-id KEY]
        replay-communication WRITE --communication-id C [--reason TEXT]
        retry-communication-delivery WRITE --communication-id C [--reason TEXT]
        retry-communication WRITE --communication-id C [--reason TEXT]
WRITE   --workflow DIGEST --if-revision R --idempotency-key K
Messages are delivered to the local durable inbox of the run only. Nothing is
sent externally and no run is resumed.
`

Manager_Allow :: enum u8 {Read, Send, Replay, Retry}

// One typed call. Request strings are borrowed for the call.
Manager_Call :: struct {
	allow:     Manager_Allow,
	channel:   mp.Channel, // writes: the GraphQL host never replays terminal work
	req:       mp.Request, // writes
	manager:   string, // reads
	run_id:    u64,
	after:     i64,
	limit:     int,
	faults:    mj.Faults,
	allocator: mem.Allocator,
	root:      string, // set by the owner call
	history:   ^mj.History, // a complete read with payloads instead of one page
	// Results. reply and history strings are owned through allocator.
	reply:     mj.Reply,
	revision:  u64,
	workflow:  [64]u8,
	terminal:  bool,
}

Manager_Perform_Proc :: #type proc(ctx: rawptr, root: string, call: ^Manager_Call)

@(private = "file")
manager_hex :: proc(out: []u8, data: []u8) {
	digits := "0123456789abcdef"
	for b, i in data {
		out[2 * i] = digits[b >> 4]
		out[2 * i + 1] = digits[b & 15]
	}
}

@(private = "file")
manager_use :: proc(ctx: rawptr, evidence: ^runhost.Manager_Evidence) {
	call := (^Manager_Call)(ctx)
	call.revision = evidence.revision
	call.terminal = evidence.terminal
	definition := evidence.definition
	manager_hex(call.workflow[:], definition[:])
	width := 2 * runhost.MANAGER_NODE_BYTES
	text, terr := make([]u8, len(evidence.nodes) * width, call.allocator)
	if terr != nil { call.reply.code = .Unavailable; return }
	defer delete(text, call.allocator)
	nodes, nerr := make([]string, len(evidence.nodes), call.allocator)
	if nerr != nil { call.reply.code = .Unavailable; return }
	defer delete(nodes, call.allocator)
	for &node, i in evidence.nodes {
		slot := text[i * width:(i + 1) * width]
		manager_hex(slot, node[:])
		nodes[i] = string(slot)
	}
	journal := mj.Evidence{
		root = call.root, root_fd = evidence.root_fd, root_device = evidence.device, root_inode = evidence.inode,
		run_id = evidence.run_id, revision = evidence.revision, definition = string(call.workflow[:]),
		binding = evidence.binding, terminal = evidence.terminal, outstanding = evidence.outstanding,
		digests = evidence.digests, nodes = nodes,
	}
	if call.allow == .Read && call.history != nil {
		mj.history(&journal, call.manager, call.history, call.allocator)
		call.reply = {code = call.history.code, found = call.history.found}
	} else if call.allow == .Read {
		call.reply = mj.read(&journal, call.manager, call.after, call.limit, call.allocator)
	} else {
		call.reply = mj.execute(&journal, call.req, call.faults, call.allocator, call.channel)
	}
}

// The production owner call of both entry points.
manager_perform :: proc(ctx: rawptr, root: string, call: ^Manager_Call) {
	call.root = root
	switch runhost.manager_borrow(root, call.run_id, manager_use, call, call.allocator) {
	case .Used:
	case .Missing:
		// A read of an absent execution is a miss. A write names nothing.
		call.reply = {code = .None if call.allow == .Read else .Session_Not_Found}
	case .Unsupported:
		call.reply = {code = .Invalid_Input}
	case .Unavailable:
		call.reply = {code = .Unavailable}
	}
}

@(private = "file")
manager_text :: proc(s: string, arena: mem.Allocator) -> gql.Value {
	copied, _ := strings.clone(s, arena)
	return gql.v_str(copied)
}

@(private = "file")
manager_optional :: proc(s: string, arena: mem.Allocator) -> gql.Value {
	return gql.v_null() if len(s) == 0 else manager_text(s, arena)
}

@(private = "file")
manager_number :: proc(v: u64, arena: mem.Allocator) -> gql.Value {
	return gql.v_str(fmt.aprintf("%d", v, allocator = arena))
}

manager_object :: proc(arena: mem.Allocator, fields: ..gql.Field_Value) -> (gql.Value, bool) {
	out, err := make([]gql.Field_Value, len(fields), arena)
	if err != nil { return {}, false }
	copy(out, fields)
	return gql.v_obj(out), true
}

@(private = "file")
manager_message_value :: proc(m: mj.Message, arena: mem.Allocator) -> (gql.Value, bool) {
	// A null body from the historical wire has no String! form. Refuse the read
	// instead of fabricating text.
	if len(m.body) == 0 { return {}, false }
	attachment := gql.v_null() if m.attachment == 0 else manager_number(m.attachment, arena)
	return manager_object(arena,
		{"communicationId", manager_text(m.id, arena)},
		{"order", manager_number(u64(m.order), arena)},
		{"operation", gql.v_str(mp.op_name(m.op))},
		{"sourceCommunicationId", manager_optional(m.source, arena)},
		{"successorCommunicationId", manager_optional(m.successor, arena)},
		{"reason", manager_optional(m.reason, arena)},
		{"message", manager_text(m.body, arena)},
		{"managerNodeExecId", manager_optional(m.node, arena)},
		{"attachmentRevision", attachment},
		{"revision", manager_number(m.revision, arena)},
		{"status", gql.v_str(mp.status_name(m.status))},
	)
}

// The one projection of a successful call. Everything is copied into arena.
manager_value :: proc(call: ^Manager_Call, arena: mem.Allocator) -> (gql.Value, bool) {
	r := &call.reply
	if call.allow == .Read {
		if !r.found { return gql.v_null(), true }
		items, err := make([]gql.Value, r.count, arena)
		if err != nil { return {}, false }
		for i in 0 ..< r.count {
			item, ok := manager_message_value(r.messages[i], arena)
			if !ok { return {}, false }
			items[i] = item
		}
		return manager_object(arena,
			{"workflowId", manager_text(string(call.workflow[:]), arena)},
			{"workflowExecutionId", manager_number(call.run_id, arena)},
			{"managerSessionId", manager_text(call.manager, arena)},
			{"revision", manager_number(call.revision, arena)},
			{"messages", gql.v_list(items)},
			{"hasMore", gql.v_bool(r.has_more)},
			{"nextOrder", manager_number(u64(r.next), arena)},
		)
	}
	m := r.message
	#partial switch call.allow {
	case .Send:
		ids, err := make([]gql.Value, 1, arena)
		if err != nil { return {}, false }
		ids[0] = manager_text(m.id, arena)
		binding, ok := manager_object(arena,
			{"workflowId", manager_text(call.req.workflow, arena)},
			{"workflowExecutionId", manager_number(call.run_id, arena)},
			{"managerSessionId", manager_text(call.req.manager, arena)},
			{"revision", manager_number(m.revision, arena)},
		)
		if !ok { return {}, false }
		// A local send derives no intent, queues no node and rejects nothing.
		return manager_object(arena,
			{"accepted", gql.v_bool(true)},
			{"managerMessageId", manager_text(m.id, arena)},
			{"workflowId", manager_text(call.req.workflow, arena)},
			{"workflowExecutionId", manager_number(call.run_id, arena)},
			{"managerSessionId", manager_text(call.req.manager, arena)},
			{"parsedIntent", gql.v_list(nil)},
			{"createdCommunicationIds", gql.v_list(ids)},
			{"queuedNodeIds", gql.v_list(nil)},
			{"rejectionReason", gql.v_null()},
			{"binding", binding},
			{"duplicate", gql.v_bool(r.duplicate)},
			{"order", manager_number(u64(m.order), arena)},
			{"status", gql.v_str(mp.status_name(m.status))},
		)
	case .Replay:
		return manager_object(arena,
			{"sourceCommunicationId", manager_text(m.source, arena)},
			{"workflowExecutionId", manager_number(call.run_id, arena)},
			{"replayedCommunicationId", manager_text(m.id, arena)},
			{"status", gql.v_str(mp.status_name(m.status))},
			{"duplicate", gql.v_bool(r.duplicate)},
		)
	case .Retry:
		return manager_object(arena,
			{"communicationId", manager_text(m.source, arena)},
			{"activeDeliveryAttemptId", manager_text(m.id, arena)},
			{"status", gql.v_str(mp.status_name(m.status))},
			{"duplicate", gql.v_bool(r.duplicate)},
		)
	}
	return {}, false
}

@(private = "file")
manager_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '"' || c == '\\' { strings.write_byte(b, '\\') }
		strings.write_byte(b, c)
	}
	strings.write_byte(b, '"')
}

// Admitted text holds no control characters, so only two bytes need escaping.
@(private = "file")
manager_json :: proc(b: ^strings.Builder, v: gql.Value) {
	#partial switch v.kind {
	case .Bool:
		strings.write_string(b, "true" if v.b else "false")
	case .String:
		manager_json_string(b, v.s)
	case .List:
		strings.write_byte(b, '[')
		for item, i in v.items {
			if i > 0 { strings.write_byte(b, ',') }
			manager_json(b, item)
		}
		strings.write_byte(b, ']')
	case .Object:
		strings.write_byte(b, '{')
		for field, i in v.fields {
			if i > 0 { strings.write_byte(b, ',') }
			manager_json_string(b, field.name)
			strings.write_byte(b, ':')
			manager_json(b, field.value)
		}
		strings.write_byte(b, '}')
	case:
		strings.write_string(b, "null")
	}
}

// Parse the whole tail before anything is opened. False is a usage error.
manager_parse :: proc(tail: []string) -> (call: Manager_Call, root: string, ok: bool) {
	if len(tail) < 1 { return }
	switch tail[0] {
	case "manager-session": call.allow = .Read
	case "send-manager-message": call.allow, call.req.op = .Send, .Send
	case "replay-communication": call.allow, call.req.op = .Replay, .Replay
	case "retry-communication-delivery", "retry-communication": call.allow, call.req.op = .Retry, .Retry
	case: return
	}
	call.limit = mp.PAGE_MAX
	names := [?]string{
		"--store", "--run-id", "--manager-session-id", "--after-order", "--limit", "--workflow", "--if-revision",
		"--idempotency-key", "--message", "--attachment-revision", "--manager-node-exec-id", "--communication-id", "--reason",
	}
	values: [13]string
	seen: [13]bool
	rest := tail[1:]
	if len(rest) % 2 != 0 { return }
	for i := 0; i < len(rest); i += 2 {
		index := -1
		for name, k in names {
			if rest[i] == name { index = k }
		}
		if index < 0 || seen[index] { return }
		seen[index], values[index] = true, rest[i + 1]
	}
	read := call.allow == .Read
	requeue := call.allow == .Replay || call.allow == .Retry
	for k in 0 ..< len(names) {
		required := k < 3 || (!read && (k >= 5 && k <= 7)) || (call.allow == .Send && k == 8) || (requeue && k == 11)
		allowed := required || (read && (k == 3 || k == 4)) || (call.allow == .Send && (k == 9 || k == 10)) || (requeue && k == 12)
		if (required && !seen[k]) || (seen[k] && !allowed) { return }
	}
	root = values[0]
	id, id_ok := runhost.canonical_run_id(values[1])
	if !id_ok { return }
	call.run_id = id
	call.manager = values[2]
	if seen[3] && values[3] != "0" {
		after, good := mp.decimal(values[3])
		if !good || after > u64(max(i64)) { return }
		call.after = i64(after)
	}
	if seen[4] {
		limit, good := mp.decimal(values[4])
		if !good || limit > mp.PAGE_MAX { return }
		call.limit = int(limit)
	}
	if !read {
		revision, good := mp.decimal(values[6])
		if !good { return }
		call.req.run_id, call.req.manager, call.req.revision = id, values[2], revision
		call.req.workflow, call.req.key, call.req.body, call.req.source = values[5], values[7], values[8], values[11]
		if seen[9] {
			attachment, attached := mp.decimal(values[9])
			if !attached { return }
			call.req.attachment = attachment
		}
		if seen[10] { call.req.node = values[10] }
		if seen[12] { call.req.reason = values[12] }
	}
	ok = true
	return
}

@(private = "file")
manager_refuse :: proc(code: mp.Code, id: string) -> int {
	_ = pdfcli.write_all(.Err, "noko workflow manager: error: ")
	_ = pdfcli.write_all(.Err, mp.code_name(code))
	if len(id) > 0 {
		_ = pdfcli.write_all(.Err, " ")
		_ = pdfcli.write_all(.Err, id)
	}
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

// Entry for argv after `workflow manager`.
manager_main :: proc(tail: []string) -> int {
	if len(tail) == 1 && tail[0] == "--help" { return 0 if pdfcli.write_all(.Out, MANAGER_HELP) else 1 }
	call, root, parsed := manager_parse(tail)
	if !parsed {
		_ = pdfcli.write_all(.Err, MANAGER_USAGE)
		return 2
	}
	// Typed values are checked before any store is opened.
	if call.allow == .Read {
		if !mp.opaque_ok(call.manager, mp.ID_MAX) { return manager_refuse(.Invalid_Input, "") }
	} else if code := mp.shape(call.req); code != .None {
		return manager_refuse(code, "")
	}
	call.allocator = context.allocator
	call.faults = mj.faults_from_env()
	manager_perform(nil, root, &call)
	defer mj.destroy(&call.reply, call.allocator)
	if call.reply.code != .None {
		return manager_refuse(call.reply.code, call.reply.message.id if call.reply.code == .Continuation_Failed else "")
	}
	if call.allow == .Read && !call.reply.found { return manager_refuse(.Session_Not_Found, "") }
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	value, ok := manager_value(&call, allocator)
	if !ok { return manager_refuse(.Unavailable, "") }
	builder := strings.builder_make(allocator)
	manager_json(&builder, value)
	strings.write_byte(&builder, '\n')
	return 0 if pdfcli.write_all(.Out, strings.to_string(builder)) else 1
}
