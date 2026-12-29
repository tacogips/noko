package runstore

import rs "../runstate"

// The host stages the attachment before append and validates each selected
// delta against its provisional replay state. It must discard that state on
// any refusal and must never deliver effects from the visitor.
Watch_Append :: struct {
	evidence: Digest,
	visit: Watch_Image_Visit,
	ctx: rawptr,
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
