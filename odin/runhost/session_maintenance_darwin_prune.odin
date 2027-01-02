#+build darwin
package runhost

import fpl "../flowplan"
import lc "../localconfig"
import st "../runstore"
import sd "../sessiondirectory"
import sm "../sessionmaintenance"
import "core:encoding/json"
import "core:sys/posix"

@(private)
maint_record_name :: proc(buf: ^[64]u8, prefix: string, id: u64) -> string {
	n := copy(buf[:], prefix)
	hex := id_hex(id)
	n += copy(buf[n:], hex[:])
	return string(buf[:n])
}

@(private)
maint_unlink :: proc(dir: i32, name: string, directory := false) -> bool {
	nbuf, ok := name_buffer(name)
	if !ok {return false}
	if directory {return posix.unlinkat(posix.FD(dir), cname_of(&nbuf), {.REMOVEDIR}) == .OK}
	return posix.unlinkat(posix.FD(dir), cname_of(&nbuf), {}) == .OK
}

@(private)
maint_record_drop :: proc(m: ^Maint, name: string) -> bool {
	exists, unsure := entry_exists(m.store_fd, name)
	if unsure {return false}
	if !exists {return true}
	return maint_unlink(m.store_fd, name) && posix.fsync(posix.FD(m.store_fd)) == .OK
}

@(private)
maint_rename :: proc(dir: i32, from, to: string) -> bool {
	a, a_ok := name_buffer(from)
	b, b_ok := name_buffer(to)
	return a_ok && b_ok && maint_renameatx(dir, cname_of(&a), dir, cname_of(&b), MAINT_RENAME_EXCL) == 0
}

// Identity of one named directory without following it.
@(private)
maint_dir_identity :: proc(dir: i32, name: string) -> (device, inode: u64, exists, ok: bool) {
	present, unsure := entry_exists(dir, name)
	if unsure {return}
	if !present {return 0, 0, false, true}
	nbuf, valid := name_buffer(name)
	if !valid {return}
	d, i, _, _, uid, mode, mok, found := named_meta(dir, cname_of(&nbuf))
	if !mok || !found || mode & 0o170000 != 0o040000 || uid != u32(posix.geteuid()) {return 0, 0, true, false}
	return d, i, true, true
}

// Bounded walk relative to pinned descriptors. Without remove it only proves
// that every entry is an owned, unshared regular file or directory on the same
// device. With remove it unlinks them.
@(private)
maint_tree :: proc(m: ^Maint, dir: i32, device: u64, depth: int, budget: ^int, remove: bool) -> bool {
	if depth > MAINT_TREE_DEPTH {return false}
	fd := sys_openat(posix.FD(dir), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return false}
	stream: posix.DIR
	if !maint_stream_refused(m, .Tree_Refused) {
		note_scan(i32(fd))
		stream = posix.fdopendir(fd)
	}
	if stream == nil {
		_ = maint_close(m, .Tree_Refused, i32(fd))
		return false
	}
	walked := maint_tree_entries(m, dir, device, depth, budget, remove, stream)
	released := maint_note_release(m, .Tree_Scan, posix.closedir(stream) == .OK)
	return walked && released
}

@(private)
maint_tree_entries :: proc(m: ^Maint, dir: i32, device: u64, depth: int,
	budget: ^int, remove: bool, stream: posix.DIR) -> bool {
	for {
		rh_errno()^ = 0
		item := posix.readdir(stream)
		if item == nil {return rh_errno()^ == 0}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		budget^ -= 1
		if budget^ < 0 {return false}
		nbuf, valid := name_buffer(leaf)
		if !valid {return false}
		d, inode, links, _, uid, mode, mok, found := named_meta(dir, cname_of(&nbuf))
		if !mok || !found || d != device || uid != u32(posix.geteuid()) || mode & 0o022 != 0 {return false}
		switch mode & 0o170000 {
		case 0o100000:
			if links != 1 {return false}
			if remove && !maint_unlink(dir, leaf) {return false}
		case 0o040000:
			child := i32(sys_openat(posix.FD(dir), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
			if child < 0 {return false}
			cd, ci, _, _, _, _, cok := fd_meta(child)
			walked := cok && cd == d && ci == inode && maint_tree(m, child, device, depth + 1, budget, remove)
			released := maint_close(m, .Tree_Child, child)
			if !walked || !released {return false}
			if remove && !maint_unlink(dir, leaf, true) {return false}
		case:
			return false
		}
	}
}

// Removes the verified staged directory and its intent.
@(private)
maint_finish_staged :: proc(m: ^Maint, arts_fd: i32, id, device, inode: u64, staged, record: string) -> bool {
	if m.hook != nil && !m.hook(m.hook_ctx, .Before_Delete, id) {return false}
	nbuf, ok := name_buffer(staged)
	if !ok {return false}
	fd := i32(sys_openat(posix.FD(arts_fd), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return false}
	d, i, _, _, _, _, mok := fd_meta(fd)
	named_dev, named_ino, exists, valid := maint_dir_identity(arts_fd, staged)
	budget := MAINT_TREE_ENTRIES
	walked := mok && d == device && i == inode && valid && exists &&
		named_dev == device && named_ino == inode && maint_tree(m, fd, device, 0, &budget, true)
	released := maint_close(m, .Staged, fd)
	if !walked || !released {return false}
	named_dev, named_ino, exists, valid = maint_dir_identity(arts_fd, staged)
	if !valid || !exists || named_dev != device || named_ino != inode ||
	   !maint_unlink(arts_fd, staged, true) {return false}
	return posix.fsync(posix.FD(arts_fd)) == .OK && maint_record_drop(m, record)
}

// Durable intent, exclusive same parent rename, then unlinking. A failure
// before the rename is durable restores the exact directory.
@(private)
maint_remove :: proc(m: ^Maint, arts_fd: i32, id: u64, leaf: string) -> bool {
	device, inode, exists, ok := maint_dir_identity(arts_fd, leaf)
	if !ok || !exists {return false}
	nbuf, valid := name_buffer(leaf)
	if !valid {return false}
	fd := i32(sys_openat(posix.FD(arts_fd), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return false}
	budget := MAINT_TREE_ENTRIES
	adev, _, _, _, _, _, aok := fd_meta(arts_fd)
	safe := aok && device == adev && maint_tree(m, fd, device, 0, &budget, false)
	released := maint_close(m, .Preflight, fd)
	if !safe || !released {return false}

	record_buf, staged_buf: [64]u8
	record := maint_record_name(&record_buf, MAINT_CLEANUP_PREFIX, id)
	staged := maint_record_name(&staged_buf, MAINT_STAGE_PREFIX, id)
	data: [MAINT_RECORD_BYTES]u8
	b := Builder{buf = data[:], ok = true}
	bput_u64(&b, device)
	bput(&b, " ")
	bput_u64(&b, inode)
	bput(&b, "\n")
	bput(&b, m.arts)
	if !b.ok || write_immutable(m.store_fd, record, data[:b.n], m.device) != .None {return false}
	if m.hook != nil && !m.hook(m.hook_ctx, .After_Intent, id) {
		_ = maint_record_drop(m, record)
		return false
	}
	d2, i2, still, ok2 := maint_dir_identity(arts_fd, leaf)
	if !ok2 || !still || d2 != device || i2 != inode || !maint_rename(arts_fd, leaf, staged) {
		_ = maint_record_drop(m, record)
		return false
	}
	synced := m.hook == nil || m.hook(m.hook_ctx, .After_Stage, id)
	if !synced || posix.fsync(posix.FD(arts_fd)) != .OK {
		// Precommit rollback. The intent stays unless the restore is durable.
		if maint_rename(arts_fd, staged, leaf) && posix.fsync(posix.FD(arts_fd)) == .OK {
			_ = maint_record_drop(m, record)
		}
		return false
	}
	return maint_finish_staged(m, arts_fd, id, device, inode, staged, record)
}

@(private)
Maint_Intent :: enum u8 {
	None, // no cleanup is pending
	Finished, // staged remnants were removed now
	Pending, // still pending, nothing may be decided for this entry
}

// Resolves a stored cleanup intent. A replacement is never removed.
@(private)
maint_resume :: proc(m: ^Maint, arts_fd: i32, id: u64, leaf: string) -> Maint_Intent {
	record_buf, staged_buf: [64]u8
	record := maint_record_name(&record_buf, MAINT_CLEANUP_PREFIX, id)
	staged := maint_record_name(&staged_buf, MAINT_STAGE_PREFIX, id)
	exists, unsure := entry_exists(m.store_fd, record)
	if unsure {return .Pending}
	if !exists {return .None}
	data: [MAINT_RECORD_BYTES]u8
	n, reason := read_private_file(m.store_fd, record, data[:], 0, m.device)
	if reason != .None || arts_fd < 0 {return .Pending}
	line := 0
	for line < n && data[line] != '\n' {line += 1}
	space := 0
	for space < line && data[space] != ' ' {space += 1}
	device, inode: u64
	parsed := false
	if line < n && space < line {
		d_ok, i_ok: bool
		device, d_ok = canonical_u64(string(data[:space]))
		inode, i_ok = canonical_u64(string(data[space + 1:line]))
		parsed = d_ok && i_ok && string(data[line + 1:n]) == m.arts
	}
	// An intent for another artifact root, or one that cannot be read, proves
	// nothing about this root. It stays pending.
	if !parsed {return .Pending}
	sdev, sino, has_staged, staged_ok := maint_dir_identity(arts_fd, staged)
	odev, oino, has_original, original_ok := maint_dir_identity(arts_fd, leaf)
	if !staged_ok || !original_ok {return .Pending}
	if !has_staged {
		// Nothing was moved, or removal completed before the record was cleared.
		untouched := has_original && odev == device && oino == inode
		if !has_original || untouched {
			if m.args.apply && !maint_record_drop(m, record) {return .Pending}
			return .None
		}
		return .Pending
	}
	if !m.args.apply || sdev != device || sino != inode {return .Pending}
	return .Finished if maint_finish_staged(m, arts_fd, id, device, inode, staged, record) else .Pending
}

@(private)
maint_marker :: proc(m: ^Maint, arts_fd: i32, leaf: string) -> sm.Marker {
	nbuf, ok := name_buffer(leaf)
	if !ok {return .Unreadable}
	fd := i32(sys_openat(posix.FD(arts_fd), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return .Unreadable}
	marker := maint_read_marker(m, fd, leaf)
	_ = maint_close(m, .Marker, fd)
	return marker
}

@(private)
maint_read_marker :: proc(m: ^Maint, fd: i32, leaf: string) -> sm.Marker {
	present, unsure := entry_exists(fd, MAINT_MARKER)
	if unsure {return .Unreadable}
	if !present {return .Absent}
	device, _, _, _, _, _, mok := fd_meta(fd)
	data, err := make([]u8, MAINT_MARKER_BYTES, m.a)
	if err != nil {return .Unreadable}
	defer delete(data, m.a)
	if !mok {return .Unreadable}
	n, reason := read_private_file(fd, MAINT_MARKER, data, 0, device)
	if reason != .None {return .Unreadable}
	// Duplicate keys are refused before typed decoding.
	for key in ([]string{"\"version\"", "\"sessionId\"", "\"sessionStore\""}) {
		count := 0
		for i in 0 ..= n - len(key) {
			if string(data[i:i + len(key)]) == key {count += 1}
		}
		if count != 1 {return .Unreadable}
	}
	marker: struct {
		version:      int `json:"version"`,
		sessionId:    string `json:"sessionId"`,
		sessionStore: string `json:"sessionStore"`,
	}
	defer {
		delete(marker.sessionId, m.a)
		delete(marker.sessionStore, m.a)
	}
	if json.unmarshal(data[:n], &marker, .JSON, m.a) != nil {return .Unreadable}
	if marker.version != MAINT_MARKER_VERSION || marker.sessionId != leaf || marker.sessionStore == "" {return .Unreadable}
	return .Match if marker.sessionStore == m.store else .Foreign
}

@(private)
Maint_Candidate :: struct {
	id, tick, revision: u64,
}

@(private)
Maint_Skip :: struct {
	id:   u64,
	keep: sm.Keep,
	path: [lc.MAX_PATH_BYTES + 32]u8,
	n:    int,
}

@(private)
Prune_Totals :: struct {
	selected, removed, failed: u64,
	skips:                     []Maint_Skip,
	skip_n:                    int,
}

// The facts of one run, read under ownership. Artifact facts are filled by the
// caller. locked is contention, which is reported as a failure.
@(private)
maint_prune_facts :: proc(m: ^Maint, id: u64) -> (facts: sm.Prune_Facts, failure: string) {
	s, discovered, state := maint_load(m, id)
	switch state {
	case .Locked: return facts, "store is locked"
	case .Unsupported: return {fence = {owner_held = true}}, ""
	case .Failed: return facts, "confirmed run unavailable"
	case .Unreleased: return facts, MAINT_RELEASE_FAILURE
	case .Ready:
	}
	facts, failure = maint_loaded_facts(m, s, id, discovered)
	// Facts read by a session that did not release authorize nothing.
	if !cleanup_session(s) {
		m.release_failed = true
		if failure == "" {failure = MAINT_RELEASE_FAILURE}
	}
	if failure != "" {facts = {}}
	return
}

@(private)
maint_loaded_facts :: proc(m: ^Maint, s: ^Session, id, discovered: u64) -> (facts: sm.Prune_Facts, failure: string) {
	no_task, known := maint_task_free(m, id)
	if !known {return facts, "task evidence unavailable"}
	sample, lost := current_sample(s)
	summary, summarized := fpl.summary(&s.admitted.handle)
	selected := m.args.workflow_n == 0
	for i in 0 ..< m.args.workflow_n {selected = selected || (summarized && summary.id == m.args.workflows[i])}
	facts = {
		fence = {owner_held = true, expected_revision = discovered, revision = u64(s.stamp.revision)},
		clock = {same_boot = !lost, now_ms = sample.now_ms, tick_ms = s.head.last_ms},
		hours = m.args.hours,
		terminal = is_terminal(s),
		supported = true,
		independent = m.independent,
		task_free = no_task,
		selected = selected,
		apply = m.args.apply,
	}
	return
}

@(private)
maint_arts_path :: proc(m: ^Maint, skip: ^Maint_Skip, id: u64) {
	b := Builder{buf = skip.path[:], ok = true}
	bput(&b, m.arts)
	bput(&b, "/")
	bput_u64(&b, id)
	skip.n = b.n
	skip.id = id
}

@(private)
maint_keep_of :: proc(text: string) -> sm.Keep {
	for k in sm.Keep {
		if k != .None && sm.keep_text(k) == text {return k}
	}
	return .None
}

// The stored kept location of one run, if any.
@(private)
maint_kept :: proc(m: ^Maint, id: u64, out: ^Maint_Skip) -> (found, ok: bool) {
	record_buf: [64]u8
	record := maint_record_name(&record_buf, MAINT_KEPT_PREFIX, id)
	exists, unsure := entry_exists(m.store_fd, record)
	if unsure {return false, false}
	if !exists {return false, true}
	data: [MAINT_RECORD_BYTES]u8
	n, reason := read_private_file(m.store_fd, record, data[:], 0, m.device)
	if reason != .None {return false, false}
	line := 0
	for line < n && data[line] != '\n' {line += 1}
	if line + 1 >= n || n - line - 1 > len(out.path) {return false, false}
	out.keep = maint_keep_of(string(data[:line]))
	out.n = copy(out.path[:], data[line + 1:n])
	out.id = id
	return true, out.keep != .None && out.path[0] == '/'
}

// Clears the record and report row of a location that was just removed. A
// record of another location stays.
@(private)
maint_forget_removed :: proc(m: ^Maint, t: ^Prune_Totals, id: u64) -> bool {
	removed, old: Maint_Skip
	maint_arts_path(m, &removed, id)
	found, ok := maint_kept(m, id, &old)
	if !ok {return false}
	if !found || string(old.path[:old.n]) != string(removed.path[:removed.n]) {return true}
	if m.hook != nil && !m.hook(m.hook_ctx, .Before_Record, id) {return false}
	record_buf: [64]u8
	if !maint_record_drop(m, maint_record_name(&record_buf, MAINT_KEPT_PREFIX, id)) {return false}
	for k in 0 ..< t.skip_n {
		if t.skips[k].id != id {continue}
		for j in k ..< t.skip_n - 1 {t.skips[j] = t.skips[j + 1]}
		t.skip_n -= 1
		break
	}
	return true
}

@(private)
maint_keep_store :: proc(m: ^Maint, skip: ^Maint_Skip) -> bool {
	record_buf: [64]u8
	record := maint_record_name(&record_buf, MAINT_KEPT_PREFIX, skip.id)
	data: [MAINT_RECORD_BYTES]u8
	b := Builder{buf = data[:], ok = true}
	bput(&b, sm.keep_text(skip.keep))
	bput(&b, "\n")
	bput(&b, string(skip.path[:skip.n]))
	if !b.ok {return false}
	old: Maint_Skip
	found, ok := maint_kept(m, skip.id, &old)
	if !ok {return false}
	if found {
		same := string(old.path[:old.n]) == string(skip.path[:skip.n])
		if same && old.keep == skip.keep {return true}
		// One durable location per run. An earlier one that still exists stays.
		if !same && !maint_path_absent(old.path[:old.n]) {return true}
	}
	if m.hook != nil && !m.hook(m.hook_ctx, .Before_Record, skip.id) {return false}
	if found && !maint_record_drop(m, record) {return false}
	return write_immutable(m.store_fd, record, data[:b.n], m.device) == .None
}

// Confirmed absence of a stored absolute location. Unknown is not absence.
@(private)
maint_add_skip :: proc(t: ^Prune_Totals, skip: Maint_Skip) {
	at := 0
	for at < t.skip_n && t.skips[at].id < skip.id {at += 1}
	if at < t.skip_n && t.skips[at].id == skip.id {
		t.skips[at] = skip
		return
	}
	if t.skip_n >= len(t.skips) {
		t.failed += 1
		return
	}
	for k := t.skip_n; k > at; k -= 1 {t.skips[k] = t.skips[k - 1]}
	t.skips[at] = skip
	t.skip_n += 1
}

@(private)
maint_leaf :: proc(buf: ^[20]u8, id: u64) -> string {
	b := Builder{buf = buf[:], ok = true}
	bput_u64(&b, id)
	return string(buf[:b.n])
}

// Pending cleanups and kept locations stay visible whatever the selectors.
// The store owner is held while their metadata and staged files change.
@(private)
maint_sweep :: proc(m: ^Maint, set: ^Directory_Set, arts_fd: i32, t: ^Prune_Totals) -> (failure: string) {
	owner: st.Owner
	token, status := maint_acquire(m, &owner)
	if status.reason != .None {return "store is locked" if status.reason == .Busy else "store ownership unavailable"}
	failure = maint_sweep_owned(m, set, arts_fd, t)
	if st.close(&owner, token).reason != .None {
		m.release_failed = true
		if failure == "" {failure = MAINT_RELEASE_FAILURE}
	}
	return
}

// The owner of the sweep and of a kept record. Only a test build has a probe.
@(private)
maint_acquire :: proc(m: ^Maint, owner: ^st.Owner) -> (u64, st.Status) {
	token, status := st.acquire_existing(owner, m.store_fd, m.device, m.inode)
	when st.RELEASE_FAULTS {
		if status.reason == .None {owner.release_probe = m.platform.release_probe}
	}
	return token, status
}

@(private)
maint_sweep_owned :: proc(m: ^Maint, set: ^Directory_Set, arts_fd: i32, t: ^Prune_Totals) -> (failure: string) {
	for i in 0 ..< set.count {
		id := set.ids[i]
		digits: [20]u8
		leaf := maint_leaf(&digits, id)
		switch maint_resume(m, arts_fd, id, leaf) {
		case .None:
		case .Finished: t.removed += 1
		case .Pending: t.failed += 1
		}
		if m.release_failed {return MAINT_RELEASE_FAILURE}
		kept: Maint_Skip
		found, ok := maint_kept(m, id, &kept)
		if !ok {return "cleanup metadata unreadable"}
		if !found {continue}
		if maint_path_absent(kept.path[:kept.n]) {
			record_buf: [64]u8
			if m.args.apply && !maint_record_drop(m, maint_record_name(&record_buf, MAINT_KEPT_PREFIX, id)) {
				return "cleanup metadata not cleared"
			}
			continue
		}
		maint_add_skip(t, kept)
	}
	return ""
}

@(private)
maint_prune_run :: proc(m: ^Maint, set: ^Directory_Set, arts_fd: i32, t: ^Prune_Totals) -> (failure: string) {
	// Eligibility first, so the family limit follows tick then id order.
	candidates: [sd.MAX_ROWS]Maint_Candidate
	count := 0
	for i in 0 ..< set.count {
		id := set.ids[i]
		facts, failed := maint_prune_facts(m, id)
		if failed != "" {return failed}
		facts.present, facts.marker, facts.remaining = true, .Match, 1
		if sm.prune_decide(facts).reason != .Eligible {continue}
		c := Maint_Candidate{id = id, tick = facts.clock.tick_ms, revision = facts.fence.revision}
		at := count
		for at > 0 && sm.candidate_before(c.tick, c.id, candidates[at - 1].tick, candidates[at - 1].id) {
			candidates[at] = candidates[at - 1]
			at -= 1
		}
		candidates[at] = c
		count += 1
	}

	if set.count > 0 {
		if failed := maint_sweep(m, set, arts_fd, t); failed != "" {return failed}
	}

	remaining := m.args.max_families
	for i in 0 ..< count {
		c := candidates[i]
		digits: [20]u8
		leaf := maint_leaf(&digits, c.id)
		record_buf: [64]u8
		pending, unsure := entry_exists(m.store_fd, maint_record_name(&record_buf, MAINT_CLEANUP_PREFIX, c.id))
		if unsure {return "cleanup metadata unreadable"}
		if pending || arts_fd < 0 {continue}
		facts, failed := maint_prune_facts(m, c.id)
		if failed != "" {return failed}
		// The head must still be the one that made it eligible.
		facts.fence.expected_revision = c.revision
		_, _, present, ok := maint_dir_identity(arts_fd, leaf)
		facts.present = present
		facts.marker = .Unreadable if !ok else maint_marker(m, arts_fd, leaf) if present else .Absent
		if m.release_failed {return MAINT_RELEASE_FAILURE}
		facts.exclusive_layout = m.exclusive
		facts.remaining = remaining
		decision := sm.prune_decide(facts)
		remaining = decision.remaining
		#partial switch decision.reason {
		case .Changed:
			return "run changed during prune"
		case .Kept:
			skip := Maint_Skip{keep = decision.keep}
			maint_arts_path(m, &skip, c.id)
			if m.args.apply {
				owner: st.Owner
				token, status := maint_acquire(m, &owner)
				if status.reason != .None {return "ownership lost before cleanup metadata"}
				stored := maint_keep_store(m, &skip)
				released := st.close(&owner, token).reason == .None
				if !released {m.release_failed = true}
				if !stored {return "cleanup metadata not stored"}
				if !released {
					// The record is stored, so its row stays in the report.
					maint_add_skip(t, skip)
					return MAINT_RELEASE_FAILURE
				}
			}
			maint_add_skip(t, skip)
		case .Absent:
		case .Eligible:
			t.selected += 1
			if !decision.remove {continue}
			// Recheck profile, marker bytes and owner right before the rename.
			s, _, state := maint_load(m, c.id)
			if state == .Unreleased {return MAINT_RELEASE_FAILURE}
			if state != .Ready {return "ownership lost before cleanup"}
			// Ownership covers the removal and the metadata that records it.
			removed := maint_unchanged(m) && u64(s.stamp.revision) == c.revision &&
				sm.ownership(maint_marker(m, arts_fd, leaf), m.exclusive) == .None && !m.release_failed &&
				maint_remove(m, arts_fd, c.id, leaf)
			cleared := true
			if removed {
				t.removed += 1
				cleared = maint_forget_removed(m, t, c.id)
			} else {
				t.failed += 1
			}
			released := cleanup_session(s)
			if !released {m.release_failed = true}
			if !cleared {return "cleanup metadata not cleared"}
			if m.release_failed {return MAINT_RELEASE_FAILURE}
		}
	}
	return ""
}

@(private)
maint_json_string :: proc(b: ^Builder, s: string) {
	digits := "0123456789abcdef"
	bput(b, "\"")
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"' || c == '\\':
			bput(b, "\\")
			bput(b, s[i:i + 1])
		case c < 0x20:
			bput(b, "\\u00")
			bput(b, digits[c >> 4:][:1])
			bput(b, digits[c & 15:][:1])
		case:
			bput(b, s[i:i + 1])
		}
	}
	bput(b, "\"")
}

@(private)
maint_prune :: proc(m: ^Maint, set: ^Directory_Set, b: ^Builder) -> (code: int, failure: string) {
	// One derived child anywhere makes independence unprovable.
	m.independent = true
	for i in 0 ..< set.count {
		name: [18]u8
		host, hr := maint_open_dir(m, m.store_fd, maint_host_name(&name, set.ids[i]))
		if hr != .None {return 1, "confirmed run unavailable"}
		binding: [BINDING_BYTES]u8
		n, br := read_private_file(host, "binding", binding[:], BINDING_BYTES, m.device)
		released := maint_close(m, .Prune_Binding, host)
		if br != .None || n != BINDING_BYTES {return 1, "confirmed run unavailable"}
		if !released {return 1, MAINT_RELEASE_FAILURE}
		if binding_is_derived(binding[:]) {m.independent = false}
	}
	arts_fd, _, _, ar := maint_walk_root(m, m.arts)
	if m.walk_release_stopped {return 1, MAINT_RELEASE_FAILURE}
	if ar != .None && ar != .Missing {return 1, "artifact root unavailable"}
	if m.release_failed {return 1, MAINT_RELEASE_FAILURE}
	code, failure = maint_prune_open(m, set, b, arts_fd)
	_ = maint_close(m, .Artifact_Root, arts_fd)
	return
}

@(private)
maint_prune_open :: proc(m: ^Maint, set: ^Directory_Set, b: ^Builder, arts_fd: i32) -> (code: int, failure: string) {
	if arts_fd >= 0 && !st.descriptor_is_local(arts_fd) {return 1, "unsupported artifact storage"}
	skips, err := make([]Maint_Skip, sd.MAX_ROWS, m.a)
	if err != nil {return 1, "out of memory"}
	defer delete(skips, m.a)
	t := Prune_Totals{skips = skips}
	failure = maint_prune_run(m, set, arts_fd, &t)
	if failure != "" || t.failed > 0 {code = 1}

	bput(b, "{\"dryRun\":")
	bput(b, "false" if m.args.apply else "true")
	bput(b, ",\"deletedFamilies\":0,\"selectedArtifacts\":")
	bput_u64(b, t.selected)
	bput(b, ",\"removedArtifacts\":")
	bput_u64(b, t.removed)
	bput(b, ",\"pendingCleanup\":")
	bput_u64(b, u64(t.skip_n) + t.failed)
	if t.skip_n > 0 {
		bput(b, ",\"skippedArtifacts\":[")
		for i in 0 ..< t.skip_n {
			skip := &t.skips[i]
			if i > 0 {bput(b, ",")}
			bput(b, "{\"sessionId\":\"")
			bput_u64(b, skip.id)
			bput(b, "\",\"path\":")
			maint_json_string(b, string(skip.path[:skip.n]))
			bput(b, ",\"reason\":\"")
			bput(b, sm.keep_text(skip.keep))
			bput(b, "\"}")
		}
		bput(b, "]")
	}
	bput(b, "}\n")
	return
}
