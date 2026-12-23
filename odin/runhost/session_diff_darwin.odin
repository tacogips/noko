#+build darwin
package runhost

import rs "../runstate"
import st "../runstore"
import sd "../sessiondiff"
import "base:runtime"
import "core:sys/posix"

// Confirmed read-only comparison of two durable runs. See
// docs/migration/noko-session-diff.md. The reader never calls writer acquire,
// create, repair, clean or sync and never opens a write handle. One shared
// nonblocking lock on the permanent owner.lock inode is held from the first
// pin to the final decision. Cooperating writers need the exclusive lock, so
// none can publish inside the interval. Pins, a second full read of both
// streams and a final fence additionally reject same-user edits.

foreign import sd_libc "system:c"

@(default_calling_convention = "c")
foreign sd_libc {
	@(private, link_name = "flock")
	sd_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
LOCK_SH_NB :: 1 | 4

Diff_Format :: enum u8 {None, Text, Json}

// Owned result. Release frees through the allocator given to the call and
// zeros the owner. An owner returned with a reason is always zero.
Session_Diff_Owner :: struct {
	allocator: runtime.Allocator,
	report:    sd.Report,
	text:      []u8,
}

// Modification and status change times of a pinned file. A same-size write in
// place keeps the inode and size but moves both times.
@(private)
Pin_Times :: struct {
	mtime_s, mtime_ns, ctime_s, ctime_ns: i64,
}

@(private)
fd_times :: proc(fd: i32) -> (t: Pin_Times, ok: bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return Pin_Times{i64(s.st_mtim.tv_sec), i64(s.st_mtim.tv_nsec), i64(s.st_ctim.tv_sec), i64(s.st_ctim.tv_nsec)}, true
}

@(private)
Diff_Side :: struct {
	journal_times:                           Pin_Times,
	id:                                      u64,
	host_name:                               [18]u8,
	run_name:                                [16]u8,
	host, run, journal, binding, receipt:    i32,
	host_inode, run_inode:                   u64,
	journal_device, journal_inode, journal_size: u64,
	check:                                   Session_Read_Check,
	header:                                  rs.Header,
	receipt_data:                            Receipt_Data,
	policy:                                  sd.Policy,
	contract:                                st.Contract,
	digest:                                 [32]u8,
	revision:                                u64,
	fold:                                    sd.Fold,
	first:                                   sd.Projection,
	first_digest:                            [32]u8,
	first_revision:                          u64,
	base_used:                               u32, // from the binding hook only
}

@(private)
Diff_Work :: struct {
	sides: [2]Diff_Side,
}

@(private)
diff_side_close :: proc(s: ^Diff_Side) {
	for fd in ([]i32{s.journal, s.run, s.binding, s.receipt, s.host}) {
		if fd >= 0 {close_fd(fd)}
	}
	s.journal, s.run, s.binding, s.receipt, s.host = -1, -1, -1, -1, -1
	session_check_release(&s.check)
}

@(private)
binding_kind :: proc(bytes: ^[BINDING_BYTES]u8) -> u8 {
	// Ordinary, Model and Profile map to 1, 2 and 3 for legacy and plan
	// bindings alike. A derived child (NOKODRV1) is its own kind, apart from
	// every plain, plan and monitored number. An unknown magic is 0.
	if binding_is_derived(bytes[:]) {return DERIVED_DIFF_KIND}
	kind, _ := binding_class(bytes[:])
	return u8(kind)
}

@(private)
DERIVED_DIFF_KIND :: u8(16)

@(private)
diff_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	s := (^Diff_Side)(ctx)
	if s != nil {_ = sd.fold_step(&s.fold, revision, record)}
}

@(private)
diff_open_journal :: proc(run: i32, device: u64) -> (fd: i32, reason: st.Reason) {
	fd = i32(sys_openat(posix.FD(run), "journal", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		if rh_errno()^ == ENOENT {return -1, .Missing}
		return -1, .Policy
	}
	if !file_binding_ok(run, "journal", fd, device) {
		posix.close(posix.FD(fd))
		return -1, .Policy
	}
	return fd, .None
}

@(private)
diff_side_open :: proc(s: ^Diff_Side, root_fd: i32, device: u64, root: string, id: u64) -> st.Reason {
	s.host, s.run, s.journal, s.binding, s.receipt = -1, -1, -1, -1, -1
	s.id = id
	copy(s.host_name[:2], "h-")
	hex := id_hex(id)
	copy(s.host_name[2:], hex[:])
	name, valid := st.run_directory_name(id)
	if !valid {return .Invalid}
	s.run_name = name
	reason: st.Reason
	s.host, reason = open_named_dir(root_fd, string(s.host_name[:]))
	if reason != .None {return reason}
	s.binding, reason = session_open_file(s.host, "binding", device, s.check.binding_bytes[:])
	if reason != .None {return reason}
	s.receipt, reason = session_open_file(s.host, "receipt", device, s.check.receipt_bytes[:])
	if reason != .None {return reason}
	s.check.pin_fd = -1
	info: Binding_Info
	s.receipt_data, info, reason = session_pair_verified(s.host, device, &s.check, id)
	if reason != .None {return reason}
	s.header = info.header
	s.contract = s.check.contract
	fingerprint := info.fingerprint
	// A derived child compares by its verified manifest, which covers its grant.
	if s.check.value.kind == .Derived {fingerprint = s.check.value.manifest}
	s.base_used = s.check.value.base_used
	s.policy = sd.Policy{kind = binding_kind(&s.check.binding_bytes), fingerprint = fingerprint, limit = s.header.limit,
		deadline_ms = s.header.deadline_ms, stall_ms = s.header.stall_ms}
	s.run, reason = open_named_dir(root_fd, string(s.run_name[:]))
	if reason != .None {return reason}
	s.journal, reason = diff_open_journal(s.run, device)
	if reason != .None {return reason}
	_, host_inode, _, _, _, _, host_ok := fd_meta(s.host)
	_, run_inode, _, _, _, _, run_ok := fd_meta(s.run)
	jdev, jino, _, jsize, _, _, journal_ok := fd_meta(s.journal)
	times, times_ok := fd_times(s.journal)
	if !host_ok || !run_ok || !journal_ok || !times_ok {return .IO}
	s.journal_times = times
	s.host_inode, s.run_inode = host_inode, run_inode
	s.journal_device, s.journal_inode, s.journal_size = jdev, jino, jsize
	s.check = Session_Read_Check{root = root_fd, host = s.host, binding = s.binding, receipt = s.receipt, device = device,
		root_path = root, host_name = string(s.host_name[:]), binding_size = BINDING_BYTES, receipt_size = RECEIPT_BYTES,
		binding_bytes = s.check.binding_bytes, receipt_bytes = s.check.receipt_bytes,
		has_pin = s.check.has_pin, pin_fd = s.check.pin_fd, pin_bytes = s.check.pin_bytes,
		manifest = s.check.manifest, value = s.check.value, contract = s.check.contract}
	return diff_staging_clean(s)
}

// Neither the journal pending image nor any receipt staging file may exist.
@(private)
diff_staging_clean :: proc(s: ^Diff_Side) -> st.Reason {
	entry: posix.stat_t
	if sys_lstatat(posix.FD(s.run), "pending", &entry) == .OK {return .Stale}
	if rh_errno()^ != ENOENT {return .IO}
	duplicate := posix.dup(posix.FD(s.host))
	if duplicate < 0 {return .IO}
	note_scan(i32(duplicate))
	dir := posix.fdopendir(duplicate)
	if dir == nil {
		posix.close(duplicate)
		return .IO
	}
	defer {
		_ = posix.closedir(dir)
	}
	posix.rewinddir(dir)
	for {
		rh_errno()^ = 0
		item := posix.readdir(dir)
		if item == nil {
			if rh_errno()^ != 0 {return .IO}
			return .None
		}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if len(leaf) >= 2 && leaf[:2] == "t-" {return .Stale}
	}
}

// One full read of the selected stream. Records are provisional until the
// sealed validation succeeds and the fold reproduces the receipt exactly.
@(private)
diff_collect :: proc(s: ^Diff_Side, root_fd: i32) -> (^sd.Projection, st.Reason) {
	if !sd.fold_init_contract(&s.fold, s.header, s.policy, s.contract == .V2, s.base_used) {return nil, .Bad_Result}
	selected, summary, status := st.committed(root_fd, s.id, session_read_final_check, &s.check, diff_observe, s)
	if status.reason != .None {return nil, status.reason}
	if !session_stream_matches(selected, summary, s.header, s.receipt_data, s.contract) {return nil, .Bad_Result}
	projection, ok := sd.fold_finish(&s.fold, summary.terminal, summary.revision)
	if !ok {return nil, .Bad_Result}
	s.digest, s.revision = summary.digest, summary.revision
	return projection, .None
}

@(private)
diff_pins_ok :: proc(s: ^Diff_Side, root_fd: i32, device: u64) -> bool {
	if !session_read_final_check(&s.check) {return false}
	_, host_inode, _, _, _, _, host_ok := fd_meta(s.host)
	_, run_inode, _, _, _, _, run_ok := fd_meta(s.run)
	jdev, jino, _, jsize, _, _, journal_ok := fd_meta(s.journal)
	times, times_ok := fd_times(s.journal)
	if !host_ok || !run_ok || !journal_ok || !times_ok || host_inode != s.host_inode || run_inode != s.run_inode ||
	   jdev != s.journal_device || jino != s.journal_inode || jsize != s.journal_size || times != s.journal_times {return false}
	if !dir_binding_ok(root_fd, string(s.run_name[:]), s.run, device) || !file_binding_size_ok(s.run, "journal", s.journal, device, s.journal_size) {return false}
	return diff_staging_clean(s) == .None
}

@(private)
diff_lock_open :: proc(root_fd: i32, device: u64) -> (fd: i32, inode: u64, reason: st.Reason) {
	fd = i32(sys_openat(posix.FD(root_fd), "owner.lock", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		if rh_errno()^ == ENOENT {return -1, 0, .Missing}
		return -1, 0, .Policy
	}
	keep := false
	defer if !keep {posix.close(posix.FD(fd))}
	if !file_binding_ok(root_fd, "owner.lock", fd, device) {return -1, 0, .Policy}
	_, ino, _, size, _, _, ok := fd_meta(fd)
	if !ok || size != 0 || ino == 0 {return -1, 0, .Policy}
	locked := false
	for attempt in 0 ..= 16 {
		if sd_flock(fd, LOCK_SH_NB) == 0 {
			locked = true
			break
		}
		err := rh_errno()^
		if err == EWOULDBLOCK {return -1, 0, .Busy}
		if err != EINTR || attempt == 16 {return -1, 0, .Unsupported}
	}
	if !locked {return -1, 0, .IO}
	// Recheck the binding after locking, then keep the descriptor.
	if !file_binding_size_ok(root_fd, "owner.lock", fd, device, 0) {return -1, 0, .Ownership_Lost}
	keep = true
	return fd, ino, .None
}

@(private)
diff_lock_ok :: proc(root_fd: i32, lock_fd: i32, device: u64, inode: u64) -> bool {
	_, ino, _, _, _, _, ok := fd_meta(lock_fd)
	return ok && ino == inode && file_binding_size_ok(root_fd, "owner.lock", lock_fd, device, 0)
}

@(private)
diff_root_ok :: proc(root_fd: i32, root: string, device: u64, inode: u64) -> bool {
	dev, ino, _, _, uid, mode, ok := fd_meta(root_fd)
	if !ok || ino != inode || !dir_meta_ok(mode, uid, dev, device) || !fd_acl_private(root_fd) || !getpath_equals(root_fd, root) {return false}
	again, again_device, again_inode, reason := walk_root(root)
	if reason != .None {return false}
	close_fd(again)
	return again_device == device && again_inode == inode
}

// The internal operation. A requested format renders before the final fence,
// so the published bytes belong to the confirmed interval.
@(private)
session_diff_confirmed :: proc(root: string, left, right: u64, allocator: runtime.Allocator, format: Diff_Format) -> (owner: Session_Diff_Owner, reason: st.Reason) {
	if left == 0 || right == 0 || !root_spelling_ok(root) {return {}, .Invalid}
	work, alloc_err := new(Diff_Work, allocator)
	if alloc_err != nil {return {}, .IO}
	defer free(work, allocator)
	count := 1 if left == right else 2
	ids := [2]u64{left, right}
	for i in 0 ..< 2 {
		work.sides[i].host, work.sides[i].run, work.sides[i].journal = -1, -1, -1
		work.sides[i].binding, work.sides[i].receipt = -1, -1
	}
	defer {
		for i in 0 ..< 2 {diff_side_close(&work.sides[i])}
	}
	root_fd, device, root_inode, root_reason := walk_root(root)
	if root_reason != .None {return {}, root_reason}
	defer close_fd(root_fd)
	lock_fd, lock_inode, lock_reason := diff_lock_open(root_fd, device)
	if lock_reason != .None {return {}, lock_reason}
	defer close_fd(lock_fd)
	if !diff_root_ok(root_fd, root, device, root_inode) {return {}, .Ownership_Lost}
	// Pin both sides before collecting either view.
	for i in 0 ..< count {
		if r := diff_side_open(&work.sides[i], root_fd, device, root, ids[i]); r != .None {return {}, r}
	}
	if count == 2 {
		a, b := &work.sides[0], &work.sides[1]
		if a.host_inode == b.host_inode || a.run_inode == b.run_inode || a.journal_inode == b.journal_inode {return {}, .Policy}
	}
	// First pass.
	for i in 0 ..< count {
		s := &work.sides[i]
		projection, r := diff_collect(s, root_fd)
		if r != .None {return {}, r}
		s.first, s.first_digest, s.first_revision = projection^, s.digest, s.revision
		if i == 0 {diff_barrier("after-left")}
	}
	diff_barrier("after-collect")
	left_projection := &work.sides[0].first
	right_projection := &work.sides[count - 1].first
	report, compared := sd.compare(left_projection, right_projection, allocator)
	if !compared {return {}, .IO}
	candidate := Session_Diff_Owner{allocator = allocator, report = report}
	published := false
	defer if !published {session_diff_release(&candidate)}
	if format != .None {
		text, rendered := diff_render(&candidate.report, format, allocator)
		if !rendered {return {}, .IO}
		candidate.text = text
	}
	// Second pass: both selected streams again, never refreshing one side.
	left_stable, right_stable := true, true
	for i in 0 ..< count {
		s := &work.sides[i]
		projection, r := diff_collect(s, root_fd)
		stable := r == .None && sd.stamps_equal(&s.first, projection) && s.digest == s.first_digest && s.revision == s.first_revision
		if i == 0 {left_stable = stable}
		if i == count - 1 {right_stable = stable}
	}
	diff_barrier("before-fence")
	pins := diff_root_ok(root_fd, root, device, root_inode) && diff_lock_ok(root_fd, lock_fd, device, lock_inode)
	for i in 0 ..< count {
		pins = pins && diff_pins_ok(&work.sides[i], root_fd, device)
	}
	verdict := sd.confirm(sd.Confirmation{lock_held = true, left_valid = true, right_valid = true,
		left_stable = left_stable, right_stable = right_stable, pins_ok = pins})
	if verdict != .Confirm {return {}, .Stale}
	published = true
	return candidate, .None
}

// Headless API. The arguments are borrowed only during the call.
session_diff :: proc(root: string, left, right: u64, allocator: runtime.Allocator) -> (owner: Session_Diff_Owner, reason: st.Reason) {
	return session_diff_confirmed(root, left, right, allocator, .None)
}

session_diff_release :: proc(owner: ^Session_Diff_Owner) {
	if owner == nil {return}
	if owner.text != nil {delete(owner.text, owner.allocator)}
	sd.report_release(&owner.report, owner.allocator)
	owner^ = {}
}
