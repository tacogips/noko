#+build darwin
// Key-value, page state and checkpoint steps. The record workflow nodes need a
// socket client, so each step holds one channel to the private owner process.
package statestephost

import statestep ".."
import policy "../../cachepolicy"
import records "../../records"
import client "../../records/client"
import process "../../records/process"
import recordworkflow "../../records/client/workflow"
import owner "../../records/owner"
import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

PRINCIPAL :: "local"
CHECKPOINT_ROWS :: records.PAGE_STATE_PREFIX + "flow-checkpoint/"
MAX_PAGE_ID_BYTES :: 400
MAX_PAGE_STATE :: recordworkflow.MAX_PAGE_STATE

// The worker owns this handle and its one adopted channel until finalization.
@(private)
Records :: struct {
	owner: process.Records_Owner,
	client: ^client.Client,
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

// Open the records directory beneath the held private state root. Both
// descriptors stay open through every attempt to acquire the owner.
@(private)
records_open :: proc(w: ^Work, out: ^Records, allowed: client.Permissions, create := true) -> (end: End, ok: bool) {
	start := time.tick_now()
	dir, derr := strings.clone_to_cstring(w.r.dir, w.a)
	path, perr := strings.concatenate({w.r.dir, "/records"}, w.a)
	if derr != nil || perr != nil {return NO_MEMORY, false}
	root := posix.open(dir, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if root < 0 {return failed(.Unsafe), false}
	end, ok = records_open_root(w, out, root, path, allowed, start, create)
	if posix.close(root) != .OK {
		if ok {return records_end(w, out, failed(.Storage)), false}
		fmt.eprintln("records state directory close failed")
		if statestep.is_transaction(w.r.op) {return failed(.Storage), false}
	}
	return end, ok
}

@(private)
records_open_root :: proc(w: ^Work, out: ^Records, root: posix.FD, path: string, allowed: client.Permissions,
                         start: time.Tick, create: bool) -> (end: End, ok: bool) {
	if !private_directory(root) {return failed(.Unsafe), false}
	st: posix.stat_t
	if posix.fstat(root, &st) != .OK ||
	   !process.ro_verify_directory(root, w.r.dir, u32(st.st_dev), u64(st.st_ino)) {
		return failed(.Unsafe), false
	}
	if stopped(w) {return STOPPED, false}
	if create && posix.mkdirat(root, "records", {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
		return failed(.Storage), false
	}
	dir := posix.openat(root, "records", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {
		if !create && posix.errno() == .ENOENT &&
		   process.ro_verify_directory(root, w.r.dir, u32(st.st_dev), u64(st.st_ino)) {
			return failed(.Missing), false
		}
		return failed(.Unsafe), false
	}
	if private_directory(dir) {
		reason := statestep.Reason.None
		if statestep.is_transaction(w.r.op) {
			reason = tx_bind_directory(w, dir, st, create)
		}
		if reason == .None && !w.latch.failed {
			end, ok = records_start(w, out, dir, path, allowed, start, create)
		} else {
			end = NO_MEMORY if w.latch.failed else failed(reason)
		}
	} else {
		end = failed(.Unsafe)
	}
	if (ok || (!create && end.o == .Failed && end.reason == .Missing)) &&
	   !process.ro_verify_directory(root, w.r.dir, u32(st.st_dev), u64(st.st_ino)) {
		end = records_end(w, out, failed(.Unsafe)) if ok else failed(.Unsafe)
		ok = false
	}
	if posix.close(dir) != .OK {
		if ok {return records_end(w, out, failed(.Storage)), false}
		fmt.eprintln("records directory close failed")
		if statestep.is_transaction(w.r.op) {return failed(.Storage), false}
	}
	return end, ok
}

@(private)
records_start :: proc(w: ^Work, out: ^Records, dir: posix.FD, path: string, allowed: client.Permissions,
                      start: time.Tick, create: bool) -> (End, bool) {
	shared: []string
	shared_ok := true
	if !statestep.is_transaction(w.r.op) {
		shared, shared_ok = allow_names(w, .Kv)
	}
	bindings, berr := make([]client.Binding, 1, w.a)
	if !shared_ok || berr != nil || w.latch.failed {return NO_MEMORY, false}
	bindings[0] = {workflow = w.r.workflow, shared = shared, allowed = allowed}
	executable: [1100]u8
	exe := process.records_owner_self_path(&executable)
	if !process.ro_exe_ok(exe) {return failed(.Storage), false}
	check_stop :: proc(data: rawptr) -> bool {return stopped(cast(^Work)data)}
	cfg := process.Records_Owner_Config{
		exe = exe, root = path, principal = PRINCIPAL, bindings = bindings, create = create,
		borrow_dir = true, held_dir = dir, stop = {ctx = w, check = check_stop},
	}
	reason := statestep.Reason.Storage
	for {
		if stopped(w) {return STOPPED, false}
		left := LOCK_WAIT - time.tick_since(start)
		if left <= 0 {return failed(reason), false}
		// A retry needs enough time for fork, exec and READY. After a
		// confirmed lock refusal, reserve that time within the single
		// acquisition budget. Keep checking for cancellation until expiry.
		if reason == .Busy && left <= 500 * time.Millisecond {
			time.sleep(min(left, LOCK_PAUSE))
			continue
		}
		cfg.startup_ms = max(1, int(time.duration_milliseconds(left)))
		err := process.records_owner_start(&out.owner, cfg, w.a)
		if err == .None {break}
		result := out.owner.result
		if result.close_failed || (out.owner.pid > 0 && !result.reaped) {
			fmt.eprintln("records owner startup cleanup failed")
			return failed(.Storage), false
		}
		if err == .Stopped || stopped(w) {return STOPPED, false}
		if err == .Resource || w.latch.failed {return NO_MEMORY, false}
		if err == .Identity ||
		   (out.owner.ready_failure && out.owner.child_code == int(process.Records_Owner_Exit.Identity)) {
			return failed(.Unsafe), false
		}
		if err != .Child_Failed || !out.owner.ready_failure ||
		   out.owner.child_code != int(process.Records_Owner_Exit.Open) ||
		   out.owner.owner_error == .None {
			// If the current launch hit the deadline after observing contention,
			// its missing READY is still a transport failure.
			return failed(.Storage), false
		}
		reason = owner_reason(out.owner.owner_error)
		if !create && out.owner.owner_error == .Not_Found {return failed(.Missing), false}
		if out.owner.owner_error != .In_Use {return failed(reason), false}
		left = LOCK_WAIT - time.tick_since(start)
		if left > 0 {time.sleep(min(left, LOCK_PAUSE))}
	}
	if stopped(w) {return records_end(w, out, STOPPED), false}
	c, status := process.records_owner_open_client(&out.owner, 0, client.DEFAULT_TIMEOUT_MS, w.a)
	if status != .None {
		end := NO_MEMORY if status == .Resource else failed(.Storage)
		return records_end(w, out, end), false
	}
	out.client = c
	if !process.records_owner_directory_matches(&out.owner, path) {
		return records_end(w, out, failed(.Unsafe)), false
	}
	return {}, true
}

// Close the data channel before the control link, then reap before returning
// the outcome. A confirmed write or refusal remains definitive after cleanup.
@(private)
records_end :: proc(w: ^Work, r: ^Records, end: End) -> End {
	close_failed := false
	if r.client != nil && r.client.link.open {
		close_failed = posix.close(r.client.link.fd) != .OK
		r.client.link = {fd = -1}
	}
	client.close(r.client)
	r.client = nil
	result := process.records_owner_stop(&r.owner)
	if close_failed || result.close_failed || !result.reaped || result.code != 0 {
		fmt.eprintln("records owner shutdown failed")
		if w.effect == .Read && end.o == .Done {return failed(.Storage)}
	}
	return end
}

@(private)
node_call :: proc(w: ^Work, c: ^client.Client, input, config: string) -> (string, client.Status) {
	text, _, status := recordworkflow.execute(c, w.r.workflow, w.r.workflow, statestep.op_id(w.r.op), "", input, config, 0, nil, w.a)
	return text, status
}

@(private)
run_kv :: proc(w: ^Work) -> End {
	allowed: client.Permissions
	#partial switch w.r.op {
	case .Kv_Get:    allowed = {.Get}
	case .Kv_List:   allowed = {.List}
	case .Kv_Set:    allowed = {.Get, .Set}
	case .Kv_Delete: allowed = {.Get, .Delete}
	case: return failed(.Config)
	}
	link: Records
	end, ok := records_open(w, &link, allowed)
	if !ok {return end}
	if stopped(w) {return records_end(w, &link, STOPPED)}
	first_id := link.client.last_id
	text, status := node_call(w, link.client, w.input_text, w.r.config)
	if status != .None {
		// node_call passes no pinned revision, so the first request for either
		// KV mutation is Head. A loss there cannot have sent the mutation.
		if (w.r.op == .Kv_Set || w.r.op == .Kv_Delete) &&
		   u64(link.client.last_id) <= u64(first_id) + 1 {
			return records_end(w, &link, failed(status_reason(status)))
		}
		return records_end(w, &link, records_refusal(w, status))
	}
	return records_end(w, &link, done(text))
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
	allowed := client.Permissions{.Page, .Set} if update else client.Permissions{.Page, .Get}
	end, ok := records_open(w, &link, allowed)
	if !ok {return end}
	return records_end(w, &link, records_page_call(w, link.client, input, strings.to_string(config)))
}

@(private)
records_page_call :: proc(w: ^Work, c: ^client.Client, input, config: string) -> End {
	if stopped(w) {return STOPPED}
	text, status := node_call(w, c, input, config)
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
	allowed := client.Permissions{.Page, .Get}
	if action.text != "load" {allowed += {.Set}}
	end, ok := records_open(w, &link, allowed)
	if !ok {return end}
	return records_end(w, &link, records_checkpoint_call(w, link.client, action.text, key.text, row, change, expected))
}

@(private)
records_checkpoint_call :: proc(w: ^Work, c: ^client.Client, action, key, row: string,
                                change: statestep.Change, expected: u64) -> End {
	if stopped(w) {return STOPPED}
	reason: statestep.Reason
	got, status := client.call(c, {op = .Get, kind = .Internal, scope = w.scope, key = row}, nil, w.a)
	// Nothing was written yet, so even a write step fails cleanly here.
	if status != .None {return failed(status_reason(status))}
	current := statestep.Checkpoint{cursor = {kind = .Null}}
	revision: u64
	if got.live {
		revision = got.entry.revision
		current, reason = statestep.checkpoint_decode(got.entry.value, key, w.a)
		if reason != .None {return failed(reason)}
	}
	if action != "load" {
		if expected != revision {return failed(.Conflict)}
		current, reason = statestep.checkpoint_apply(current, change, w.a)
		if reason != .None {return failed(reason)}
		next: string
		next, reason = statestep.checkpoint_encode(&current, key, w.a)
		if reason != .None {return failed(reason)}
		if w.latch.failed {return NO_MEMORY}
		if stopped(w) {return STOPPED}
		saved, set_status := client.call(c, {op = .Set, kind = .Internal, scope = w.scope, key = row, value = next, expected = expected}, nil, w.a)
		if set_status != .None {return records_refusal(w, set_status)}
		revision = saved.revision
	}
	text, rreason := statestep.checkpoint_result(current, revision, w.a)
	if rreason != .None {return LOST if w.effect != .Read else failed(rreason)}
	return done(text)
}
