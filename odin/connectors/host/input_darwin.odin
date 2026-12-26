#+build darwin
package connector_host

// Confined input snapshot. The directory is walked exactly and must be private. The leaf
// is checked by stored spelling, single link, regular owner-only file with no ACL. The
// size is checked against the cap before any allocation or read. Bytes are read through
// EOF into owned storage, hashed once, and the named and opened identities are compared
// before and after. The same bytes go to the handler. Nothing reopens the path later.

import "base:runtime"
import "core:sys/posix"
import anydoc "../../anydoc"

Snapshot :: struct {
	bytes:  []u8, // the input, a view of owner
	owner:  []u8, // the whole read buffer, released by snapshot_release
	alloc:  runtime.Allocator, // owner's
	digest: Digest, // SHA-256 of bytes
	target: Digest, // binding over names, identities, size, change time and digest
	size:   u64,
}

// `a` keeps the earlier two-argument call form. The buffer is always freed through the
// allocator that made it, so `a` is not used.
snapshot_release :: proc(s: ^Snapshot, a: runtime.Allocator = {}) {
	if s.owner != nil {delete(s.owner, s.alloc)}
	s^ = {}
}

Cancel :: struct {
	ctx: rawptr,
	test: proc(ctx: rawptr) -> bool,
}

@(private)
is_cancelled :: proc(c: Cancel) -> bool {
	return c.test != nil && c.test(c.ctx)
}

// store_path may be empty. A non-empty store path must be disjoint from the input
// directory by identity and by spelling.
input_snapshot :: proc(dir_path, leaf: string, limit: u64, store: ^Store, c: Cancel, a: runtime.Allocator) -> (snap: Snapshot, why: Reason) {
	if !anydoc.name_ok(leaf) || len(leaf) > MAX_LEAF_BYTES {return {}, .Invalid_Request}
	if is_cancelled(c) {return {}, .Cancelled}
	dfd, dmeta, wwhy := walk_private_dir(dir_path)
	if wwhy != .None {return {}, wwhy}
	defer close_fd(dfd)
	if store != nil {
		sp := store_path(store)
		if (dmeta.device == store.dir_meta.device && dmeta.inode == store.dir_meta.inode) || under(sp, dir_path) || under(dir_path, sp) {
			return {}, .Unsafe
		}
	}
	cn := cname(leaf)
	if !cn.ok {return {}, .Invalid_Request}
	pre, pok, found := named_meta(dfd, cptr(&cn))
	if !pok {return {}, .IO}
	if !found {return {}, .Missing}
	if !file_ok(pre, dmeta) {return {}, .Unsafe}
	if !stored_name_equals(dfd, cptr(&cn), leaf) {return {}, .Unsafe}
	if pre.size > limit {return {}, .Limit}
	fd := i32(posix.openat(posix.FD(dfd), cptr(&cn), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return {}, open_error()}
	defer close_fd(fd)
	when FAULTS {
		if hook := input_opened; hook != nil {
			input_opened = nil
			hook(dfd, cptr(&cn))
		}
	}
	om, mok := fd_meta(fd)
	if !mok {return {}, .Unsafe}
	when FAULTS {
		if hook := input_described; hook != nil {
			input_described = nil
			hook(dfd, cptr(&cn))
		}
	}
	// A rename or unlink since the open takes the last name from the file that was
	// verified by name. That is a changed target, not a hard link. Every other
	// refusal still applies to it.
	unlinked := om.links == 0 && om.device == pre.device && om.inode == pre.inode
	checked := om
	if unlinked {checked.links = 1}
	if !file_ok(checked, dmeta) || !fd_acl_none(fd) {return {}, .Unsafe}
	if unlinked {return {}, .Target_Changed}
	if om.device != pre.device || om.inode != pre.inode || om.size != pre.size || om.ctime_s != pre.ctime_s || om.ctime_ns != pre.ctime_ns {return {}, .Target_Changed}
	size := int(pre.size)
	buf, err := make([]u8, size + 1, a)
	if err != nil {return {}, .Allocation}
	keep := false
	defer if !keep {delete(buf, a)}
	done, calls := 0, 0
	for done < size + 1 {
		if is_cancelled(c) {return {}, .Cancelled}
		if calls >= MAX_READ_CALLS {return {}, .Limit}
		calls += 1
		want := min(size + 1 - done, READ_CHUNK)
		n := posix.read(posix.FD(fd), raw_data(buf[done:]), uint(want))
		if n < 0 {
			if fs_errno()^ == EINTR {continue}
			return {}, .IO
		}
		if n == 0 {break}
		done += int(n)
	}
	if done != size {return {}, .Target_Changed} // short read or growth
	am, aok := fd_meta(fd)
	nm, nok, nfound := named_meta(dfd, cptr(&cn))
	if !aok || !nok || !nfound || am.size != om.size || am.inode != om.inode || am.device != om.device ||
	   am.ctime_s != om.ctime_s || am.ctime_ns != om.ctime_ns || am.mtime_s != om.mtime_s || am.mtime_ns != om.mtime_ns ||
	   nm.inode != om.inode || nm.device != om.device || nm.links != 1 || nm.size != om.size || nm.ctime_s != om.ctime_s || nm.ctime_ns != om.ctime_ns {
		return {}, .Target_Changed
	}
	if _, ok := dir_private(dfd); !ok || !getpath_equals(dfd, dir_path) {return {}, .Target_Changed}
	snap.owner = buf
	snap.alloc = a
	snap.bytes = buf[:size]
	snap.size = u64(size)
	snap.digest = sha256(snap.bytes)
	hs: Hasher
	hasher_init(&hs)
	h_text(&hs, "noko.connector.target/1")
	h_text(&hs, dir_path)
	h_u64(&hs, dmeta.device)
	h_u64(&hs, dmeta.inode)
	h_text(&hs, leaf)
	h_u64(&hs, om.device)
	h_u64(&hs, om.inode)
	h_u64(&hs, om.size)
	h_u64(&hs, u64(om.ctime_s))
	h_u64(&hs, u64(om.ctime_ns))
	h_bytes(&hs, snap.digest[:])
	snap.target = h_final(&hs)
	keep = true
	return snap, .None
}

@(private)
file_ok :: proc(m: Meta, dir: Meta) -> bool {
	return m.mode & S_IFMT == S_IFREG && m.mode & 0o077 == 0 && m.uid == u32(posix.geteuid()) && m.links == 1 && m.device == dir.device
}

// a is a path component prefix of b, or equal.
@(private)
under :: proc(a, b: string) -> bool {
	if len(a) < len(b) {return false}
	if a[:len(b)] != b {return false}
	return len(a) == len(b) || a[len(b)] == '/' || b == "/"
}
