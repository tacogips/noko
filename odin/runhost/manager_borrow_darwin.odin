#+build darwin
package runhost

// One synchronous read-only borrow of committed run evidence for the local
// manager ledger (docs/migration/noko-manager-messages.md). The existing owner
// lock is held from before the first read until the callback returns, so the
// head cannot move under the caller. Nothing is created, repaired, appended or
// cancelled. Review and window runs are explicitly unsupported.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "core:sys/posix"

MANAGER_NODE_BYTES :: st.KEY_BYTES

// Borrowed for the callback only.
Manager_Evidence :: struct {
	root_fd:       i32,
	device, inode: u64,
	run_id:        u64,
	revision:      u64,
	definition:    [32]u8,
	binding:       []u8,
	terminal:      bool,
	outstanding:   bool, // a dispatched attempt is still open
	digests:       [][32]u8, // committed prefix digest, indexed by revision
	nodes:         [][MANAGER_NODE_BYTES]u8, // committed node execution keys
}

Manager_Use :: #type proc(ctx: rawptr, evidence: ^Manager_Evidence)

Manager_Borrow :: enum u8 {Used, Missing, Unsupported, Unavailable}

@(private)
Manager_Digests :: struct {
	at: [rs.MAX_REVISION + 1][32]u8,
}

@(private)
manager_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	d := (^Manager_Digests)(ctx)
	if d != nil && revision < u64(len(d.at)) {d.at[revision] = digest}
}

manager_borrow :: proc(root: string, id: u64, use: Manager_Use, ctx: rawptr, a: mem.Allocator) -> Manager_Borrow {
	if id == 0 || use == nil {return .Unavailable}
	root_fd, device, inode, wreason := walk_root(root)
	if wreason != .None {return .Unavailable}
	defer close_fd(root_fd)
	// Acquisition could create owner.lock, so it must already exist.
	meta: posix.stat_t
	if posix.fstatat(posix.FD(root_fd), "owner.lock", &meta, {.SYMLINK_NOFOLLOW}) != .OK {return .Unavailable}
	owner: st.Owner
	token, ist := st.acquire(&owner, root_fd, device, inode)
	if ist.reason != .None {return .Unavailable}
	defer _ = st.close(&owner, token)

	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host_name := string(name[:])
	host, hr := open_named_dir(root_fd, host_name)
	if hr == .Missing {return .Missing}
	if hr != .None {return .Unavailable}
	defer close_fd(host)
	binding: [BINDING_BYTES]u8
	bfd, br := session_open_file(host, "binding", device, binding[:])
	if br != .None {return .Unavailable}
	defer close_fd(bfd)
	if binding_is_review(binding[:]) || binding_is_window(binding[:]) {return .Unsupported}
	bytes: [RECEIPT_BYTES]u8
	rfd, er := session_open_file(host, "receipt", device, bytes[:])
	if er != .None {return .Unavailable}
	defer close_fd(rfd)
	check := Session_Read_Check{root = root_fd, host = host, binding = bfd, receipt = rfd, device = device, root_path = root, host_name = host_name, binding_size = u64(len(binding)), receipt_size = u64(len(bytes)), binding_bytes = binding, receipt_bytes = bytes, pin_fd = -1}
	receipt, info, pair_reason := session_pair_verified(host, device, &check, id)
	if pair_reason != .None {return .Unavailable}
	defer session_check_release(&check)
	header := info.header
	value := check.value

	source, serr := make([]u8, fr.MAX_INPUT_BYTES, a)
	if serr != nil {return .Unavailable}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, a)
	}
	sn, sreason := read_private_file(host, "source", source, 0, device)
	if sreason != .None {return .Unavailable}
	if sha256(source[:sn]) != header.identity.definition {return .Unavailable}
	admitted, qplan, acode := admit_or_question(source[:sn], true, a, info.version)
	if len(acode) != 0 {return .Unavailable}
	defer admitted_release(&admitted)
	defer question_release(&qplan)
	if qplan != nil && info.version != .Legacy {return .Unavailable}
	pin: Maybe([32]u8)
	if check.has_pin {pin = check.pin_bytes}
	if check_admitted_pin(info, pin, &admitted) != .None {return .Unavailable}
	plan := qplan if qplan != nil else admitted_plan(&admitted)

	ws_a, aerr := new(rs.Workspace, a)
	if aerr != nil {return .Unavailable}
	defer {
		mem.zero_explicit(ws_a, size_of(rs.Workspace))
		free(ws_a, a)
	}
	ws_b, berr := new(rs.Workspace, a)
	if berr != nil {return .Unavailable}
	defer {
		mem.zero_explicit(ws_b, size_of(rs.Workspace))
		free(ws_b, a)
	}
	trace, terr := new(Result_Trace, a)
	if terr != nil {return .Unavailable}
	defer {
		mem.zero_explicit(trace, size_of(Result_Trace))
		free(trace, a)
	}
	trace.inner = {host_fd = host, device = device, identity = header.identity}
	derived: ^Derived_Seed
	defer if derived != nil {
		derived_seed_release(derived)
		free(derived, a)
	}
	seed: ^rs.Seed
	if value.kind == .Derived {
		allocated, derr := new(Derived_Seed, a)
		if derr != nil {return .Unavailable}
		derived = allocated
		if derived_seed_reconstruct(derived, root_fd, device, binding[:], check.manifest.bytes[:], plan) != .None {return .Unavailable}
		seed = &derived.seed
	}

	digests, gerr := new(Manager_Digests, a)
	if gerr != nil {return .Unavailable}
	defer free(digests, a)
	selected, summary, status := st.committed(root_fd, id, session_read_final_check, &check, manager_observe, digests)
	if status.reason != .None || !session_stream_matches(selected, summary, header, receipt) {return .Unavailable}
	head, replayed, rstatus := st.committed_replay(root_fd, header, plan, receipt.revision, receipt.chain, trace_reader, trace, ws_a, ws_b, session_read_final_check, &check, seed)
	if rstatus.reason != .None || head == nil || replayed.digest != receipt.chain {return .Unavailable}
	if receipt.revision == 0 || receipt.revision > rs.MAX_REVISION || digests.at[receipt.revision] != receipt.chain {return .Unavailable}

	nodes, nerr := make([dynamic][MANAGER_NODE_BYTES]u8, 0, len(head.receipts) + 1, a)
	if nerr != nil {return .Unavailable}
	defer delete(nodes)
	if head.wait.phase == .Pending || head.wait.phase == .Answered {
		append(&nodes, st.key_bytes(head.wait.park))
	}
	for r in head.receipts {
		if r.disposition == .Success || r.disposition == .Failure {
			append(&nodes, st.key_bytes(rs.Key{identity = header.identity, ticket = r.ticket, attempt = r.attempt}))
		}
	}
	outstanding := false
	for i in 0 ..< head.active_n {
		if head.active[i].phase == .Dispatched {outstanding = true}
	}
	if !session_read_final_check(&check) {return .Unavailable}
	evidence := Manager_Evidence{
		root_fd     = root_fd,
		device      = device,
		inode       = inode,
		run_id      = id,
		revision    = receipt.revision,
		definition  = header.identity.definition,
		binding     = binding[:],
		terminal    = receipt.terminal.cause != .None,
		outstanding = outstanding,
		digests     = digests.at[:int(receipt.revision) + 1],
		nodes       = nodes[:],
	}
	use(ctx, &evidence)
	return .Used
}
