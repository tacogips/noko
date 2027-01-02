#+build darwin
package localconfig

// Catalog transactions over one private ROOT. Every decision runs under the
// exclusive ROOT directory lock. Involved profiles are then locked in name
// order with the writer lock of set. The index rename is the only visibility
// point. A new store lives in a fresh ROOT/.g-HEX/NAME generation that is
// never adopted, reused or removed.

import "core:crypto"
import "core:sys/posix"

@(private = "file")
GENERATION_PREFIX :: ".g-"

Catalog_Fault :: enum u8 {
	None,
	Mkdir, // generation directory create
	Store_Sync, // sync of the new directories through ROOT
	Stage, // index staging create
	Short_Write,
	File_Sync,
	Rename,
	Dir_Sync, // after a successful index rename
}

when FAULTS {
	@(private)
	catalog_fault_next: Catalog_Fault
	@(private)
	generation_next: u64

	// Arm one failure of the given step; it is consumed when hit.
	inject_catalog_fault :: proc(f: Catalog_Fault) {
		catalog_fault_next = f
	}

	// Force the next drawn generation, to exercise a collision.
	inject_generation :: proc(value: u64) {
		generation_next = value
	}
}

@(private = "file")
catalog_fault_hit :: proc(f: Catalog_Fault) -> bool {
	when FAULTS {
		if catalog_fault_next == f {
			catalog_fault_next = .None
			return true
		}
	}
	return false
}

@(private)
draw_generation :: proc() -> u64 {
	when FAULTS {
		if generation_next != 0 {
			v := generation_next
			generation_next = 0
			return v
		}
	}
	bytes: [8]u8
	v: u64
	for v == 0 {
		crypto.rand_bytes(bytes[:])
		for b in bytes {v = v << 8 | u64(b)}
	}
	return v
}

// Called with the complete next snapshot before anything is published. False
// aborts the change.
Catalog_Prepare_Proc :: #type proc(ctx: rawptr, next: ^Catalog) -> bool

// One pinned and locked ROOT with what was read from its index.
@(private)
Root_Store :: struct {
	fd:            i32,
	device:        u64,
	root:          string,
	index_present: bool,
	index_inode:   u64,
}

@(private)
root_close :: proc(s: ^Root_Store) {
	close_fd(s.fd)
	s.fd = -1
}

@(private)
root_open :: proc(root: string, s: ^Root_Store, lock_attempts := 400) -> Catalog_Reason {
	s.fd = -1
	s.root = root
	// The default member must resolve, so this also bounds the ROOT spelling.
	if _, r := resolve(root, CATALOG_DEFAULT_PROFILE); r != .None {return .IO}
	fd, device, walked := walk_private_dir(root)
	if walked != .None {return .IO}
	s.fd, s.device = fd, device
	for _ in 0 ..< lock_attempts {
		if lc_flock(fd, 2 | 4) == 0 {return .None} // LOCK_EX | LOCK_NB
		err := lc_errno()^
		if err == EINTR {continue}
		if err != EWOULDBLOCK {
			root_close(s)
			return .IO
		}
		if lock_attempts > 1 {lc_usleep(5000)}
	}
	root_close(s)
	return .Busy
}

@(private)
root_still_pinned :: proc(s: ^Root_Store) -> bool {
	_, ok := dir_private(s.fd)
	return ok && getpath_equals(s.fd, s.root)
}

// The localconfig root that holds one member's store, written into dst.
@(private)
member_root :: proc(dst: []u8, root: string, generation: u64) -> (string, bool) {
	if len(root) > len(dst) {return "", false}
	n := copy(dst, root)
	if generation != 0 {
		hex: [CATALOG_GENERATION_DIGITS]u8
		digits := format_generation(&hex, generation)
		if n + 1 + len(GENERATION_PREFIX) + len(digits) > len(dst) {return "", false}
		dst[n] = '/'
		n += 1
		n += copy(dst[n:], GENERATION_PREFIX)
		n += copy(dst[n:], digits)
	}
	return string(dst[:n]), true
}

@(private = "file")
member_locator :: proc(root: string, m: ^Catalog_Member) -> (loc: Locator, ok: bool) {
	buf: [MAX_PATH_BYTES]u8
	base := member_root(buf[:], root, m.generation) or_return
	r: Reason
	loc, r = resolve(base, name_string(&m.name))
	return loc, r == .None
}

// Open one member's store, take its writer lock and reread its settings. On
// None the caller owns p and its lock.
@(private)
member_open_locked :: proc(s: ^Root_Store, m: ^Catalog_Member, p: ^Profile, lock_attempts := 400) -> Catalog_Reason {
	p.root, p.dir = -1, -1
	loc, ok := member_locator(s.root, m)
	if !ok {return .IO}
	if open_profile(&loc, p) != .None {return .IO}
	reason: Catalog_Reason
	if p.device != s.device {
		reason = .IO
	} else if lr := lock_profile(p, lock_attempts); lr != .None {
		reason = .Busy if lr == .Busy else .IO
	} else if _, sr := read_settings(p); sr != .None {
		reason = .IO
	}
	if reason != .None {profile_close(p)}
	return reason
}

// Read the index alone. Only an absent index bootstraps revision zero with the
// single default member. No member store is opened.
@(private)
catalog_read_index :: proc(s: ^Root_Store, out: ^Catalog) -> Catalog_Reason {
	c := cname(CATALOG_NAME)
	_, ok, found := named_meta(s.fd, cptr(&c))
	if !ok {return .IO}
	s.index_present = found
	if !found {
		catalog_initial(out)
	} else {
		fd := i32(posix.openat(posix.FD(s.fd), cptr(&c), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if fd < 0 {return .IO}
		defer close_fd(fd)
		m, admitted := file_private(fd, s.device)
		if !admitted || m.size == 0 || m.size > CATALOG_MAX_BYTES {return .IO}
		buf: [CATALOG_MAX_BYTES + 1]u8
		n, read := read_fd_exact(fd, buf[:m.size + 1])
		if !read || u64(n) != m.size {return .IO}
		after, after_ok := fd_meta(fd)
		named, named_ok, named_found := named_meta(s.fd, cptr(&c))
		if !after_ok || after.size != m.size || !named_ok || !named_found || named.inode != m.inode || named.device != m.device {return .IO}
		if !parse_catalog(buf[:n], out) {return .IO}
		s.index_inode = m.inode
	}
	return .None
}

// Read the authoritative state. Every referenced store must be valid.
@(private)
catalog_load :: proc(s: ^Root_Store, out: ^Catalog, lock_attempts := 400) -> Catalog_Reason {
	if r := catalog_read_index(s, out); r != .None {return r}
	for i in 0 ..< out.count {
		p: Profile
		if r := member_open_locked(s, &out.members[i], &p, lock_attempts); r != .None {return r}
		profile_close(&p)
	}
	return .None
}

// Reload the persisted selection. Nothing is created or published.
catalog_observe :: proc(root: string, out: ^Catalog) -> Catalog_Reason {
	if root_adopted(root) {
		txn: Owner_Txn
		if o := owner_begin(root, &txn); o != .Admit {return .Busy if o == .Unavailable else .IO}
		defer owner_end(&txn)
		shared_catalog(txn.state, out)
		return .None
	}
	s: Root_Store
	if r := root_open(root, &s); r != .None {return r}
	defer root_close(&s)
	return catalog_load(&s, out)
}

// The store locator of one current member, for trusted callers. A name that is
// not a member is an invalid operation.
catalog_locator :: proc(root, name: string) -> (Locator, Catalog_Reason) {
	if root_adopted(root) {
		// Adopted members are addressed logically. No generation path escapes.
		members: Catalog
		if r := catalog_observe(root, &members); r != .None {return {}, r}
		if _, found := catalog_find(&members, name); !found {return {}, .Invalid_Operation}
		logical, reason := resolve(root, name)
		if reason != .None {return {}, .IO}
		return logical, .None
	}
	s: Root_Store
	if r := root_open(root, &s); r != .None {return {}, r}
	defer root_close(&s)
	current: Catalog
	if r := catalog_load(&s, &current); r != .None {return {}, r}
	index, found := catalog_find(&current, name)
	if !found {return {}, .Invalid_Operation}
	loc, ok := member_locator(root, &current.members[index])
	if !ok {return {}, .IO}
	return loc, .None
}

// Create one fresh private store and publish initial settings in it. Settings
// are built from initial_settings, never copied from another profile. A failed
// attempt leaves an unreachable generation that is never scanned or removed.
@(private)
create_store :: proc(s: ^Root_Store, name: string) -> (generation: u64, r: Catalog_Reason) {
	for _ in 0 ..< 8 {
		generation = draw_generation()
		buf: [MAX_PATH_BYTES]u8
		base, fits := member_root(buf[:], s.root, generation)
		if !fits {return 0, .IO}
		loc, resolved := resolve(base, name)
		if resolved != .None {return 0, .IO}
		dir := cname(base[len(s.root) + 1:])
		if !dir.ok {return 0, .IO}
		if catalog_fault_hit(.Mkdir) {return 0, .IO}
		if posix.mkdirat(posix.FD(s.fd), cptr(&dir), transmute(posix.mode_t)u16(0o700)) != .OK {
			if lc_errno()^ == EEXIST {continue} // never adopt a collision
			return 0, .IO
		}
		parent, parent_r := open_child_dir(s.fd, s.device, string(dir.buf[:len(base) - len(s.root) - 1]), base, true)
		if parent_r != .None {return 0, .IO}
		defer close_fd(parent)
		leaf := cname(name)
		if !leaf.ok || posix.mkdirat(posix.FD(parent), cptr(&leaf), transmute(posix.mode_t)u16(0o700)) != .OK {return 0, .IO}
		p := Profile{root = -1, dir = -1, device = s.device}
		full, joined := join_path(p.path_buf[:], base, locator_name(&loc), "")
		if !joined {return 0, .IO}
		p.path_n = len(full)
		store, store_r := open_child_dir(parent, s.device, name, full, true)
		if store_r != .None {return 0, .IO}
		p.dir = store
		defer profile_close(&p)
		settings := initial_settings()
		if publish(&p, &settings, true) != .None {return 0, .IO}
		if catalog_fault_hit(.Store_Sync) || posix.fsync(posix.FD(parent)) != .OK || posix.fsync(posix.FD(s.fd)) != .OK {return 0, .IO}
		return generation, .None
	}
	return 0, .IO
}

// The index is still the one that was loaded.
@(private = "file")
index_unchanged :: proc(s: ^Root_Store) -> bool {
	c := cname(CATALOG_NAME)
	m, ok, found := named_meta(s.fd, cptr(&c))
	if !ok || found != s.index_present {return false}
	return !found || m.inode == s.index_inode
}

// The name of a held member still leads to the pinned directory.
@(private = "file")
member_unchanged :: proc(s: ^Root_Store, m: ^Catalog_Member, held: ^Profile) -> bool {
	loc, ok := member_locator(s.root, m)
	if !ok {return false}
	again: Profile
	if open_profile(&loc, &again) != .None {return false}
	defer profile_close(&again)
	a, aok := fd_meta(held.dir)
	b, bok := fd_meta(again.dir)
	return aok && bok && a.inode == b.inode && a.device == b.device
}

// Stage, sync, recheck and rename the index. Failure before the rename leaves
// the published index unchanged and removes only the owned stage.
@(private = "file")
publish_index :: proc(s: ^Root_Store, next: ^Catalog) -> Catalog_Reason {
	image: [CATALOG_MAX_BYTES]u8
	n := render_catalog(next, &image)
	stage: Cname
	fd: i32 = -1
	for _ in 0 ..< 8 {
		stage = stage_name(CATALOG_NAME, ".", staging_ticket())
		if !stage.ok || catalog_fault_hit(.Stage) {return .IO}
		fd = i32(posix.openat(posix.FD(s.fd), cptr(&stage), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 {break}
		if lc_errno()^ != EEXIST {return .IO}
	}
	if fd < 0 {return .IO}
	defer close_fd(fd)
	renamed := false
	defer if !renamed {unlink_name(s.fd, &stage)}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {return .IO}
	if _, ok := file_private(fd, s.device); !ok {return .IO}
	data := image[:n]
	if catalog_fault_hit(.Short_Write) {
		_ = write_fd_all(fd, data[:n / 2])
		return .IO
	}
	if !write_fd_all(fd, data) {return .IO}
	if catalog_fault_hit(.File_Sync) || posix.fsync(posix.FD(fd)) != .OK || !fullsync(fd) {return .IO}
	staged, staged_ok := file_private(fd, s.device)
	named, named_ok, named_found := named_meta(s.fd, cptr(&stage))
	if !staged_ok || !named_ok || !named_found || named.inode != staged.inode || named.size != u64(n) {return .IO}
	if !root_still_pinned(s) || !index_unchanged(s) {return .IO}
	target := cname(CATALOG_NAME)
	if catalog_fault_hit(.Rename) {return .IO}
	if !s.index_present {
		if lc_renameatx(s.fd, cptr(&stage), s.fd, cptr(&target), RENAME_EXCL) != 0 {return .IO}
	} else if posix.renameat(posix.FD(s.fd), cptr(&stage), posix.FD(s.fd), cptr(&target)) != .OK {
		return .IO
	}
	renamed = true
	if catalog_fault_hit(.Dir_Sync) || posix.fsync(posix.FD(s.fd)) != .OK {return .Uncertain}
	return .None
}

@(private = "file")
catalog_change_shared :: proc(root: string, input: Catalog_Input, out: ^Catalog, prepare: Catalog_Prepare_Proc, ctx: rawptr) -> Catalog_Reason {
	txn: Owner_Txn
	if o := owner_begin(root, &txn); o != .Admit {return .Busy if o == .Unavailable else .IO}
	defer owner_end(&txn)
	current, next: Catalog
	shared_catalog(txn.state, &current)
	if r := decide_catalog(&current, input, max(u64), &next); r != .None {return r}
	outcome := Owner_Outcome.Invalid
	switch input.op {
	case .Create: outcome = owner_create(&txn, input.name)
	case .Switch: outcome = shared_switch(txn.state, input.name)
	case .Remove: outcome = shared_remove(txn.state, input.name)
	}
	if outcome != .Admit {return .Invalid_Operation if outcome == .Invalid else .IO}
	shared_catalog(txn.state, &next)
	if prepare != nil && !prepare(ctx, &next) {return .IO}
	#partial switch owner_commit(&txn) {
	case .Admit:
		out^ = next
		return .None
	case .Uncertain: return .Uncertain
	}
	return .IO
}

// Apply one fenced change. out is written only on None. Uncertain means the
// new index is visible but its durability is unknown, so the caller must
// reread and must not compensate.
catalog_change :: proc(root: string, input: Catalog_Input, out: ^Catalog, prepare: Catalog_Prepare_Proc = nil, ctx: rawptr = nil) -> Catalog_Reason {
	if root_adopted(root) {return catalog_change_shared(root, input, out, prepare, ctx)}
	s: Root_Store
	if r := root_open(root, &s); r != .None {return r}
	defer root_close(&s)
	if root_adopted(root) {return .Busy}
	current, next: Catalog
	if r := catalog_load(&s, &current); r != .None {return r}
	// Decide with a placeholder generation so nothing is created for a refusal.
	if r := decide_catalog(&current, input, max(u64), &next); r != .None {return r}

	// The involved members are the active one and the target of a switch or
	// removal. A new target has no store yet. Lock them in name order.
	involved: [2]int
	count := 0
	active_index, _ := catalog_find(&current, name_string(&current.active))
	involved[0] = active_index
	count = 1
	if input.op != .Create {
		target, found := catalog_find(&current, input.name)
		if found && target != active_index {
			involved[1] = target
			count = 2
			if target < active_index {involved[0], involved[1] = target, active_index}
		}
	}
	held: [2]Profile
	for &p in held {p.root, p.dir = -1, -1}
	defer for &p in held {profile_close(&p)}
	for i in 0 ..< count {
		if r := member_open_locked(&s, &current.members[involved[i]], &held[i]); r != .None {return r}
	}

	if input.op == .Create {
		generation, r := create_store(&s, input.name)
		if r != .None {return r}
		index, found := catalog_find(&next, input.name)
		if !found {return .IO}
		next.members[index].generation = generation
		if !valid_catalog(&next) {return .IO}
	}
	if prepare != nil && !prepare(ctx, &next) {return .IO}
	for i in 0 ..< count {
		if !member_unchanged(&s, &current.members[involved[i]], &held[i]) {return .IO}
	}
	if r := publish_index(&s, &next); r != .None {return r}
	out^ = next
	return .None
}

// Distinguish a genuinely empty profile root from an incomplete or invalid
// catalog. The check observes only the names that can establish configuration.
catalog_unconfigured :: proc(root: string) -> bool {
	s: Root_Store
	if root_open(root, &s) != .None {return false}
	empty := true
	for name in ([3]string{CATALOG_NAME, OWNER_MARKER, CATALOG_DEFAULT_PROFILE}) {
		c := cname(name)
		_, ok, found := named_meta(s.fd, cptr(&c))
		if !ok || found {empty = false; break}
	}
	current := root_still_pinned(&s)
	closed := posix.close(posix.FD(s.fd)) == .OK
	return empty && current && closed
}
