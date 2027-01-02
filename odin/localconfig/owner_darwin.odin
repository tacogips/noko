#+build darwin
package localconfig

// The one transaction over an adopted ROOT, and the one conversion into it.
// Every step runs under the exclusive ROOT lock. A conversion also holds every
// member's writer lock so that an older writer cannot slip in.
//
// ROOT/.adopted is the adoption witness. It carries no setting and no counter.
// "pending" binds the exact old and proposed image digests. "sealed" forbids
// any fallback to the older files.

import "base:runtime"
import "core:crypto/sha2"
import "core:sys/posix"
import ca "../configadmin"

OWNER_MARKER :: ".adopted"
@(private)
MARKER_SEALED :: "sealed\n"
@(private)
MARKER_PENDING :: "pending\n"
@(private)
MARKER_ABSENT_IMAGE :: "absent"
@(private)
MARKER_MAX :: 160
@(private)
DIGEST_HEX :: 64

Owner_Fault :: enum u8 {
	None,
	Before_Marker,
	Before_Rename,
	After_Rename, // interrupted before the seal
	Dir_Sync, // one failed directory sync
}

when FAULTS {
	@(private)
	owner_fault_next: Owner_Fault

	inject_owner_fault :: proc(f: Owner_Fault) {
		owner_fault_next = f
	}
}

@(private)
owner_fault_hit :: proc(f: Owner_Fault) -> bool {
	when FAULTS {
		if owner_fault_next == f {
			owner_fault_next = .None
			return true
		}
	}
	return false
}

// root is borrowed until owner_end.
Owner_Txn :: struct {
	state:         ^Shared,
	allocator:     runtime.Allocator, // owns state
	root:          string,
	fd:            i32,
	device:        u64,
	adopted:       bool,
	pending:       bool, // the visible candidate still needs its seal
	image_present: bool,
	image_inode:   u64,
	old_digest:    [DIGEST_HEX]u8,
	locks:         [CATALOG_MAX_PROFILES]i32,
	lock_count:    int,
}

@(private)
digest_hex :: proc(data: []u8, out: ^[DIGEST_HEX]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	digits := "0123456789abcdef"
	for b, i in sum {
		out[2 * i] = digits[b >> 4]
		out[2 * i + 1] = digits[b & 15]
	}
}

// Bounded private read of one ROOT file. data is heap memory owned by the
// caller. found false with ok true means the name does not exist.
@(private)
owner_read_file :: proc(fd: i32, device: u64, name: string, limit: int, allocation_failed: ^bool = nil) -> (data: []u8, inode: u64, found, ok: bool) {
	c := cname(name)
	if !c.ok {return}
	_, named_ok, present := named_meta(fd, cptr(&c))
	if !named_ok {return}
	if !present {return nil, 0, false, true}
	file := i32(posix.openat(posix.FD(fd), cptr(&c), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if file < 0 {return nil, 0, true, false}
	defer close_fd(file)
	m, admitted := file_private(file, device)
	if !admitted || m.size == 0 || m.size > u64(limit) {return nil, 0, true, false}
	buf, err := make([]u8, int(m.size))
	if err != nil {
		if allocation_failed != nil {allocation_failed^ = true}
		return nil, 0, true, false
	}
	n, read := read_fd_exact(file, buf)
	extra: [1]u8
	excess, at_end := read_fd_exact(file, extra[:])
	after, after_ok := fd_meta(file)
	named, again_ok, again := named_meta(fd, cptr(&c))
	if !read || !at_end || excess != 0 || u64(n) != m.size || !after_ok || after.size != m.size || !again_ok || !again || named.inode != m.inode {
		delete(buf)
		return nil, 0, true, false
	}
	return buf, m.inode, true, true
}

@(private)
Marker :: enum u8 {
	Absent,
	Sealed,
	Pending,
	Bad,
}

@(private)
owner_marker :: proc(fd: i32, device: u64, old, proposed: ^[DIGEST_HEX]u8, old_absent: ^bool, allocation_failed: ^bool = nil) -> Marker {
	data, _, found, ok := owner_read_file(fd, device, OWNER_MARKER, MARKER_MAX, allocation_failed)
	defer delete(data)
	if !ok {return .Bad}
	if !found {return .Absent}
	text := string(data)
	if text == MARKER_SEALED {return .Sealed}
	if len(text) <= len(MARKER_PENDING) || text[:len(MARKER_PENDING)] != MARKER_PENDING {return .Bad}
	rest := text[len(MARKER_PENDING):]
	line := len(MARKER_ABSENT_IMAGE)
	old_absent^ = len(rest) > line && rest[:line] == MARKER_ABSENT_IMAGE
	if !old_absent^ {line = DIGEST_HEX}
	if len(rest) != line + 1 + DIGEST_HEX + 1 || rest[line] != '\n' || rest[len(rest) - 1] != '\n' {return .Bad}
	if !old_absent^ {copy(old[:], rest[:line])}
	copy(proposed[:], rest[line + 1:len(rest) - 1])
	return .Pending
}

// True when ROOT must be served by the shared owner. Damaged or ambiguous
// evidence is also true so that the owner fails closed. Nothing is written.
root_adopted :: proc(root: string) -> bool {
	fd, device, walked := walk_private_dir(root)
	if walked != .None {return false}
	defer close_fd(fd)
	return root_adopted_at(fd, device)
}

@(private)
root_adopted_at :: proc(fd: i32, device: u64, allocation_failed: ^bool = nil) -> bool {
	old, proposed: [DIGEST_HEX]u8
	old_absent: bool
	switch owner_marker(fd, device, &old, &proposed, &old_absent, allocation_failed) {
	case .Absent: return false
	case .Sealed, .Bad: return true
	case .Pending:
	}
	data, _, found, ok := owner_read_file(fd, device, CATALOG_NAME, SHARED_MAX_BYTES, allocation_failed)
	defer delete(data)
	if !ok {return true}
	if !found {return !old_absent}
	now: [DIGEST_HEX]u8
	digest_hex(data, &now)
	return old_absent || now != old
}

owner_end :: proc(txn: ^Owner_Txn) {
	for i in 0 ..< txn.lock_count {close_fd(txn.locks[i])}
	txn.lock_count = 0
	close_fd(txn.fd)
	txn.fd = -1
	if txn.state != nil {free(txn.state, txn.allocator)}
	txn.state = nil
}

@(private)
owner_parse :: proc(data: []u8, out: ^Shared, allocation_failed: ^bool = nil) -> bool {
	if len(data) == 0 {return false}
	scratch, err := make([]u8, len(data))
	if err != nil {
		if allocation_failed != nil {allocation_failed^ = true}
		return false
	}
	defer delete(scratch)
	return parse_shared(data, out, scratch)
}

// Lock ROOT and load the state. Reads never write. On failure nothing is held.
owner_begin :: proc(root: string, txn: ^Owner_Txn, allocator := context.allocator) -> Owner_Outcome {
	txn^ = {}
	txn.fd = -1
	store: Root_Store
	switch root_open(root, &store) {
	case .None:
	case .Busy: return .Unavailable
	case .Invalid_Operation, .Exhausted, .Conflict, .IO, .Uncertain: return .Io
	}
	txn.fd, txn.device, txn.root = store.fd, store.device, root
	txn.allocator = allocator
	state, err := new(Shared, allocator)
	if err != nil {
		owner_end(txn)
		return .Io
	}
	txn.state = state
	outcome := owner_load(txn)
	if outcome != .Admit {owner_end(txn)}
	return outcome
}

@(private)
owner_load :: proc(txn: ^Owner_Txn, allow_legacy := true, allocation_failed: ^bool = nil) -> Owner_Outcome {
	old, proposed: [DIGEST_HEX]u8
	old_absent: bool
	marker := owner_marker(txn.fd, txn.device, &old, &proposed, &old_absent, allocation_failed)
	if marker == .Bad {return .Io}
	data, inode, found, ok := owner_read_file(txn.fd, txn.device, CATALOG_NAME, SHARED_MAX_BYTES, allocation_failed)
	defer delete(data)
	if !ok {return .Io}
	txn.image_present, txn.image_inode = found, inode
	if found {digest_hex(data, &txn.old_digest)}
	switch marker {
	case .Sealed:
		if !found || !owner_parse(data, txn.state, allocation_failed) {return .Io}
		txn.adopted = true
		return .Admit
	case .Pending:
		if found && txn.old_digest == proposed {
			if !owner_parse(data, txn.state, allocation_failed) {return .Io}
			txn.adopted, txn.pending = true, true
			return .Admit
		}
		exact_old := !found if old_absent else (found && txn.old_digest == old)
		if !exact_old {return .Io}
	case .Absent:
	case .Bad: return .Io
	}
	if !allow_legacy {return .Io}
	return owner_load_older(txn, data, found)
}

// Build the baseline from an older index, or from the single default profile.
@(private)
owner_load_older :: proc(txn: ^Owner_Txn, data: []u8, indexed: bool) -> Owner_Outcome {
	catalog: Catalog
	if indexed {
		if !parse_catalog(data, &catalog) {return .Io}
	} else {
		catalog_initial(&catalog)
	}
	s := txn.state
	s.active, s.count = catalog.active, catalog.count
	highest := catalog.revision
	store := Root_Store{fd = txn.fd, device = txn.device, root = txn.root}
	for i in 0 ..< catalog.count {
		p: Profile
		switch member_open_locked(&store, &catalog.members[i], &p) {
		case .None:
		case .Busy: return .Unavailable
		case .Invalid_Operation, .Exhausted, .Conflict, .IO, .Uncertain: return .Io
		}
		// Keep the writer lock until owner_end.
		txn.locks[txn.lock_count] = p.dir
		txn.lock_count += 1
		settings, reason := read_settings(&p)
		close_fd(p.root)
		if reason != .None || settings.revision > u64(SHARED_MAX_REVISION) {return .Io}
		highest = max(highest, i64(settings.revision))
		s.members[i].name, s.members[i].generation = catalog.members[i].name, catalog.members[i].generation
		source := settings.admin
		record: ca.Record
		if source.n > 0 {
			if !ca.decode(admin_string(&source), &record) {return .Io}
			if record.port != 0 && s.port != 0 && record.port != s.port {return .Io}
			if record.enabled != .Unset && s.enabled != .Unset && record.enabled != s.enabled {return .Io}
		}
		if !shared_absorb(s, i, &settings) {return .Io}
	}
	// Independent older counters get one successor above their maximum.
	if indexed {
		if highest >= SHARED_MAX_REVISION {return .Io}
		highest += 1
	}
	s.revision = highest
	return .Admit
}

// Stage a fresh private generation and insert it. Only for an admitted fence.
owner_create :: proc(txn: ^Owner_Txn, name: string) -> Owner_Outcome {
	_, found := shared_find(txn.state, name)
	if !valid_name(name) || found || txn.state.count >= CATALOG_MAX_PROFILES {return .Invalid}
	store := Root_Store{fd = txn.fd, device = txn.device, root = txn.root}
	generation, reason := create_store(&store, name)
	if reason != .None {return .Io}
	return shared_create(txn.state, name, generation)
}

// Stage, sync and rename one ROOT file while the lock is held.
@(private)
owner_publish :: proc(txn: ^Owner_Txn, name: string, data: []u8) -> Owner_Outcome {
	stage := stage_name(name, ".stage.", staging_ticket())
	target := cname(name)
	if !stage.ok || !target.ok {return .Io}
	fd := i32(posix.openat(posix.FD(txn.fd), cptr(&stage), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .Io}
	defer close_fd(fd)
	renamed := false
	defer if !renamed {unlink_name(txn.fd, &stage)}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {return .Io}
	if _, ok := file_private(fd, txn.device); !ok {return .Io}
	if fault_hit(.Write) {
		_ = write_fd_all(fd, data[:len(data) / 2])
		return .Io
	}
	if !write_fd_all(fd, data) || posix.fsync(posix.FD(fd)) != .OK || !fullsync(fd) {return .Io}
	staged, staged_ok := file_private(fd, txn.device)
	named, named_ok, named_found := named_meta(txn.fd, cptr(&stage))
	if !staged_ok || !named_ok || !named_found || named.inode != staged.inode || named.size != u64(len(data)) {return .Io}
	store := Root_Store{fd = txn.fd, device = txn.device, root = txn.root}
	if !root_still_pinned(&store) {return .Io}
	_, probe_ok, present := named_meta(txn.fd, cptr(&target))
	if !probe_ok {return .Io}
	if present {
		if posix.renameat(posix.FD(txn.fd), cptr(&stage), posix.FD(txn.fd), cptr(&target)) != .OK {return .Io}
	} else if lc_renameatx(txn.fd, cptr(&stage), txn.fd, cptr(&target), RENAME_EXCL) != 0 {
		return .Io
	}
	renamed = true
	if owner_fault_hit(.Dir_Sync) || posix.fsync(posix.FD(txn.fd)) != .OK {return .Uncertain}
	return .Admit
}

// The published image is still the one that was loaded.
@(private)
owner_image_unchanged :: proc(txn: ^Owner_Txn) -> bool {
	c := cname(CATALOG_NAME)
	m, ok, found := named_meta(txn.fd, cptr(&c))
	if !ok || found != txn.image_present {return false}
	return !found || m.inode == txn.image_inode
}

// Publish the staged state. Admit means confirmed durable. Uncertain means the
// new image may be visible and the caller must reread and never compensate.
owner_commit :: proc(txn: ^Owner_Txn) -> Owner_Outcome {
	image := make([]u8, SHARED_MAX_BYTES)
	defer delete(image)
	n, fits := render_shared(txn.state, image)
	if !fits || !owner_image_unchanged(txn) {return .Io}
	data := image[:n]
	sealed := transmute([]u8)string(MARKER_SEALED)
	// Finish the interrupted candidate before anything newer replaces it.
	if txn.pending {
		if posix.fsync(posix.FD(txn.fd)) != .OK || owner_publish(txn, OWNER_MARKER, sealed) != .Admit {return .Io}
		txn.pending = false
	}
	adopting := !txn.adopted
	if adopting {
		if owner_fault_hit(.Before_Marker) {return .Io}
		marker: [MARKER_MAX]u8
		proposed: [DIGEST_HEX]u8
		digest_hex(data, &proposed)
		i := copy(marker[:], MARKER_PENDING)
		if txn.image_present {
			i += copy(marker[i:], string(txn.old_digest[:]))
		} else {
			i += copy(marker[i:], MARKER_ABSENT_IMAGE)
		}
		marker[i] = '\n'
		i += 1
		i += copy(marker[i:], string(proposed[:]))
		marker[i] = '\n'
		i += 1
		if owner_publish(txn, OWNER_MARKER, marker[:i]) != .Admit {return .Io}
	}
	if owner_fault_hit(.Before_Rename) {return .Io}
	outcome := owner_publish(txn, CATALOG_NAME, data)
	if outcome != .Admit && outcome != .Uncertain {return outcome}
	if owner_fault_hit(.After_Rename) {return .Uncertain}
	if outcome == .Uncertain {
		// Retry the sync only for the exact proposed bytes.
		visible, _, found, ok := owner_read_file(txn.fd, txn.device, CATALOG_NAME, SHARED_MAX_BYTES)
		defer delete(visible)
		if !ok || !found || string(visible) != string(data) || posix.fsync(posix.FD(txn.fd)) != .OK {return .Uncertain}
	}
	if adopting && owner_publish(txn, OWNER_MARKER, sealed) != .Admit {return .Uncertain}
	txn.adopted = true
	return .Admit
}

@(private)
owner_reason :: proc(o: Owner_Outcome) -> Reason {
	switch o {
	case .Admit: return .None
	case .Denied: return .Unsafe
	case .Conflict: return .Stale
	case .Exhausted: return .Exhausted
	case .Invalid: return .Invalid
	case .Unavailable: return .Busy
	case .Io: return .IO
	case .Uncertain: return .Uncertain
	}
	return .IO
}

// A generation directory of an adopted ROOT is not a public locator.
@(private)
owner_bypass :: proc(loc: ^Locator) -> bool {
	root := locator_root(loc)
	slash := len(root) - 1
	for slash > 0 && root[slash] != '/' {slash -= 1}
	leaf := root[slash + 1:]
	if slash <= 0 || len(leaf) < 3 || leaf[:3] != ".g-" {return false}
	return root_adopted(root[:slash])
}

// The member's settings through the shared image. Missing for a non-member.
@(private)
owner_inspect :: proc(loc: ^Locator) -> (s: Settings, r: Reason) {
	txn: Owner_Txn
	if o := owner_begin(locator_root(loc), &txn); o != .Admit {return {}, owner_reason(o)}
	defer owner_end(&txn)
	index, found := shared_find(txn.state, locator_name(loc))
	if !found {return {}, .Missing}
	out, ok := shared_project(txn.state, index)
	if !ok {return {}, .Invalid}
	return out, .None
}

// The older writers on an adopted ROOT. change edits a projected copy.
@(private)
owner_update :: proc(loc: ^Locator, expected: u64, change: proc(ctx: rawptr, settings: ^Settings) -> Reason, ctx: rawptr) -> (s: Settings, r: Reason) {
	txn: Owner_Txn
	if o := owner_begin(locator_root(loc), &txn); o != .Admit {return {}, owner_reason(o)}
	defer owner_end(&txn)
	index, found := shared_find(txn.state, locator_name(loc))
	if !found {return {}, .Missing}
	return owner_apply(&txn, index, expected, change, ctx)
}

// Change one member inside a held transaction and commit it.
@(private)
owner_apply :: proc(txn: ^Owner_Txn, index: int, expected: u64, change: proc(ctx: rawptr, settings: ^Settings) -> Reason, ctx: rawptr) -> (s: Settings, r: Reason) {
	if expected != u64(txn.state.revision) {return {}, .Stale}
	if txn.state.revision >= SHARED_MAX_REVISION {return {}, .Exhausted}
	next, ok := shared_project(txn.state, index)
	if !ok {return {}, .Invalid}
	if r = change(ctx, &next); r != .None {return {}, r}
	if o := shared_store(txn.state, index, &next); o != .Admit {
		return {}, .Bad_Value if o == .Invalid else owner_reason(o)
	}
	o := owner_commit(txn)
	if o != .Admit && o != .Uncertain {return {}, owner_reason(o)}
	next.revision = u64(txn.state.revision)
	return next, owner_reason(o)
}

// set_observed_appearance on an adopted ROOT: one transaction holds the ROOT lock
// from the selection check to the commit.
@(private)
owner_observed_appearance :: proc(root: string, seen: Observed_Selection, color: Color) -> (s: Settings, r: Reason) {
	txn: Owner_Txn
	if o := owner_begin(root, &txn); o != .Admit {return {}, owner_reason(o)}
	defer owner_end(&txn)
	catalog: Catalog
	shared_catalog(txn.state, &catalog)
	if !selection_current(&catalog, seen) {return {}, .Stale}
	index, found := shared_find(txn.state, seen.active)
	if !found {return {}, .Missing}
	color := color
	return owner_apply(&txn, index, seen.settings_revision, proc(ctx: rawptr, settings: ^Settings) -> Reason {
		settings.color = (cast(^Color)ctx)^
		return .None
	}, &color)
}

// The root that holds one member's data directories, written into dst. It is
// the locator root unless an adopted member lives in a generation.
data_root :: proc(loc: ^Locator, dst: []u8) -> (string, bool) {
	root := locator_root(loc)
	if !root_adopted(root) {
		if len(root) > len(dst) {return "", false}
		return string(dst[:copy(dst, root)]), true
	}
	txn: Owner_Txn
	if owner_begin(root, &txn) != .Admit {return "", false}
	defer owner_end(&txn)
	index, found := shared_find(txn.state, locator_name(loc))
	if !found {return "", false}
	return member_root(dst, root, txn.state.members[index].generation)
}
