package pdfinspect

// Confined extraction. All filesystem effects go through `Fs`, a table of
// descriptor-relative operations. The real table is in fs_darwin.odin and
// tests wrap it to inject faults at the same boundary production uses.
//
// Flow: precompute the manifest and admit its budget, pin the granted
// directory, create a private staging directory inside it, write and close
// each file, reopen and compare every byte, then publish with one exclusive
// no-replace rename. Before the rename a failure leaves no published batch
// and removes only the entries this call created. After the rename nothing
// is rolled back. The decision at each step is `pub_step`.

import "core:mem"

Fs_Err :: enum u8 {
	None,
	Denied,
	Exists,
	Missing,
	Io,
	Unsupported,
}

File_Kind :: enum u8 {
	Other,
	Regular,
	Dir,
}

Stat_Info :: struct {
	kind:  File_Kind,
	dev:   u64,
	ino:   u64,
	size:  u64,
	nlink: u32,
	uid:   u32,
	mode:  u32, // permission bits only
}

Visit :: proc(user: rawptr, name: string) -> bool

Fs :: struct {
	ctx:         rawptr,
	open_root:   proc(ctx: rawptr, path: string) -> (fd: i32, err: Fs_Err),
	stat:        proc(ctx: rawptr, fd: i32) -> (info: Stat_Info, err: Fs_Err),
	euid:        proc(ctx: rawptr) -> u32,
	exists:      proc(ctx: rawptr, dir: i32, name: string) -> (found: bool, err: Fs_Err),
	mkdir:       proc(ctx: rawptr, dir: i32, name: string) -> (fd: i32, err: Fs_Err),
	create:      proc(ctx: rawptr, dir: i32, name: string) -> (fd: i32, err: Fs_Err),
	open_read:   proc(ctx: rawptr, dir: i32, name: string) -> (fd: i32, err: Fs_Err),
	write:       proc(ctx: rawptr, fd: i32, data: []u8) -> (n: int, err: Fs_Err),
	read:        proc(ctx: rawptr, fd: i32, buf: []u8) -> (n: int, err: Fs_Err),
	close:       proc(ctx: rawptr, fd: i32) -> Fs_Err,
	entries:     proc(ctx: rawptr, dir: i32, visit: Visit, user: rawptr) -> Fs_Err,
	rename_excl: proc(ctx: rawptr, dir: i32, from, to: string) -> Fs_Err,
	unlink:      proc(ctx: rawptr, dir: i32, name: string) -> Fs_Err,
	rmdir:       proc(ctx: rawptr, dir: i32, name: string) -> Fs_Err,
	cancelled:   proc(ctx: rawptr) -> bool,
}

Extract_Kind :: enum u8 {
	Attachments,
	Images,
}

Extract_Error :: enum u8 {
	None,
	Denied, // grant refused or lost (exit 3)
	Collision, // the destination exists or appeared (exit 3)
	Io, // filesystem failure or verification mismatch (exit 7)
	Limit, // see `failure.limit` (exit 5)
	Damaged, // see `failure.finding` (exit 4)
	No_Memory,
	Internal,
}

Extract_Outcome :: struct {
	err:     Extract_Error,
	failure: Failure,
	state:   Pub_State,
	files:   int,
	residue: bool, // cleanup failed: private staging entries may remain
}

@(private) STAGE_PREFIX :: ".pdfinspect-stage-"
@(private) MAX_STAGE_TRIES :: 32
@(private) COMPARE_CHUNK :: 64 << 10

// An absolute path of non-empty, non-dot components without NUL. The root
// itself and a trailing slash are refused.
grant_path_ok :: proc "contextless" (path: string) -> bool {
	if len(path) < 2 || len(path) > 1023 || path[0] != '/' {
		return false
	}
	start := 1
	for k in 1 ..= len(path) {
		if k == len(path) || path[k] == '/' {
			comp := path[start:k]
			if len(comp) == 0 || comp == "." || comp == ".." {
				return false
			}
			start = k + 1
		}
		if k < len(path) && path[k] == 0 {
			return false
		}
	}
	return true
}

@(private)
dest_name :: proc "contextless" (kind: Extract_Kind) -> string {
	return "attachments" if kind == .Attachments else "images"
}

@(private)
Entry_Check :: struct {
	count:    int,
	expected: int,
	images:   bool,
	bad:      bool,
	seen:     [MAX_FILES]bool,
}

@(private)
visit_entry :: proc(user: rawptr, name: string) -> bool {
	c := (^Entry_Check)(user)
	if name == "." || name == ".." {
		return true
	}
	leaf: [LEAF_BYTES]u8
	for k in 0 ..< c.expected {
		if leaf_name(leaf[:], c.images, k) == name && !c.seen[k] {
			c.seen[k] = true
			c.count += 1
			return true
		}
	}
	c.bad = true
	return true
}

@(private)
cleanup :: proc(fs: Fs, root, stage: i32, stage_name: string, made: int, images: bool) -> (residue: bool) {
	if stage >= 0 {
		leaf: [LEAF_BYTES]u8
		for k in 0 ..< made {
			if e := fs.unlink(fs.ctx, stage, leaf_name(leaf[:], images, k)); e != .None && e != .Missing {
				residue = true
			}
		}
		_ = fs.close(fs.ctx, stage)
		if e := fs.rmdir(fs.ctx, root, stage_name); e != .None && e != .Missing {
			residue = true
		}
	}
	return
}

@(private)
same_identity :: proc(x, y: Stat_Info) -> bool {
	return x.dev == y.dev && x.ino == y.ino && x.uid == y.uid && x.mode == y.mode && x.kind == y.kind
}

@(private)
write_all :: proc(fs: Fs, fd: i32, data: []u8) -> Fs_Err {
	off := 0
	for off < len(data) {
		n, err := fs.write(fs.ctx, fd, data[off:])
		if err != .None {
			return err
		}
		if n <= 0 || n > len(data) - off {
			return .Io
		}
		off += n
	}
	return .None
}

// Reopens one staged file without following links and compares it with the
// validated payload byte by byte, then requires end of file.
@(private)
verify_file :: proc(fs: Fs, stage: i32, name: string, payload: []u8, euid: u32, a: mem.Allocator) -> (ok: bool, err: Fs_Err, no_mem: bool) {
	fd, oerr := fs.open_read(fs.ctx, stage, name)
	if oerr != .None {
		return false, oerr, false
	}
	defer fs.close(fs.ctx, fd)
	info, serr := fs.stat(fs.ctx, fd)
	if serr != .None {
		return false, serr, false
	}
	if info.kind != .Regular || info.nlink != 1 || info.size != u64(len(payload)) || info.uid != euid {
		return false, .None, false
	}
	buf, merr := make([]u8, COMPARE_CHUNK, a)
	if merr != nil {
		return false, .None, true
	}
	defer delete(buf, a)
	off := 0
	for {
		n, rerr := fs.read(fs.ctx, fd, buf)
		if rerr != .None {
			return false, rerr, false
		}
		if n < 0 || n > len(buf) {
			return false, .Io, false
		}
		if n == 0 {
			break
		}
		if off + n > len(payload) {
			return false, .None, false
		}
		for k in 0 ..< n {
			if buf[k] != payload[off + k] {
				return false, .None, false
			}
		}
		off += n
	}
	return off == len(payload), .None, false
}

@(private)
fail_extract :: proc(st: Pub_State, e: Extract_Error, f: Failure = {}) -> Extract_Outcome {
	return Extract_Outcome{err = e, failure = f, state = st}
}

// Publishes the inventory of `kind` beneath the directory `root`. `bytes` is
// the snapshot that `ins` was read from. The caller reports the result and
// then records it with `pub_step(.Report)`.
extract :: proc(
	fs: Fs,
	root: string,
	kind: Extract_Kind,
	bytes: []u8,
	ins: Inspection,
	budget: ^Budget,
	a: mem.Allocator,
) -> Extract_Outcome {
	images := kind == .Images
	count := len(ins.images) if images else len(ins.attachments)
	st := pub_init()

	if !grant_path_ok(root) {
		return fail_extract(st, .Denied)
	}
	if fs.cancelled(fs.ctx) {
		return fail_extract(st, .Io)
	}

	// Manifest first. Nothing is touched before the budget admits it.
	total: u64
	for k in 0 ..< count {
		if images {
			total += ins.images[k].decoded
		} else {
			total += ins.attachments[k].decoded
		}
	}
	if count > 0 {
		st = pub_step(st, Pub_Input{op = .Admit, used = budget.published, files = u64(count), bytes = total})
		if st.err != .None {
			return fail_extract(st, .Limit, limited(.Files if u64(count) > MAX_FILES else .Published))
		}
	}

	// Pin the granted directory.
	rfd, oerr := fs.open_root(fs.ctx, root)
	if oerr != .None {
		st = pub_step(st, Pub_Input{op = .Grant, ok = false})
		return fail_extract(st, .Denied if oerr == .Denied || oerr == .Missing else .Io)
	}
	defer fs.close(fs.ctx, rfd)
	euid := fs.euid(fs.ctx)
	pinned, perr := fs.stat(fs.ctx, rfd)
	if perr != .None {
		return fail_extract(st, .Io)
	}
	dest := dest_name(kind)
	found, eerr := fs.exists(fs.ctx, rfd, dest)
	if eerr != .None {
		return fail_extract(st, .Io)
	}
	granted := pinned.kind == .Dir && pinned.uid == euid && pinned.mode == 0o700 && !found
	if count == 0 {
		if !granted {
			return fail_extract(st, .Collision if found else .Denied)
		}
		return Extract_Outcome{state = st, files = 0}
	}
	st = pub_step(st, Pub_Input{op = .Grant, ok = granted})
	if !granted {
		return fail_extract(st, .Collision if found && pinned.kind == .Dir else .Denied)
	}

	// Staging directory, owned by this call.
	stage := i32(-1)
	stage_name_buf: [32]u8
	stage_name: string
	for attempt in 0 ..< MAX_STAGE_TRIES {
		n := copy(stage_name_buf[:], STAGE_PREFIX)
		stage_name_buf[n] = u8('0') + u8(attempt / 10)
		stage_name_buf[n + 1] = u8('0') + u8(attempt % 10)
		stage_name = string(stage_name_buf[:n + 2])
		fd, merr := fs.mkdir(fs.ctx, rfd, stage_name)
		if merr == .None {
			stage = fd
			break
		}
		if merr != .Exists {
			return fail_extract(st, .Io)
		}
	}
	if stage < 0 {
		return fail_extract(st, .Io)
	}

	payloads, perr2 := make([][]u8, count, a)
	if perr2 != nil {
		_ = cleanup(fs, rfd, stage, stage_name, 0, images)
		return fail_extract(st, .No_Memory)
	}
	made := 0
	defer {
		for p in payloads {
			if p != nil {
				delete(p, a)
			}
		}
		delete(payloads, a)
	}

	out := fail_extract(st, .None)
	leaf: [LEAF_BYTES]u8

	// Decode, create, write and close.
	for k in 0 ..< count {
		if fs.cancelled(fs.ctx) {
			out.err = .Io
			break
		}
		data: []u8
		df: Failure
		if images {
			r := ins.images[k]
			data, df = decode_row(bytes, r.enc_off, r.enc_len, r.flate, r.decoded, budget, a)
		} else {
			r := ins.attachments[k]
			data, df = decode_row(bytes, r.enc_off, r.enc_len, r.flate, r.decoded, budget, a)
		}
		if df.status != .Ok {
			out.err = map_failure(df)
			out.failure = df
			break
		}
		payloads[k] = data
		fd, cerr := fs.create(fs.ctx, stage, leaf_name(leaf[:], images, k))
		if cerr != .None {
			out.err = .Io
			break
		}
		made += 1
		werr := write_all(fs, fd, data)
		cl := fs.close(fs.ctx, fd)
		if werr != .None || cl != .None {
			out.err = .Io
			break
		}
	}
	if out.err == .None {
		st = pub_step(st, Pub_Input{op = .Stage, files = u64(made)})
		if st.err != .None {
			out.err = .Io
		}
	}

	// Verify the complete staged set.
	if out.err == .None {
		all_equal := true
		verified := 0
		for k in 0 ..< count {
			if fs.cancelled(fs.ctx) {
				out.err = .Io
				break
			}
			ok, verr, nomem := verify_file(fs, stage, leaf_name(leaf[:], images, k), payloads[k], euid, a)
			if nomem {
				out.err = .No_Memory
				break
			}
			if verr != .None {
				all_equal = false // a file that cannot be reopened counts as missing
				break
			}
			verified += 1
			if !ok {
				all_equal = false
			}
		}
		if out.err == .None {
			chk := Entry_Check{expected = count, images = images}
			if e := fs.entries(fs.ctx, stage, visit_entry, &chk); e != .None {
				out.err = .Io
			} else if chk.bad || chk.count != count {
				all_equal = false
			}
		}
		if out.err == .None {
			st = pub_step(st, Pub_Input{op = .Verify, files = u64(verified), ok = all_equal})
			if st.err != .None {
				out.err = .Io
			}
		}
	}

	// The granted directory must still be the pinned one.
	if out.err == .None {
		now, nerr := fs.stat(fs.ctx, rfd)
		if nerr != .None || !same_identity(pinned, now) {
			out.err = .Denied
		}
	}

	// Commit: one exclusive rename, allowed only by the decision.
	if out.err == .None {
		if !st.may_rename {
			out.err = .Internal
		} else {
			rerr := fs.rename_excl(fs.ctx, rfd, stage_name, dest)
			st = pub_step(st, Pub_Input{op = .Rename, ok = rerr == .None})
			switch {
			case st.committed:
				_ = fs.close(fs.ctx, stage)
				budget.published += total // admitted above, cannot exceed the cap
				return Extract_Outcome{state = st, files = count}
			case rerr == .Exists:
				out.err = .Collision
			case:
				out.err = .Io
			}
		}
	}

	out.state = st
	out.residue = cleanup(fs, rfd, stage, stage_name, made, images)
	return out
}

@(private)
map_failure :: proc(f: Failure) -> Extract_Error {
	switch f.status {
	case .Ok:          return .None
	case .Damaged, .Unsupported: return .Damaged
	case .Limit:       return .Limit
	case .Encrypted:   return .Damaged
	case .No_Memory:   return .No_Memory
	case .Internal:    return .Internal
	}
	return .Internal
}
