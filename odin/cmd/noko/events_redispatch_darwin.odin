#+build darwin
package main

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import approot "../../approot"
import sch "../../eventschedules"
import evs "../../eventsserve"
import fp "../../flowplan"
import hookintake "../../hookintake"
import runhome "../../runhome"

@(private = "file")
RD_JOURNAL :: "redispatch.v1"
@(private = "file")
RD_CONFLICT :: "redispatch refused: retained request or current authority does not match"
@(private = "file")
RD_UNCERTAIN :: "redispatch outcome uncertain; this retry key cannot start another run"
@(private = "file")
RD_PUBLICATION :: "redispatch result confirmed; retry this request to recover its receipt"
@(private = "file")
RD_FLAGS :: posix.O_Flags{.RDWR, .APPEND, .CLOEXEC, .NONBLOCK, .NOFOLLOW, .NOCTTY}

ees_same_file :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

@(private = "file")
rd_same_snapshot :: proc(a, b: posix.stat_t) -> bool {
	return ees_same_file(a, b) && a.st_size == b.st_size && a.st_mtim == b.st_mtim &&
	       a.st_ctim == b.st_ctim && a.st_mode == b.st_mode && a.st_uid == b.st_uid &&
	       a.st_nlink == b.st_nlink
}

ees_file_stable :: proc(root: i32, name: cstring, fd: i32, expected: posix.stat_t) -> bool {
	named, opened: posix.stat_t
	return posix.fstat(posix.FD(fd), &opened) == .OK && sch.file_admitted(ees_meta(opened)) &&
	       posix.fstatat(posix.FD(root), name, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
	       rd_same_snapshot(expected, opened) && rd_same_snapshot(opened, named)
}

@(private = "file")
rd_read :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.read(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return false
		done += int(n)
	}
	return true
}

ees_file_eof :: proc(fd: i32) -> bool {
	byte: u8
	for {
		n := posix.read(posix.FD(fd), &byte, 1)
		if n < 0 && posix.errno() == .EINTR do continue
		return n == 0
	}
}

// Reads the configuration bytes with the same name and private metadata
// checks as the receipts and journal. The explicit close is part of success.
ees_read_stable_config :: proc(root, fd: i32, name: cstring, limit: int, allocator: mem.Allocator) -> ([]u8, bool) {
	if fd < 0 do return nil, false
	data: []u8
	ok := false
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) == .OK && st.st_size >= 0 && st.st_size <= posix.off_t(limit) &&
	   ees_file_stable(root, name, fd, st) {
		buf, err := make([]u8, int(st.st_size), allocator)
		if err == nil && rd_read(fd, buf) && ees_file_eof(fd) && ees_file_stable(root, name, fd, st) {
			data, ok = buf, true
		}
	}
	closed := posix.close(posix.FD(fd)) == .OK
	if !ok || !closed do return nil, false
	return data, true
}

@(private = "file")
rd_write :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return false
		done += int(n)
	}
	return true
}

@(private = "file")
rd_sync :: proc(fd: i32) -> bool {
	for posix.fsync(posix.FD(fd)) != .OK {
		if posix.errno() != .EINTR do return false
	}
	return true
}

@(private = "file")
Rd_Detail :: enum u8 { None, Started, Admission, Failed, Cancelled, Spawn_Refused, No_Agent_Journal }

// All members are byte-aligned and padding-free. Multi-byte values are
// big-endian byte arrays. The checksum covers every byte preceding it.
Rd_Frame :: struct {
	magic: [4]u8,
	phase: evs.Redispatch_Phase,
	access: evs.Agent_Access,
	detail: Rd_Detail,
	zero: u8,
	identity: [4][8]u8, // root then receipts: device and inode
	key, binding, request: evs.Digest,
	child: [evs.RECEIPT_ID_BYTES]u8,
	number: [8]u8,
	run_identity: [2][8]u8,
	line, checksum: evs.Digest,
}

@(private = "file")
RD_FRAME_BYTES :: size_of(Rd_Frame)
#assert(RD_FRAME_BYTES == 260)

@(private = "file")
Rd_Entry :: struct {
	frame: Rd_Frame,
	row: int, // -1 until a matching physical child was read
}

@(private = "file")
Rd_Journal :: struct {
	fd: i32,
	size, reserved: int,
	snapshot: posix.stat_t,
	identity: [4][8]u8,
	entries: map[evs.Digest]Rd_Entry,
}

@(private = "file")
rd_checksum :: proc(frame: ^Rd_Frame) -> evs.Digest {
	return evs.digest_bytes(([^]u8)(frame)[:offset_of(Rd_Frame, checksum)])
}

@(private = "file")
rd_frame_valid :: proc(frame: ^Rd_Frame, identity: [4][8]u8) -> bool {
	if frame.magic != {82, 68, 89, 1} || frame.zero != 0 || frame.identity != identity ||
	   frame.phase < .Bound || frame.phase > .Published || frame.detail > .No_Agent_Journal ||
	   frame.access < .None || frame.access > .Danger_Full_Access || frame.checksum != rd_checksum(frame) ||
	   frame.request != evs.redispatch_request(&frame.key, &frame.binding) ||
	   frame.child != evs.redispatch_id(&frame.request) {
		return false
	}
	if frame.phase == .Bound {
		return frame.number == {} && frame.run_identity == {} && frame.detail == .None && frame.line == {}
	}
	uses_agent := frame.access != .None
	if uses_agent != (frame.number != {}) || uses_agent != (frame.run_identity != {}) {
		return false
	}
	if frame.phase == .Issued {
		return frame.detail == .None && frame.line == {}
	}
	if frame.detail == .None {
		return false
	}
	switch frame.detail {
	case .None: return false
	case .Started: return true
	case .Admission, .Failed, .Cancelled: return !uses_agent
	case .Spawn_Refused, .No_Agent_Journal: return uses_agent
	}
	return false
}

@(private = "file")
rd_follows :: proc(previous, next: ^Rd_Frame) -> bool {
	if next.phase == .Bound || int(next.phase) != int(previous.phase) + 1 ||
	   next.binding != previous.binding || next.access != previous.access {
		return false
	}
	switch next.phase {
	case .Absent, .Bound: return false
	case .Issued: return true
	case .Confirmed: return next.number == previous.number && next.run_identity == previous.run_identity
	case .Published:
		return next.number == previous.number && next.run_identity == previous.run_identity &&
		       next.detail == previous.detail && next.line == previous.line
	}
	return false
}

@(private = "file")
rd_file_stable :: proc(journal: ^Rd_Journal, root: i32) -> bool {
	if journal.fd >= 0 {
		return ees_file_stable(root, RD_JOURNAL, journal.fd, journal.snapshot)
	}
	st: posix.stat_t
	return posix.fstatat(posix.FD(root), RD_JOURNAL, &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

@(private = "file")
rd_scan :: proc(journal: ^Rd_Journal, root: i32, log: ^Ees_Log, allocator: mem.Allocator) -> bool {
	journal.entries = make(map[evs.Digest]Rd_Entry, allocator)
	journal.fd = i32(posix.openat(posix.FD(root), RD_JOURNAL, RD_FLAGS, {}))
	if journal.fd < 0 {
		return posix.errno() == .ENOENT && !evs.has_lineage(log.receipts[:]) && rd_file_stable(journal, root)
	}
	st := &journal.snapshot
	if posix.fstat(posix.FD(journal.fd), st) != .OK || !rd_file_stable(journal, root) ||
	   st.st_size < 0 || st.st_size > evs.MAX_LOG_BYTES || st.st_size % RD_FRAME_BYTES != 0 {
		return false
	}
	journal.size = int(st.st_size)
	by_child := make(map[[evs.RECEIPT_ID_BYTES]u8]evs.Digest, allocator)
	defer delete(by_child)
	for _ in 0 ..< journal.size / RD_FRAME_BYTES {
		frame: Rd_Frame
		if !rd_read(journal.fd, ([^]u8)(&frame)[:RD_FRAME_BYTES]) || !rd_frame_valid(&frame, journal.identity) {
			return false
		}
		prior, exists := journal.entries[frame.key]
		if exists {
			if !rd_follows(&prior.frame, &frame) do return false
			journal.reserved -= RD_FRAME_BYTES
		} else {
			if frame.phase != .Bound || frame.child in by_child do return false
			if _, err := map_insert(&by_child, frame.child, frame.key); err != nil do return false
			journal.reserved += 3 * RD_FRAME_BYTES
		}
		if _, err := map_insert(&journal.entries, frame.key, Rd_Entry{frame, -1}); err != nil do return false
	}
	if !evs.log_fits(journal.size, journal.reserved) || !ees_file_eof(journal.fd) || !rd_file_stable(journal, root) {
		return false
	}
	for row, i in log.receipts {
		child: [evs.RECEIPT_ID_BYTES]u8
		found := false
		key: evs.Digest
		if len(row.receipt_id) == len(child) {
			copy(child[:], row.receipt_id)
			key, found = by_child[child]
		}
		if row.original_receipt_id == "" {
			if found do return false
			continue
		}
		if !found do return false
		entry := &journal.entries[key]
		request := evs.digest_text(entry.frame.request)
		if entry.row >= 0 || entry.frame.phase < .Confirmed || row.request_digest != string(request[:]) ||
		   entry.frame.line != row.line_digest {
			return false
		}
		entry.row = i
	}
	for _, entry in journal.entries {
		if entry.frame.phase == .Published && entry.row < 0 do return false
	}
	// A frame may have become visible before its writer got a successful sync.
	return rd_sync(journal.fd) && rd_sync(root) && rd_file_stable(journal, root)
}

@(private = "file")
rd_append :: proc(journal: ^Rd_Journal, root: i32, frame: ^Rd_Frame) -> bool {
	if !rd_file_stable(journal, root) || !evs.log_fits(journal.size, RD_FRAME_BYTES) do return false
	if journal.fd < 0 {
		journal.fd = i32(posix.openat(posix.FD(root), RD_JOURNAL, RD_FLAGS | {.CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
		if journal.fd < 0 || posix.fstat(posix.FD(journal.fd), &journal.snapshot) != .OK ||
		   !rd_file_stable(journal, root) || !rd_sync(journal.fd) || !rd_sync(root) {
			return false
		}
	}
	frame.checksum = rd_checksum(frame)
	if !rd_frame_valid(frame, journal.identity) ||
	   !rd_write(journal.fd, ([^]u8)(frame)[:RD_FRAME_BYTES]) {
		return false
	}
	when REDISPATCH_PROBE {
		cuts := [evs.Redispatch_Phase]string {
			.Absent = "",
			.Bound = "bound-written", .Issued = "issued-written",
			.Confirmed = "confirmed-written", .Published = "published-written",
		}
		_ = rd_probe(root, cuts[frame.phase])
	}
	if !rd_sync(journal.fd) do return false
	journal.size += RD_FRAME_BYTES
	st: posix.stat_t
	if posix.fstat(posix.FD(journal.fd), &st) != .OK || !ees_same_file(st, journal.snapshot) ||
	   st.st_size != posix.off_t(journal.size) {
		return false
	}
	journal.snapshot = st
	return rd_file_stable(journal, root)
}

@(private = "file")
rd_config_current :: proc(config: ^Ees_Config, guard: ^Ees_Guard) -> bool {
	check: Ees_Config
	reason := ees_load(&check, guard, stable = true)
	first, second: posix.stat_t
	same := reason == "" && check.root == config.root && check.directory == config.directory &&
	        check.config_digest == config.config_digest &&
	        posix.fstat(posix.FD(config.root_fd), &first) == .OK &&
	        posix.fstat(posix.FD(check.root_fd), &second) == .OK && ees_same_file(first, second)
	closed := check.root_fd < 0 || posix.close(posix.FD(check.root_fd)) == .OK
	return same && closed && guard.failures == 0
}

@(private = "file")
rd_configured_rule :: proc(config: ^Ees_Config, original: evs.Receipt) -> (rule: Ees_Rule, ok: bool) {
	sources, rules := 0, 0
	for source in config.sources {
		if source.id == original.source_id {
			if source.kind != "webhook" do return {}, false
			sources += 1
		}
	}
	for other in config.rules {
		if other.id == original.rule_id {
			if other.source != original.source_id || other.routine do return {}, false
			rule = other
			rules += 1
		}
	}
	return rule, sources == 1 && rules == 1
}

@(private = "file")
rd_definitions :: proc(config: ^Ees_Config, rule: Ees_Rule, out: ^evs.Writer) -> bool {
	doc := &config.doc
	for group in ([2]string{"sources", "rules"}) {
		arr := evs.member_of_kind(doc, 0, group, .Array) or_return
		wanted := rule.source if group == "sources" else rule.id
		found := false
		for next := doc.nodes[arr].first; next != 0; next = doc.nodes[next].sibling {
			id := evs.member_of_kind(doc, next, "id", .String) or_return
			if doc.nodes[id].text == wanted {
				evs.render(doc, next, out)
				found = true
				break
			}
		}
		if !found do return false
	}
	return !out.failed
}

@(private = "file")
rd_envelope :: proc(original: evs.Receipt, allocator: mem.Allocator) -> (payload: evs.Doc, envelope: evs.Envelope, ok: bool) {
	doc := evs.parse(transmute([]u8)original.envelope, allocator, evs.MAX_CONFIG_DEPTH, evs.MAX_RECEIPT_NODES) or_return
	e := evs.envelope_full(&doc) or_return
	if e.event_id != original.event_id ||
	   evs.admit_envelope(e, original.source_id, len(original.envelope)) != .Ok ||
	   ees_count_nodes(&doc, e.payload) > evs.MAX_RECEIPT_NODES - EES_ROW_NODES - evs.Lineage_Nodes {
		return {}, {}, false
	}
	canonical := evs.writer(allocator)
	evs.render_envelope(&doc, e, &canonical)
	return doc, e, !canonical.failed && string(canonical.bytes[:]) == original.envelope
}

@(private = "file")
rd_hash_number :: proc(ctx: ^sha2.Context_256, number: u64) {
	bytes := evs.u64be(number)
	evs.digest_field(ctx, string(bytes[:]))
}

@(private = "file")
rd_path_identity :: proc(ctx: ^sha2.Context_256, path: string, directory: bool, allocator: mem.Allocator) -> bool {
	evs.digest_field(ctx, path)
	name, err := strings.clone_to_cstring(path, allocator)
	if err != nil do return false
	flags := posix.O_Flags{.CLOEXEC, .NONBLOCK, .NOCTTY}
	if directory {
		flags += {.DIRECTORY}
	} else {
		flags += {.NOFOLLOW}
	}
	fd := i32(posix.open(name, flags, {}))
	if fd < 0 do return false
	st: posix.stat_t
	read := posix.fstat(posix.FD(fd), &st) == .OK
	closed := posix.close(posix.FD(fd)) == .OK
	if !read || !closed do return false
	rd_hash_number(ctx, u64(st.st_dev))
	rd_hash_number(ctx, u64(st.st_ino))
	if !directory {
		if !posix.S_ISREG(st.st_mode) || st.st_uid != posix.geteuid() || transmute(u16)st.st_mode & 0o022 != 0 ||
		   posix.access(name, {.X_OK}) != .OK {
			return false
		}
		rd_hash_number(ctx, u64(st.st_ctim.tv_sec))
		rd_hash_number(ctx, u64(st.st_ctim.tv_nsec))
	}
	return true
}

@(private = "file")
rd_binding :: proc(
	run: ^Ees_Run, frame: ^Rd_Frame, original: evs.Receipt, rule: Ees_Rule,
	prepared: ^Ees_Prepared, dispatch: Ees_Dispatch, allocator: mem.Allocator,
) -> (answer: evs.Digest, ok: bool) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	evs.digest_field(&ctx, "noko/redispatch/binding/v1")
	for each in ([5]string{run.config.root, original.source_id, original.event_id, rule.id, rule.workflow}) {
		evs.digest_field(&ctx, each)
	}
	for bytes in frame.identity {
		part := bytes
		evs.digest_field(&ctx, string(part[:]))
	}
	out := evs.writer(allocator)
	evs.render_receipt(&out, original)
	if out.failed do return {}, false
	evs.digest_field(&ctx, string(out.bytes[:]))
	clear(&out.bytes)
	if !rd_definitions(run.config, rule, &out) do return {}, false
	evs.digest_field(&ctx, string(out.bytes[:]))
	rd_hash_number(&ctx, u64(run.opts.scope))
	for id in prepared.root_ids do rd_hash_number(&ctx, id)
	evs.digest_field(&ctx, prepared.workflow.token)
	evs.digest_field(&ctx, string(prepared.workflow.bytes))
	summary := fp.summary(&prepared.workflow.plan) or_return
	evs.digest_field(&ctx, string(summary.revision[:]))
	evs.digest_field(&ctx, string(summary.instance[:]))
	rd_hash_number(&ctx, u64(len(prepared.pairs)))
	for pair in prepared.pairs {
		evs.digest_field(&ctx, pair.name)
		evs.digest_field(&ctx, pair.value)
	}
	rd_hash_number(&ctx, u64(dispatch.launch))
	rd_hash_number(&ctx, u64(frame.access))
	if dispatch.launch {
		agents := &run.agents
		grant := agents.grant
		if !rd_path_identity(&ctx, grant.executable, false, allocator) ||
		   !rd_path_identity(&ctx, grant.working_dir, true, allocator) ||
		   !rd_path_identity(&ctx, grant.home, true, allocator) ||
		   !rd_path_identity(&ctx, agents.home, true, allocator) {
			return {}, false
		}
		evs.digest_field(&ctx, grant.model)
		rd_hash_number(&ctx, u64(agents.limit))
		rd_hash_number(&ctx, u64(agents.max_steps))
		rd_hash_number(&ctx, agents.deadline_ms)
	}
	digest: evs.Digest
	sha2.final(&ctx, digest[:])
	return digest, true
}

@(private = "file")
rd_current :: proc(
	run: ^Ees_Run, log: ^Ees_Log, journal: ^Rd_Journal, frame: ^Rd_Frame,
	original: evs.Receipt, rule: Ees_Rule, doc: ^evs.Doc, envelope: evs.Envelope,
	guard: ^Ees_Guard,
) -> bool {
	root := run.config.root_fd
	if !ees_log_stable(log, root) || !rd_file_stable(journal, root) || !rd_config_current(run.config, guard) {
		return false
	}
	live: Ees_Prepared
	defer ees_workflow_release(&live.workflow)
	current := Ees_Run{config = run.config, opts = run.opts, mode = .Emit}
	allocator := ees_guard_allocator(guard)
	if _, status := ees_agents_prepare(&current.agents, current.opts, allocator); status != 0 {
		return false
	}
	d := ees_dispatch_prepare(&current, rule, doc, envelope, guard, &live, true)
	if d.detail != "" || d.stopped || d.held != .Ok || live.workflow.plan == nil ||
	   (d.access if d.launch else evs.Agent_Access.None) != frame.access {
		return false
	}
	binding, ok := rd_binding(&current, frame, original, rule, &live, d, allocator)
	return ok && binding == frame.binding && guard.failures == 0 && !hookintake.stop_requested() &&
	       ees_log_stable(log, root) && rd_file_stable(journal, root) && rd_config_current(run.config, guard)
}

@(private = "file")
rd_terminal :: proc(row: ^evs.Receipt, frame: ^Rd_Frame, session: string, digits: ^[runhome.MAX_NAME]u8) {
	row.outcome, row.agent_access = .Failed, .None
	switch frame.detail {
	case .None: row.detail = ""
	case .Started:
		row.outcome, row.agent_access = .Dispatched, frame.access
		row.detail = runhome.number_text(evs.read_u64be(frame.number), digits) if frame.number != {} else session
	case .Admission: row.detail = "workflow admission failed"
	case .Failed: row.detail = "workflow execution failed"
	case .Cancelled: row.detail = "workflow cancelled"
	case .Spawn_Refused: row.detail = "agent launch refused"
	case .No_Agent_Journal: row.detail = evs.UNRECORDED_AGENT
	}
}

@(private = "file")
rd_render :: proc(out: ^evs.Writer, row: evs.Receipt) -> bool {
	clear(&out.bytes)
	out.failed = false
	evs.render_receipt(out, row)
	return !out.failed
}

rd_room :: proc(log: ^Ees_Log, guard: ^Ees_Guard, row: evs.Receipt, frame: Rd_Frame, session: string) -> bool {
	probe := frame
	digits: [runhome.MAX_NAME]u8
	largest := 0
	line := evs.writer(ees_guard_allocator(guard))
	for i in int(Rd_Detail.Started) ..= int(Rd_Detail.No_Agent_Journal) {
		probe.detail = Rd_Detail(i)
		if probe.access != .None do probe.number = evs.u64be(max(u64))
		terminal := row
		rd_terminal(&terminal, &probe, session, &digits)
		if !rd_render(&line, terminal) do return false
		parsed, ok := evs.parse_receipt(line.bytes[:], ees_guard_allocator(guard))
		if !ok do return false
		readable := parsed.envelope == row.envelope && parsed.original_receipt_id == row.original_receipt_id &&
		            parsed.request_digest == row.request_digest && parsed.detail == terminal.detail
		evs.receipt_destroy(&parsed, ees_guard_allocator(guard))
		if !readable do return false
		if len(line.bytes) > largest {
			largest = len(line.bytes)
			if ees_log_room(log, guard, terminal) != .Ok do return false
		}
	}
	return guard.failures == 0
}

@(private = "file")
Rd_Result :: struct {
	item: Ees_Item,
	reason: string,
	committed: bool,
}

// These selectors exist only in the isolated verification executables.
REDISPATCH_PROBE :: #config(NOKO_REDISPATCH_PROBE, false)
REDISPATCH_HOST_MUTANT :: #config(NOKO_REDISPATCH_HOST_MUTANT, "")
#assert(REDISPATCH_HOST_MUTANT == "" || (REDISPATCH_PROBE &&
        (REDISPATCH_HOST_MUTANT == "skip_scope" || REDISPATCH_HOST_MUTANT == "double_start")))

@(private = "file")
rd_probe :: proc(root: i32, point: string, rule := "") -> bool {
	when REDISPATCH_PROBE {
		if rule != "" {
			fd := i32(posix.openat(posix.FD(root), "redispatch.starts",
				{.WRONLY, .APPEND, .CREAT, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
			if fd < 0 do return false
			row: [256]u8
			if len(rule) >= len(row) {
				_ = posix.close(posix.FD(fd))
				return false
			}
			copy(row[:], rule)
			row[len(rule)] = '\n'
			written := rd_write(fd, row[:len(rule) + 1]) && rd_sync(fd)
			closed := posix.close(posix.FD(fd)) == .OK
			if !written || !closed do return false
		}
		if ees_env("NOKO_REDISPATCH_TEST_CUT") == point do posix._exit(86)
	}
	return true
}

@(private = "file")
rd_run_identity :: proc(path: string) -> (identity: [2][8]u8, ok: bool) {
	fd, found := ees_open_directory(path)
	if found != .Ok do return {}, false
	st: posix.stat_t
	admitted := posix.fstat(posix.FD(fd), &st) == .OK && sch.root_admitted(ees_meta(st))
	closed := posix.close(posix.FD(fd)) == .OK
	if !admitted || !closed do return {}, false
	return {evs.u64be(u64(st.st_dev)), evs.u64be(u64(st.st_ino))}, true
}

@(private = "file")
rd_issue :: proc(
	run: ^Ees_Run, log: ^Ees_Log, journal: ^Rd_Journal, frame: ^Rd_Frame, dispatch: Ees_Dispatch,
	original: evs.Receipt, rule: Ees_Rule, doc: ^evs.Doc, envelope: evs.Envelope,
	prepared: ^Ees_Prepared, session: string, guard: ^Ees_Guard,
) -> Rd_Detail {
	root := run.config.root_fd
	agents := &run.agents
	request := dispatch.request
	slot := -1
	path: [approot.MAX_PATH]u8
	if dispatch.launch {
		slot = ees_agents_free(agents)
		if slot < 0 do return .None
		number, failure := runhome.reserve(agents.home)
		if failure.reason != .None || number == 0 do return .None
		store, named := runhome.root(agents.home, number, path[:])
		if !named do return .None
		identity, identified := rd_run_identity(store)
		if !identified do return .None
		frame.run_identity = identity
		frame.number = evs.u64be(number)
		request.store, request.run_id = store, number
		_ = rd_probe(root, "reserved")
	}
	current := rd_current(run, log, journal, frame, original, rule, doc, envelope, guard)
	if !evs.redispatch_may_issue(frame.phase, true, current, hookintake.stop_requested()) do return .None
	frame.phase = .Issued
	if !rd_append(journal, root, frame) ||
	   !rd_current(run, log, journal, frame, original, rule, doc, envelope, guard) {
		return .None
	}
	if !rd_probe(root, "before-start") do return .None
	if dispatch.launch {
		before, admitted := rd_run_identity(request.store)
		if !admitted || before != frame.run_identity do return .None
		if !rd_probe(root, "start", rule.id) do return .None
		if !ees_agents_spawn(agents, slot, root, request, ees_guard_allocator(guard)) do return .Spawn_Refused
		outcome := ees_agents_confirm(agents, slot)
		after, retained := rd_run_identity(request.store)
		if !retained || after != frame.run_identity do return .None
		#partial switch outcome {
		case .Confirmed: return .Started
		case .Absent: return .No_Agent_Journal
		case: return .None
		}
	}
	if !rd_probe(root, "start", rule.id) do return .None
	result := ees_dispatch_local(prepared, session)
	when REDISPATCH_HOST_MUTANT == "double_start" {
		if !rd_probe(root, "start", rule.id) do return .None
		_ = ees_dispatch_local(prepared, session)
	}
	if result.outcome == .Dispatched do return .Started
	switch result.detail {
	case "workflow execution failed": return .Failed
	case "workflow cancelled": return .Cancelled
	case: return .Admission
	}
}

@(private = "file")
rd_settle :: proc(
	run: ^Ees_Run, log: ^Ees_Log, journal: ^Rd_Journal, frame: ^Rd_Frame,
	row: evs.Receipt, prior_row: int, fresh: bool, guard: ^Ees_Guard,
) -> Rd_Result {
	root := run.config.root_fd
	if !ees_log_stable(log, root) || !rd_file_stable(journal, root) do return {reason = RD_PUBLICATION}
	if prior_row >= 0 {
		if log.receipts[prior_row].line_digest != frame.line || !ees_log_sync(log) do return {reason = RD_PUBLICATION}
	} else {
		if frame.phase == .Published || ees_log_line(log, guard, row) != .Ok do return {reason = RD_PUBLICATION}
		start := 1 if log.needs_lf else 0
		if evs.digest_bytes(log.line.bytes[start:len(log.line.bytes) - 1]) != frame.line ||
		   ees_log_write(log) != .Ok || !ees_log_refresh(log, root) {
			return {reason = RD_PUBLICATION}
		}
	}
	if !rd_config_current(run.config, guard) || !ees_log_stable(log, root) || !rd_file_stable(journal, root) {
		return {reason = RD_PUBLICATION}
	}
	if frame.phase != .Published {
		if !rd_probe(root, "receipt-synced") do return {reason = RD_PUBLICATION}
		frame.phase = .Published
		if !rd_append(journal, root, frame) do return {reason = RD_PUBLICATION}
	}
	_ = rd_probe(root, "published")
	return {item = {row, !fresh}, committed = true}
}

@(private = "file")
rd_locked :: proc(run: ^Ees_Run, log: ^Ees_Log, journal: ^Rd_Journal, guard: ^Ees_Guard) -> Rd_Result {
	refused := Rd_Result{reason = RD_CONFLICT}
	if !rd_config_current(run.config, guard) do return refused
	index, selected := evs.select_original(log.receipts[:], run.opts.redispatch, run.opts.source)
	if selected != .Eligible do return refused
	original := log.receipts[index]
	rule, configured := rd_configured_rule(run.config, original)
	if !configured do return refused
	allocator := ees_guard_allocator(guard)
	doc, envelope, admitted := rd_envelope(original, allocator)
	if !admitted do return refused
	reason, status := ees_agents_prepare(&run.agents, run.opts, allocator)
	if status != 0 || reason != "" || guard.failures != 0 do return refused
	prepared: Ees_Prepared
	defer ees_workflow_release(&prepared.workflow)
	d := ees_dispatch_prepare(run, rule, &doc, envelope, guard, &prepared, true)
	if d.detail != "" || d.stopped || d.held != .Ok || prepared.workflow.plan == nil do return refused

	frame := Rd_Frame{magic = {82, 68, 89, 1}, identity = journal.identity, access = .None}
	if d.launch do frame.access = d.access
	frame.key = evs.digest_fields({"noko/redispatch/key/v1", run.opts.retry_key})
	binding, bound := rd_binding(run, &frame, original, rule, &prepared, d, allocator)
	if !bound || guard.failures != 0 do return refused
	frame.binding = binding
	frame.request = evs.redispatch_request(&frame.key, &frame.binding)
	frame.child = evs.redispatch_id(&frame.request)
	prior, exists := journal.entries[frame.key]
	phase := prior.frame.phase if exists else evs.Redispatch_Phase.Absent
	if exists && prior.frame.binding != binding do return refused
	if !exists {
		for existing in log.receipts {
			if existing.receipt_id == string(frame.child[:]) do return refused
		}
		for _, entry in journal.entries {
			if entry.frame.child == frame.child do return refused
		}
	}

	child_id, id_error := strings.clone(string(frame.child[:]), allocator)
	if id_error != nil do return refused
	request_text := evs.digest_text(frame.request)
	request_id, request_error := strings.clone(string(request_text[:]), allocator)
	if request_error != nil do return refused
	row := original
	row.receipt_id, row.original_receipt_id, row.request_digest = child_id, original.receipt_id, request_id
	session := ees_local_session(row.receipt_id, allocator)
	if session == "" || guard.failures != 0 do return refused
	root := run.config.root_fd
	digits: [runhome.MAX_NAME]u8
	terminal := evs.writer(allocator)
	switch evs.redispatch_decide(phase, true, true, evs.log_fits(journal.size, journal.reserved + 4 * RD_FRAME_BYTES)) {
	case .Deny: return refused
	case .Uncertain: return {reason = RD_UNCERTAIN}
	case .Return, .Recover:
		frame = prior.frame
		rd_terminal(&row, &frame, session, &digits)
		if !rd_render(&terminal, row) || evs.digest_bytes(terminal.bytes[:]) != frame.line ||
		   !rd_current(run, log, journal, &frame, original, rule, &doc, envelope, guard) {
			return refused
		}
		// Keep numeric session text after this frame returns.
		detail, err := strings.clone(row.detail, allocator)
		if err != nil || guard.failures != 0 do return refused
		row.detail = detail
		return rd_settle(run, log, journal, &frame, row, prior.row, false, guard)
	case .Bind:
		if !rd_room(log, guard, row, frame, session) do return {reason = "redispatch receipt does not fit"}
		if reserve(&terminal.bytes, cap(log.line.bytes)) != nil ||
		   !rd_current(run, log, journal, &frame, original, rule, &doc, envelope, guard) {
			return refused
		}
	}
	// Preserve room for the result's longest possible session number even
	// when an allocation would otherwise fail after the execution boundary.
	detail_storage, detail_error := make([]u8, evs.MAX_DETAIL_BYTES, allocator)
	if detail_error != nil do return refused
	_ = rd_probe(root, "before-bound")
	frame.phase = .Bound
	if !rd_append(journal, root, &frame) do return {reason = RD_UNCERTAIN}
	_ = rd_probe(root, "bound")

	detail := rd_issue(run, log, journal, &frame, d, original, rule, &doc, envelope, &prepared, session, guard)
	if detail == .None do return {reason = RD_UNCERTAIN}
	_ = rd_probe(root, "after-start")
	frame.phase, frame.detail = .Confirmed, detail
	rd_terminal(&row, &frame, session, &digits)
	copied := copy(detail_storage, row.detail)
	if copied != len(row.detail) do return {reason = RD_UNCERTAIN}
	row.detail = string(detail_storage[:copied])
	if !rd_render(&terminal, row) do return {reason = RD_UNCERTAIN}
	frame.line = evs.digest_bytes(terminal.bytes[:])
	if !rd_append(journal, root, &frame) do return {reason = RD_UNCERTAIN}
	_ = rd_probe(root, "confirmed")
	if !rd_current(run, log, journal, &frame, original, rule, &doc, envelope, guard) do return {reason = RD_PUBLICATION}
	return rd_settle(run, log, journal, &frame, row, -1, true, guard)
}

ees_redispatch :: proc(opts: evs.Options, parent: mem.Allocator) -> int {
	guard: Ees_Guard
	allocator := ees_guard_init(&guard, parent)
	posix.signal(.SIGINT, ees_on_signal)
	posix.signal(.SIGTERM, ees_on_signal)
	config: Ees_Config
	located := ees_locate(&config, allocator, stable = true)
	if !located || guard.failures != 0 do return ees_fail(.Emit, RD_CONFLICT)
	root, found := ees_open_directory(config.root)
	if found != .Ok do return ees_fail(.Emit, RD_CONFLICT)
	config.root_fd = root
	run := Ees_Run{config = &config, opts = opts, mode = .Emit}
	log := Ees_Log{fd = -1}
	faults: Ees_Faults // lifetime: the command owns the injected log operations
	when REDISPATCH_PROBE {
		switch ees_env("NOKO_REDISPATCH_TEST_APPEND") {
		case "sync":
			faults = {fail_append = 1, sync = true}
		case "short":
			faults = {fail_append = 1, short = 24, error = .EIO}
		case "torn":
			faults = {fail_append = 1, short = 24, error = .EIO, truncate = true}
		}
	}
	if faults.fail_append != 0 do log.fault = &faults
	journal := Rd_Journal{fd = -1}
	result := Rd_Result{reason = RD_CONFLICT}
	st: posix.stat_t
	if posix.fstat(posix.FD(root), &st) == .OK && sch.root_admitted(ees_meta(st)) &&
	   ees_log_open(&log, root, true, .Emit, nil, &guard, existing_only = true) == .Ok {
		journal.identity = {evs.u64be(u64(st.st_dev)), evs.u64be(u64(st.st_ino)),
		                    evs.u64be(u64(log.snapshot.st_dev)), evs.u64be(u64(log.snapshot.st_ino))}
		// Load configuration anew under the lock. The named root must still
		// be the exact directory opened before the lock.
		live: Ees_Config
		load_reason := ees_load(&live, &guard, stable = true)
		held: posix.stat_t
		same := load_reason == "" && live.root == config.root &&
		        posix.fstat(posix.FD(live.root_fd), &held) == .OK && ees_same_file(st, held)
		closed := live.root_fd < 0 || posix.close(posix.FD(live.root_fd)) == .OK
		if same && closed {
			live.root_fd = root
			run.config = &live
			if rd_scan(&journal, root, &log, allocator) && guard.failures == 0 {
				result = rd_locked(&run, &log, &journal, &guard)
			}
			run.config = &config
		}
	}
	journal_closed := journal.fd < 0 || posix.close(posix.FD(journal.fd)) == .OK
	log_closed := ees_log_close(&log)
	root_closed := posix.close(posix.FD(root)) == .OK
	ees_agents_finish(&run.agents, false)
	if !journal_closed || !log_closed || !root_closed {
		return ees_fail(.Emit, "redispatch result committed; closing storage failed" if result.committed else result.reason)
	}
	if result.reason != "" {
		return ees_fail(.Emit, result.reason, 130 if hookintake.stop_requested() else 1)
	}
	out := evs.writer(allocator)
	ees_render_items(&out, {result.item}, opts.output == "jsonl")
	if opts.output != "jsonl" do evs.put(&out, "\n")
	if out.failed || !ees_write(.Out, string(out.bytes[:])) {
		return ees_fail(.Emit, "redispatch result committed; writing the result failed")
	}
	return 130 if hookintake.stop_requested() else 0
}
