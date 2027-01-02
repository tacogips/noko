package pdfinspect

// Confined extraction. All filesystem effects go through `Fs`, a table of
// descriptor-relative operations. The real table is in fs_darwin.odin and
// tests wrap it to inject faults at the same boundary production uses.
//
// Flow: precompute the manifest and admit its budget, pin the granted
// directory, create a private staging directory inside it, write and close
// each file, reopen and compare every byte, then publish with one exclusive
// no-replace rename. The identity of the stage and of each file is recorded
// from the descriptor that created it. A name is verified, renamed or removed
// only while it still is that entry. Before the rename a failure leaves no
// published batch. After the rename nothing is rolled back, also when a
// directory then does not close: the outcome is committed with `Io`. The
// decision at each step is `pub_step`.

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
	// The entry `name` itself, a link not followed.
	stat_at:     proc(ctx: rawptr, dir: i32, name: string) -> (info: Stat_Info, err: Fs_Err),
	euid:        proc(ctx: rawptr) -> u32,
	exists:      proc(ctx: rawptr, dir: i32, name: string) -> (found: bool, err: Fs_Err),
	// `residue`: the call failed and what it made may remain.
	mkdir:       proc(ctx: rawptr, dir: i32, name: string) -> (fd: i32, err: Fs_Err, residue: bool),
	create:      proc(ctx: rawptr, dir: i32, name: string) -> (fd: i32, err: Fs_Err, residue: bool),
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
	// Not .None with `state.committed`: the batch is published, but a directory
	// did not close.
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
	parses:   int, // names parsed, counted in test builds only
}

// The index of a leaf exactly as `leaf_name` spells it for this kind, -1 for any
// other name.
@(private)
leaf_index :: proc "contextless" (name: string, images: bool, parses: ^int = nil) -> int {
	when ODIN_TEST {
		if parses != nil {
			parses^ += 1
		}
	}
	prefix := "image-" if images else "attachment-"
	DIGITS :: 4
	if len(name) != len(prefix) + DIGITS + len(".bin") || name[:len(prefix)] != prefix || name[len(prefix) + DIGITS:] != ".bin" {
		return -1
	}
	index := 0
	for k in len(prefix) ..< len(prefix) + DIGITS {
		if name[k] < '0' || name[k] > '9' {
			return -1
		}
		index = index * 10 + int(name[k] - '0')
	}
	return index
}

// Checks one listed name against the expected set, in constant work. The first
// entry that is not an expected, unseen leaf stops the listing.
@(private)
visit_entry :: proc(user: rawptr, name: string) -> bool {
	c := (^Entry_Check)(user)
	if name == "." || name == ".." {
		return true
	}
	index := leaf_index(name, c.images, &c.parses)
	if index < 0 || index >= min(c.expected, len(c.seen)) || c.seen[index] {
		c.bad = true
		return false
	}
	c.seen[index] = true
	c.count += 1
	return true
}

// One staged file: its payload, owned by `extract`, and what the descriptor
// that created it reported.
@(private)
Staged :: struct {
	payload: []u8,
	id:      Stat_Info,
	known:   bool,
}

@(private)
same_entry :: proc "contextless" (x, y: Stat_Info) -> bool {
	return x.dev == y.dev && x.ino == y.ino && x.uid == y.uid && x.kind == y.kind
}

@(private)
same_identity :: proc "contextless" (x, y: Stat_Info) -> bool {
	return same_entry(x, y) && x.mode == y.mode
}

// Whether `info` still is the file this call created as `id`: private, alone
// under one name and of `size` bytes. Shared with the writer of odin/pdfcli.
file_intact :: proc "contextless" (info, id: Stat_Info, known: bool, size: u64, euid: u32) -> bool {
	return known && same_entry(info, id) && info.kind == .Regular && info.nlink == 1 && info.uid == euid && info.mode == 0o600 && info.size == size
}

// The same for a private directory this call created.
dir_intact :: proc "contextless" (info, id: Stat_Info, known: bool, euid: u32) -> bool {
	return known && same_entry(info, id) && info.kind == .Dir && info.uid == euid && info.mode == 0o700
}

Held :: enum u8 {
	Gone,
	Ours,
	Unverified, // another entry, or one that cannot be told: it is left alone
}

// What the name holds now, a link not followed, compared with what this call
// created. Only `Ours` may be removed or renamed.
held_entry :: proc(fs: Fs, dir: i32, name: string, id: Stat_Info, known: bool) -> Held {
	now, err := fs.stat_at(fs.ctx, dir, name)
	if err == .Missing {
		return .Gone
	}
	if err != .None || !known || !same_entry(now, id) {
		return .Unverified
	}
	return .Ours
}

// Removes what this call created and can still recognise. `files` are the
// created ones only. Closes `stage`.
@(private)
cleanup :: proc(fs: Fs, root, stage: i32, stage_name: string, stage_id: Stat_Info, stage_known: bool, files: []Staged, images: bool) -> (residue: bool) {
	leaf: [LEAF_BYTES]u8
	for file, k in files {
		name := leaf_name(leaf[:], images, k)
		switch held_entry(fs, stage, name, file.id, file.known) {
		case .Gone:
		case .Ours:
			if e := fs.unlink(fs.ctx, stage, name); e != .None && e != .Missing {
				residue = true
			}
		case .Unverified:
			residue = true
		}
	}
	_ = fs.close(fs.ctx, stage)
	switch held_entry(fs, root, stage_name, stage_id, stage_known) {
	case .Gone:
	case .Ours:
		if e := fs.rmdir(fs.ctx, root, stage_name); e != .None && e != .Missing {
			residue = true
		}
	case .Unverified:
		residue = true
	}
	return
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

// Reopens one staged file without following links or blocking, requires the
// created file and compares it with the validated payload byte by byte, then
// requires end of file. A failed close is a failed verification.
@(private)
verify_file :: proc(fs: Fs, stage: i32, name: string, file: Staged, euid: u32, a: mem.Allocator) -> (ok: bool, err: Fs_Err, no_mem: bool) {
	fd, oerr := fs.open_read(fs.ctx, stage, name)
	if oerr != .None {
		return false, oerr, false
	}
	same, rerr, short := compare_file(fs, fd, file, euid, a)
	if cerr := fs.close(fs.ctx, fd); cerr != .None && rerr == .None {
		same, rerr = false, cerr
	}
	return same, rerr, short
}

@(private)
compare_file :: proc(fs: Fs, fd: i32, file: Staged, euid: u32, a: mem.Allocator) -> (ok: bool, err: Fs_Err, no_mem: bool) {
	info, serr := fs.stat(fs.ctx, fd)
	if serr != .None {
		return false, serr, false
	}
	if !file_intact(info, file.id, file.known, u64(len(file.payload)), euid) {
		return false, .None, false
	}
	payload := file.payload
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
	// Closed once: by the defer on a refusal, or explicitly on success, where a
	// failure counts.
	root_open := true
	defer if root_open {
		_ = fs.close(fs.ctx, rfd)
	}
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
		root_open = false
		if fs.close(fs.ctx, rfd) != .None {
			return fail_extract(st, .Io)
		}
		return Extract_Outcome{state = st, files = 0}
	}
	st = pub_step(st, Pub_Input{op = .Grant, ok = granted})
	if !granted {
		return fail_extract(st, .Collision if found && pinned.kind == .Dir else .Denied)
	}

	// The per-file table is admitted before anything exists on disk.
	files, terr := make([]Staged, count, a)
	if terr != nil {
		return fail_extract(st, .No_Memory)
	}
	defer {
		for file in files {
			delete(file.payload, a)
		}
		delete(files, a)
	}

	// Staging directory, owned by this call.
	stage := i32(-1)
	stage_name_buf: [32]u8
	stage_name: string
	left := false // a failed creation may have left something behind
	for attempt in 0 ..< MAX_STAGE_TRIES {
		n := copy(stage_name_buf[:], STAGE_PREFIX)
		stage_name_buf[n] = u8('0') + u8(attempt / 10)
		stage_name_buf[n + 1] = u8('0') + u8(attempt % 10)
		stage_name = string(stage_name_buf[:n + 2])
		fd, merr, partial := fs.mkdir(fs.ctx, rfd, stage_name)
		left ||= partial
		if merr == .None {
			stage = fd
			break
		}
		// Only a collision that made nothing is tried again under another name.
		if merr != .Exists || partial {
			break
		}
	}
	out := fail_extract(st, .None)
	if stage < 0 {
		out.err = .Io
		out.residue = left
		return out
	}
	stage_id, ierr := fs.stat(fs.ctx, stage)
	stage_known := ierr == .None && stage_id.kind == .Dir
	if !stage_known {
		out.err = .Io
	}

	made := 0
	leaf: [LEAF_BYTES]u8

	// Decode, create, write and close.
	for k in 0 ..< count {
		if out.err != .None {
			break
		}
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
		files[k].payload = data
		fd, cerr, partial := fs.create(fs.ctx, stage, leaf_name(leaf[:], images, k))
		left ||= partial
		if cerr != .None {
			out.err = .Io
			break
		}
		made += 1
		id, serr := fs.stat(fs.ctx, fd)
		files[k].id = id
		files[k].known = serr == .None && id.kind == .Regular
		werr := write_all(fs, fd, data) if files[k].known else Fs_Err.Io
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
			ok, verr, nomem := verify_file(fs, stage, leaf_name(leaf[:], images, k), files[k], euid, a)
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
			// A listing that the visitor stopped reports Io too: the set is
			// refused by the Verify step, not as a failed listing.
			if e := fs.entries(fs.ctx, stage, visit_entry, &chk); e != .None && !chk.bad {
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
	// The names are what gets renamed: each still is the verified entry.
	if out.err == .None && held_entry(fs, rfd, stage_name, stage_id, stage_known) != .Ours {
		out.err = .Io
	}
	for k in 0 ..< count {
		if out.err != .None {
			break
		}
		info, e := fs.stat_at(fs.ctx, stage, leaf_name(leaf[:], images, k))
		if e != .None || !file_intact(info, files[k].id, files[k].known, u64(len(files[k].payload)), euid) {
			out.err = .Io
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
				budget.published += total // admitted above, cannot exceed the cap
				// Both are closed, whatever the first reports. The batch stays.
				stage_closed := fs.close(fs.ctx, stage) == .None
				root_open = false
				root_closed := fs.close(fs.ctx, rfd) == .None
				done := Extract_Outcome{state = st, files = count}
				if !stage_closed || !root_closed {
					done.err = .Io
				}
				return done
			case rerr == .Exists:
				out.err = .Collision
			case:
				out.err = .Io
			}
		}
	}

	out.state = st
	removed := cleanup(fs, rfd, stage, stage_name, stage_id, stage_known, files[:made], images)
	out.residue = removed || left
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
