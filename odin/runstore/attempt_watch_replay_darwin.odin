package runstore

import fc "../flowcore"
import rs "../runstate"
import "core:mem"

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
                     cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (head: ^rs.Workspace, stamp: Stamp, status: Status) {
	if owner == nil || expected.watch != .Normal || binding.mode != .Normal || binding.contract != .V1 ||
	   binding.identity != expected.identity || visit == nil || a == nil || b == nil || a == b ||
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
		visit = visit, visit_ctx = visit_ctx,
	}
	selected, result := inspect_watch(owner, token, expected, watch_replay_record, &ctx, cancel, cancel_ctx)
	if result.reason != .None {
		if result.reason == .Corrupt && ctx.reason != .None {result.reason = ctx.reason}
		return nil, {}, result
	}
	return ctx.current, selected, result
}
