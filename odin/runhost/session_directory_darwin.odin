#+build darwin
package runhost

// The confirmed session directory of one private store. The CLI list and
// latest commands and the loopback workflowSessions query share this one read.
// Every run candidate is confirmed exactly as session status confirms it, its
// frozen source is admitted again and only then is its workflow id read. Any
// unsafe, stale or unsupported candidate fails the whole request. Nothing is
// written, repaired, synced, locked, launched or indexed.
// See docs/migration/noko-session-directory.md.

import fpl "../flowplan"
import fr "../flowrun"
import ps "../publicsessions"
import rs "../runstate"
import st "../runstore"
import sd "../sessiondirectory"
import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:sys/posix"

SESSION_DIRECTORY_MAX_ENTRIES :: 4096

// Private synchronous fault seam. False ends the read as an IO failure would.
@(private)
Directory_Point :: enum u8 {
	Candidate, // before one candidate is confirmed
	Before_Release, // after every candidate, before the final revalidation
}

@(private)
Directory_Hook :: #type proc(ctx: rawptr, point: Directory_Point, run_id: u64) -> bool

// Candidate ids in ascending order. Bit 1 is the run directory, bit 2 the h-
// directory. Names only locate candidates.
@(private)
Directory_Set :: struct {
	count: int,
	ids:   [sd.MAX_ROWS]u64,
	seen:  [sd.MAX_ROWS]u8,
}

@(private)
Directory_Check :: struct {
	read:        Session_Read_Check,
	source:      i32,
	source_size: u64,
	source_buf:  []u8, // borrowed scratch
	definition:  [32]u8,
}

// Returns an inline owned page, or a zero page and the reason. The request is
// borrowed for the call and all temporary storage is released before return.
session_directory :: proc(root: string, request: sd.Request, a: mem.Allocator) -> (page: sd.Page, reason: sd.Reason) {
	return session_directory_observed(root, request, a, nil, nil)
}

@(private)
session_directory_observed :: proc(
	root: string, request: sd.Request, a: mem.Allocator, hook: Directory_Hook, hook_ctx: rawptr,
) -> (page: sd.Page, reason: sd.Reason) {
	if !sd.request_ok(request) {return {}, .Invalid}
	root_fd, device, inode, wreason := walk_root(root)
	if wreason != .None {return {}, .Unavailable}
	defer close_fd(root_fd)
	if !st.descriptor_is_local(root_fd) {return {}, .Unavailable}

	before: Directory_Set
	if r := directory_scan(root_fd, &before); r != .None {return {}, r}

	rows, rows_err := make([]sd.Row, sd.MAX_ROWS, a)
	if rows_err != nil {return {}, .Unavailable}
	defer {
		mem.zero_explicit(raw_data(rows), len(rows) * size_of(sd.Row))
		delete(rows, a)
	}
	source, source_err := make([]u8, fr.MAX_INPUT_BYTES, a)
	if source_err != nil {return {}, .Unavailable}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, a)
	}

	scan := sd.Scan{rows = rows}
	for i in 0 ..< before.count {
		row: sd.Row
		if (hook != nil && !hook(hook_ctx, .Candidate, before.ids[i])) ||
		   !directory_confirm(root_fd, device, root, before.ids[i], source, a, &row) {
			sd.scan_reject(&scan)
			break
		}
		sd.scan_confirm(&scan, row)
	}
	if !scan.failed && hook != nil && !hook(hook_ctx, .Before_Release, 0) {sd.scan_reject(&scan)}

	// The same root and the same membership, or nothing is released.
	after: Directory_Set
	if r := directory_scan(root_fd, &after); r != .None {return {}, r}
	if after != before {sd.scan_reject(&scan)}
	again, again_device, again_inode, again_reason := walk_root(root)
	if again_reason != .None {return {}, .Unavailable}
	close_fd(again)
	if again_device != device || again_inode != inode {sd.scan_reject(&scan)}

	return sd.scan_select(&scan, request)
}

// Exactly 16 lowercase hex digits naming a nonzero id.
@(private)
directory_hex :: proc(text: string) -> (id: u64, ok: bool) {
	if len(text) != 16 {return 0, false}
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '0' ..= '9':
			id = id << 4 | u64(c - '0')
		case 'a' ..= 'f':
			id = id << 4 | u64(c - 'a' + 10)
		case:
			return 0, false
		}
	}
	return id, id != 0
}

// Kind 0 is an unrelated entry. A reserved shape with a bad spelling is not ok.
@(private)
directory_entry :: proc(leaf: string) -> (id: u64, kind: u8, ok: bool) {
	if len(leaf) >= 2 && leaf[:2] == "h-" {
		id, ok = directory_hex(leaf[2:])
		return id, 2, ok
	}
	if len(leaf) != 16 {return 0, 0, true}
	for i in 0 ..< len(leaf) {
		switch leaf[i] {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return 0, 0, true
		}
	}
	id, ok = directory_hex(leaf)
	return id, 1, ok
}

@(private)
directory_add :: proc(set: ^Directory_Set, id: u64, kind: u8) -> sd.Reason {
	at := 0
	for at < set.count && set.ids[at] < id {at += 1}
	if at == set.count || set.ids[at] != id {
		if set.count == sd.MAX_ROWS {return .Capacity}
		for k := set.count; k > at; k -= 1 {
			set.ids[k], set.seen[k] = set.ids[k - 1], set.seen[k - 1]
		}
		set.ids[at], set.seen[at] = id, 0
		set.count += 1
	}
	if set.seen[at] & kind != 0 {return .Unavailable}
	set.seen[at] |= kind
	return .None
}

// Bounded enumeration through a fresh descriptor of the pinned root.
@(private)
directory_scan :: proc(root_fd: i32, set: ^Directory_Set) -> sd.Reason {
	set^ = {}
	fd := sys_openat(posix.FD(root_fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return .Unavailable}
	note_scan(i32(fd))
	dir := posix.fdopendir(fd)
	if dir == nil {
		posix.close(fd)
		return .Unavailable
	}
	defer {
		_ = posix.closedir(dir)
	}
	entries := 0
	for {
		rh_errno()^ = 0
		item := posix.readdir(dir)
		if item == nil {
			if rh_errno()^ != 0 {return .Unavailable}
			break
		}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		entries += 1
		if entries > SESSION_DIRECTORY_MAX_ENTRIES {return .Capacity}
		id, kind, ok := directory_entry(leaf)
		if !ok {return .Unavailable}
		if kind == 0 {continue}
		if r := directory_add(set, id, kind); r != .None {return r}
	}
	for i in 0 ..< set.count {
		if set.seen[i] != 3 {return .Unavailable}
	}
	return .None
}

// The terminal cause of the confirmed head. An unknown value is refused.
@(private)
directory_status :: proc(cause: rs.Cause) -> (sd.Status, bool) {
	switch cause {
	case .None:
		return .Nonterminal, true
	case .Succeeded:
		return .Completed, true
	case .Cancelled:
		return .Cancelled, true
	case .Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory:
		return .Failed, true
	}
	return .Nonterminal, false
}

@(private)
directory_source_unchanged :: proc(c: ^Directory_Check) -> bool {
	n, reason := read_private_file(c.read.host, "source", c.source_buf, 0, c.read.device)
	return reason == .None && u64(n) == c.source_size && sha256(c.source_buf[:n]) == c.definition &&
		file_binding_size_ok(c.read.host, "source", c.source, c.read.device, c.source_size)
}

@(private)
directory_final_check :: proc "contextless" (ctx: rawptr) -> bool {
	context = runtime.default_context()
	c := (^Directory_Check)(ctx)
	if c == nil {return false}
	return session_read_final_check(&c.read) && directory_source_unchanged(c)
}

// An older question source has no typed plan. Its admitted bytes name the id.
@(private)
directory_question_id :: proc(source: []u8, a: mem.Allocator, row: ^sd.Row) -> bool {
	head: struct {
		id: string `json:"id"`,
	}
	if err := json.unmarshal(source, &head, .JSON, a); err != nil {
		delete(head.id, a)
		return false
	}
	defer delete(head.id, a)
	return sd.row_set_workflow(row, head.id)
}

// The reopen admission of the stored source, then the id of the admitted plan.
@(private)
directory_workflow :: proc(source: []u8, info: Binding_Info, pin: Maybe([32]u8), a: mem.Allocator, row: ^sd.Row) -> bool {
	ad, qplan, code := admit_or_question(source, true, a, info.version, info.header.commands)
	if len(code) != 0 {return false}
	defer {
		admitted_release(&ad)
		question_release(&qplan)
	}
	if qplan != nil {
		_, pinned := pin.?
		return info.version == .Legacy && !pinned && directory_question_id(source, a, row)
	}
	if info.version == .Plan_1 && info.header.limit > ad.max_issues {return false}
	if check_admitted_pin(info, pin, &ad) != .None {return false}
	summary, ok := fpl.summary(&ad.handle)
	return ok && sd.row_set_workflow(row, summary.id)
}

// One confirmed candidate against the pinned root. The row is written only
// when the whole confirmation holds.
@(private)
directory_confirm :: proc(
	root_fd: i32, device: u64, root: string, id: u64, source: []u8, a: mem.Allocator, out: ^sd.Row,
) -> bool {
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host_name := string(name[:])
	host, hr := open_named_dir(root_fd, host_name)
	if hr != .None {return false}
	defer close_fd(host)
	binding: [BINDING_BYTES]u8
	bfd, br := session_open_file(host, "binding", device, binding[:])
	if br != .None {return false}
	defer close_fd(bfd)
	bytes: [RECEIPT_BYTES]u8
	rfd, er := session_open_file(host, "receipt", device, bytes[:])
	if er != .None {return false}
	defer close_fd(rfd)
	check := Directory_Check {
		read = {
			root = root_fd, host = host, binding = bfd, receipt = rfd, device = device, root_path = root,
			host_name = host_name, binding_size = u64(len(binding)), receipt_size = u64(len(bytes)),
			binding_bytes = binding, receipt_bytes = bytes, pin_fd = -1,
		},
		source = -1,
		source_buf = source,
	}
	receipt, info, pair_reason := session_pair_verified(host, device, &check.read, id)
	if pair_reason != .None {return false}
	defer session_check_release(&check.read)

	n, sr := read_private_file(host, "source", source, 0, device)
	if sr != .None || n == 0 {return false}
	sfd, sfr := session_open_file(host, "source", device, source[:n])
	if sfr != .None {return false}
	defer close_fd(sfd)
	check.source, check.source_size = sfd, u64(n)
	check.definition = info.header.identity.definition
	if sha256(source[:n]) != check.definition {return false}

	pin: Maybe([32]u8)
	if check.read.has_pin {pin = check.read.pin_bytes}
	row: sd.Row
	if !directory_workflow(source[:n], info, pin, a, &row) {return false}

	selected, summary, status := st.committed(root_fd, id, directory_final_check, &check)
	if status.reason != .None {return false}
	if !session_stream_matches(selected, summary, info.header, receipt) {return false}
	mapped, known := directory_status(receipt.terminal.cause)
	if !known {return false}
	row.run_id, row.status, row.boot, row.start_ms = id, mapped, info.boot, info.header.start_ms
	out^ = row
	return true
}

// The public list over the same candidate scan, confirmation and final
// revalidation as session_directory. Statuses follow the public lifecycle.
session_public_list :: proc(root: string, request: ps.List_Request, a: mem.Allocator) -> (page: ps.Page, ok: bool) {
	if !ps.request_ok(request) {return {}, false}
	root_fd, device, inode, wreason := walk_root(root)
	if wreason != .None {return {}, false}
	defer close_fd(root_fd)
	if !st.descriptor_is_local(root_fd) {return {}, false}
	before: Directory_Set
	if directory_scan(root_fd, &before) != .None {return {}, false}

	rows, rows_err := make([]ps.Row, sd.MAX_ROWS, a)
	if rows_err != nil {return {}, false}
	defer {
		mem.zero_explicit(raw_data(rows), len(rows) * size_of(ps.Row))
		delete(rows, a)
	}
	source, source_err := make([]u8, fr.MAX_INPUT_BYTES, a)
	if source_err != nil {return {}, false}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, a)
	}
	for i in 0 ..< before.count {
		item: Public_Session
		if !public_confirm(root_fd, device, root, before.ids[i], source, a, &item) {return {}, false}
		status, known := ps.lifecycle_status({item.cause, item.revision, item.wait_pending})
		row := ps.Row{run_id = item.id, start_ms = item.start_ms, boot = item.boot, status = status}
		named := ps.row_set_workflow(&row, item.workflow_id)
		public_session_release(&item)
		if !known || !named {return {}, false}
		rows[i] = row
	}
	after: Directory_Set
	if directory_scan(root_fd, &after) != .None || after != before {return {}, false}
	if !public_root_unchanged(root, device, inode) {return {}, false}
	return ps.select(rows[:before.count], request)
}
