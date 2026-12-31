package runhost

import rs "../runstate"
import st "../runstore"
import "core:mem"

@(private)
Watch_Readback :: struct {
	check: ^Session_Read_Check,
	run: ^Report_Run,
	stamp: ^Report_Stamp,
	view: Session_View,
	receipt: Receipt_Data,
	observe: st.Observer,
	observe_ctx: rawptr,
	reason: st.Reason,
	logs: bool,
}

// Borrow an already pinned binding and receipt from the lock-free session
// readers. The watch lifecycle supplies the same compiled plan and fold as
// an owner reopen, with the committed read capability in place of a cursor.
@(private)
watch_read_projection :: proc(read: ^Watch_Readback, id: u64, a: mem.Allocator) -> st.Reason {
	check := read.check
	s, alloc := new(Session, a)
	if alloc != nil {return .Limit}
	s.a, s.root_fd, s.host_fd, s.lock_fd = a, -1, -1, -1
	defer {
		// These descriptors belong to the caller.
		s.root_fd, s.host_fd = -1, -1
		_ = cleanup_session(s)
	}
	out, err := new(Report, a)
	if err != nil {return .Limit}
	defer free(out, a)
	s.root_fd, s.host_fd, s.device = check.root, check.host, check.device
	s.req = {op = .Status, verb = "status", run_id = id, root = check.root_path}
	s.out = out
	alloc_a, alloc_b: mem.Allocator_Error
	s.ws_a, alloc_a = new(rs.Workspace, a)
	s.ws_b, alloc_b = new(rs.Workspace, a)
	if alloc_a != nil || alloc_b != nil {return .Limit}
	watch_reopen(s, check.binding_bytes, read)
	if out.kind == .Error {
		switch report_code(out) {
		case "out_of_memory", "limit": return .Limit
		case "missing_read", "missing_validate": return .Missing
		case "policy_validate", "denied": return .Policy
		case "identity_mismatch_validate": return .Identity_Mismatch
		case: return .Corrupt
		}
	}
	return read.reason
}

@(private)
watch_read_selected :: proc(s: ^Session, source: []u8, validate: st.Window_Validate, read: ^Watch_Readback) -> st.Reason {
	check := read.check
	receipt, decoded := decode_receipt(check.receipt_bytes[:])
	if !decoded || receipt.binding != s.binding_bytes || receipt.run_id != s.identity.run_id {
		return .Bad_Result
	}
	w := s.watch
	w.current.observe, w.current.observe_ctx = read.observe, read.observe_ctx
	head, summary, status := st.committed_watch_replay(s.root_fd, s.header, s.binding, s.ws_a, s.ws_b,
		result_reader, &s.result_ctx, watch_fold_record, w.current, session_read_final_check, check, validate, w.window)
	if status.reason != .None {return status.reason}
	if r := session_stream_reason(s.header, summary, s.header, receipt); r != .None {return r}
	s.head = head
	s.stamp = {identity = summary.identity, revision = summary.revision, digest = summary.digest}
	if w.window != nil && !rs.window_cache_verify(head, journal_cache(w.window, head)) {return .Corrupt}
	if is_terminal(s) {
		w.provisional^ = w.current^
		if r := watch_suffix_read(s); r != .None {return r}
		suffix := w.suffix
		w.current, w.provisional = w.provisional, w.current
		w.suffix = {}
		if r := watch_suffix_read(s); r != .None {return r}
		if w.suffix != suffix {return .Stale}
	}
	// Rebind the immutable host material and selected journal after the
	// suffix read. A raced projection is discarded instead of published.
	if !watch_recheck_binding(s) {return .Ownership_Lost}
	again, observed := st.committed_watch(s.root_fd, s.header, watch_checkpoint_row, &Watch_Checkpoint{},
	                                     session_read_final_check, check)
	if observed.reason != .None {return observed.reason}
	if again.revision != summary.revision || again.digest != summary.digest {return .Stale}
	f := w.current
	if read.run != nil {
		workflow, known := workflow_id_of(source)
		if !known || len(workflow) == 0 || !no_nul(string(workflow)) {return .Unsupported}
		for byte in workflow {if byte == '\\' {return .Unsupported}}
		projected := report_project(read.run, receipt.run_id, string(workflow), f.plan, head, summary.revision, &f.collect, s.a, read.logs)
		if projected != .None {return .Limit if projected == .Limit else .Corrupt}
		_, inode, _, _, _, _, ok := fd_meta(s.host_fd)
		if !ok {return .IO}
		read.stamp^ = {id = receipt.run_id, host_inode = inode, revision = summary.revision,
		              digest = summary.digest, binding = s.binding_bytes, chain_tip = f.reader.previous, events = w.suffix.last}
	}
	v := Session_View{
		id = receipt.run_id, revision = summary.revision, has_engine = f.engine_revision != 0,
		engine_revision = f.engine_revision, attempts = f.attempts, receipts = f.receipts,
		allowance_used = f.budget.replacements, allowance_left = f.budget.replacement_cap - f.budget.replacements,
		observed = f.observed.present, observed_ms = f.observed.ms,
	}
	if receipt.terminal.cause != .None {v.terminal = cause_name(receipt.terminal.cause)}
	read.view, read.receipt = v, receipt
	return .None
}
