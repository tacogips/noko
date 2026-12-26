#+build darwin
// Key-value, page state and checkpoint steps. The record workflow nodes need a
// socket client, so each step runs the record service on a private pair.
package statestephost

import statestep ".."
import policy "../../cachepolicy"
import records "../../records"
import client "../../records/client"
import service "../../records/client/service"
import recordworkflow "../../records/client/workflow"
import owner "../../records/owner"
import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:thread"
import "core:time"

PRINCIPAL :: "local"
CHECKPOINT_ROWS :: records.PAGE_STATE_PREFIX + "flow-checkpoint/"
MAX_PAGE_ID_BYTES :: 400
MAX_PAGE_STATE :: recordworkflow.MAX_PAGE_STATE

// An owner, its server thread and the client of one step. The caller of
// records_open owns it and releases it with records_close on every path.
@(private)
Records :: struct {
	owner:  ^owner.Owner,
	server: ^thread.Thread,
	client: ^client.Client,
}

// lifetime: o is owned by the Records of the caller, which joins this thread
// before it closes o. a is thread safe and outlives the thread.
@(private)
records_serve :: proc(o: ^owner.Owner, end: posix.FD, a: mem.Allocator) {
	ends := [1]posix.FD{end}
	// serve closes the end. It returns when the client end closes.
	_ = service.serve(o, ends[:], {allocator = a})
}

@(private)
owner_reason :: proc(e: owner.Error) -> statestep.Reason {
	switch e {
	case .None: return .None
	case .Invalid: return .Config
	case .Denied, .Bad_Scope: return .Denied
	case .Bad_Key, .Reserved_Key: return .Key
	case .Bad_Page, .Too_Large, .Overflow: return .Limit
	case .Bad_Value: return .Value
	case .Bad_Pattern: return .Config
	case .Conflict: return .Conflict
	case .Busy, .In_Use: return .Busy
	case .Unsafe: return .Unsafe
	case .Corrupt: return .Corrupt
	case .Resource: return .Out_Of_Memory
	case .Cancelled, .Work_Limit, .Unknown_Outcome, .Not_Found, .Io, .Closed: return .Storage
	}
	return .Storage
}

@(private)
status_reason :: proc(s: client.Status) -> statestep.Reason {
	switch s {
	case .None: return .None
	case .Invalid, .Bad_Pattern: return .Config
	case .Denied, .Bad_Scope: return .Denied
	case .Bad_Key, .Reserved_Key: return .Key
	case .Bad_Page, .Too_Large, .Overflow: return .Limit
	case .Bad_Value: return .Value
	case .Conflict: return .Conflict
	case .Busy, .In_Use: return .Busy
	case .Unsafe: return .Unsafe
	case .Corrupt: return .Corrupt
	case .Resource: return .Out_Of_Memory
	case .Cancelled, .Work_Limit, .Unknown_Outcome, .Not_Found, .Io, .Closed, .Protocol, .Timeout, .Broken: return .Storage
	}
	return .Storage
}

// These refusals prove that a write changed nothing. Every other status is
// unclear.
@(private)
status_definite :: proc(s: client.Status) -> bool {
	#partial switch s {
	case .Invalid, .Denied, .Bad_Scope, .Bad_Key, .Reserved_Key, .Bad_Page, .Bad_Value, .Too_Large, .Conflict, .Overflow:
		return true
	}
	return false
}

// The end of a failed call on the channel.
@(private)
records_refusal :: proc(w: ^Work, s: client.Status) -> End {
	if w.effect != .Read && !status_definite(s) {return LOST}
	return failed(status_reason(s))
}

// false: nothing was changed and end says why.
@(private)
records_open :: proc(w: ^Work, out: ^Records) -> (end: End, ok: bool) {
	path, reason := area(w, "records")
	if reason != .None {return failed(reason), false}
	shared, shared_ok := allow_names(w, .Kv)
	bindings, berr := make([]client.Binding, 1, w.a)
	if !shared_ok || berr != nil {return NO_MEMORY, false}
	bindings[0] = {workflow = w.r.workflow, shared = shared, allowed = {.Get, .List, .Set, .Delete, .Page}}
	channels, channels_ok := service.owner_channels(bindings, w.a)
	if !channels_ok || w.latch.failed {return NO_MEMORY, false}
	start := time.tick_now()
	held: ^owner.Owner
	for {
		if stopped(w) {return STOPPED, false}
		err: owner.Error
		held, err = owner.open(path, PRINCIPAL, channels, {create = true, allocator = w.raw})
		if err == .None {break}
		if err != .In_Use {return failed(owner_reason(err)), false}
		again, over := pause(w, start)
		if again {continue}
		return over if over.o == .Stopped else failed(.Busy), false
	}
	mine, theirs, pst := client.pair()
	if pst != .None {
		owner.close(held)
		return failed(.Storage), false
	}
	server := thread.create_and_start_with_poly_data3(held, theirs, w.raw, records_serve)
	if server == nil {
		posix.close(mine)
		posix.close(theirs)
		owner.close(held)
		return NO_MEMORY, false
	}
	// open takes the descriptor whatever happens.
	c, cst := client.open(mine, bindings[0], 0, w.a)
	if cst != .None {
		thread.destroy(server)
		owner.close(held)
		return NO_MEMORY if cst == .Resource else failed(.Storage), false
	}
	out^ = {held, server, c}
	return {}, true
}

// The client goes first so that the server ends, then the join, then the owner.
@(private)
records_close :: proc(r: ^Records) {
	client.close(r.client)
	thread.destroy(r.server)
	owner.close(r.owner)
	r^ = {}
}

@(private)
node_call :: proc(w: ^Work, c: ^client.Client, input, config: string) -> (string, client.Status) {
	text, _, status := recordworkflow.execute(c, w.r.workflow, w.r.workflow, statestep.op_id(w.r.op), "", input, config, 0, nil, w.a)
	return text, status
}

@(private)
run_kv :: proc(w: ^Work) -> End {
	link: Records
	end, ok := records_open(w, &link)
	if !ok {return end}
	defer records_close(&link)
	if stopped(w) {return STOPPED}
	text, status := node_call(w, link.client, w.input_text, w.r.config)
	if status != .None {return records_refusal(w, status)}
	return done(text)
}

@(private)
run_page :: proc(w: ^Work) -> End {
	if w.r.op == .Checkpoint {return run_checkpoint(w)}
	// Page state takes nothing from the input.
	action, has_action := policy.member(w.config, "action")
	id, has_id := policy.member(w.config, "pageId")
	if !has_action || action.kind != .String || (action.text != "load" && action.text != "update") {return failed(.Config)}
	if !has_id || id.kind != .String {return failed(.Config)}
	if strings.trim_space(id.text) == "" || len(id.text) > MAX_PAGE_ID_BYTES {return failed(.Key)}
	state, has_state := policy.member(w.config, "state")
	expected, has_expected := policy.member(w.config, "expectedRevision")
	update := action.text == "update"
	revision: i64
	state_text := ""
	if update {
		ok: bool
		revision, ok = policy.integer(expected)
		if !has_expected || !ok || revision < 0 {return failed(.Config)}
		if !has_state || state.kind != .Object {return failed(.Value)}
		state_text = policy.canonical(state, w.a)
		if len(state_text) > MAX_PAGE_STATE {return failed(.Limit)}
	} else if has_state || has_expected {
		return failed(.Config)
	}
	// The rendered state goes in as input data, so it is not rendered twice.
	config := strings.builder_make(w.a)
	put(&config, `{"action":`)
	put_quoted(&config, action.text)
	put(&config, `,"pageId":`)
	put_quoted(&config, id.text)
	put(&config, `,"scope":`)
	put_quoted(&config, w.scope)
	input := "{}"
	if update {
		put(&config, `,"expectedRevision":`)
		policy.write_int(&config, revision)
		put(&config, `,"state":"{{s}}"`)
		joined, err := strings.concatenate({`{"s":`, state_text, "}"}, w.a)
		if err != nil {return NO_MEMORY}
		input = joined
	}
	put(&config, "}")
	if w.latch.failed {return NO_MEMORY}
	link: Records
	end, ok := records_open(w, &link)
	if !ok {return end}
	defer records_close(&link)
	if stopped(w) {return STOPPED}
	text, status := node_call(w, link.client, input, strings.to_string(config))
	if status != .None {return records_refusal(w, status)}
	if len(text) < 2 || text[0] != '{' {return LOST if w.effect != .Read else failed(.Storage)}
	joined, err := strings.concatenate({`{"when":{"always":true},`, text[1:]}, w.a)
	if err != nil {return LOST if w.effect != .Read else NO_MEMORY}
	return done(joined)
}

// The internal row of a checkpoint key. The hash keeps any key inside the
// prefix, and hex page ids never contain its '-'.
checkpoint_row :: proc(key: string, a: mem.Allocator) -> (string, bool) {
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, key, digest[:])
	hex := "0123456789abcdef"
	text: [64]u8
	for b, i in digest {
		text[2 * i] = hex[b >> 4]
		text[2 * i + 1] = hex[b & 15]
	}
	row, err := strings.concatenate({CHECKPOINT_ROWS, string(text[:])}, a)
	return row, err == nil
}

@(private)
checkpoint_change :: proc(w: ^Work, action: string) -> (change: statestep.Change, expected: u64, reason: statestep.Reason) {
	revision_value, has_revision := policy.member(w.config, "expectedRevision")
	items_value, has_items := policy.member(w.config, "items")
	cursor, has_cursor := policy.member(w.config, "cursor")
	complete, has_complete := policy.member(w.config, "acquisitionComplete")
	if action == "load" {
		if has_revision || has_items || has_cursor || has_complete {return {}, 0, .Config}
		return {}, 0, .None
	}
	revision, ok := policy.integer(revision_value)
	if !has_revision || !ok || revision < 0 || !has_items {return {}, 0, .Config}
	change.items, reason = statestep.checkpoint_items(items_value, w.a)
	if reason != .None {return {}, 0, reason}
	if action == "acknowledge" {
		if has_cursor || has_complete {return {}, 0, .Config}
		change.acknowledge = true
		return change, u64(revision), .None
	}
	if !has_cursor {return {}, 0, .Config}
	if reason = statestep.cursor_valid(cursor, w.a); reason != .None {return {}, 0, reason}
	change.cursor = cursor
	change.complete = cursor.kind == .Null
	if has_complete {
		if complete.kind != .Bool {return {}, 0, .Config}
		change.complete = complete.boolean
	}
	return change, u64(revision), .None
}

@(private)
run_checkpoint :: proc(w: ^Work) -> End {
	action, has_action := policy.member(w.config, "action")
	key, has_key := policy.member(w.config, "key")
	if !has_action || action.kind != .String || (action.text != "load" && action.text != "record" && action.text != "acknowledge") {
		return failed(.Config)
	}
	if !has_key || key.kind != .String {return failed(.Config)}
	if strings.trim_space(key.text) == "" || len(key.text) > records.MAX_KEY {return failed(.Key)}
	change, expected, reason := checkpoint_change(w, action.text)
	if reason != .None {return failed(reason)}
	row, row_ok := checkpoint_row(key.text, w.a)
	if !row_ok || w.latch.failed {return NO_MEMORY}
	link: Records
	end, ok := records_open(w, &link)
	if !ok {return end}
	defer records_close(&link)
	if stopped(w) {return STOPPED}
	got, status := client.call(link.client, {op = .Get, kind = .Internal, scope = w.scope, key = row}, nil, w.a)
	// Nothing was written yet, so even a write step fails cleanly here.
	if status != .None {return failed(status_reason(status))}
	current := statestep.Checkpoint{cursor = {kind = .Null}}
	revision: u64
	if got.live {
		revision = got.entry.revision
		current, reason = statestep.checkpoint_decode(got.entry.value, key.text, w.a)
		if reason != .None {return failed(reason)}
	}
	if action.text != "load" {
		if expected != revision {return failed(.Conflict)}
		current, reason = statestep.checkpoint_apply(current, change, w.a)
		if reason != .None {return failed(reason)}
		next: string
		next, reason = statestep.checkpoint_encode(&current, key.text, w.a)
		if reason != .None {return failed(reason)}
		if w.latch.failed {return NO_MEMORY}
		if stopped(w) {return STOPPED}
		saved, set_status := client.call(link.client, {op = .Set, kind = .Internal, scope = w.scope, key = row, value = next, expected = expected}, nil, w.a)
		if set_status != .None {return records_refusal(w, set_status)}
		revision = saved.revision
	}
	text, rreason := statestep.checkpoint_result(current, revision, w.a)
	if rreason != .None {return LOST if w.effect != .Read else failed(rreason)}
	return done(text)
}
