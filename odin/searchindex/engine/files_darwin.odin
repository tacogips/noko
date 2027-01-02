#+build darwin
package searchindex_engine

// Darwin file primitives. Every name is opened relative to a descriptor the
// caller or this package pinned, without following links, and every file must
// be a private regular file with one link owned by the caller.

import "core:c"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import darwinfs "../../darwinfs"

foreign import si_libc "system:c"

@(default_calling_convention = "c")
foreign si_libc {
	@(private, link_name = "__error")
	si_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	si_flock :: proc(fd: i32, op: i32) -> i32 ---
}

@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
EEXIST :: 17
@(private)
EWOULDBLOCK :: 35
@(private)
LOCK_SH :: 1
@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
LOCK_UN :: 8
@(private)
CHUNK :: 64 * 1024

@(private)
Meta :: struct {
	dev, ino, links, size: u64,
	uid, mode:             u32,
}

@(private)
fd_meta :: proc(fd: i32) -> (m: Meta, ok: bool) {
	for attempt in 0 ..= 16 {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK {
			if st.st_size < 0 {return {}, false}
			return Meta{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(st.st_size), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}, true
		}
		if si_errno()^ != EINTR || attempt == 16 {return {}, false}
	}
	return {}, false
}

@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, found: bool, ok: bool) {
	for attempt in 0 ..= 16 {
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
			if st.st_size < 0 {return {}, true, false}
			return Meta{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(st.st_size), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}, true, true
		}
		err := si_errno()^
		if err == ENOENT {return {}, false, true}
		if err != EINTR || attempt == 16 {return {}, false, false}
	}
	return {}, false, false
}

@(private)
dir_private :: proc(m: Meta) -> bool {
	return m.mode == 0o040700 && m.uid == u32(posix.geteuid())
}

@(private)
file_private :: proc(m: Meta) -> bool {
	return m.mode == 0o100600 && m.links == 1 && m.uid == u32(posix.geteuid())
}

// The directory the caller handed over must itself be private.
dir_checked :: proc(d: Dir) -> Failure {
	m, ok := fd_meta(d.fd)
	if d.fd < 0 || !ok || !dir_private(m) || len(d.path) == 0 {return .Inaccessible}
	return .None
}

@(private)
Name :: struct {
	buf: [96]u8,
}

@(private)
cname :: proc(n: ^Name, s: string) -> cstring {
	k := copy(n.buf[:len(n.buf) - 1], s)
	n.buf[k] = 0
	return cstring(&n.buf[0])
}

@(private)
gen_cname :: proc(n: ^Name, id: u64) -> cstring {
	s := fmt.bprintf(n.buf[:len(n.buf) - 1], "gen-%d", id)
	n.buf[len(s)] = 0
	return cstring(&n.buf[0])
}

// The id of a directory name exactly as gen_cname writes it. Any other
// spelling is foreign.
@(private)
gen_id :: proc "contextless" (name: string) -> (id: u64, ok: bool) {
	if len(name) < 5 || name[:4] != "gen-" || name[4] == '0' {return 0, false}
	for i in 4 ..< len(name) {
		if name[i] < '0' || name[i] > '9' {return 0, false}
		digit := u64(name[i] - '0')
		if id > (max(u64) - digit) / 10 {return 0, false}
		id = id * 10 + digit
	}
	return id, true
}

// Where the older sweep stands: the ids [next, upper) are left in this pass.
@(private)
Sweep_Cursor :: struct {
	next, upper: u64,
}

@(private)
SWEEP_MAGIC :: "sweep 1\n"
@(private)
SWEEP_BYTES :: 64
// Stage names tried: a foreign or left-over file at one must not stop a write.
@(private)
STAGE_TRIES :: 8

@(private)
sweep_text :: proc(buf: []u8, c: Sweep_Cursor) -> string {
	return fmt.bprintf(buf, "%s%d %d\n", SWEEP_MAGIC, c.next, c.upper)
}

@(private)
Cursor_State :: enum u8 {
	Unusable, // foreign, damaged or unreadable: left alone, nothing is saved
	Absent,
	Valid,
}

// What held the cursor name, kept apart from the cursor that then advances.
// `meta` and `text` are those of a valid file, read through its descriptor.
@(private)
Cursor_Seen :: struct {
	state: Cursor_State,
	meta:  Meta,
	text:  [SWEEP_BYTES]u8,
}

// The saved cursor. Only a private single-link file with exactly the spelling
// written here is valid. A cursor only chooses which ids are examined.
@(private)
load_cursor :: proc(dir: Dir) -> (Sweep_Cursor, Cursor_Seen) {
	n: Name
	fd, m, f := open_private(dir.fd, cname(&n, SWEEP_NAME))
	if f == .Missing {return {}, {state = .Absent}}
	if f != .None {return {}, {}}
	defer posix.close(posix.FD(fd))
	if m.size == 0 || m.size > SWEEP_BYTES {return {}, {}}
	seen := Cursor_Seen{state = .Valid, meta = m}
	if !read_exact(fd, seen.text[:m.size]) {return {}, {}}
	text := string(seen.text[:m.size])
	if !strings.has_prefix(text, SWEEP_MAGIC) {return {}, {}}
	rest := text[len(SWEEP_MAGIC):]
	space := strings.index_byte(rest, ' ')
	if space < 0 || rest[len(rest) - 1] != '\n' {return {}, {}}
	next, next_ok := strconv.parse_u64(rest[:space], 10)
	upper, upper_ok := strconv.parse_u64(rest[space + 1:len(rest) - 1], 10)
	if !next_ok || !upper_ok || next < 1 || next > upper {return {}, {}}
	read := Sweep_Cursor{next, upper}
	buf: [SWEEP_BYTES]u8
	if sweep_text(buf[:], read) != text {return {}, {}}
	return read, seen
}

// Whether `name` still is the private single-link file that was written, with
// its identity and its length.
@(private)
stage_unchanged :: proc(dir: i32, name: cstring, made: Meta) -> bool {
	m, found, ok := named_meta(dir, name)
	return ok && found && file_private(m) && m == made
}

// Unlink a stage only while its name is the private file that was created.
@(private)
discard_stage :: proc(dir: i32, name: cstring, made: Meta) {
	if stage_unchanged(dir, name, made) {posix.unlinkat(posix.FD(dir), name, {})}
}

// Write `data` to a new private file under the first free stage name: `base`,
// then `base.1` to `base.7`, or `base.<salt>.1` to `base.<salt>.7` when `salt`
// is not zero. A salt that no earlier attempt used keeps left-over stages from
// ever filling the names. An occupant of a stage name is skipped, never
// changed. `name` points into `n`. A refused open, every name taken or a file
// that is not the private one just written is .Inaccessible; a failed write,
// flush or close is .Engine.
@(private)
stage_file :: proc(dir: i32, base: string, salt: u64, data: []u8, n: ^Name, hooks: ^Hooks) -> (name: cstring, staged: Meta, f: Failure) {
	for attempt in 0 ..< STAGE_TRIES {
		if attempt == 0 {
			name = cname(n, base)
		} else {
			made := salt == 0 ? fmt.bprintf(n.buf[:len(n.buf) - 1], "%s.%d", base, attempt) : fmt.bprintf(n.buf[:len(n.buf) - 1], "%s.%d.%d", base, salt, attempt)
			n.buf[len(made)] = 0
			name = cstring(&n.buf[0])
		}
		fd := i32(posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(PRIVATE_FILE_PERMISSIONS)))
		if fd < 0 {
			if si_errno()^ == EEXIST {continue}
			return nil, {}, .Inaccessible
		}
		wrote := posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(PRIVATE_FILE_PERMISSIONS)) == .OK && write_exact(fd, data) && flush(fd)
		if faulted(hooks, .Stage_Write, base) {wrote = false}
		// The identity comes from the descriptor, never from a later lookup.
		m, described := fd_meta(fd)
		closed := posix.close(posix.FD(fd)) == .OK
		if wrote && closed && described && file_private(m) && m.size == u64(len(data)) {return name, m, .None}
		if described {discard_stage(dir, name, m)}
		return nil, {}, wrote && closed ? Failure.Inaccessible : Failure.Engine
	}
	return nil, {}, .Inaccessible
}

// Replace the cursor that was `seen`, or install one where there was none.
// Losing it only repeats ids, so the directory is not flushed. An absent name is
// taken without replacing anything. A valid file is read again and replaced only
// while it is the same file with the same bytes. That check and the rename are
// not one step: it is the writer lock, which the caller holds, that keeps other
// writers out between them.
@(private)
save_cursor :: proc(dir: Dir, c: Sweep_Cursor, seen: Cursor_Seen, hooks: ^Hooks) {
	if seen.state == .Unusable {return}
	buf: [SWEEP_BYTES]u8
	text := sweep_text(buf[:], c)
	n, final: Name
	stage, staged, sf := stage_file(dir.fd, SWEEP_TMP, 0, transmute([]u8)text, &n, hooks)
	if sf != .None {return}
	if hooks != nil && hooks.installing != nil {hooks.installing(hooks.data)}
	unchanged := true
	if seen.state == .Valid {
		_, now := load_cursor(dir)
		unchanged = now.state == .Valid && now.meta == seen.meta && now.text == seen.text
	}
	// A substitute at the stage name stays where it is.
	if unchanged && stage_unchanged(dir.fd, stage, staged) {
		to := cname(&final, SWEEP_NAME)
		if seen.state == .Absent {
			if darwinfs.rename_exclusive(dir.fd, stage, dir.fd, to) {return}
		} else if posix.renameat(posix.FD(dir.fd), stage, posix.FD(dir.fd), to) == .OK {
			return
		}
	}
	discard_stage(dir.fd, stage, staged)
}

@(private)
FILE_TYPE_MASK :: 0o170000
@(private)
REGULAR_FILE :: 0o100000
@(private)
DIRECTORY_FILE :: 0o040000
@(private)
PRIVATE_FILE_PERMISSIONS :: 0o600

// Hako creates its database files with the caller's umask, so a file this
// package just had created inside its own fresh generation is narrowed to owner
// access before anything validates it. Only an owned single-link regular file
// reached without following links is changed. Published or copied files never
// pass through here: open_private still refuses any other mode.
@(private)
tighten_private :: proc(gen_fd: i32, name: string) -> Failure {
	n: Name
	path := cname(&n, name)
	nm, found, ok := named_meta(gen_fd, path)
	if !ok || !found {return .Inaccessible}
	fd := i32(posix.openat(posix.FD(gen_fd), path, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return .Inaccessible}
	defer posix.close(posix.FD(fd))
	om, mok := fd_meta(fd)
	if !mok || om.mode & FILE_TYPE_MASK != REGULAR_FILE || om.links != 1 || om.uid != u32(posix.geteuid()) || om.ino != nm.ino || om.dev != nm.dev {
		return .Inaccessible
	}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(PRIVATE_FILE_PERMISSIONS)) != .OK {return .Inaccessible}
	return .None
}

@(private)
read_exact :: proc(fd: i32, dst: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(dst) {
		remaining: int = len(dst) - done
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), c.size_t(uint(remaining)))
		if n < 0 {
			if si_errno()^ != EINTR || interrupted >= 16 {return false}
			interrupted += 1
			continue
		}
		if n == 0 {return false}
		done += int(n)
		interrupted = 0
	}
	return true
}

@(private)
write_exact :: proc(fd: i32, data: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(uint(remaining)))
		if n < 0 {
			if si_errno()^ != EINTR || interrupted >= 16 {return false}
			interrupted += 1
			continue
		}
		if n == 0 || int(n) > remaining {return false}
		done += int(n)
		interrupted = 0
	}
	return true
}

@(private)
flush :: proc(fd: i32) -> bool {
	return posix.fsync(posix.FD(fd)) == .OK
}

digest :: proc(data: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return
}

// Exact fingerprint of one prepared row. Lengths prefix both fields.
fingerprint :: proc(title, body: string) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	n: [16]u8
	for i in 0 ..< 8 {
		n[i] = u8(u64(len(title)) >> (8 * u64(i)))
		n[8 + i] = u8(u64(len(body)) >> (8 * u64(i)))
	}
	sha2.update(&ctx, n[:])
	sha2.update(&ctx, transmute([]u8)title)
	sha2.update(&ctx, transmute([]u8)body)
	sha2.final(&ctx, out[:])
	return
}

// Open a private regular file relative to dir. Missing is reported apart.
@(private)
open_private :: proc(dir: i32, name: cstring) -> (fd: i32, m: Meta, f: Failure) {
	nm, found, ok := named_meta(dir, name)
	if !ok {return -1, {}, .Inaccessible}
	if !found {return -1, {}, .Missing}
	fd = i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return -1, {}, .Inaccessible}
	om, mok := fd_meta(fd)
	if !mok || !file_private(om) || om.ino != nm.ino || om.dev != nm.dev {
		posix.close(posix.FD(fd))
		return -1, {}, .Inaccessible
	}
	return fd, om, .None
}

// Nothing is returned unless the close worked too. The first failure is kept.
@(private)
read_small :: proc(dir: i32, name: string, max_bytes: int, hooks: ^Hooks, allocator: mem.Allocator) -> (data: []u8, f: Failure) {
	n: Name
	fd, m, of := open_private(dir, cname(&n, name))
	if of != .None {return nil, of}
	buf: []u8
	switch {
	case m.size > u64(max_bytes):
		f = .Too_Large
	case m.size == 0:
		f = .Corrupt
	case:
		made, err := make([]u8, int(m.size), allocator)
		if err != .None {
			f = .Allocation
		} else {
			buf = made
			if !read_exact(fd, buf) {f = .Corrupt}
		}
	}
	if !close_checked(fd, hooks, .Validation_Close, name) && f == .None {f = .Engine}
	if f != .None {
		delete(buf, allocator)
		return nil, f
	}
	return buf, .None
}

// Streamed length and digest of a whole file, returned only when the close
// worked too. `site` names which close a test may report as failed.
@(private)
hash_named :: proc(dir: i32, name: string, hooks: ^Hooks, site: Fault_Site) -> (sum: [32]u8, length: u64, f: Failure) {
	n: Name
	fd, m, of := open_private(dir, cname(&n, name))
	if of != .None {return {}, 0, of}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	chunk: [CHUNK]u8
	total: u64
	if m.size > MAX_FILE_BYTES {f = .Too_Large}
	for f == .None && total < m.size {
		want := min(u64(CHUNK), m.size - total)
		if !read_exact(fd, chunk[:want]) {
			f = .Corrupt
			break
		}
		sha2.update(&ctx, chunk[:want])
		total += want
	}
	if !close_checked(fd, hooks, site, name) && f == .None {f = .Engine}
	if f != .None {return {}, 0, f}
	sha2.final(&ctx, sum[:])
	return sum, total, .None
}

@(private)
faulted :: proc(h: ^Hooks, site: Fault_Site, name: string) -> bool {
	return h != nil && h.faults != nil && h.faults(h.data, site, name)
}

// Release a descriptor and report whether that worked.
@(private)
close_checked :: proc(fd: i32, hooks: ^Hooks, site: Fault_Site, name: string) -> bool {
	closed := posix.close(posix.FD(fd)) == .OK
	return !faulted(hooks, site, name) && closed
}

@(private)
create_file :: proc(dir: i32, name: string, data: []u8, hooks: ^Hooks) -> Failure {
	n: Name
	fd := i32(posix.openat(posix.FD(dir), cname(&n, name), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .Inaccessible}
	wrote := write_exact(fd, data) && flush(fd)
	closed := close_checked(fd, hooks, .Manifest_Close, name)
	return wrote && closed ? Failure.None : Failure.Engine
}

// Independent copy of a closed base file, never a link.
@(private)
copy_file :: proc(src_dir, dst_dir: i32, name: string, hooks: ^Hooks) -> Failure {
	n: Name
	sfd, m, of := open_private(src_dir, cname(&n, name))
	if of != .None {return of}
	f := Failure.None
	dfd: i32 = -1
	if m.size > MAX_FILE_BYTES {
		f = .Too_Large
	} else {
		dfd = i32(posix.openat(posix.FD(dst_dir), cname(&n, name), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
		if dfd < 0 {f = .Inaccessible}
	}
	if f == .None {f = copy_bytes(sfd, dfd, m.size)}
	// Both closes run once; the first failure is the one reported.
	if dfd >= 0 && !close_checked(dfd, hooks, .Copy_Target_Close, name) && f == .None {f = .Engine}
	if !close_checked(sfd, hooks, .Copy_Source_Close, name) && f == .None {f = .Engine}
	return f
}

@(private)
copy_bytes :: proc(sfd, dfd: i32, size: u64) -> Failure {
	chunk: [CHUNK]u8
	total: u64
	for total < size {
		want := min(u64(CHUNK), size - total)
		if !read_exact(sfd, chunk[:want]) || !write_exact(dfd, chunk[:want]) {return .Engine}
		total += want
	}
	if !flush(dfd) {return .Engine}
	return .None
}

@(private)
unlink_file :: proc(dir: i32, name: string) {
	n: Name
	posix.unlinkat(posix.FD(dir), cname(&n, name), {})
}

@(private)
open_gen :: proc(dir: Dir, id: u64) -> (fd: i32, f: Failure) {
	n: Name
	fd = i32(posix.openat(posix.FD(dir.fd), gen_cname(&n, id), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {
		if si_errno()^ == ENOENT {return -1, .Missing}
		return -1, .Inaccessible
	}
	m, ok := fd_meta(fd)
	if !ok || !dir_private(m) {
		posix.close(posix.FD(fd))
		return -1, .Inaccessible
	}
	return fd, .None
}

@(private)
GEN_FILES := [?]string{"manifest", "literal.db", "word.db", "literal.db-journal", "word.db-journal"}

// Whether the name of generation `id` still is the private directory held by
// `gen_fd`. A check covers changes visible when it runs.
@(private)
gen_bound :: proc(dir: Dir, id: u64, gen_fd: i32) -> bool {
	n: Name
	held, ok := fd_meta(gen_fd)
	named, found, nok := named_meta(dir.fd, gen_cname(&n, id))
	return ok && nok && found && dir_private(named) && named.dev == held.dev && named.ino == held.ino
}

// Remove one generation directory and the files this package puts in it. A
// directory that was moved from its name keeps its files, and whatever holds
// the name instead is left alone.
@(private)
remove_gen :: proc(dir: Dir, id: u64, gen_fd: i32) {
	if !gen_bound(dir, id, gen_fd) {return}
	for name in GEN_FILES {unlink_file(gen_fd, name)}
	if !gen_bound(dir, id, gen_fd) {return}
	n: Name
	posix.unlinkat(posix.FD(dir.fd), gen_cname(&n, id), {.REMOVEDIR})
}

@(private)
db_path :: proc(dir: Dir, id: u64, mode: Mode, allocator: mem.Allocator) -> string {
	return fmt.aprintf("%s/gen-%d/%s", dir.path, id, mode == .Literal ? "literal.db" : "word.db", allocator = allocator)
}

@(private)
db_name :: proc "contextless" (mode: Mode) -> string {
	return mode == .Literal ? "literal.db" : "word.db"
}
