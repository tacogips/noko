#+build darwin
package searchindex_engine

// Rebuild and sync. A build never touches the published generation: it fills a
// fresh shadow directory, verifies it, then moves the head with one atomic
// rename under the publication lock. The decisions come from policy.

import "core:mem"
import "core:slice"
import "core:sys/posix"
import hako "../../../vendor/hako/search"
import policy "../policy"
import darwinfs "../../darwinfs"

HEAD_NAME :: "head"
HEAD_TMP :: "head.tmp" // the first stage name of a new head
MANIFEST_NAME :: "manifest"
WRITER_LOCK :: "writer.lock"
SWEEP_NAME :: "sweep" // the saved position of the older sweep
SWEEP_TMP :: "sweep.tmp" // the first stage name of a new position

@(private)
hooked :: proc(h: ^Hooks, p: Phase) -> bool {
	return h != nil && h.fail != nil && h.fail(h.data, p)
}

@(private)
is_cancelled :: proc(h: ^Hooks) -> bool {
	return h != nil && h.cancelled != nil && h.cancelled(h.data)
}

@(private)
inventory_release :: proc(inv: []Inv, allocator: mem.Allocator) {
	for e in inv {
		if len(e.key) > 0 {delete(e.key, allocator)}
	}
	if len(inv) > 0 {delete(inv, allocator)}
}

@(private)
Pre :: struct {
	key: string,
	at:  int,
}

// Sorted, duplicate-free inventory of the target and the doc index per entry.
@(private)
build_inventory :: proc(t: ^Target, allocator: mem.Allocator) -> (inv: []Inv, order: []int, f: Failure) {
	if len(t.docs) > MAX_DOCS {return nil, nil, .Too_Large}
	if len(t.docs) == 0 {return nil, nil, .None}
	pre, err := make([]Pre, len(t.docs), allocator)
	if err != .None {return nil, nil, .Allocation}
	defer delete(pre, allocator)
	for d, i in t.docs {
		if len(d.key) == 0 || len(d.key) > MAX_KEY_BYTES {return nil, nil, .Invalid}
		pre[i] = Pre{d.key, i}
	}
	slice.sort_by(pre, proc(a, b: Pre) -> bool {return a.key < b.key})
	for i in 1 ..< len(pre) {
		if pre[i - 1].key == pre[i].key {return nil, nil, .Invalid}
	}
	made, e1 := make([]Inv, len(pre), allocator)
	if e1 != .None {return nil, nil, .Allocation}
	ord, e2 := make([]int, len(pre), allocator)
	if e2 != .None {
		delete(made, allocator)
		return nil, nil, .Allocation
	}
	for p, i in pre {
		key, ke := make([]u8, len(p.key), allocator)
		if ke != .None {
			inventory_release(made, allocator)
			delete(ord, allocator)
			return nil, nil, .Allocation
		}
		copy(key, p.key)
		d := t.docs[p.at]
		made[i] = Inv{key = string(key), fp = fingerprint(d.title, d.body)}
		ord[i] = p.at
	}
	return made, ord, .None
}

@(private)
inventories_equal :: proc(a, b: []Inv) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		if a[i].key != b[i].key || a[i].fp != b[i].fp {return false}
	}
	return true
}

// Field text as stored in one mode. owned is true when the caller frees it.
@(private)
field_for :: proc(mode: Mode, text: string, limit: int, encode: Encoder, allocator: mem.Allocator) -> (s: string, owned: bool, ok: bool) {
	if mode == .Word {return text, false, true}
	enc, eok := encode(text, limit, allocator)
	if !eok {return "", false, false}
	return enc, len(enc) > 0, true
}

@(private)
put_doc :: proc(ix: ^hako.Index, mode: Mode, d: Doc, limit: int, encode: Encoder, allocator: mem.Allocator) -> Failure {
	title, t_owned, ok1 := field_for(mode, d.title, limit, encode, allocator)
	if !ok1 {return .Too_Large}
	defer if t_owned {delete(title, allocator)}
	body, b_owned, ok2 := field_for(mode, d.body, limit, encode, allocator)
	if !ok2 {return .Too_Large}
	defer if b_owned {delete(body, allocator)}
	rec := hako.Record{key = {scope = SCOPE, kind = .Document, id = d.key}, title = title, body = body}
	return engine_failure(hako.upsert(ix, rec))
}

// Apply the exact difference between base and target to one mode. An empty
// base is a plain rebuild. Counts are posting mutations in this mode.
@(private)
apply_mode :: proc(path: string, mode: Mode, t: ^Target, inv: []Inv, order: []int, base: []Inv, allocator: mem.Allocator) -> (upserted, removed: int, f: Failure) {
	ix, oerr := hako.open_file(path)
	if oerr != .None {return 0, 0, engine_failure(oerr)}
	i, j := 0, 0
	for i < len(base) || j < len(inv) {
		step: enum {Remove, Add, Same}
		switch {
		case i >= len(base): step = .Add
		case j >= len(inv): step = .Remove
		case base[i].key < inv[j].key: step = .Remove
		case base[i].key > inv[j].key: step = .Add
		case: step = .Same
		}
		switch step {
		case .Remove:
			if !policy.live_after(true, false) {
				if e := hako.remove(ix, hako.Key{scope = SCOPE, kind = .Document, id = base[i].key}); e != .None {
					hako.close(ix)
					return upserted, removed, engine_failure(e)
				}
				removed += 1
			}
			i += 1
		case .Add:
			if pf := put_doc(ix, mode, t.docs[order[j]], t.field_scalars, t.encode, allocator); pf != .None {
				hako.close(ix)
				return upserted, removed, pf
			}
			upserted += 1
			j += 1
		case .Same:
			if base[i].fp != inv[j].fp {
				if pf := put_doc(ix, mode, t.docs[order[j]], t.field_scalars, t.encode, allocator); pf != .None {
					hako.close(ix)
					return upserted, removed, pf
				}
				upserted += 1
			}
			i += 1
			j += 1
		}
	}
	if hako.close(ix) != .None {return upserted, removed, .Engine}
	return upserted, removed, .None
}

// Reopen the closed file and compare the stored fields with the target.
@(private)
verify_mode :: proc(path: string, mode: Mode, t: ^Target, inv: []Inv, order: []int, base: []Inv, allocator: mem.Allocator) -> Failure {
	ix, oerr := hako.open_file(path)
	if oerr != .None {return engine_failure(oerr)}
	failure := Failure.None
	for e, j in inv {
		rec, found, gerr := hako.get(ix, hako.Key{scope = SCOPE, kind = .Document, id = e.key})
		if gerr != .None {
			failure = engine_failure(gerr)
			break
		}
		if !found {
			failure = .Corrupt
			break
		}
		d := t.docs[order[j]]
		title, t_owned, ok1 := field_for(mode, d.title, t.field_scalars, t.encode, allocator)
		body, b_owned, ok2 := field_for(mode, d.body, t.field_scalars, t.encode, allocator)
		same := ok1 && ok2 && rec.title == title && rec.body == body
		if t_owned {delete(title, allocator)}
		if b_owned {delete(body, allocator)}
		hako.free_record(&rec)
		if !same {
			failure = .Corrupt
			break
		}
	}
	// Tombstones: a key of the base that the complete walk no longer lists has no record.
	if failure == .None {
		for b in base {
			if _, found := find_key(inv, b.key); found {continue}
			rec, present, gerr := hako.get(ix, hako.Key{scope = SCOPE, kind = .Document, id = b.key})
			if gerr != .None {
				failure = engine_failure(gerr)
				break
			}
			if present {
				hako.free_record(&rec)
				failure = .Corrupt
				break
			}
		}
	}
	if hako.close(ix) != .None && failure == .None {failure = .Engine}
	return failure
}

@(private)
find_key :: proc(inv: []Inv, key: string) -> (at: int, found: bool) {
	lo, hi := 0, len(inv)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		switch {
		case inv[mid].key < key: lo = mid + 1
		case inv[mid].key > key: hi = mid
		case: return mid, true
		}
	}
	return lo, false
}

@(private)
MAX_HEAD_BYTES :: 4096

@(private)
Head_Read :: struct {
	exists: bool, // a private file holds the head name, readable or not
	meta:   Meta, // the identity of the opened file
	file:   Head_File,
	sum:    [32]u8, // digest of the head bytes, zero when none were read
}

// .Corrupt and .Too_Large describe a head that was observed completely.
// A failed read or close observed nothing that may be compared, and is .Engine.

@(private)
read_head :: proc(dir: Dir, hooks: ^Hooks) -> (h: Head_Read, f: Failure) {
	n: Name
	fd, m, of := open_private(dir.fd, cname(&n, HEAD_NAME))
	if of == .Missing {return {}, .None}
	if of != .None {return {}, of}
	h.exists, h.meta = true, m
	buf: [MAX_HEAD_BYTES]u8
	switch {
	case m.size > MAX_HEAD_BYTES:
		f = .Too_Large
	case m.size == 0:
		f = .Corrupt
	case:
		data := buf[:m.size]
		complete := read_exact(fd, data)
		if faulted(hooks, .Head_Read, HEAD_NAME) {complete = false}
		if !complete {
			f = .Engine
		} else {
			h.sum = digest(data)
			file, ok := head_decode(data)
			if ok {h.file = file} else {f = .Corrupt}
		}
	}
	// A content verdict does not outlive a failed close.
	if !close_checked(fd, hooks, .Head_Close, HEAD_NAME) && (f == .None || f == .Corrupt) {f = .Engine}
	return h, f
}

// Whether the head name still is what `seen` observed: the same file with the
// same bytes, or still nothing. A directory in its place is .Engine, as the
// rename onto it would be.
@(private)
head_unchanged :: proc(dir: Dir, seen: Head_Read, hooks: ^Hooks) -> Failure {
	n: Name
	m, found, ok := named_meta(dir.fd, cname(&n, HEAD_NAME))
	if ok && found && m.mode & FILE_TYPE_MASK == DIRECTORY_FILE {return .Engine}
	again, f := read_head(dir, hooks)
	if f == .Engine {return f}
	if f != .None && f != .Corrupt {return .Stale}
	if again.exists != seen.exists || again.meta != seen.meta || again.sum != seen.sum {return .Stale}
	return .None
}

// After the last hook, the selected name must still hold the file we wrote
// with exactly the encoded bytes. `name` and `expected` are borrowed for this call.
@(private)
check_staged_head :: proc(dir: i32, name: cstring, staged: Meta, expected: []u8) -> Failure {
	if len(expected) == 0 || len(expected) > MAX_HEAD_BYTES {return .Engine}
	if staged.size != u64(len(expected)) {return .Inaccessible}
	fd, before, f := open_private(dir, name)
	if f != .None {return .Inaccessible}
	verdict := Failure.Inaccessible
	if before == staged {
		buf: [MAX_HEAD_BYTES]u8
		data := buf[:len(expected)]
		complete := read_exact(fd, data)
		after, described := fd_meta(fd)
		if !complete {
			verdict = .Engine
		} else if described && after == staged && string(data) == string(expected) {
			verdict = .None
		}
	}
	if posix.close(posix.FD(fd)) != .OK {return .Engine}
	if verdict != .None {return verdict}
	if !stage_unchanged(dir, name, staged) {return .Inaccessible}
	return .None
}

// Install the staged head. A first head never replaces a file that arrived
// meanwhile. The check and the rename are not one step: the writer and
// publication locks keep cooperating writers out between them.
@(private)
install_head :: proc(dir: Dir, stage: cstring, seen: Head_Read) -> Failure {
	n: Name
	to := cname(&n, HEAD_NAME)
	if seen.exists {
		return posix.renameat(posix.FD(dir.fd), stage, posix.FD(dir.fd), to) == .OK ? Failure.None : Failure.Engine
	}
	if darwinfs.rename_exclusive(dir.fd, stage, dir.fd, to) {return .None}
	return si_errno()^ == EEXIST ? Failure.Stale : Failure.Engine
}

// The manifest under a generation directory, bound to the head's digest and
// to the exact length and digest of both Hako files.
@(private)
validate_generation :: proc(gen_fd: i32, id: u64, want: [32]u8, hooks: ^Hooks, allocator: mem.Allocator) -> (m: Manifest, f: Failure) {
	data, rf := read_small(gen_fd, MANIFEST_NAME, MAX_MANIFEST_BYTES, hooks, allocator)
	if rf != .None {
		if rf == .Missing {return {}, .Corrupt}
		return {}, rf
	}
	defer delete(data, allocator)
	if digest(data) != want {return {}, .Corrupt}
	made, ok := manifest_decode(data, allocator)
	if !ok {return {}, .Corrupt}
	if made.generation != id || len(made.identity) > MAX_IDENTITY_BYTES {
		manifest_release(&made)
		return {}, .Corrupt
	}
	refs := [Mode]File_Ref{.Literal = made.literal, .Word = made.word}
	for mode in Mode {
		sum, length, hf := hash_named(gen_fd, db_name(mode), hooks, .Validation_Close)
		if hf != .None || length != refs[mode].length || sum != refs[mode].sha {
			manifest_release(&made)
			return {}, hf if hf != .None && hf != .Missing else .Corrupt
		}
	}
	return made, .None
}

@(private)
lock_ok :: proc(fd: i32, op: i32) -> Failure {
	for _ in 0 ..< 16 {
		if si_flock(fd, op | LOCK_NB) == 0 {return .None}
		err := si_errno()^
		if err == EWOULDBLOCK {return .Busy}
		if err != EINTR {return .Inaccessible}
	}
	return .Busy
}

// Retire one generation when it is owned, below the head and unpinned.
@(private)
retire_one :: proc(dir: Dir, id, head_gen: u64) {
	fd, f := open_gen(dir, id)
	if f != .None {return}
	pinned := lock_ok(fd, LOCK_EX) != .None
	if policy.retire_verdict(true, id == head_gen, pinned) {
		remove_gen(dir, id, fd)
	}
	posix.close(posix.FD(fd)) // also drops the lock
}

// Ids are probed by number, never listed, so the work does not depend on what
// else the directory holds. Each publication examines the SWEEP_RECENT ids
// below the head, the previous head wherever it is, and the next SWEEP_BUDGET
// older ids of a pass over [1, upper). `upper` is fixed when a pass starts, so a
// pass ends although the head grows, and takes at most
// ceil((upper - 1) / SWEEP_BUDGET) publications. A generation released after its
// turn waits for the rest of that pass and the next one. This assumes the cursor
// can be read and saved. The caller holds the writer lock, so no generation below
// the head is being built.
@(private)
retire_old :: proc(dir: Dir, head_gen, previous: u64, hooks: ^Hooks) {
	floor: u64 = 1
	if head_gen > SWEEP_RECENT {floor = head_gen - SWEEP_RECENT}
	for id := floor; id < head_gen; id += 1 {retire_one(dir, id, head_gen)}
	if previous > 0 && previous < floor {retire_one(dir, previous, head_gen)}

	c, seen := load_cursor(dir)
	if c.next >= c.upper || c.upper > head_gen {c = {1, floor}}
	budget := SWEEP_BUDGET
	// A hook only lowers the ceiling.
	if hooks != nil && hooks.sweep_budget > 0 {budget = min(hooks.sweep_budget, SWEEP_BUDGET)}
	for probes := 0; probes < budget && c.next < c.upper; probes += 1 {
		if hooks != nil && hooks.swept != nil {hooks.swept(hooks.data, c.next)}
		retire_one(dir, c.next, head_gen)
		c.next += 1
	}
	save_cursor(dir, c, seen, hooks)
}

// Rebuild writes a complete new generation from the target alone.
rebuild :: proc(dir: Dir, t: ^Target, hooks: ^Hooks = nil, allocator := context.allocator) -> (Report, Failure) {
	return write_generation(dir, t, hooks, false, allocator)
}

// Sync applies the exact difference to the validated published base.
sync :: proc(dir: Dir, t: ^Target, hooks: ^Hooks = nil, allocator := context.allocator) -> (Report, Failure) {
	return write_generation(dir, t, hooks, true, allocator)
}

@(private)
write_generation :: proc(dir: Dir, t: ^Target, hooks: ^Hooks, do_sync: bool, allocator: mem.Allocator) -> (rep: Report, f: Failure) {
	context.allocator = allocator
	if f = dir_checked(dir); f != .None {return {}, f}
	if t.encode == nil || t.field_scalars <= 0 || len(t.identity) > MAX_IDENTITY_BYTES {return {}, .Invalid}
	inv, order, inf := build_inventory(t, allocator)
	if inf != .None {return {}, inf}
	defer inventory_release(inv, allocator)
	defer if len(order) > 0 {delete(order, allocator)}
	if is_cancelled(hooks) {return {}, .Interrupted}

	// One writer at a time. The lock file is private and never published.
	lock_name: Name
	lfd := i32(posix.openat(posix.FD(dir.fd), cname(&lock_name, WRITER_LOCK), {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if lfd < 0 {return {}, .Inaccessible}
	defer posix.close(posix.FD(lfd))
	if lm, lok := fd_meta(lfd); !lok || !file_private(lm) {return {}, .Inaccessible}
	if f = lock_ok(lfd, LOCK_EX); f != .None {return {}, f}

	// The base is read under the writer lock. Rebuild survives a missing or
	// corrupt base, but not one whose release failed: that leaves it unobserved.
	head, hf := read_head(dir, hooks)
	if hf != .None && do_sync {return {}, hf}
	if hf != .None && hf != .Corrupt {return {}, hf}
	base: Manifest
	have_base := false
	defer if have_base {manifest_release(&base)}
	base_head := policy.Head{}
	if hf == .None && head.exists {
		gfd, gf := open_gen(dir, head.file.generation)
		if gf == .None {
			bm, vf := validate_generation(gfd, head.file.generation, head.file.manifest, hooks, allocator)
			posix.close(posix.FD(gfd))
			if vf == .None {
				base, have_base = bm, true
				base_head = policy.Head{exists = true, generation = head.file.generation, vector = bm.vector}
			} else if do_sync || vf == .Engine {
				return {}, vf
			}
		} else if do_sync {
			if gf == .Missing {return {}, Failure.Corrupt}
			return {}, gf
		}
	}
	if do_sync {
		if !head.exists {return {}, .Missing}
		switch policy.sync_verdict(base_head, true, have_base && base.identity == t.identity, t.vector) {
		case .Apply:
		case .Missing_Base: return {}, .Missing
		case .Bad_Format: return {}, .Corrupt
		case .Bad_Binding, .Regression, .Changed_Image: return {}, .Refused
		}
		if base.vector == t.vector && inventories_equal(base.inv, inv) {
			return Report{generation = head.file.generation, docs = len(inv), unchanged = true, bytes = i64(base.literal.length + base.word.length)}, .None
		}
	}

	// A fresh identity: probe past anything already present, never reuse it.
	first, gok := policy.next_generation(head.file.generation)
	if !gok {return {}, .Too_Large}
	gen := first
	gen_fd: i32 = -1
	probes := 0
	for {
		n: Name
		if posix.mkdirat(posix.FD(dir.fd), gen_cname(&n, gen), transmute(posix.mode_t)u16(0o700)) == .OK {
			gen_fd = open_gen_checked(dir, gen)
			break
		}
		if si_errno()^ != EEXIST || probes >= MAX_GENERATION_PROBES {return {}, .Inaccessible}
		probes += 1
		bumped, nok := policy.next_generation(gen)
		if !nok {return {}, .Too_Large}
		gen = bumped
	}
	if gen_fd < 0 {return {}, .Inaccessible}
	defer posix.close(posix.FD(gen_fd))
	crashed := false
	defer if f != .None && !crashed {remove_gen(dir, gen, gen_fd)}

	base_inv: []Inv
	if do_sync && have_base {
		base_inv = base.inv
		base_fd, bf := open_gen(dir, head.file.generation)
		if bf != .None {return {}, bf}
		defer posix.close(posix.FD(base_fd))
		for mode in Mode {
			if cf := copy_file(base_fd, gen_fd, db_name(mode), hooks); cf != .None {return {}, cf}
		}
	}
	upserted, removed := 0, 0
	for mode in Mode {
		path := db_path(dir, gen, mode, allocator)
		defer delete(path, allocator)
		up, rm, af := apply_mode(path, mode, t, inv, order, base_inv, allocator)
		if af != .None {return {}, af}
		// Without a copied base, Hako just created this file.
		if !(do_sync && have_base) {
			if tf := tighten_private(gen_fd, db_name(mode)); tf != .None {return {}, tf}
		}
		if mode == .Literal {upserted, removed = up, rm}
		phase := Phase.After_Word
		if mode == .Literal {phase = .After_Literal}
		if hooked(hooks, phase) {
			crashed = true
			return {}, .Interrupted
		}
		if is_cancelled(hooks) {return {}, .Interrupted}
	}
	for mode in Mode {
		path := db_path(dir, gen, mode, allocator)
		defer delete(path, allocator)
		if vf := verify_mode(path, mode, t, inv, order, base_inv, allocator); vf != .None {return {}, vf}
	}

	// Seal: digests of the closed files, then the manifest, then the directories.
	m := Manifest{allocator = allocator, generation = gen, vector = t.vector, identity = t.identity, inv = inv}
	lsum, llen, lf := hash_named(gen_fd, db_name(.Literal), hooks, .Seal_Close)
	if lf != .None {return {}, lf}
	wsum, wlen, wf := hash_named(gen_fd, db_name(.Word), hooks, .Seal_Close)
	if wf != .None {return {}, wf}
	m.literal, m.word = File_Ref{llen, lsum}, File_Ref{wlen, wsum}
	bytes, mok := manifest_encode(&m, allocator)
	if !mok {return {}, .Allocation}
	defer delete(bytes, allocator)
	if cf := create_file(gen_fd, MANIFEST_NAME, bytes, hooks); cf != .None {return {}, cf}
	if !flush(gen_fd) || !flush(dir.fd) {return {}, .Engine}
	mdigest := digest(bytes)

	// Publish under the exclusive publication lock.
	if f = lock_ok(dir.fd, LOCK_EX); f != .None {return {}, f}
	locked := true
	defer if locked {si_flock(dir.fd, LOCK_UN)}
	now, nf := read_head(dir, hooks)
	if nf == .Engine {return {}, nf}
	sources_same := hooks == nil || hooks.recheck == nil || hooks.recheck(hooks.data)
	check := policy.Publish_Check {
		literal_done = true,
		word_done    = true,
		verified     = true,
		pins_same    = sources_same,
		grant_same   = sources_same,
		base_same    = nf == .None || (nf == .Corrupt && hf == .Corrupt),
		cancelled    = is_cancelled(hooks),
	}
	// The same file, not only the same bytes: a copy put there during the build
	// is another writer's.
	if check.base_same {check.base_same = now.exists == head.exists && now.meta == head.meta && now.sum == head.sum}
	verdict := policy.publish_verdict(check)
	next := policy.next_head(base_head, gen, t.vector, verdict)
	if verdict != .Publish || !next.exists || next.generation != gen {
		switch verdict {
		case .Publish, .Incomplete: return {}, .Engine
		case .Pins, .Grant, .Base: return {}, .Stale
		case .Cancelled: return {}, .Interrupted
		}
	}
	hbytes, hok := head_encode(Head_File{generation = gen, manifest = mdigest}, allocator)
	if !hok {return {}, .Allocation}
	defer delete(hbytes, allocator)
	// The head is staged in a new file: whatever already holds a stage name is
	// kept. The generation id is new at every attempt, so stages left by
	// crashes never fill the names.
	stage_name: Name
	stage, staged, sf := stage_file(dir.fd, HEAD_TMP, gen, hbytes, &stage_name, hooks)
	if sf != .None {return {}, sf}
	if hooked(hooks, .Before_Rename) {
		crashed = true
		return {}, .Interrupted
	}
	// A substitute at the stage name is neither published nor removed.
	if !stage_unchanged(dir.fd, stage, staged) {return {}, .Inaccessible}
	// The head may only name the directory that was filled and verified, and
	// only replace what the base check observed.
	refused := Failure.None
	if !gen_bound(dir, gen, gen_fd) {refused = .Inaccessible}
	if refused == .None {refused = head_unchanged(dir, now, hooks)}
	if refused == .None && hooks != nil && hooks.before_install != nil && !hooks.before_install(hooks.data) {refused = .Stale}
	if refused == .None {refused = check_staged_head(dir.fd, stage, staged, hbytes)}
	if refused == .None {refused = install_head(dir, stage, now)}
	if refused != .None {
		discard_stage(dir.fd, stage, staged)
		return {}, refused
	}
	// The rename is the visibility point. From here a failure is uncertain.
	crashed = true
	if hooked(hooks, .After_Rename) {return {}, .Uncertain}
	flushed := flush(dir.fd)
	if faulted(hooks, .Parent_Flush, HEAD_NAME) {flushed = false}
	when #config(SEARCHINDEX_TEST_PARENT_FLUSH, false) {
		if do_sync {flushed = false}
	}
	if !policy.acknowledge_install(flushed) {return {}, .Uncertain}
	si_flock(dir.fd, LOCK_UN)
	locked = false
	retire_old(dir, gen, head.file.generation, hooks)
	return Report{generation = gen, docs = len(inv), upserted = upserted, removed = removed, bytes = i64(llen + wlen)}, .None
}

@(private)
open_gen_checked :: proc(dir: Dir, id: u64) -> i32 {
	fd, f := open_gen(dir, id)
	if f != .None {return -1}
	return fd
}
