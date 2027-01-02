#+build darwin
package runhost

// Local repository boundary for finalization. The repository is pinned by
// descriptors, never repinned, and checked against a strict minimal layout
// before any Git process starts. The branch tip is read straight from the
// direct loose ref by descriptor. Git only verifies objects and publishes.

import gf "../gitfinalize"
import gs "../gitstep"
import "core:sys/posix"

@(private)
Gf_Repo :: struct {
	fd, git_fd:          i32,
	dev, ino, gdev, gino: u64,
	w:                   [32]u8,
}

@(private)
gf_repo_close :: proc(r: ^Gf_Repo) {
	close_fd(r.git_fd)
	close_fd(r.fd)
	r^ = {fd = -1, git_fd = -1}
}

@(private)
gf_encode_workspace :: proc(path: string, dev, ino, gdev, gino: u64) -> (w: [32]u8, ok: bool) {
	buf: [1024 + 5 + 32]u8
	if len(path) == 0 || len(path) > 1023 {return {}, false}
	buf[0] = 1
	n := u32(len(path))
	buf[1], buf[2], buf[3], buf[4] = u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)
	copy(buf[5:], path)
	at := 5 + len(path)
	for v in ([4]u64{dev, ino, gdev, gino}) {
		for j in 0 ..< 8 {
			buf[at + j] = u8(v >> uint(56 - 8 * j))
		}
		at += 8
	}
	return sha256(buf[:at]), true
}

// Pin the repository: canonical private directory plus a real private .git.
@(private)
gf_pin_repo :: proc(path: string, r: ^Gf_Repo) -> bool {
	r^ = {fd = -1, git_fd = -1}
	fd, dev, ino, reason := walk_root(path)
	if reason != .None {return false}
	r.fd, r.dev, r.ino = fd, dev, ino
	gfd, greason := open_named_dir(fd, ".git")
	if greason != .None {
		gf_repo_close(r)
		return false
	}
	r.git_fd = gfd
	gdev, gino, _, _, _, _, ok := fd_meta(gfd)
	if !ok || gino == 0 {
		gf_repo_close(r)
		return false
	}
	r.gdev, r.gino = gdev, gino
	w, wok := gf_encode_workspace(path, dev, ino, gdev, gino)
	if !wok {
		gf_repo_close(r)
		return false
	}
	r.w = w
	return true
}

// Recheck the names against the held descriptors and saved values.
@(private)
gf_repo_still_pinned :: proc(path: string, r: ^Gf_Repo) -> bool {
	fd, dev, ino, reason := walk_root(path)
	if reason != .None {return false}
	defer close_fd(fd)
	if dev != r.dev || ino != r.ino {return false}
	gfd, greason := open_named_dir(fd, ".git")
	if greason != .None {return false}
	defer close_fd(gfd)
	gdev, gino, _, _, _, _, ok := fd_meta(gfd)
	hdev, hino, _, _, _, _, hok := fd_meta(r.git_fd)
	return ok && hok && gdev == r.gdev && gino == r.gino && hdev == r.gdev && hino == r.gino
}

// Read one small regular file by name under a held directory, never
// following a final link. The file must belong to the effective user.
@(private)
gf_read_small :: proc(dir: i32, name: string, dst: []u8) -> (n: int, found: bool, ok: bool) {
	nbuf, nok := name_buffer(name)
	if !nok {return 0, false, false}
	fd := i32(sys_openat(posix.FD(dir), cname_of(&nbuf), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		if rh_errno()^ == ENOENT {return 0, false, true}
		return 0, true, false
	}
	defer close_fd(fd)
	_, _, links, size, uid, mode, mok := fd_meta(fd)
	if !mok || mode & 0o170000 != 0o100000 || uid != u32(posix.geteuid()) || links != 1 || int(size) > len(dst) {
		return 0, true, false
	}
	got, rok := read_exact_fd(fd, dst[:size])
	if !rok || got != int(size) {return 0, true, false}
	extra: [1]u8
	more, eok := read_exact_fd(fd, extra[:])
	if !eok || more != 0 {return 0, true, false}
	return int(size), true, true
}

// Open a directory chain below dir without following links.
@(private)
gf_open_chain :: proc(dir: i32, names: []string) -> (fd: i32, found: bool, ok: bool) {
	cur := i32(posix.dup(posix.FD(dir)))
	if cur < 0 {return -1, false, false}
	for name in names {
		nbuf, nok := name_buffer(name)
		if !nok {
			close_fd(cur)
			return -1, false, false
		}
		next := i32(sys_openat(posix.FD(cur), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		// Read before the close, which may overwrite it.
		err := rh_errno()^ if next < 0 else 0
		close_fd(cur)
		if next < 0 {
			if err == ENOENT {return -1, false, true}
			return -1, true, false
		}
		_, _, _, _, uid, mode, mok := fd_meta(next)
		if !mok || mode & 0o170000 != 0o040000 || uid != u32(posix.geteuid()) {
			close_fd(next)
			return -1, true, false
		}
		cur = next
	}
	return cur, true, true
}

// Observe the direct loose ref. Anything but one exact object line is unknown.
@(private)
gf_tip :: proc(r: ^Gf_Repo, ref: string, p, c: gf.Oid) -> gf.Tip {
	if !gf.ref_valid(ref) {return .Unknown}
	dir, found, ok := gf_open_chain(r.git_fd, {"refs", "heads", "noko-finalize"})
	if !ok {return .Unknown}
	if !found {return .Missing}
	defer close_fd(dir)
	buf: [64]u8
	n, ffound, fok := gf_read_small(dir, ref[len(gf.REF_PREFIX):], buf[:])
	if !fok {return .Unknown}
	if !ffound {return .Missing}
	if n != gf.OID_LEN + 1 || buf[gf.OID_LEN] != '\n' {return .Unknown}
	oid := string(buf[:gf.OID_LEN])
	if !gf.oid_valid(oid) {return .Unknown}
	pl, cl := p, c
	if oid == string(pl[:]) {return .Is_P}
	if oid == string(cl[:]) {return .Is_C}
	return .Other
}

@(private)
gf_exists_rel :: proc(dir: i32, rel: string) -> (exists: bool, uncertain: bool) {
	nbuf: [128]u8
	if len(rel) == 0 || len(rel) >= len(nbuf) {return false, true}
	copy(nbuf[:], rel)
	s: posix.stat_t
	if sys_lstatat(posix.FD(dir), cstring(&nbuf[0]), &s) == .OK {return true, false}
	if rh_errno()^ == ENOENT {return false, false}
	return false, true
}

// Allowed lines of the minimal local configuration. Nothing else is read by Git.
@(private)
gf_config_line_ok :: proc(line: string) -> bool {
	for allowed in ([]string{
		"[core]", "repositoryformatversion = 0", "filemode = true", "filemode = false", "bare = false",
		"logallrefupdates = true", "ignorecase = true", "precomposeunicode = true",
	}) {
		if line == allowed {return true}
	}
	return false
}

@(private)
gf_config_ok :: proc(r: ^Gf_Repo) -> bool {
	buf: [1024]u8
	n, found, ok := gf_read_small(r.git_fd, "config", buf[:])
	if !ok || !found || n == 0 {return false}
	text := string(buf[:n])
	start := 0
	for i in 0 ..= len(text) {
		if i == len(text) || text[i] == '\n' {
			line := text[start:i]
			for len(line) > 0 && (line[0] == '\t' || line[0] == ' ') {line = line[1:]}
			for len(line) > 0 && (line[len(line) - 1] == ' ' || line[len(line) - 1] == '\r') {line = line[:len(line) - 1]}
			if len(line) > 0 && !gf_config_line_ok(line) {return false}
			start = i + 1
		}
	}
	return true
}

// One no-follow stat of a ref file: zero when `out` was filled, else the errno.
// nil is the real call. A test or the driver build replaces the lookup of the
// target's own file; ctx is its own and is borrowed for the call.
@(private)
Gf_Stat :: #type proc(ctx: rawptr, dir: i32, name: cstring, out: ^posix.stat_t) -> i32

@(private = "file")
gf_native_stat :: proc(ctx: rawptr, dir: i32, name: cstring, out: ^posix.stat_t) -> i32 {
	if sys_lstatat(posix.FD(dir), name, out) == .OK {return 0}
	return i32(rh_errno()^)
}

@(private = "file")
Gf_Ident :: struct {
	dev, ino: u64,
}

@(private = "file")
Gf_Seen :: enum u8 {Uncertain, Absent, Present}

// Which file a ref name opens. Only ENOENT is absence. A failed or interrupted
// lookup and anything but an own regular file prove nothing.
@(private = "file")
gf_ref_identity :: proc(dir: i32, name: string, stat: Gf_Stat, ctx: rawptr) -> (id: Gf_Ident, seen: Gf_Seen) {
	nbuf, ok := name_buffer(name)
	if !ok {return {}, .Uncertain}
	look: Gf_Stat = gf_native_stat
	if stat != nil {look = stat}
	for _ in 0 ..= 16 {
		s: posix.stat_t
		err := look(ctx, dir, cname_of(&nbuf), &s)
		if err == 0 {
			dev, ino, _, _, uid, mode, mok := meta_of(s)
			if !mok || ino == 0 || mode & 0o170000 != 0o100000 || uid != u32(posix.geteuid()) {return {}, .Uncertain}
			return {dev, ino}, .Present
		}
		if err == ENOENT {return {}, .Absent}
		if err != EINTR {break}
	}
	return {}, .Uncertain
}

// Reject everything outside the supported ordinary files-backend layout.
// check_lock refuses a lock file of the target: at entry and at settlement, not
// while the prepared transaction holds it. live marks the two publication
// guards, where the target must be positively found.
@(private)
gf_layout_ok :: proc(r: ^Gf_Repo, ref: string, check_lock, live: bool, stat: Gf_Stat = nil, ctx: rawptr = nil) -> bool {
	if !gf_config_ok(r) {return false}
	for rel in ([]string{"objects/info/alternates", "info/grafts", "shallow", "refs/replace", "packed-refs", "worktrees", "commondir", "gitdir", "modules"}) {
		exists, uncertain := gf_exists_rel(r.git_fd, rel)
		if exists || uncertain {return false}
	}
	// A busy lock for this branch is never broken.
	if check_lock {
		lock: [gf.MAX_REF + 8]u8
		copy(lock[:], ref)
		copy(lock[len(ref):], ".lock")
		exists, uncertain := gf_exists_rel(r.git_fd, string(lock[:len(ref) + 5]))
		if exists || uncertain {return false}
	}
	return gf_head_ok(r, ref, live, stat, ctx)
}

// HEAD must be a symbolic reference to another local branch that is a direct
// ref or unborn. A symbolic or linked branch, or the target under another
// spelling, would move with the target while index and work tree stay. At entry
// a truly missing target is left to the tip observation; at a live guard the
// target must be there, and no failed lookup is ever read as absence.
@(private = "file")
gf_head_ok :: proc(r: ^Gf_Repo, ref: string, live: bool, stat: Gf_Stat, ctx: rawptr) -> bool {
	head: [256]u8
	n, found, ok := gf_read_small(r.git_fd, "HEAD", head[:])
	if !ok || !found || n < 17 {return false}
	text := string(head[:n])
	if text[:16] != "ref: refs/heads/" || text[n - 1] != '\n' {return false}
	branch := text[5:n - 1]
	// The whole name first: a missing leaf or parent must not admit a bad one.
	if branch == ref || !gs.branch_ok(branch) {return false}
	// Canonical components only, so each step opens exactly one entry.
	names: [32]string
	count, start := 0, 0
	for i in 0 ..= len(branch) {
		if i < len(branch) && branch[i] != '/' {continue}
		if count == len(names) {return false}
		names[count] = branch[start:i]
		count += 1
		start = i + 1
	}
	born := false
	mine: Gf_Ident
	dir, dfound, dok := gf_open_chain(r.git_fd, names[:count - 1])
	if !dok {return false}
	if dfound {
		defer close_fd(dir)
		leaf := names[count - 1]
		buf: [64]u8
		size, lfound, lok := gf_read_small(dir, leaf, buf[:])
		if !lok {return false}
		if lfound {
			if size != gf.OID_LEN + 1 || buf[gf.OID_LEN] != '\n' || !gf.oid_valid(string(buf[:gf.OID_LEN])) {return false}
			seen: Gf_Seen
			mine, seen = gf_ref_identity(dir, leaf, nil, nil)
			if seen != .Present {return false}
			born = true
		}
	}
	// An unborn branch names no file, so at entry there is nothing to compare.
	if !born && !live {return true}
	// A case or normalization alias reaches the target's own file.
	target, tfound, tok := gf_open_chain(r.git_fd, {"refs", "heads", "noko-finalize"})
	if !tok {return false}
	if !tfound {return !live}
	defer close_fd(target)
	theirs, seen := gf_ref_identity(target, ref[len(gf.REF_PREFIX):], stat, ctx)
	if seen == .Absent {return !live}
	if seen != .Present {return false}
	return !born || mine != theirs
}
