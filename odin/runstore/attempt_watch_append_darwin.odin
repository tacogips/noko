package runstore

import rs "../runstate"
import "core:sys/posix"

// The host stages the attachment before append and validates each selected
// delta against its provisional replay state. It must discard that state on
// any refusal and must never deliver effects from the visitor.
Watch_Append :: struct {
	evidence: Digest,
	visit: Watch_Image_Visit,
	ctx: rawptr,
	before_select: Cancel_Check,
	select_ctx: rawptr,
}

append_watch :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding,
                     sample: rs.Sample, command: rs.Command, record: rs.Record, reader: Result_Reader,
                     ctx: rawptr, scratch: ^rs.Workspace, watch: Watch_Append,
                     cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (Commit_Result, Stamp) {
	if current == nil || current.header.watch != .Normal || watch.evidence == {} || watch.visit == nil ||
	   command.op == .Recover || command.op == .Reconcile || command.reason == .Exhausted {
		return {status = {reason = .Invalid, phase = .Validate}}, {}
	}
	return append_internal(owner, token, stamp, current, binding, sample, command, record, reader, ctx,
	                       scratch, false, cancel, cancel_ctx, watch = watch)
}

@(private)
watch_binding_matches :: proc(h: rs.Header, binding: Binding) -> bool {
	return h.watch != .Off && rs.header_valid(h) && binding.contract == .V1 &&
	       binding.identity == h.identity && (binding.mode == .Window) == (h.watch == .Window)
}

// A watch window needs both proofs: the cursor transition and the evidence
// fold. Neither hook is used by legacy WIN1.
window_append_watch :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace,
                            binding: Binding, request: rs.Event, record: rs.Record,
                            validate: Window_Validate, validate_ctx: rawptr, scratch: ^rs.Workspace,
                            watch: Watch_Append, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (Commit_Result, Stamp) {
	if current == nil || current.header.watch != .Window || validate == nil ||
	   watch.evidence == {} || watch.visit == nil || request.op == .Recover ||
	   request.op == .Reconcile || request.reason == .Exhausted {
		return {status = {reason = .Invalid, phase = .Validate}}, {}
	}
	return append_internal(owner, token, stamp, current, binding, {}, {event = request}, record,
	                       nil, nil, scratch, false, cancel, cancel_ctx, window = validate, window_ctx = validate_ctx, watch = watch)
}

// Release a rebuilt cursor's takeover fence only on a selected recovery
// transition, or a revalidated idle prefix with no outstanding tickets.
recover_watch :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace,
                      binding: Binding, sample: rs.Sample, decision: rs.Decision, scratch: ^rs.Workspace,
                      watch: Watch_Append, validate: Window_Validate = nil, validate_ctx: rawptr = nil) -> (Commit_Result, Stamp) {
	if reason := validate_owner_binding(owner, token); reason != .None {
		return {status = {reason = reason, phase = .Validate}}, {}
	}
	if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {
		return {status = {reason = .Stale, phase = .Validate}}, {}
	}
	if !owner.recovery_required || !watch_binding_matches(current.header, binding) ||
	   owner.plan != binding.plan || (binding.mode == .Window) != (validate != nil) {
		return {status = {reason = .Invalid, phase = .Validate}}, {}
	}
	if decision.status == .Idle && current.active_n == 0 && current.terminal.cause == .None {
		guard := rs.decide_priority(current.header, current.last_ms, nil, sample, false, true)
		if guard.priority != .Proceed {
			return {status = {reason = .Invalid, phase = .Validate}}, {}
		}
		selected, status := inspect_watch(owner, token, current.header, accept_watch_envelope, nil)
		if status.reason != .None {return {status = status}, {}}
		if selected.identity != stamp.identity || selected.revision != stamp.revision || selected.digest != stamp.digest {
			return {status = {reason = .Stale, phase = .Validate}}, {}
		}
		owner.recovery_required = false
		return {status = status, revision = stamp.revision, digest = stamp.digest}, stamp
	}
	record := decision.record
	terminal := record.terminal.cause != .None && (record.event.op == .Stop || record.event.op == .Poll)
	if decision.status != .Prepared || (record.event.op != .Recover && !terminal) ||
	   watch.evidence == {} || watch.visit == nil {
		return {status = {reason = .Invalid, phase = .Validate}}, {}
	}
	event := rs.Event{op = .Recover}
	if record.event.op == .Stop && record.event.reason == .Clock_Lost {event = record.event}
	result, successor := append_internal(owner, token, stamp, current, binding, sample, {event = event},
	                                    record, nil, nil, scratch, true, window = validate, window_ctx = validate_ctx, watch = watch)
	if result.status.reason == .None {owner.recovery_required = false}
	return result, successor
}

@(private)
accept_watch_envelope :: proc(_: rawptr, _, _, _: Digest, _: rs.Record) -> bool {return true}

@(private)
stage_watch_append :: proc(source, pending: i32, h: rs.Header, selected: Stamp, mode: Image_Mode,
                           record: rs.Record, evidence: Digest, cancel: Cancel_Check, ctx: rawptr) -> (Summary, Reason) {
	size, bounded := watch_image_size(selected.revision)
	if !bounded || selected.revision >= rs.MAX_REVISION {return {}, .Limit}
	frame, digest, encoded := encode_watch_frame(record, evidence, selected.digest, h.watch)
	seal, sealed := encode_seal(record.revision, digest)
	if !encoded || !sealed {return {}, .Invalid}
	// Copy the prefix in bounded blocks. The full candidate validation after
	// sync checks those exact bytes against the predecessor and successor.
	prefix := size - SEAL_BYTES
	buf: [16384]u8
	for offset := u64(0); offset < prefix; {
		if cancel != nil && cancel(ctx) {return {}, .Cancelled}
		bytes := buf[:int(min(u64(len(buf)), prefix-offset))]
		if _, r := transfer_all_checked(source, bytes, offset, false, native_transfer); r != .None {return {}, r}
		if _, r := transfer_all_checked(pending, bytes, offset, true, native_transfer); r != .None {return {}, r}
		offset += u64(len(bytes))
	}
	if _, r := transfer_all_checked(pending, frame[:], prefix, true, native_transfer); r != .None {return {}, r}
	if _, r := transfer_all_checked(pending, seal[:], prefix+WATCH_FRAME_BYTES, true, native_transfer); r != .None {return {}, r}
	return {identity = h.identity, revision = record.revision, digest = digest,
	        terminal = record.terminal, mode = mode, contract = .V1}, .None
}
