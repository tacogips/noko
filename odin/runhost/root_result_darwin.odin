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
import "core:sys/posix"

#assert(rr.MAX_BYTES == fr.MAX_JOINED_BYTES)

// What one verified read saw of a result file, taken from the descriptor the
// bytes came from. The first read keeps that descriptor open until the export
// ends, so its inode number cannot be reused and device and inode name the file.
// The size and times additionally catch a rewrite in place.
@(private)
Result_Identity :: struct {
	device, inode, size:  u64,
	born_s, born_ns:      i64,
	times:                Pin_Times,
}

@(private)
result_identity :: proc(fd: i32) -> (id: Result_Identity, ok: bool) {
	s: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	device, inode, _, size, _, _, mok := meta_of(s)
	if !mok || inode == 0 {return {}, false}
	return Result_Identity{
		device = device, inode = inode, size = size,
		born_s = i64(s.st_birthtimespec.tv_sec), born_ns = i64(s.st_birthtimespec.tv_nsec),
		times = {i64(s.st_mtim.tv_sec), i64(s.st_mtim.tv_nsec), i64(s.st_ctim.tv_sec), i64(s.st_ctim.tv_nsec)},
	}, true
}

// Every result file read during replay, in replay order. The first replay
// records each key, reference and file identity and keeps the descriptor in
// pins[:n]. After result_trace_verify a second replay has to open and read
// exactly those files again, in that order. A read past MAX_BUDGET sets
// overflow, which the caller denies. The owner calls result_trace_release once,
// before the memory is wiped or freed.
@(private)
Result_Trace :: struct {
	inner:     Result_Ctx,
	n:         int,
	overflow:  bool,
	close_failed: bool,
	verifying: bool,
	seen:      int, // reads matched by the verifying replay
	reads:     int, // result files read by both replays
	probe:     ^Result_Probe, // lifetime: the caller's, outlives the release; nil in production
	keys:      [fr.MAX_BUDGET]rs.Key,
	refs:      [fr.MAX_BUDGET]rs.Ref,
	ids:       [fr.MAX_BUDGET]Result_Identity,
	pins:      [fr.MAX_BUDGET]i32, // only pins[:n] are descriptors
}

// Test seam: counts result reads and descriptor pins for one export. Native
// literal exports pin the catalog snapshot before pinning any result files.
Result_Probe :: struct {
	deny_at:                       int, // 0 refuses none
	reads, pinned, released, peak: int,
}

// The test seams of one export. Production entries pass the zero value.
// lifetime: ctx and probe are the caller's and outlive the export.
Result_Hooks :: struct {
	// Runs after staging and before the final checks, so a test can replace a
	// pinned file at that exact moment.
	after_stage: proc(ctx: rawptr),
	ctx:         rawptr,
	probe:       ^Result_Probe,
}

// False when the probe refuses this pin.
@(private)
result_pin_allowed :: proc(p: ^Result_Probe) -> bool {
	if p == nil {return true}
	if p.deny_at == p.pinned + 1 {return false}
	p.pinned += 1
	p.peak = max(p.peak, p.pinned - p.released)
	return true
}

// Closes every pinned descriptor once and forgets the records.
@(private)
result_trace_release :: proc(t: ^Result_Trace, probe: st.Release_Probe = {}) {
	for fd in t.pins[:t.n] {
		if fd >= 0 && !release_fd(probe, fd) {t.close_failed = true}
		if t.probe != nil && fd >= 0 {t.probe.released += 1}
	}
	if t.probe != nil {t.probe.reads = t.reads}
	t.n, t.seen, t.verifying = 0, 0, false
}

// The export holds up to MAX_BUDGET descriptors, above the usual Darwin soft
// limit of 256. It only raises that limit; a refused raise leaves an export that
// runs out of descriptors denied.
@(private)
raise_result_pin_limit :: proc() {
	limit: posix.rlimit
	if posix.getrlimit(.NOFILE, &limit) != .OK {return}
	want := min(limit.rlim_max, 1024)
	if limit.rlim_cur < want {
		limit.rlim_cur = want
		_ = posix.setrlimit(.NOFILE, &limit)
	}
}

@(private)
result_trace_verify :: proc(t: ^Result_Trace) {
	t.verifying, t.seen = true, 0
}

// The verifying replay read every recorded file and nothing else.
@(private)
result_trace_complete :: proc(t: ^Result_Trace) -> bool {
	return t.verifying && !t.overflow && t.seen == t.n
}

@(private)
trace_reader :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, st.Reason) {
	t := (^Result_Trace)(ctx)
	fd, n, reason := result_open(&t.inner, key, ref, dst)
	if reason != .None {return n, reason}
	// This read's descriptor is closed here unless it becomes a pin.
	pinned := false
	defer if !pinned && !release_fd({}, fd) {t.close_failed = true}
	refused := st.Reason.Bad_Result
	if id, identified := result_identity(fd); identified {
		t.reads += 1
		switch {
		case t.verifying:
			// An extra, reordered or substituted file, or one changed since.
			if t.seen < t.n && t.keys[t.seen] == key && t.refs[t.seen] == ref && t.ids[t.seen] == id {
				t.seen += 1
				return n, .None
			}
		case t.n >= len(t.keys):
			t.overflow = true
			return n, .None
		case result_pin_allowed(t.probe):
			t.keys[t.n], t.refs[t.n], t.ids[t.n], t.pins[t.n] = key, ref, id, fd
			t.n += 1
			pinned = true
			return n, .None
		case:
			refused = .IO
		}
	}
	if len(dst) > 0 {mem.zero_explicit(raw_data(dst), len(dst))}
	return 0, refused
}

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
root_result_stage :: proc(root: string, id: u64, a: mem.Allocator, expected: ^Receipt_Data = nil, hooks := Result_Hooks{}, allow_native_literal := false) -> (staged: Staged_Result, reason: st.Reason) {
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
	native_literal := allow_native_literal && catalog_native_binding(binding[:])
	// Pin the token before the shared pair check. Its separate read must
	// describe this same token, and the named file must survive both replays.
	snapshot: [CATALOG_SNAPSHOT_MAX]u8
	snapshot_fd := i32(-1)
	snapshot_n: int
	defer {
		result_snapshot_close(&snapshot_fd, hooks.probe)
		mem.zero_slice(snapshot[:])
	}
	if native_literal {
		fd, n, sr := open_private_file(host, SNAPSHOT_FILE_NAME, snapshot[:], 0, device)
		if sr != .None {return {}, sr}
		if !result_pin_allowed(hooks.probe) {
			close_fd(fd)
			return {}, .IO
		}
		snapshot_fd, snapshot_n = fd, n
	}
	// The pair check picks exactly one family from the magic: the shared derived
	// hook with its pinned manifest, or verify_binding with the plan pin. Both are
	// held in `check` and rechecked by every final check.
	check := Session_Read_Check{root = root_fd, host = host, binding = bfd, receipt = rfd, device = device, root_path = root, host_name = host_name, binding_size = u64(len(binding)), receipt_size = u64(len(bytes)), binding_bytes = binding, receipt_bytes = bytes, pin_fd = -1}
	defer session_check_release(&check)
	defer if native_literal {mem.zero_slice(check.catalog_snapshot[:])}
	receipt, info, pair_reason := session_pair_verified(host, device, &check, id, native_literal)
	if pair_reason != .None {return {}, pair_reason}
	if expected != nil && receipt != expected^ {return {}, .Stale}
	header := info.header
	value := check.value
	contract := check.contract
	if receipt.terminal.cause != .Succeeded {return {}, .Bad_Result}
	if native_literal && (check.catalog_n <= 0 || check.catalog_n != snapshot_n ||
		check.catalog_snapshot != snapshot || !check.has_pin || info.version != .Plan_1 ||
		!header.commands || contract != .V1 || header.watch != .Off) {return {}, .Bad_Result}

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
	admitted: Admitted
	qplan: ^fr.Plan
	acode: string
	defer admitted_release(&admitted)
	defer question_release(&qplan)
	if native_literal {
		admitted, acode = admit_catalog_source(source[:sn], {}, false, true, a)
		coord, valid := catalog_snapshot_decode(check.catalog_snapshot[:check.catalog_n])
		if acode != "" || !valid || admitted.natives == 0 || header.limit > admitted.max_issues ||
			!catalog_admission_matches(&admitted, coord.id, source[:sn], header.identity.definition, check.pin_bytes) {
			return {}, .Bad_Result
		}
	} else {
		admitted, qplan, acode = admit_or_question(source[:sn], true, a, info.version, header.commands)
		if acode != "" {return {}, .Bad_Result}
	}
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
		result_trace_release(trace)
		mem.zero_explicit(trace, size_of(Result_Trace))
		free(trace, a)
	}
	trace.inner = {host_fd = host, device = device, identity = header.identity}
	trace.probe = hooks.probe
	raise_result_pin_limit()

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

	head, replay_reason := root_result_replay(root_fd, header, plan, receipt, contract, trace, ws_a, ws_b, session_read_final_check, &check, seed)
	if replay_reason != .None {return {}, replay_reason}
	terminal, text, ok := rs.terminal_result(head)
	if !ok || terminal != receipt.terminal || trace.overflow ||
		(native_literal && !root_result_literal(head, header, plan, terminal, text)) {return {}, .Bad_Result}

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

	if hooks.after_stage != nil {hooks.after_stage(hooks.ctx)}
	staged.evidence.final_ok = root_result_recheck(&check, host, device, header, sfd, source[:sn]) &&
		root_result_seed_unchanged(&check, root_fd, plan, derived, a) &&
		root_result_rereplay(&check, root_fd, header, plan, receipt, contract, trace, ws_a, ws_b, staged.data, seed, native_literal)
	if native_literal {
		final_ok := staged.evidence.final_ok &&
			private_file_unchanged(host, "source", sfd, device, source[:sn], header.identity.definition) &&
			private_file_unchanged(host, SNAPSHOT_FILE_NAME, snapshot_fd, device, snapshot[:snapshot_n],
				sha256(check.catalog_snapshot[:check.catalog_n])) && snapshot == check.catalog_snapshot
		closed := result_snapshot_close(&snapshot_fd, hooks.probe)
		if !final_ok || !closed {
			wipe_staged(&staged, a)
			return {}, .Bad_Result
		}
	}
	return staged, .None
}

@(private = "file")
result_snapshot_close :: proc(fd: ^i32, probe: ^Result_Probe) -> bool {
	if fd^ < 0 {return true}
	closed := posix.close(posix.FD(fd^)) == .OK
	fd^ = -1
	if probe != nil {probe.released += 1}
	return closed
}

// The decisive ticket identifies the executed sink. Other closures and
// declarations can contain the very same text without authorizing publication.
@(private = "file")
root_result_literal :: proc(head: ^rs.Workspace, header: rs.Header, plan: ^fr.Plan, terminal: rs.Terminal, text: string) -> bool {
	key := terminal.decisive
	ticket := key.ticket
	if terminal.cause != .Succeeded || terminal.identity != header.identity || key.identity != header.identity ||
		ticket.run_id != header.identity.run_id || ticket.wave != 0 || int(ticket.step) >= plan.n_steps {
		return false
	}
	closure, found := rs.receipt(head, ticket)
	return found && closure.disposition == .Success && closure.attempt == key.attempt &&
		closure.revision == terminal.revision && closure.output == terminal.sink &&
		fr.plan_node_kind(plan, ticket.step) == .Literal && text == fr.plan_literal(plan, ticket.step)
}

// Recheck the source against its verified content, then the pinned store
// bindings. The result files are checked by the final replay.
@(private)
root_result_recheck :: proc(check: ^Session_Read_Check, host: i32, device: u64, header: rs.Header, source_fd: i32, source: []u8) -> bool {
	if !private_file_unchanged(host, "source", source_fd, device, source, header.identity.definition) {return false}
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
// the store and require the same checkpoint, the same result files and the same
// root bytes, so a late swap, corruption or unlink of the journal or of a
// result denies the export.
@(private)
root_result_rereplay :: proc(check: ^Session_Read_Check, root_fd: i32, header: rs.Header, plan: ^fr.Plan, receipt: Receipt_Data, contract: st.Contract, trace: ^Result_Trace, ws_a, ws_b: ^rs.Workspace, want: []u8, seed: ^rs.Seed, native_literal: bool) -> bool {
	mem.zero_explicit(ws_a, size_of(rs.Workspace))
	mem.zero_explicit(ws_b, size_of(rs.Workspace))
	trace.inner = {host_fd = check.host, device = check.device, identity = header.identity}
	result_trace_verify(trace)
	head, replay_reason := root_result_replay(root_fd, header, plan, receipt, contract, trace, ws_a, ws_b, session_read_final_check, check, seed)
	if replay_reason != .None {return false}
	terminal, text, ok := rs.terminal_result(head)
	if !ok || terminal != receipt.terminal || !result_trace_complete(trace) || len(text) != len(want) {return false}
	if native_literal && !root_result_literal(head, header, plan, terminal, text) {return false}
	return mem.compare(transmute([]u8)text, want) == 0
}

// Both readers require the exact checkpoint and normal replay summary.
@(private)
root_result_replay :: proc(root_fd: i32, header: rs.Header, plan: ^fr.Plan, receipt: Receipt_Data,
	contract: st.Contract, trace: ^Result_Trace, ws_a, ws_b: ^rs.Workspace,
	final_check: st.Cancel_Check, ctx: rawptr, seed: ^rs.Seed = nil) -> (^rs.Workspace, st.Reason) {
	head, summary, status := st.committed_replay(root_fd, header, plan, receipt.revision, receipt.chain,
		trace_reader, trace, ws_a, ws_b, final_check, ctx, seed)
	if status.reason != .None {return nil, status.reason}
	if head == nil || summary.identity != header.identity || summary.revision != receipt.revision ||
	   summary.digest != receipt.chain || summary.terminal != receipt.terminal ||
	   summary.contract != contract || summary.mode != .Normal {return nil, .Bad_Result}
	return head, .None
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

// Test adapter: the export of root_result_export under one invocation's own
// seams. It exists in test builds only, so no other program can pass hooks.
when ODIN_TEST {
	root_result_export_observed :: proc(root: string, id: u64, hooks: Result_Hooks, write: rr.Writer, wctx: rawptr, a: mem.Allocator) -> Result_Outcome {
		return root_result_emit(root, id, nil, write, wctx, a, hooks)
	}
}

@(private)
root_result_emit :: proc(root: string, id: u64, expected: ^Receipt_Data, write: rr.Writer, wctx: rawptr, a: mem.Allocator, hooks := Result_Hooks{}, allow_native_literal := false) -> Result_Outcome {
	staged, reason := root_result_stage(root, id, a, expected, hooks, allow_native_literal)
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
	switch root_result_emit(args[2], id, nil, native_result_write, nil, runtime.heap_allocator(), allow_native_literal = true) {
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
