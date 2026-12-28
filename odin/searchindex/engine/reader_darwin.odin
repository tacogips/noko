#+build darwin
package searchindex_engine

// Pinned readers. A reader takes the shared publication lock only while it
// validates the head and takes a shared pin on the generation directory, then
// releases the publication lock. The pin keeps writers from retiring the files.

import "core:mem"
import "core:sys/posix"
import hako "../../../vendor/hako/search"

Reader :: struct {
	allocator: mem.Allocator,
	dir:       Dir,
	gen_fd:    i32,
	manifest:  Manifest,
	index:     [Mode]^hako.Index,
}

// Validate the published head and pin its generation. Nothing is repaired and
// nothing is created. Unrequested or invalid state is refused.
open_reader :: proc(dir: Dir, allocator := context.allocator) -> (r: ^Reader, f: Failure) {
	context.allocator = allocator
	if f = dir_checked(dir); f != .None {return nil, f}
	if f = lock_ok(dir.fd, LOCK_SH); f != .None {return nil, f}
	defer si_flock(dir.fd, LOCK_UN)
	head, hf := read_head(dir, nil)
	if hf != .None {return nil, hf}
	if !head.exists {return nil, .Missing}
	gfd, gf := open_gen(dir, head.file.generation)
	if gf != .None {return nil, gf == .Missing ? Failure.Corrupt : gf}
	if f = lock_ok(gfd, LOCK_SH); f != .None {
		posix.close(posix.FD(gfd))
		return nil, f
	}
	m, vf := validate_generation(gfd, head.file.generation, head.file.manifest, nil, allocator)
	if vf != .None {
		posix.close(posix.FD(gfd))
		return nil, vf
	}
	made, err := new(Reader, allocator)
	if err != .None {
		manifest_release(&m)
		posix.close(posix.FD(gfd))
		return nil, .Allocation
	}
	made^ = Reader{allocator = allocator, dir = dir, gen_fd = gfd, manifest = m}
	return made, .None
}

reader_close :: proc(r: ^Reader) {
	if r == nil {return}
	for mode in Mode {
		if r.index[mode] != nil {hako.close(r.index[mode])}
	}
	manifest_release(&r.manifest)
	posix.close(posix.FD(r.gen_fd)) // drops the pin after the handles are closed
	allocator := r.allocator
	free(r, allocator)
}

reader_info :: proc(r: ^Reader) -> Info {
	return Info {
		generation = r.manifest.generation,
		vector = r.manifest.vector,
		docs = len(r.manifest.inv),
		bytes = i64(r.manifest.literal.length + r.manifest.word.length),
	}
}

// The identity text the generation was built for. Borrowed from the reader.
reader_identity :: proc(r: ^Reader) -> string {
	return r.manifest.identity
}

// Fingerprint the pinned inventory holds for key.
reader_lookup :: proc(r: ^Reader, key: string) -> (fp: [32]u8, found: bool) {
	at, ok := find_key(r.manifest.inv, key)
	if !ok {return {}, false}
	return r.manifest.inv[at].fp, true
}

// Hash both files again. A pinned reader must still see the exact bytes.
reader_verify :: proc(r: ^Reader) -> Failure {
	if !gen_bound(r.dir, r.manifest.generation, r.gen_fd) {return .Inaccessible}
	refs := [Mode]File_Ref{.Literal = r.manifest.literal, .Word = r.manifest.word}
	for mode in Mode {
		sum, length, hf := hash_named(r.gen_fd, db_name(mode), nil, .Validation_Close)
		if hf != .None {return hf}
		if length != refs[mode].length || sum != refs[mode].sha {return .Corrupt}
	}
	return .None if gen_bound(r.dir, r.manifest.generation, r.gen_fd) else .Inaccessible
}

// The persisted file of one mode. Valid only while the whole corpus equals the
// eligible set of the request. Closed by reader_close.
reader_index :: proc(r: ^Reader, mode: Mode) -> (ix: ^hako.Index, f: Failure) {
	if !gen_bound(r.dir, r.manifest.generation, r.gen_fd) {return nil, .Inaccessible}
	if r.index[mode] != nil {return r.index[mode], .None}
	path := db_path(r.dir, r.manifest.generation, mode, r.allocator)
	defer delete(path, r.allocator)
	opened, err := hako.open_file(path)
	if err != .None {return nil, engine_failure(err)}
	if !gen_bound(r.dir, r.manifest.generation, r.gen_fd) {
		hako.close(opened)
		return nil, .Inaccessible
	}
	r.index[mode] = opened
	return opened, .None
}

// A temporary Hako index holding exactly the named keys, copied with `get`.
// The caller closes it. A key the pinned file does not hold is corruption.
reader_subset :: proc(r: ^Reader, mode: Mode, keys: []string) -> (out: ^hako.Index, f: Failure) {
	src, sf := reader_index(r, mode)
	if sf != .None {return nil, sf}
	mem_index, merr := hako.open_memory()
	if merr != .None {return nil, engine_failure(merr)}
	for k in keys {
		rec, found, gerr := hako.get(src, hako.Key{scope = SCOPE, kind = .Document, id = k})
		if gerr != .None || !found {
			hako.close(mem_index)
			return nil, gerr != .None ? engine_failure(gerr) : Failure.Corrupt
		}
		uerr := hako.upsert(mem_index, rec)
		hako.free_record(&rec)
		if uerr != .None {
			hako.close(mem_index)
			return nil, engine_failure(uerr)
		}
	}
	return mem_index, .None
}

// Status without a reader: validate and report.
status :: proc(dir: Dir, allocator := context.allocator) -> (info: Info, identity: string, f: Failure) {
	r, rf := open_reader(dir, allocator)
	if rf != .None {return {}, "", rf}
	defer reader_close(r)
	info = reader_info(r)
	if len(r.manifest.identity) > 0 {
		buf, err := make([]u8, len(r.manifest.identity), allocator)
		if err != .None {return {}, "", .Allocation}
		copy(buf, r.manifest.identity)
		identity = string(buf)
	}
	return info, identity, .None
}
