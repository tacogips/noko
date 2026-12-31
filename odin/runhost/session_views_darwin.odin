#+build darwin
package runhost

// Read-only snapshots for the session view host (docs/migration/noko-graphql-
// session-views.md). One call reads one confirmed snapshot of one run and
// returns allowlisted scalars with a typed code. It never opens an owner,
// syncs, repairs, writes or launches. Family and result reuse the confirmed
// family and singleton readers. Progress extends the same pinned read scope
// with the monitored manifest and evidence chain, using the read parts that
// the owner open uses.

import fr "../flowrun"
import ps "../publicsessions"
import rc "../recovery"
import rs "../runstate"
import st "../runstore"
import sd "../sessiondirectory"
import ss "../sessionsnapshot"
import sv "../sessionview"
import "core:mem"

// Allowlisted scalars only. Strings are static names. Empty means null.
Session_View :: struct {
	id, revision:     u64,
	terminal:         string, // CLI cause name, empty for a nonterminal head
	family:           bool,
	link:             string, // phase name of a family, empty for a singleton
	has_child:        bool,
	child_ordinal:    u64,
	child_attempt:    u64,
	child_phase:      string,
	child_terminal:   string, // only from settlement onward
	has_engine:       bool,
	engine_revision:  u64,
	attempts, receipts, allowance_used, allowance_left: u32,
	// Latest committed backend observation of a monitored chain.
	observed:         bool,
	observed_ms:      u64,
}

// The typed code of the first failed check. A reason is mapped where the
// check detects it, so a later generic error never replaces it.
view_code :: proc "contextless" (r: st.Reason) -> sv.Code {
	switch r {
	case .None: return .Ok
	case .Missing, .Missing_Result, .Incomplete: return .Missing
	case .Corrupt, .Bad_Result: return .Corrupt
	case .Identity_Mismatch: return .Mixed
	case .Stale, .Ownership_Lost: return .Stale // includes a changed pin or failed final check
	case .Policy: return .Policy
	case .Unsupported: return .Unsupported
	case .Limit: return .Limit
	case .Invalid, .Busy, .Frozen, .IO, .Cancelled, .Unknown_Commit: return .IO
	}
	return .IO
}

// One confirmed snapshot for the grant. Family and result share the confirmed
// family read. Progress reads the monitored chain.
session_view_read :: proc(root: string, id: u64, grant: sv.Grant) -> (view: Session_View, code: sv.Code) {
	switch grant {
	case .Family, .Result: return family_view_read(root, id)
	case .Progress: return progress_view_read(root, id)
	case .None:
	}
	return {}, .Policy
}

@(private)
family_view_of :: proc(row: Family_Row) -> Session_View {
	v := Session_View{id = row.id, revision = row.revision, family = row.family}
	if row.terminal != .None {v.terminal = cause_name(row.terminal)}
	if row.family {
		v.link = link_phase_name(row.link.phase)
		if row.link.phase != .None {
			v.has_child = true
			v.child_ordinal = u64(row.link.ordinal)
			v.child_attempt = row.link.key.attempt
			v.child_phase = v.link
			if row.link.phase >= .Settled && row.link.cause != .None {v.child_terminal = cause_name(row.link.cause)}
		}
	}
	return v
}

// The one confirmed root row of a run. The family image is tried first. Only
// Unsupported, which is how a version one journal answers, falls back to the
// confirmed singleton read. The optional observers see validated frames before
// the final check. Only tests pass them.
@(private)
confirmed_root_row :: proc(root_fd: i32, device, inode: u64, root: string, id: u64, observe: st.Observer = nil, family_observe: st.Family_Observer = nil, observe_ctx: rawptr = nil) -> (row: Family_Row, reason: st.Reason) {
	row, reason = family_read_open(root_fd, device, inode, root, id, true, family_observe, observe_ctx)
	if reason != .Unsupported {return}
	receipt, legacy := session_read_observed(root, id, observe, observe_ctx, true)
	if legacy != .None {return {}, legacy}
	return {id = receipt.run_id, revision = receipt.revision, terminal = receipt.terminal.cause}, .None
}

@(private)
family_view_read :: proc(root: string, id: u64) -> (view: Session_View, code: sv.Code) {
	if id == 0 {return {}, .IO}
	root_fd, device, inode, wr := walk_root(root)
	if wr != .None {return {}, view_code(wr)}
	row, reason := confirmed_root_row(root_fd, device, inode, root, id)
	close_fd(root_fd)
	if reason != .None {return {}, view_code(reason)}
	return family_view_of(row), .Ok
}

// Read the monitored manifest bytes for the before and after comparison.
@(private)
progress_manifest_bytes :: proc(host: i32, device: u64, dst: ^[st.MONITOR_MANIFEST_BYTES]u8) -> (n: int, reason: st.Reason) {
	return read_private_file(host, PROGRESS_MANIFEST_NAME, dst[:], st.MONITOR_MANIFEST_BYTES, device)
}

// Monitored progress of one run, or UNMONITORED for a confirmed run without a
// monitor manifest. Every descriptor is closed and every scratch buffer is
// wiped and freed on each return.
@(private)
progress_view_read :: proc(root: string, id: u64, absent: ^bool = nil) -> (view: Session_View, code: sv.Code) {
	if id == 0 {return {}, .IO}
	root_fd, device, _, rr := walk_root(root)
	if rr != .None {return {}, view_code(rr)}
	defer close_fd(root_fd)
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host_name := string(name[:])
	host, hr := open_named_dir(root_fd, host_name)
	// Only a valid store without a directory for this run is absent.
	if hr == .Missing && absent != nil {absent^ = true}
	if hr != .None {return {}, view_code(hr)}
	defer close_fd(host)
	check := Session_Read_Check{root = root_fd, host = host, binding = -1, receipt = -1, device = device, root_path = root, host_name = host_name, binding_size = BINDING_BYTES, receipt_size = RECEIPT_BYTES, pin_fd = -1}
	defer {
		close_fd(check.binding)
		close_fd(check.receipt)
	}
	bfd, br := session_open_file(host, "binding", device, check.binding_bytes[:])
	if br != .None {return {}, view_code(br)}
	check.binding = bfd
	rfd, er := session_open_file(host, "receipt", device, check.receipt_bytes[:])
	if er != .None {return {}, view_code(er)}
	check.receipt = rfd
	if watch_binding_mode(check.binding_bytes[:]) != .Off {
		read := Watch_Readback{check = &check}
		reason := watch_read_projection(&read, id, context.allocator)
		return read.view, view_code(reason)
	}
	receipt, info, pair_reason := session_pair_verified(host, device, &check, id)
	if pair_reason != .None {return {}, view_code(pair_reason)}
	defer session_check_release(&check)
	monitored := binding_is_v4(check.binding_bytes[:])
	exists, uncertain := entry_exists(host, PROGRESS_MANIFEST_NAME)
	if uncertain {return {}, .Policy}
	// A monitored binding without its manifest is missing evidence and a stray
	// manifest beside an ordinary binding is a mixed layout.
	if monitored && !exists {return {}, .Missing}
	if !monitored && exists {return {}, .Mixed}
	if !progress_mode_ok(check.binding_bytes[:], info.header) {return {}, .Mixed}

	ctx := new(Progress_Ctx)
	if ctx == nil {return {}, .Limit}
	defer {
		mem.zero_explicit(ctx, size_of(Progress_Ctx))
		free(ctx)
	}
	observer: st.Observer
	if monitored {observer = observe_progress}
	selected, summary, status := st.committed(root_fd, id, session_read_final_check, &check, observer, ctx)
	if status.reason != .None {return {}, view_code(status.reason)}
	if r := session_stream_reason(selected, summary, info.header, receipt); r != .None {return {}, view_code(r)}
	if !monitored {return {}, .Unmonitored}
	if ctx.overflow || ctx.head != summary.revision {return {}, .Limit}

	s := new(Session)
	if s == nil {return {}, .Limit}
	defer {
		progress_release(s)
		mem.zero_explicit(s, size_of(Session))
		free(s)
	}
	s.a = context.allocator
	s.host_fd, s.device, s.header = host, device, info.header
	manifest_before: [st.MONITOR_MANIFEST_BYTES]u8
	defer mem.zero_explicit(&manifest_before, size_of(manifest_before))
	if _, r := progress_manifest_bytes(host, device, &manifest_before); r != .None {return {}, view_code(r)}
	if r := progress_open(s, check.binding_bytes[:], info.fingerprint); r != .None {return {}, view_code(r)}
	if r := progress_load_chain(host, device, s.mon, ctx.digests[:], summary.revision, ctx); r != .None {return {}, view_code(r)}
	if r := progress_restore_head(host, device, info.header, s.mon); r != .None {return {}, view_code(r)}
	chain := s.mon.chain
	engine: rc.Summary
	if chain.engine != 0 {
		if !s.mon.cur.ready {return {}, .Corrupt}
		engine = rc.inspect(&s.mon.cur)
		if engine.live < -1 {return {}, .Corrupt}
	}

	// Recheck before release. The receipt, binding, manifest, selected head,
	// evidence chain and head image must be what this snapshot read.
	if !session_read_final_check(&check) {return {}, .Stale}
	manifest_after: [st.MONITOR_MANIFEST_BYTES]u8
	defer mem.zero_explicit(&manifest_after, size_of(manifest_after))
	if _, r := progress_manifest_bytes(host, device, &manifest_after); r != .None {return {}, view_code(r)}
	if manifest_after != manifest_before {return {}, .Stale}
	_, again, again_status := st.committed(root_fd, id)
	if again_status.reason != .None {return {}, view_code(again_status.reason)}
	if again.revision != summary.revision || again.digest != summary.digest {return {}, .Stale}
	if r := progress_load_chain(host, device, s.mon, ctx.digests[:], summary.revision, ctx); r != .None {return {}, view_code(r)}
	if s.mon.chain != chain {return {}, .Stale}
	if r := progress_restore_head(host, device, info.header, s.mon); r != .None {return {}, view_code(r)}
	if chain.engine != 0 && rc.inspect(&s.mon.cur) != engine {return {}, .Stale}

	view = Session_View{id = id, revision = summary.revision}
	confirmed := session_status(receipt)
	if confirmed.terminal {view.terminal = confirmed.cause}
	view.observed, view.observed_ms = chain.observed, chain.observed_ms
	if chain.engine != 0 {
		view.has_engine = true
		view.engine_revision = chain.engine
		view.attempts, view.receipts = engine.attempts, engine.receipts
		view.allowance_used, view.allowance_left = engine.allowance_used, engine.allowance_left
	}
	return view, .Ok
}

// The selected journal must be exactly the one the binding and receipt name.
// A receipt behind the head is stale, a conflicting identity is mixed and any
// other disagreement is corrupt.
@(private)
session_stream_reason :: proc(selected: rs.Header, summary: st.Summary, header: rs.Header, receipt: Receipt_Data) -> st.Reason {
	if session_stream_matches(selected, summary, header, receipt) {return .None}
	if selected != header || summary.identity != header.identity {return .Identity_Mismatch}
	if summary.revision > receipt.revision {return .Stale}
	return .Bad_Result
}

// One confirmed rollup tree. `sessions[i]` belongs to `entries[i]`.
Public_Tree :: struct {
	outcome:   ss.Outcome,
	truncated: bool,
	entries:   []ps.Entry,
	sessions:  []Public_Session,
	allocator: mem.Allocator,
}

public_tree_release :: proc(tree: ^Public_Tree) {
	if tree == nil {return}
	if tree.allocator.procedure != nil {
		for &item in tree.sessions {public_session_release(&item)}
		delete(tree.sessions, tree.allocator)
		delete(tree.entries, tree.allocator)
	}
	tree^ = {}
}

// The derived descendants of one run inside the same pinned root. Every run of
// the store is confirmed, so one unsafe, stale or unsupported candidate fails
// the whole tree.
session_public_tree :: proc(root: string, id: u64, limit: int, a: mem.Allocator) -> (tree: Public_Tree) {
	if id == 0 || limit < 1 {return}
	root_fd, device, inode, walked := walk_root(root)
	if walked != .None {return}
	defer close_fd(root_fd)
	if !st.descriptor_is_local(root_fd) {return}
	before: Directory_Set
	if directory_scan(root_fd, &before) != .None {return}
	found := false
	for i in 0 ..< before.count {
		if before.ids[i] == id {found = true}
	}
	// A scan that succeeded pairs every run, so an unlisted id is absent.
	if !found {return {outcome = .Missing}}

	source, source_err := make([]u8, fr.MAX_INPUT_BYTES, a)
	if source_err != nil {return}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, a)
	}
	all, all_err := make([]Public_Session, before.count, a)
	if all_err != nil {return}
	defer {
		for &item in all {public_session_release(&item)}
		delete(all, a)
	}
	nodes, nodes_err := make([]ps.Child, before.count, a)
	if nodes_err != nil {return}
	defer delete(nodes, a)
	for i in 0 ..< before.count {
		if !public_confirm(root_fd, device, root, before.ids[i], source, a, &all[i]) {return}
		nodes[i] = {id = all[i].id, parent = all[i].parent, boot = all[i].boot, start_ms = all[i].start_ms}
	}
	out: [sd.MAX_ROWS + 1]ps.Entry
	result, rolled := ps.rollup(nodes, id, limit, out[:])
	if !rolled {return}
	after: Directory_Set
	if directory_scan(root_fd, &after) != .None || after != before {return}
	if !public_root_unchanged(root, device, inode) {return}

	entries, entries_err := make([]ps.Entry, result.count, a)
	if entries_err != nil {return}
	sessions, sessions_err := make([]Public_Session, result.count, a)
	if sessions_err != nil {
		delete(entries, a)
		return
	}
	copy(entries, out[:result.count])
	// Ownership of each visited session moves into the tree.
	for entry, k in entries {
		for &item in all {
			if item.id == entry.id {
				sessions[k] = item
				item = {}
				break
			}
		}
	}
	return {outcome = .Confirmed, truncated = result.truncated, entries = entries, sessions = sessions, allocator = a}
}
