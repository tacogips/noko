package runstore

import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// Reconcile is the only entry that may commit the version two operator failure
// decision. Ordinary append rejects the Reconcile operation. The entry reads
// the actual selected Dispatch frame, checks its chain digest, recomputes the
// operation ID from the initial header digest and the frame key, and lets
// runstate decide. It passes through the recovery fence and the same publish
// barriers as every other commit. It never retries a call and grants no launch.

// Request names one open dispatch and the head the operator inspected. The
// operation ID and the chain digests are checked against the real image. None
// of them is trusted on its own.
Reconcile_Request :: struct {
	head_revision: u64,
	head_digest: Digest,
	operation: rs.Operation_Id,
	dispatch_revision: u64,
	dispatch_digest: Digest,
}

// verdict explains a rejection from the pure evidence check. reconciled is
// false when cancellation, timeout or clock loss won and froze its own cause.
Reconcile_Result :: struct {
	using commit: Commit_Result,
	verdict: rs.Verdict,
	reconciled: bool,
}

// Initial header digest for operation IDs. It covers the framing contract, so
// a version one header can never produce a version two operation ID.
header_digest :: proc(header: rs.Header, contract: Contract) -> (digest: Digest, ok: bool) {
	bytes, valid := encode_header(header, contract)
	if !valid {return {}, false}
	copy(digest[:], bytes[112:144])
	return digest, true
}

// The same digest for a live head. The head must be a version two workspace.
head_header_digest :: proc(head: ^rs.Workspace) -> (Digest, bool) {
	if head == nil || head.revision == 0 || !head.pause_uncertain {return {}, false}
	return header_digest(head.header, .V2)
}

@(private)
Dispatch_Frame :: struct {
	want: u64,
	header_digest, digest: Digest,
	event: rs.Event,
	found: bool,
}

@(private)
observe_dispatch :: proc(ctx: rawptr, revision: u64, digest: Digest, record: ^rs.Record) {
	c := cast(^Dispatch_Frame)ctx
	if revision == 1 {c.header_digest = digest; return}
	if revision == c.want && record != nil {c.digest, c.event, c.found = digest, record.event, true}
}

@(private)
verdict_reason :: proc "contextless" (v: rs.Verdict) -> Reason {
	switch v {
	case .Accepted: return .None
	case .Not_Paused_Contract: return .Unsupported
	case .Not_Dispatched, .Wrong_Dispatch_Revision: return .Stale
	case .Wrong_Id: return .Identity_Mismatch
	case .Multiple_Pending: return .Policy
	case .Frozen: return .Frozen
	case .Bad_Digest: return .Invalid
	}
	return .Invalid
}

// Read the selected image under the held owner and observe the frame at the
// requested revision. The head must still be the stamped head. Chain prefixes
// are append only, so a frame seen under that head is the committed frame.
@(private)
read_dispatch_frame :: proc(owner: ^Owner, token: u64, stamp: Stamp, frame: ^Dispatch_Frame, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release = native_release, release_ctx: rawptr = nil) -> (status: Status) {
	status.phase = .Read
	dir, opened := open_run_directory(owner, token, stamp.identity.run_id)
	if opened.reason != .None {return opened}
	image: i32 = -1
	read := dispatch_frame_opened(owner, token, stamp, frame, cancel, cancel_ctx, dir, &image)
	// The evidence counts only when both descriptors closed.
	status = settle_read(read, image, dir, release, release_ctx)
	if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
	return
}

// The read below the opened run directory. It opens the image into image^,
// which the caller closes, and closes neither descriptor itself.
@(private = "file")
dispatch_frame_opened :: proc(owner: ^Owner, token: u64, stamp: Stamp, frame: ^Dispatch_Frame, cancel: Cancel_Check, cancel_ctx: rawptr, dir: i32, image: ^i32) -> (status: Status) {
	status.phase = .Read
	fd, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
	if reason != .None {status.reason = reason; return}
	image^ = fd
	meta, ok := fd_metadata(fd)
	if !ok {status.reason = .IO; return}
	status.phase = .Validate
	_, summary, read := validate_stream_prefixes_checked(fd, meta.size, 0, {}, 0, nil, 0, nil, native_transfer, cancel, cancel_ctx, observe_dispatch, frame)
	if read != .None {status.reason = read; return}
	if reason = compare_head(stamp, summary); reason != .None {status.reason = reason; return}
	if reason = validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
	if !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {status.reason = .Ownership_Lost; return}
	return
}

// Commit the one failure decision for a paused version two run. Only a fresh
// owner that found the open dispatch may call it, so a live effect is never
// failed behind the original coordinator. On Unknown_Commit the owner is
// poisoned and both candidate coordinates are in the result. Reacquire, then
// call resolve with the previous and proposed coordinates. The successor
// stamp is valid only on a definite commit.
reconcile :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, sample: rs.Sample, request: Reconcile_Request, scratch: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Reconcile_Result, successor: Stamp) {
	return reconcile_internal(owner, token, stamp, current, binding, sample, request, scratch, cancel, cancel_ctx, nil)
}

@(private)
reconcile_internal :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, sample: rs.Sample, request: Reconcile_Request, scratch: ^rs.Workspace, cancel: Cancel_Check, cancel_ctx: rawptr, select_fn: Select_Fn, release: Release = native_release, release_ctx: rawptr = nil) -> (result: Reconcile_Result, successor: Stamp) {
	result.status.phase = .Validate
	active: ^rs.Workspace
	if owner != nil {active = owner.workspace}
	defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {
		mem.zero_explicit(scratch, size_of(rs.Workspace))
	}
	if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
	if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
	if binding.plan == nil || binding.plan != owner.plan || scratch == nil || scratch == current {result.status.reason = .Invalid; return}
	if binding.contract != .V2 || workspace_contract(current) != .V2 {result.status.reason = .Unsupported; return}
	if !owner.paused_uncertain {result.status.reason = .Invalid; return}
	if request.head_revision != stamp.revision || request.head_digest != stamp.digest {result.status.reason = .Stale; return}
	if request.dispatch_revision < 2 || request.dispatch_revision > stamp.revision {result.status.reason = .Stale; return}
	frame := Dispatch_Frame{want = request.dispatch_revision}
	if status := read_dispatch_frame(owner, token, stamp, &frame, cancel, cancel_ctx, release, release_ctx); status.reason != .None {result.status = status; return}
	if !frame.found || frame.event.op != .Dispatch {result.verdict = .Not_Dispatched; result.status.reason = .Stale; return}
	if frame.digest != request.dispatch_digest {result.status.reason = .Identity_Mismatch; return}
	evidence := rs.Evidence{header_digest = frame.header_digest, id = request.operation, key = frame.event.key, dispatch_revision = request.dispatch_revision}
	decision, verdict := rs.reconcile_failure(current, binding.plan, binding.identity, current.revision, sample, evidence, scratch)
	result.verdict = verdict
	if verdict != .Accepted {result.status.reason = verdict_reason(verdict); return}
	if decision.status != .Prepared {result.status.reason = .Invalid; return}
	command := rs.Command{event = {op = .Reconcile, key = evidence.key, outcome = .Failed}}
	result.commit, successor = append_internal(owner, token, stamp, current, binding, sample, command, decision.record, nil, nil, scratch, true, cancel, cancel_ctx, select_fn)
	if result.status.reason != .None {return}
	owner.recovery_required = false
	result.reconciled = decision.record.event.op == .Reconcile
	return
}
