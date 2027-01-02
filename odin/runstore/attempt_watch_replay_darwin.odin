package runstore

import fc "../flowcore"
import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// The host verifies the selected delta against both scheduler prefixes.
// Both pointers are borrowed for the callback and must stay unchanged.
Watch_Replay_Visit :: proc(ctx: rawptr, before, after: ^rs.Workspace, previous, next, evidence: Digest, record: rs.Record) -> bool

@(private = "file")
Watch_Replay_State :: struct {
	current, scratch: ^rs.Workspace,
	plan: ^fc.Plan,
	read: Result_Reader,
	read_ctx: rawptr,
	visit: Watch_Replay_Visit,
	visit_ctx: rawptr,
	reason: Reason,
	window: Window_Validate,
	window_ctx: rawptr,
}

@(private = "file")
watch_replay_record :: proc(ctx: rawptr, previous, next, evidence: Digest, record: rs.Record) -> bool {
	c := (^Watch_Replay_State)(ctx)
	c.reason = watch_replay_apply(c, record)
	if c.reason != .None {return false}
	if !c.visit(c.visit_ctx, c.current, c.scratch, previous, next, evidence, record) {
		c.reason = .Corrupt
		return false
	}
	c.current, c.scratch = c.scratch, c.current
	return true
}

@(private = "file")
watch_replay_apply :: proc(c: ^Watch_Replay_State, record: rs.Record) -> Reason {
	if c.window != nil {return validate_window_transition(c.current, {plan = c.plan, identity = c.current.header.identity, mode = .Window}, record, c.window, c.window_ctx, c.scratch)}
	ref, needed, shaped := rs.record_payload(c.plan, c.current.header, record)
	if !shaped {return .Corrupt}
	if !needed {
		return .None if rs.apply_record(c.current, c.plan, record, nil, c.scratch) else .Corrupt
	}
	if c.read == nil {return .Missing_Result}
	buf: [fc.MAX_RESULT_BYTES]u8
	if ref.size == 0 || ref.size > len(buf) {return .Corrupt}
	data := buf[:ref.size]
	defer mem.zero_explicit(raw_data(data), len(data))
	n, reason := c.read(c.read_ctx, record.event.key, ref, data)
	if reason != .None {return reason}
	if n != len(data) || hash_bytes(data) != ref.hash || !replay_text_ok(c.plan, record, data) {return .Bad_Result}
	return .None if rs.apply_record(c.current, c.plan, record, data, c.scratch) else .Corrupt
}

// Replays a normal watch into provisional workspaces without installing a
// cursor. A reopened run cannot gain a launch right from this projection.
replay_watch :: proc(owner: ^Owner, token: u64, expected: rs.Header, binding: Binding,
                     a, b: ^rs.Workspace, reader: Result_Reader, reader_ctx: rawptr,
                     visit: Watch_Replay_Visit, visit_ctx: rawptr,
                     cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil,
                     window: Window_Validate = nil, window_ctx: rawptr = nil) -> (head: ^rs.Workspace, stamp: Stamp, status: Status) {
	if owner == nil || !watch_binding_matches(expected, binding) || (binding.mode == .Window) != (window != nil) || visit == nil || a == nil || b == nil || a == b ||
	   a == owner.workspace || b == owner.workspace {
		return nil, {}, {reason = .Invalid, phase = .Validate}
	}
	defer if status.reason != .None {
		mem.zero_explicit(a, size_of(rs.Workspace))
		mem.zero_explicit(b, size_of(rs.Workspace))
	}
	if !rs.create(a, binding.plan, expected) {return nil, {}, {reason = .Invalid, phase = .Validate}}
	ctx := Watch_Replay_State{
		current = a, scratch = b, plan = binding.plan, read = reader, read_ctx = reader_ctx,
		visit = visit, visit_ctx = visit_ctx, window = window, window_ctx = window_ctx,
	}
	selected, result := inspect_watch(owner, token, expected, watch_replay_record, &ctx, cancel, cancel_ctx)
	if result.reason != .None {
		if result.reason == .Corrupt && ctx.reason != .None {result.reason = ctx.reason}
		return nil, {}, result
	}
	return ctx.current, selected, result
}

// Install a cursor only after the selected evidence and scheduler have both
// replayed. A nonterminal cursor starts behind the mandatory takeover fence.
rebuild_watch :: proc(owner: ^Owner, token: u64, expected: rs.Header, binding: Binding,
                      a, b: ^rs.Workspace, reader: Result_Reader, reader_ctx: rawptr,
                      visit: Watch_Replay_Visit, visit_ctx: rawptr,
                      window: Window_Validate = nil, window_ctx: rawptr = nil) -> (^rs.Workspace, Stamp, Status) {
	if reason := validate_owner_binding(owner, token); reason != .None {
		return nil, {}, {reason = reason, phase = .Validate}
	}
	invalidate_cursor(owner)
	if owner.cursor == max(u64) {return nil, {}, {reason = .Limit, phase = .Validate}}
	head, selected, status := replay_watch(owner, token, expected, binding, a, b, reader, reader_ctx,
	                                      visit, visit_ctx, window = window, window_ctx = window_ctx)
	if status.reason != .None {return nil, {}, status}
	summary := Summary{
		identity = selected.identity, revision = selected.revision, digest = selected.digest,
		terminal = head.terminal, mode = binding.mode, contract = .V1,
	}
	stamp, reason := install_cursor(owner, token, i32(posix.getpid()), head, summary)
	if reason != .None {
		mem.zero_explicit(a, size_of(rs.Workspace))
		mem.zero_explicit(b, size_of(rs.Workspace))
		return nil, {}, {reason = reason, phase = .Validate}
	}
	owner.plan = binding.plan
	owner.recovery_required = head.terminal.cause == .None
	owner.paused_uncertain = false
	return head, stamp, status
}

// Verify a watch snapshot with no owner, sync, append or recovery. The
// last name check in committed_watch happens after semantic replay.
committed_watch_replay :: proc(root: i32, expected: rs.Header, binding: Binding,
                               a, b: ^rs.Workspace, reader: Result_Reader, reader_ctx: rawptr,
                               visit: Watch_Replay_Visit, visit_ctx: rawptr,
                               final_check: Cancel_Check, check_ctx: rawptr,
                               window: Window_Validate = nil, window_ctx: rawptr = nil) -> (^rs.Workspace, Summary, Status) {
	if !watch_binding_matches(expected, binding) || (binding.mode == .Window) != (window != nil) ||
	   visit == nil || a == nil || b == nil || a == b || !rs.create(a, binding.plan, expected) {
		return nil, {}, {reason = .Invalid, phase = .Validate}
	}
	ctx := Watch_Replay_State{
		current = a, scratch = b, plan = binding.plan, read = reader, read_ctx = reader_ctx,
		visit = visit, visit_ctx = visit_ctx, window = window, window_ctx = window_ctx,
	}
	selected, status := committed_watch(root, expected, watch_replay_record, &ctx, final_check, check_ctx)
	if status.reason != .None {
		mem.zero_explicit(a, size_of(rs.Workspace))
		mem.zero_explicit(b, size_of(rs.Workspace))
		if status.reason == .Corrupt && ctx.reason != .None {status.reason = ctx.reason}
		return nil, {}, status
	}
	selected.terminal = ctx.current.terminal
	return ctx.current, selected, status
}
