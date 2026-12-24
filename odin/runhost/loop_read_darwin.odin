#+build darwin
package runhost

// Read-only access to committed local review runs for the loop views. See
// docs/migration/noko-graphql-loop-evidence.md. One shared nonblocking lock on
// the permanent owner.lock is held from open to close. Every demanded run is
// read, replayed and read again. loop_reader_confirm repeats the whole checked
// read for each demanded run before anything may be published. Nothing here
// acquires a writer, claims, repairs, resumes, syncs or writes. Any failure
// latches the reader.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "base:runtime"
import "core:mem"
import "core:sys/posix"

LOOP_MAX_RUNS :: 8
LOOP_MAX_ROWS :: 128

// Typed causes. Invalid_Receipt covers only malformed receipt bytes or invalid
// intrinsic receipt fields.
Loop_Reason :: enum u8 {
	None,
	Unavailable,
	Busy,
	Invalid_Receipt,
	Stale,
	Mismatch,
	Corrupt,
	Limit,
	Ownership_Lost,
	// Only a findings read separates an absent blob from a corrupt one.
	Missing_Evidence,
}

// One validated finding set of a demanded run.
Loop_Finding_Group :: st.Review_Finding_Group
#assert(st.REVIEW_FINDING_GROUPS == LOOP_MAX_ROWS)

// One closed role receipt of the replayed journal, in closure order.
Loop_Row :: struct {
	role:         fr.Review_Role,
	step, serial: u32,
	disposition:  rs.Disposition,
	verdict:      fr.Review_Verdict,
}

// Committed facts only. No prompt, path, reply or finding text.
Loop_Facts :: struct {
	run_id, revision:      u64,
	definition:            [32]u8,
	steps:                 [4]u32,
	verifier:              [32]u8,
	max_visits, max_equal: u32,
	cause:                 rs.Cause,
	accepted:              bool,
	rows:                  [LOOP_MAX_ROWS]Loop_Row,
	n:                     int,
}

@(private = "file")
Loop_File :: enum u8 {Receipt, Binding, Header, Source, Journal}

@(private = "file")
Loop_Pin :: struct {
	fd:          i32,
	inode, size: u64,
	times:       Pin_Times,
	digest:      [32]u8,
}

@(private = "file")
Loop_Side :: struct {
	id, revision:          u64,
	definition:            [32]u8,
	host, run:             i32,
	host_inode, run_inode: u64,
	pins:                  [Loop_File]Loop_Pin,
	facts:                 Loop_Facts,
	findings:              ^st.Review_Finding_Collector, // only on demand
}

Loop_Reader :: struct {
	allocator:               runtime.Allocator,
	root:                    string, // borrowed for the reader lifetime
	root_fd, lock_fd:        i32,
	device:                  u64,
	root_inode, lock_inode:  u64,
	a, b:                    ^rs.Review_Workspace,
	sides:                   [LOOP_MAX_RUNS]Loop_Side,
	n:                       int,
	failed:                  bool,
	file_reads:              int, // private files read at this boundary
}

// Open the shared read interval. The root must stay valid until close.
loop_reader_open :: proc(root: string, allocator: runtime.Allocator) -> (reader: ^Loop_Reader, reason: Loop_Reason) {
	if !root_spelling_ok(root) {return nil, .Unavailable}
	r, err := new(Loop_Reader, allocator)
	if err != nil {return nil, .Limit}
	r.allocator, r.root, r.root_fd, r.lock_fd = allocator, root, -1, -1
	for &side in r.sides {
		side.host, side.run = -1, -1
		for &pin in side.pins {pin.fd = -1}
	}
	keep := false
	defer if !keep {_ = loop_reader_close(r)}
	root_fd, device, inode, root_reason := walk_root(root)
	if root_reason != .None {return nil, .Unavailable}
	r.root_fd, r.device, r.root_inode = root_fd, device, inode
	lock_fd, lock_inode, lock_reason := diff_lock_open(root_fd, device)
	if lock_reason != .None {return nil, .Busy if lock_reason == .Busy else .Unavailable}
	r.lock_fd, r.lock_inode = lock_fd, lock_inode
	if !loop_owned(r) {return nil, .Ownership_Lost}
	r.a, err = new(rs.Review_Workspace, allocator)
	if err != nil {return nil, .Limit}
	r.b, err = new(rs.Review_Workspace, allocator)
	if err != nil {return nil, .Limit}
	keep = true
	return r, .None
}

// Release every pin, the lock and the workspaces. False when a close failed.
loop_reader_close :: proc(r: ^Loop_Reader) -> bool {
	if r == nil {return false}
	ok := true
	shut :: proc(fd: i32) -> bool {
		return fd < 0 || posix.close(posix.FD(fd)) == .OK
	}
	for &side in r.sides {
		for pin in side.pins {ok = shut(pin.fd) && ok}
		ok = shut(side.host) && ok
		ok = shut(side.run) && ok
	}
	ok = shut(r.lock_fd) && ok
	ok = shut(r.root_fd) && ok
	a := r.allocator
	for &side in r.sides {loop_findings_free(r, &side.findings)}
	for ws in ([2]^rs.Review_Workspace{r.a, r.b}) {
		if ws != nil {
			mem.zero_explicit(ws, size_of(rs.Review_Workspace))
			free(ws, a)
		}
	}
	mem.zero_explicit(r, size_of(Loop_Reader))
	free(r, a)
	return ok
}

@(private = "file")
loop_owned :: proc(r: ^Loop_Reader) -> bool {
	return diff_root_ok(r.root_fd, r.root, r.device, r.root_inode) &&
		diff_lock_ok(r.root_fd, r.lock_fd, r.device, r.lock_inode)
}

@(private = "file")
loop_findings_new :: proc(r: ^Loop_Reader) -> ^st.Review_Finding_Collector {
	c, err := new(st.Review_Finding_Collector, r.allocator)
	if err != nil {return nil}
	c.allocator = r.allocator
	return c
}

@(private = "file")
loop_findings_free :: proc(r: ^Loop_Reader, c: ^^st.Review_Finding_Collector) {
	if c^ == nil {return}
	st.review_findings_release(c^)
	free(c^, r.allocator)
	c^ = nil
}

// The groups of a loaded run that demanded them. They borrow the reader until
// close. A latched reader has none.
loop_reader_findings :: proc(r: ^Loop_Reader, id: u64) -> (groups: []Loop_Finding_Group, ok: bool) {
	if r == nil || r.failed {return nil, false}
	for &side in r.sides[:r.n] {
		if side.id == id && side.findings != nil {return side.findings.groups[:side.findings.n], true}
	}
	return nil, false
}

// Repeat one checked read and require the same facts and finding bytes.
@(private = "file")
loop_reread :: proc(r: ^Loop_Reader, side: ^Loop_Side) -> Loop_Reason {
	again, err := new(Loop_Facts, r.allocator)
	if err != nil {return .Limit}
	defer free(again, r.allocator)
	findings: ^st.Review_Finding_Collector
	defer loop_findings_free(r, &findings)
	if side.findings != nil {
		findings = loop_findings_new(r)
		if findings == nil {return .Limit}
	}
	if reason := loop_read(r, side, false, again, findings); reason != .None {return reason}
	if again^ != side.facts {return .Ownership_Lost}
	if side.findings != nil && !st.review_findings_equal(side.findings, findings) {return .Ownership_Lost}
	return .None
}

// Read one demanded run at its granted revision and definition, then read it
// again for confirmation. out is zero unless the reason is None. with_findings
// also keeps the validated finding sets for loop_reader_findings.
loop_reader_load :: proc(r: ^Loop_Reader, id, revision: u64, definition: [32]u8, out: ^Loop_Facts, with_findings := false) -> (reason: Loop_Reason) {
	if out == nil {return .Unavailable}
	out^ = {}
	if r == nil || r.failed {return .Unavailable}
	// Replay allocates from the context. Keep it on the reader allocator.
	context.allocator = r.allocator
	defer if reason != .None {
		r.failed = true
		out^ = {}
	}
	if id == 0 || r.n >= LOOP_MAX_RUNS {return .Limit}
	for side in r.sides[:r.n] {
		if side.id == id {return .Unavailable}
	}
	if !loop_owned(r) {return .Ownership_Lost}
	side := &r.sides[r.n]
	r.n += 1
	side.id, side.revision, side.definition = id, revision, definition
	if with_findings {
		side.findings = loop_findings_new(r)
		if side.findings == nil {return .Limit}
	}
	if reason = loop_read(r, side, true, &side.facts, side.findings); reason != .None {return}
	if reason = loop_reread(r, side); reason != .None {return}
	out^ = side.facts
	return .None
}

// The final fence over every demanded run, content, reference and ownership.
loop_reader_confirm :: proc(r: ^Loop_Reader) -> (reason: Loop_Reason) {
	if r == nil || r.failed {return .Unavailable}
	context.allocator = r.allocator
	defer if reason != .None {r.failed = true}
	if !loop_owned(r) {return .Ownership_Lost}
	for &side in r.sides[:r.n] {
		if reason = loop_reread(r, &side); reason != .None {return}
	}
	if !loop_owned(r) {return .Ownership_Lost}
	return .None
}

// Read one private file whole. The first read keeps its descriptor as the pin.
// Later reads must show the same inode, size, times and bytes. The caller owns
// the returned bytes, which are zeroed and freed with loop_free.
@(private = "file")
loop_file :: proc(r: ^Loop_Reader, dir: i32, name: string, pin: ^Loop_Pin, first: bool, max_size: int) -> (data: []u8, reason: Loop_Reason) {
	nbuf, valid := name_buffer(name)
	if !valid {return nil, .Unavailable}
	fd := i32(posix.openat(posix.FD(dir), cname_of(&nbuf), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return nil, .Unavailable}
	keep := false
	defer if !keep {posix.close(posix.FD(fd))}
	if !file_binding_ok(dir, name, fd, r.device) {return nil, .Unavailable}
	_, inode, _, size, _, _, ok := fd_meta(fd)
	times, times_ok := fd_times(fd)
	if !ok || !times_ok || inode == 0 {return nil, .Unavailable}
	if size > u64(max_size) {return nil, .Limit}
	r.file_reads += 1
	buf, err := make([]u8, int(size), r.allocator)
	if err != nil {return nil, .Limit}
	defer if reason != .None {
		loop_free(r, buf)
		data = nil
	}
	if size > 0 {
		n, read_ok := read_exact_fd(fd, buf)
		if !read_ok || n != int(size) {return buf, .Unavailable}
	}
	after, after_ok := fd_times(fd)
	if !after_ok || after != times || !file_binding_size_ok(dir, name, fd, r.device, size) {return buf, .Ownership_Lost}
	digest := sha256(buf)
	if first {
		pin^ = {fd = fd, inode = inode, size = size, times = times, digest = digest}
		keep = true
	} else if inode != pin.inode || size != pin.size || times != pin.times || digest != pin.digest ||
	   !file_binding_size_ok(dir, name, pin.fd, r.device, pin.size) {
		return buf, .Ownership_Lost
	}
	return buf, .None
}

@(private = "file")
loop_free :: proc(r: ^Loop_Reader, data: []u8) {
	if len(data) > 0 {mem.zero_explicit(raw_data(data), len(data))}
	delete(data, r.allocator)
}

@(private = "file")
loop_host_name :: proc(id: u64) -> (name: [18]u8) {
	hex := id_hex(id)
	copy(name[:2], "h-")
	copy(name[2:], hex[:])
	return
}

@(private = "file")
loop_staging_clean :: proc(host, run: i32) -> Loop_Reason {
	entry: posix.stat_t
	if posix.fstatat(posix.FD(run), "pending", &entry, {.SYMLINK_NOFOLLOW}) == .OK {return .Stale}
	if rh_errno()^ != ENOENT {return .Unavailable}
	// A fresh descriptor, so no shared directory offset is moved.
	duplicate := posix.openat(posix.FD(host), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if duplicate < 0 {return .Unavailable}
	dir := posix.fdopendir(duplicate)
	if dir == nil {
		posix.close(duplicate)
		return .Unavailable
	}
	defer _ = posix.closedir(dir)
	for {
		rh_errno()^ = 0
		item := posix.readdir(dir)
		if item == nil {return .Unavailable if rh_errno()^ != 0 else .None}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if len(leaf) >= 2 && leaf[:2] == "t-" {return .Stale}
	}
}

// One full checked read. The receipt is decoded before anything else is read.
@(private = "file")
loop_read :: proc(r: ^Loop_Reader, side: ^Loop_Side, first: bool, facts: ^Loop_Facts, findings: ^st.Review_Finding_Collector) -> Loop_Reason {
	facts^ = {}
	host_array := loop_host_name(side.id)
	host_name := string(host_array[:])
	if first {
		host, hr := open_named_dir(r.root_fd, host_name)
		if hr != .None {return .Unavailable}
		side.host = host
		_, inode, _, _, _, _, ok := fd_meta(host)
		if !ok {return .Unavailable}
		side.host_inode = inode
	} else if !dir_binding_ok(r.root_fd, host_name, side.host, r.device) {
		return .Ownership_Lost
	}

	receipt_bytes, rr := loop_file(r, side.host, "receipt", &side.pins[.Receipt], first, RECEIPT_BYTES)
	if rr == .Limit {return .Invalid_Receipt}
	if rr != .None {return rr}
	receipt, receipt_ok := decode_receipt(receipt_bytes)
	loop_free(r, receipt_bytes)
	if !receipt_ok {return .Invalid_Receipt}
	if receipt.run_id != side.id {return .Mismatch}
	if receipt.revision != side.revision {return .Stale}

	binding_bytes, br := loop_file(r, side.host, "binding", &side.pins[.Binding], first, BINDING_BYTES)
	if br != .None {return .Mismatch if br == .Limit else br}
	defer loop_free(r, binding_bytes)
	base, boot, fingerprint, bound := decode_binding_review(binding_bytes)
	if !bound || string(receipt.binding[:]) != string(binding_bytes) || base.identity.run_id != side.id ||
	   base.identity.definition != side.definition {
		return .Mismatch
	}
	if _, matched := policy_rule(base.identity.policy, fingerprint, boot, base.limit, base.start_ms, base.deadline_ms, base.stall_ms); !matched {
		return .Mismatch
	}

	header_bytes, hr := loop_file(r, side.host, REVIEW_HEADER_FILE, &side.pins[.Header], first, st.REVIEW_HEADER_BYTES)
	if hr != .None {return .Mismatch if hr == .Limit else hr}
	header, header_ok := st.decode_review_header(header_bytes)
	loop_free(r, header_bytes)
	if !header_ok || header.base != base {return .Mismatch}

	source, sr := loop_file(r, side.host, "source", &side.pins[.Source], first, fr.MAX_INPUT_BYTES)
	if sr != .None {return sr}
	defer loop_free(r, source)
	if sha256(source) != side.definition {return .Mismatch}
	plan, code := fr.plan_compile(source, r.allocator)
	if code != .None {return .Limit if code == .Out_Of_Memory || code == .Limit else .Mismatch}
	defer fr.plan_release(&plan)
	if !review_plan_ok(plan, header.steps) {return .Mismatch}

	run_name, named := st.run_directory_name(side.id)
	if !named {return .Unavailable}
	if first {
		run, run_reason := open_named_dir(r.root_fd, string(run_name[:]))
		if run_reason != .None {return .Unavailable}
		side.run = run
		_, inode, _, _, _, _, ok := fd_meta(run)
		if !ok {return .Unavailable}
		side.run_inode = inode
	} else if !dir_binding_ok(r.root_fd, string(run_name[:]), side.run, r.device) {
		return .Ownership_Lost
	}
	// Neither a pending image nor receipt staging may exist.
	if reason := loop_staging_clean(side.host, side.run); reason != .None {return reason}

	image, ir := loop_file(r, side.run, "journal", &side.pins[.Journal], first, st.REVIEW_MAX_IMAGE_BYTES)
	if ir != .None {return ir}
	defer loop_free(r, image)
	if st.classify_journal(image) != .Review {return .Corrupt}
	results := Result_Ctx{host_fd = side.host, device = r.device, identity = base.identity}
	defer {
		mem.zero_explicit(r.a, size_of(rs.Review_Workspace))
		mem.zero_explicit(r.b, size_of(rs.Review_Workspace))
	}
	head, summary, replayed := st.review_replay_image(image, header, plan, review_reader, &results, r.a, r.b, findings)
	if replayed != .None {
		if findings != nil {
			if findings.exhausted {return .Limit}
			if replayed == .Missing_Result {return .Missing_Evidence}
		}
		return .Corrupt
	}
	if summary.revision != receipt.revision || summary.digest != receipt.chain || summary.terminal != receipt.terminal {
		return .Mismatch
	}

	facts.run_id, facts.revision, facts.definition = side.id, summary.revision, side.definition
	facts.steps, facts.verifier = header.steps, header.contract
	facts.max_visits, facts.max_equal = header.max_visits, header.max_equal
	facts.cause, facts.accepted = head.terminal.cause, head.gate.accepted

	// Fold only the frames of the image that just replayed.
	digest: st.Digest
	copy(digest[:], image[184:216])
	for revision in u64(2) ..= summary.revision {
		offset := st.REVIEW_HEADER_BYTES + int(revision - 2) * st.REVIEW_FRAME_BYTES
		record, next, ok := st.decode_review_frame(image[offset:offset + st.REVIEW_FRAME_BYTES], digest)
		if !ok {return .Corrupt}
		digest = next
		if !record.has_closed {continue}
		if facts.n >= LOOP_MAX_ROWS {return .Limit}
		closed := record.closed
		row := Loop_Row{step = closed.ticket.step, serial = closed.ticket.serial, disposition = closed.disposition}
		role_found := false
		for step, i in header.steps {
			if step == closed.ticket.step {
				row.role, role_found = fr.Review_Role(i), true
			}
		}
		if !role_found {return .Corrupt}
		if record.event.op == .Complete && closed.disposition == .Success {row.verdict = record.event.verdict}
		facts.rows[facts.n] = row
		facts.n += 1
	}
	if digest != summary.digest {return .Corrupt}
	return .None
}
