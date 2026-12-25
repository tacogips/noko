#+build darwin
package runhost

// Explicit read-only export of one confirmed root result. The store is only
// read. Pinned descriptors, the receipt, the binding, the selected journal
// and the committed replay come from the same shared checks as session status.
// The root bytes are staged in private bounded memory, every binding is
// rechecked, and only then does the single writer see the bytes.

import fr "../flowrun"
import rr "../rootresult"
import rs "../runstate"
import st "../runstore"
import "base:runtime"
import "core:mem"

#assert(rr.MAX_BYTES == fr.MAX_JOINED_BYTES)

// Every successful agent result file read during replay, kept so the same
// files can be validated again after staging. Overflow denies.
@(private)
Result_Trace :: struct {
	inner:    Result_Ctx,
	n:        int,
	overflow: bool,
	keys:     [fr.MAX_BUDGET]rs.Key,
	refs:     [fr.MAX_BUDGET]rs.Ref,
}

@(private)
trace_reader :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, st.Reason) {
	t := (^Result_Trace)(ctx)
	n, reason := result_reader(&t.inner, key, ref, dst)
	if reason != .None {return n, reason}
	if t.n >= len(t.keys) {
		t.overflow = true
	} else {
		t.keys[t.n] = key
		t.refs[t.n] = ref
		t.n += 1
	}
	return n, reason
}

// Test seam. It runs after staging and before the final checks, nil in
// production, so tests can replace a pinned file at that exact moment.
root_result_after_stage: proc(ctx: rawptr)
root_result_after_stage_ctx: rawptr

// Staged bytes are owned by the caller, who must wipe and delete them.
@(private)
Staged_Result :: struct {
	data:     []u8,
	evidence: rr.Evidence,
}

@(private)
wipe_staged :: proc(s: ^Staged_Result, a: mem.Allocator) {
	if s.data != nil {
		mem.zero_explicit(raw_data(s.data), len(s.data))
		delete(s.data, a)
	}
	s^ = {}
}

// Collect evidence and stage the root bytes. Any failure returns no bytes. With
// `expected` the stored receipt must be that one in binding, run, chain,
// revision and terminal, and every later check is made against the files of
// this read.
@(private)
root_result_stage :: proc(root: string, id: u64, a: mem.Allocator, expected: ^Receipt_Data = nil) -> (staged: Staged_Result, reason: st.Reason) {
	if id == 0 {return {}, .Invalid}
	root_fd, device, _, rr_reason := walk_root(root)
	if rr_reason != .None {return {}, rr_reason}
	defer close_fd(root_fd)
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host_name := string(name[:])
	host, hr := open_named_dir(root_fd, host_name)
	if hr != .None {return {}, hr}
	defer close_fd(host)
	binding: [BINDING_BYTES]u8
	bfd, br := session_open_file(host, "binding", device, binding[:])
	if br != .None {return {}, br}
	defer close_fd(bfd)
	bytes: [RECEIPT_BYTES]u8
	rfd, er := session_open_file(host, "receipt", device, bytes[:])
	if er != .None {return {}, er}
	defer close_fd(rfd)
	// The pair check picks exactly one family from the magic: the shared derived
	// hook with its pinned manifest, or verify_binding with the plan pin. Both are
	// held in `check` and rechecked by every final check.
	check := Session_Read_Check{root = root_fd, host = host, binding = bfd, receipt = rfd, device = device, root_path = root, host_name = host_name, binding_size = u64(len(binding)), receipt_size = u64(len(bytes)), binding_bytes = binding, receipt_bytes = bytes, pin_fd = -1}
	receipt, info, pair_reason := session_pair_verified(host, device, &check, id)
	if pair_reason != .None {return {}, pair_reason}
	defer session_check_release(&check)
	if expected != nil && receipt != expected^ {return {}, .Stale}
	header := info.header
	value := check.value
	contract := check.contract
	if receipt.terminal.cause != .Succeeded {return {}, .Bad_Result}

	// The frozen source, never the original file, supplies the plan.
	source, serr := make([]u8, fr.MAX_INPUT_BYTES, a)
	if serr != nil {return {}, .IO}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, a)
	}
	// Held through staging and the final checks: the name must still be this file.
	sfd, sn, sreason := open_private_file(host, "source", source, 0, device)
	if sreason != .None {return {}, sreason}
	defer close_fd(sfd)
	if sha256(source[:sn]) != header.identity.definition {return {}, .Corrupt}
	admitted, qplan, acode := admit_or_question(source[:sn], true, a, info.version, info.header.commands)
	if len(acode) != 0 {return {}, .Bad_Result}
	defer admitted_release(&admitted)
	defer question_release(&qplan)
	if qplan != nil && info.version != .Legacy {return {}, .Corrupt}
	pin: Maybe([32]u8)
	if check.has_pin {pin = check.pin_bytes}
	if pr := check_admitted_pin(info, pin, &admitted); pr != .None {return {}, pr}
	plan := qplan if qplan != nil else admitted_plan(&admitted)

	ws_a, aerr := new(rs.Workspace, a)
	if aerr != nil {return {}, .IO}
	defer {
		mem.zero_explicit(ws_a, size_of(rs.Workspace))
		free(ws_a, a)
	}
	ws_b, berr := new(rs.Workspace, a)
	if berr != nil {return {}, .IO}
	defer {
		mem.zero_explicit(ws_b, size_of(rs.Workspace))
		free(ws_b, a)
	}
	trace, terr := new(Result_Trace, a)
	if terr != nil {return {}, .IO}
	defer {
		mem.zero_explicit(trace, size_of(Result_Trace))
		free(trace, a)
	}
	trace.inner = {host_fd = host, device = device, identity = header.identity}

	// A derived child replays from its authenticated seed, never as an entry.
	derived: ^Derived_Seed
	defer if derived != nil {
		derived_seed_release(derived)
		free(derived, a)
	}
	seed: ^rs.Seed
	if value.kind == .Derived {
		allocated, derr := new(Derived_Seed, a)
		if derr != nil {return {}, .IO}
		derived = allocated
		if r := derived_seed_reconstruct(derived, root_fd, device, binding[:], check.manifest.bytes[:], plan); r != .None {return {}, r}
		seed = &derived.seed
	}

	head, summary, status := st.committed_replay(root_fd, header, plan, receipt.revision, receipt.chain, trace_reader, trace, ws_a, ws_b, session_read_final_check, &check, seed)
	if status.reason != .None {return {}, status.reason}
	if summary.identity != header.identity || summary.revision != receipt.revision || summary.digest != receipt.chain || summary.terminal != receipt.terminal || summary.contract != contract || summary.mode != .Normal {return {}, .Bad_Result}
	terminal, text, ok := rs.terminal_result(head)
	if !ok || terminal != receipt.terminal || trace.overflow {return {}, .Bad_Result}

	staged.evidence = rr.Evidence {
		confirmed = true,
		succeeded = terminal.cause == .Succeeded,
		present   = true,
		declared  = {size = receipt.terminal.sink.size, hash = receipt.terminal.sink.hash},
	}
	if len(text) > rr.MAX_BYTES {return {}, .Bad_Result}
	if len(text) > 0 {
		data, derr := make([]u8, len(text), a)
		if derr != nil {return {}, .IO}
		copy(data, text)
		staged.data = data
	}

	if root_result_after_stage != nil {root_result_after_stage(root_result_after_stage_ctx)}
	staged.evidence.final_ok = root_result_recheck(&check, host, device, header, sfd, source[:sn], trace) &&
		root_result_seed_unchanged(&check, root_fd, plan, derived, a) &&
		root_result_rereplay(&check, root_fd, header, plan, receipt, contract, trace, ws_a, ws_b, staged.data, seed)
	return staged, .None
}

// Recheck every file the staged bytes depend on against its verified
// content, then the pinned store bindings.
@(private)
root_result_recheck :: proc(check: ^Session_Read_Check, host: i32, device: u64, header: rs.Header, source_fd: i32, source: []u8, trace: ^Result_Trace) -> bool {
	if !private_file_unchanged(host, "source", source_fd, device, source, header.identity.definition) {return false}
	buf: [fr.MAX_RESULT_BYTES]u8
	defer mem.zero_explicit(raw_data(buf[:]), len(buf))
	for i in 0 ..< trace.n {
		n, reason := result_reader(&trace.inner, trace.keys[i], trace.refs[i], buf[:])
		if reason != .None || n != int(trace.refs[i].size) {return false}
	}
	return session_read_final_check(check)
}

// A derived child must still rebuild the very same seed from its origins. A
// plain run has no seed and passes.
@(private)
root_result_seed_unchanged :: proc(check: ^Session_Read_Check, root_fd: i32, plan: ^fr.Plan, derived: ^Derived_Seed, a: mem.Allocator) -> bool {
	if derived == nil {return !check.manifest.present}
	fresh, err := new(Derived_Seed, a)
	if err != nil {return false}
	defer {
		derived_seed_release(fresh)
		free(fresh, a)
	}
	if derived_seed_reconstruct(fresh, root_fd, check.device, check.binding_bytes[:], check.manifest.bytes[:], plan) != .None {return false}
	return fresh.base_used == derived.base_used && fresh.manifest == derived.manifest &&
		fresh.seed.kind == derived.seed.kind && fresh.seed.step == derived.seed.step &&
		fresh.seed.manifest == derived.seed.manifest && fresh.seed.grant == derived.seed.grant &&
		mem.compare(fresh.seed.input, derived.seed.input) == 0
}

// The selected journal was closed after the first replay. Replay it again from
// the store and require the same checkpoint and the same root bytes, so a late
// swap, corruption or unlink of the journal denies the export.
@(private)
root_result_rereplay :: proc(check: ^Session_Read_Check, root_fd: i32, header: rs.Header, plan: ^fr.Plan, receipt: Receipt_Data, contract: st.Contract, trace: ^Result_Trace, ws_a, ws_b: ^rs.Workspace, want: []u8, seed: ^rs.Seed) -> bool {
	mem.zero_explicit(ws_a, size_of(rs.Workspace))
	mem.zero_explicit(ws_b, size_of(rs.Workspace))
	trace.inner = {host_fd = check.host, device = check.device, identity = header.identity}
	trace.n, trace.overflow = 0, false
	head, summary, status := st.committed_replay(root_fd, header, plan, receipt.revision, receipt.chain, trace_reader, trace, ws_a, ws_b, session_read_final_check, check, seed)
	if status.reason != .None || head == nil {return false}
	if summary.identity != header.identity || summary.revision != receipt.revision || summary.digest != receipt.chain || summary.terminal != receipt.terminal || summary.contract != contract || summary.mode != .Normal {return false}
	terminal, text, ok := rs.terminal_result(head)
	if !ok || terminal != receipt.terminal || trace.overflow || len(text) != len(want) {return false}
	return mem.compare(transmute([]u8)text, want) == 0
}

Result_Outcome :: enum u8 {Written, Empty, Unavailable, Write_Failed}

// Stage, decide and emit. The writer is called at most once with the whole
// verified slice. Denials call no writer and leak no data.
root_result_export :: proc(root: string, id: u64, write: rr.Writer, wctx: rawptr, a: mem.Allocator) -> Result_Outcome {
	return root_result_emit(root, id, nil, write, wctx, a)
}

// The export for a caller that already confirmed one receipt of this run. Any
// other stored receipt, also a valid one with the same id, revision and cause,
// is refused before the writer is called.
root_result_export_confirmed :: proc(root: string, id: u64, expected: Receipt_Data, write: rr.Writer, wctx: rawptr, a: mem.Allocator) -> Result_Outcome {
	expected := expected
	return root_result_emit(root, id, &expected, write, wctx, a)
}

@(private)
root_result_emit :: proc(root: string, id: u64, expected: ^Receipt_Data, write: rr.Writer, wctx: rawptr, a: mem.Allocator) -> Result_Outcome {
	staged, reason := root_result_stage(root, id, a, expected)
	if reason != .None {return .Unavailable}
	defer wipe_staged(&staged, a)
	emitted, _ := rr.emit(staged.evidence, staged.data, write, wctx)
	switch emitted {
	case .Written: return .Written
	case .Empty: return .Empty
	case .Write_Failed: return .Write_Failed
	case .Denied: return .Unavailable
	}
	return .Unavailable
}

@(private)
native_result_write :: proc(ctx: rawptr, data: []u8) -> bool {
	return fr.native_write(.Out, string(data))
}

// noko session result ID --store ROOT. args exclude the verb.
@(private)
session_result_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	valid := len(args) == 3 && args[1] == "--store" && root_spelling_ok(args[2])
	id: u64
	if valid {
		parsed, id_ok := canonical_run_id(args[0])
		id = parsed
		valid = id_ok
	}
	if !valid {
		_ = fr.native_write(.Err, "noko session: error: usage\n")
		return 2
	}
	switch root_result_export(args[2], id, native_result_write, nil, runtime.heap_allocator()) {
	case .Written, .Empty:
		return 0
	case .Write_Failed:
		_ = fr.native_write(.Err, "noko session: error: write failed\n")
		return 1
	case .Unavailable:
		_ = fr.native_write(.Err, "noko session: error: result unavailable\n")
		return 1
	}
	return 1
}
