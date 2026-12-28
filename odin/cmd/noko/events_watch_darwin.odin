#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import sch "../../eventschedules"
import evs "../../eventsserve"
import hookintake "../../hookintake"

EES_WATCH_ENTRIES :: 10_000
EES_WATCH_DEPTH :: 48
EES_WATCH_FILE_MAX :: 64 * 1024 * 1024
EES_SOURCE_CHUNK :: 64 * 1024

Ees_Watch_Entry :: struct {
	path: string,
	digest: evs.Digest,
	st: posix.stat_t,
}

Ees_Watch_Dir :: struct {
	dir: posix.DIR,
	fd: posix.FD, // owned by dir
	entry: int,
}

Ees_Watch :: struct {
	active: bool,
	arena: virtual.Arena,
	stack: [EES_WATCH_DEPTH]Ees_Watch_Dir,
	depth: int,
	items: [dynamic]Ees_Watch_Entry,
	file: posix.FD,
	have_file: bool,
	hasher: sha2.Context_256,
	read: i64,
	verify: int,
}

ees_watch_close :: proc(w: ^Ees_Watch) {
	if !w.active do return
	if w.have_file do _ = posix.close(w.file)
	for i in 0 ..< w.depth {
		_ = posix.closedir(w.stack[i].dir)
	}
	virtual.arena_destroy(&w.arena)
	w^ = {}
}

@(private = "file")
ees_watch_begin :: proc(host: ^Ees_Sources, r: ^Ees_Reader) -> bool {
	w := &r.watch
	if virtual.arena_init_growing(&w.arena) != nil do return false
	w.active = true
	a := virtual.arena_allocator(&w.arena)
	w.items = make([dynamic]Ees_Watch_Entry, a)
	if reserve(&w.items, EES_WATCH_ENTRIES + 1) != nil do return false
	fd, found := ees_source_open_path(host.config.root_fd, r.relative, true)
	if found != .Ok do return false
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !ees_same_file(st, r.input_info) {
		_ = posix.close(posix.FD(fd))
		return false
	}
	dir := posix.fdopendir(posix.FD(fd))
	if dir == nil {
		_ = posix.close(posix.FD(fd))
		return false
	}
	append(&w.items, Ees_Watch_Entry{st = st})
	w.stack[0] = {dir, posix.FD(fd), 0}
	w.depth = 1
	return true
}

@(private = "file")
ees_watch_step_file :: proc(w: ^Ees_Watch) -> Ees_Observation {
	buf: [EES_SOURCE_CHUNK]u8
	n := posix.read(w.file, raw_data(buf[:]), len(buf))
	if n < 0 do return .More if posix.errno() == .EINTR else .Idle
	entry := &w.items[len(w.items)-1]
	if n > 0 {
		w.read += i64(n)
		if w.read > i64(entry.st.st_size) do return .Idle
		sha2.update(&w.hasher, buf[:int(n)])
		return .More
	}
	st: posix.stat_t
	ok := w.read == i64(entry.st.st_size) && posix.fstat(w.file, &st) == .OK && rd_same_snapshot(entry.st, st)
	closed := posix.close(w.file) == .OK
	w.have_file = false
	if !ok || !closed do return .Idle
	sha2.final(&w.hasher, entry.digest[:])
	return .More
}

@(private = "file")
ees_watch_step_dir :: proc(w: ^Ees_Watch) -> Ees_Observation {
	parent := &w.stack[w.depth-1]
	posix.set_errno(.NONE)
	ent := posix.readdir(parent.dir)
	if ent == nil {
		entry := &w.items[parent.entry]
		st: posix.stat_t
		ok := posix.errno() == .NONE && posix.fstat(parent.fd, &st) == .OK && rd_same_snapshot(entry.st, st)
		closed := posix.closedir(parent.dir) == .OK
		w.depth -= 1
		return .More if ok && closed else .Idle
	}
	name := string(cstring(raw_data(ent.d_name[:])))
	if name == "." || name == ".." do return .More
	if len(w.items) >= EES_WATCH_ENTRIES + 1 || !utf8.valid_string(name) do return .Idle
	parent_path := w.items[parent.entry].path
	a := virtual.arena_allocator(&w.arena)
	path, err := strings_for_watch(parent_path, name, a)
	if err != nil || !evs.source_relative(path) do return .Idle
	entry: Ees_Watch_Entry
	entry.path = path
	if posix.fstatat(parent.fd, cstring(raw_data(ent.d_name[:])), &entry.st, {.SYMLINK_NOFOLLOW}) != .OK do return .Idle
	meta := ees_meta(entry.st)
	is_dir := meta.is_dir
	if is_dir {
		if !sch.root_admitted(meta) || w.depth >= len(w.stack) do return .Idle
	} else if !sch.file_admitted(meta) || entry.st.st_size < 0 || entry.st.st_size > EES_WATCH_FILE_MAX {
		return .Idle
	}
	flags := EES_SOURCE_FLAGS
	if is_dir do flags += {.DIRECTORY}
	fd := posix.openat(parent.fd, cstring(raw_data(ent.d_name[:])), flags, {})
	if fd < 0 do return .Idle
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !rd_same_snapshot(entry.st, st) {
		_ = posix.close(fd)
		return .Idle
	}
	index := len(w.items)
	append(&w.items, entry)
	if is_dir {
		dir := posix.fdopendir(fd)
		if dir == nil {
			_ = posix.close(fd)
			return .Idle
		}
		w.stack[w.depth] = {dir, fd, index}
		w.depth += 1
	} else {
		w.file, w.have_file, w.read = fd, true, 0
		sha2.init_256(&w.hasher)
	}
	return .More
}

@(private = "file")
strings_for_watch :: proc(parent, name: string, a: mem.Allocator) -> (string, mem.Allocator_Error) {
	prefix := "" if parent == "" else "/"
	buf, err := make([]u8, len(parent) + len(prefix) + len(name), a)
	if err != nil do return "", err
	used := copy(buf, parent) + len(prefix)
	if prefix != "" do buf[len(parent)] = '/'
	copy(buf[used:], name)
	return string(buf), nil
}

@(private = "file")
ees_watch_step :: proc(host: ^Ees_Sources, r: ^Ees_Reader, a: mem.Allocator) -> Ees_Observation {
	w := &r.watch
	if hookintake.stop_requested() do return .Idle
	if !w.active && !ees_watch_begin(host, r) do return .Idle
	if w.have_file do return ees_watch_step_file(w)
	if w.depth > 0 do return ees_watch_step_dir(w)
	if w.verify < len(w.items) {
		entry := &w.items[w.verify]
		path := r.relative
		if entry.path != "" {
			err: mem.Allocator_Error
			path, err = strings_for_watch(r.relative, entry.path, a)
			if err != nil do return .Idle
		}
		fd, found := ees_source_open_path(host.config.root_fd, path, posix.S_ISDIR(entry.st.st_mode))
		if found != .Ok do return .Idle
		st: posix.stat_t
		ok := posix.fstat(posix.FD(fd), &st) == .OK && rd_same_snapshot(entry.st, st)
		if posix.close(posix.FD(fd)) != .OK || !ok do return .Idle
		w.verify += 1
		return .More
	}
	return .Ready
}

@(private = "file")
ees_inventory :: proc(w: ^Ees_Watch, a: mem.Allocator) -> (string, bool) {
	slice.sort_by(w.items[:], proc(x, y: Ees_Watch_Entry) -> bool { return x.path < y.path })
	out := evs.writer(a, evs.MAX_SOURCE_RECORD)
	evs.put(&out, "[")
	first := true
	for entry in w.items {
		if !posix.S_ISREG(entry.st.st_mode) do continue
		if !first do evs.put(&out, ",")
		first = false
		evs.put(&out, "[")
		evs.put_quoted(&out, entry.path)
		evs.put(&out, ",")
		digest := evs.digest_text(entry.digest)
		evs.put_quoted(&out, string(digest[:]))
		evs.put(&out, "]")
	}
	evs.put(&out, "]")
	return string(out.bytes[:]), !out.failed
}

@(private = "file")
ees_inventory_entry :: proc(d: ^evs.Doc, node: int) -> (path, hash: string, ok: bool) {
	if node == 0 do return "", "", true
	if d.nodes[node].kind != .Array || d.nodes[node].count != 2 do return
	p := d.nodes[node].first
	h := d.nodes[p].sibling
	if d.nodes[p].kind != .String || d.nodes[h].kind != .String ||
	   !evs.source_relative(d.nodes[p].text) || len(d.nodes[h].text) != 64 {
	   return
	}
	return d.nodes[p].text, d.nodes[h].text, true
}

@(private = "file")
ees_watch_changes :: proc(r: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) -> bool {
	before := evs.parse(transmute([]u8)cp.position.inventory, a) or_return
	after := evs.parse(transmute([]u8)cp.candidate.inventory, a) or_return
	if before.nodes[0].kind != .Array || after.nodes[0].kind != .Array do return false
	old, new := before.nodes[0].first, after.nodes[0].first
	cp.events = make([dynamic]string, a)
	gen := evs.writer(a, 24)
	evs.put_integer(&gen, cp.candidate.generation)
	if gen.failed do return false
	now := ees_source_second()
	for old != 0 || new != 0 {
		prior, prior_hash := ees_inventory_entry(&before, old) or_return
		current, current_hash := ees_inventory_entry(&after, new) or_return
		path := current
		if new == 0 || (old != 0 && prior < current) {
			path = prior
			old = before.nodes[old].sibling
		} else {
			new = after.nodes[new].sibling
			if prior == current {
				old = before.nodes[old].sibling
				if prior_hash == current_hash do continue
			}
		}
		out := evs.writer(a, evs.MAX_ENVELOPE_BYTES)
		evs.put(&out, `{"path":`)
		evs.put_quoted(&out, path)
		evs.put(&out, "}")
		id := evs.digest_text(evs.digest_fields({r.binding.id, string(gen.bytes[:]), path}))
		if out.failed do return false
		envelope := evs.source_envelope(r.binding.id, string(id[:]), now, string(out.bytes[:]), a) or_return
		if _, err := append(&cp.events, envelope); err != nil do return false
	}
	return true
}

ees_watch_current :: proc(host: ^Ees_Sources, r: ^Ees_Reader) -> bool {
	fd, found := ees_source_open_path(host.config.root_fd, r.relative, true)
	if found != .Ok do return false
	info: posix.stat_t
	same := posix.fstat(posix.FD(fd), &info) == .OK && ees_same_file(info, r.input_info)
	return posix.close(posix.FD(fd)) == .OK && same
}

ees_watch_pass :: proc(host: ^Ees_Sources, r: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) -> Ees_Observation {
	// Small directories finish in a single turn. Files use 64 KiB reads, with
	// cancellation checked between chunks.
	for _ in 0 ..< 32 {
		switch ees_watch_step(host, r, a) {
		case .More: continue
		case .Idle, .Invalid:
			ees_watch_close(&r.watch)
			return .Idle
		case .Ready:
			inventory, ok := ees_inventory(&r.watch, a)
			ees_watch_close(&r.watch)
			if !ok || cp.position.generation == max(i64) do return .Invalid
			if inventory == cp.position.inventory do return .Idle
			cp.candidate = {generation = cp.position.generation + 1, inventory = inventory}
			if cp.position.generation == 0 do return .Ready // first complete scan is silent
			return .Ready if ees_watch_changes(r, cp, a) else .Invalid
		}
	}
	return .More
}

ees_source_second :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000_000
}
