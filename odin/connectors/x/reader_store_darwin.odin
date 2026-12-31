package x

import "core:crypto"
import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import auth "../auth"
import store "../intentstore"
import soc "../soceffects"
import "spec"

// The foreground host authenticates the full request against its current
// owner policy, active ticket, generation, exact path and anchored directory.
// Only the host supplies this callback. A capability record alone grants
// no authority.
Reader_Local_Gate :: struct {
	user: rawptr,
	current: proc(user: rawptr, capability: Local_Capability, owner: soc.Digest,
	              root: File_Root, leaf: string, bytes: u64) -> bool,
}

Reader_Local_File :: struct {
	root: File_Root,
	leaf: string,
	owner: soc.Digest,
}

@(private)
reader_leaf_valid :: proc(leaf: string) -> bool {
	if len(leaf) == 0 || len(leaf) > 180 || leaf[0] == '.' {return false}
	for c in transmute([]u8)leaf {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' ||
		   c == '.' || c == '-' || c == '_' {continue}
		return false
	}
	return true
}

@(private)
reader_local_valid :: proc(file: Reader_Local_File, cap: Local_Capability, right: spec.Secondary_Right) -> bool {
	if cap.right != spec.secondary_right(right) || !auth.valid_name(cap.account) ||
	   cap.generation == {} || cap.max_files == 0 || file.owner == {} ||
	   cap.root == "" || cap.root != file.root.path || !reader_leaf_valid(file.leaf) {return false}
	target, ok := cap.target.(State_File)
	return ok && target.path == file.leaf
}

@(private)
reader_local_current :: proc(file: Reader_Local_File, cap: Local_Capability, gate: Reader_Local_Gate, size: u64) -> bool {
	return gate.current != nil && gate.current(gate.user, cap, file.owner, file.root, file.leaf, size)
}

@(private)
Reader_File_Status :: enum u8 {Uncertain, Found, Missing, Limit}

@(private)
reader_read_file :: proc(dir: posix.FD, leaf: cstring, bound: int, a: mem.Allocator) -> ([]u8, Reader_File_Status) {
	fd := posix.openat(dir, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return nil, (.Missing if posix.errno() == .ENOENT else .Uncertain)}
	info: posix.stat_t
	buf: []u8
	result := Reader_File_Status.Uncertain
	if store.private_input_stat(fd, &info) {
		if i64(info.st_size) > i64(bound) {
			result = .Limit
		} else {
			data, err := make([]u8, int(info.st_size), a)
			if err == nil && store.read_open(fd, data) && store.private_regular(fd, len(data)) {
				buf, result = data, .Found
			}
		}
	}
	closed := posix.close(fd)
	if closed != .OK || posix.fsync(dir) != .OK {return nil, .Uncertain}
	return buf, result
}

@(private)
reader_record_digest :: proc(bytes: []u8) -> soc.Digest {
	h: hash.Context
	digest_init(&h, "noko.x.reader.record.v1")
	frame_bytes(&h, bytes)
	return finish(&h)
}

Reader_Replace_Fault :: enum {Before_Replace, After_Replace}

Reader_Replace_Probe :: struct {
	user: rawptr,
	at: proc(user: rawptr, step: Reader_Replace_Fault) -> bool,
}

@(private)
reader_replace :: proc(dir: posix.FD, target: cstring, bytes: []u8,
                        file: Reader_Local_File, cap: Local_Capability, gate: Reader_Local_Gate,
                        probe: Reader_Replace_Probe) -> soc.Category {
	nonce: [16]u8
	crypto.rand_bytes(nonce[:])
	temp: [len(".x-reader-") + 32 + 1]u8
	n := copy(temp[:], ".x-reader-")
	hex := "0123456789abcdef"
	for b, i in nonce {
		temp[n+2*i], temp[n+2*i+1] = hex[b>>4], hex[b&15]
	}
	leaf := cstring(&temp[0])
	fd := posix.openat(dir, leaf, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return .Unsent}
	written := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && store.write_all(fd, bytes) &&
		store.private_regular(fd, len(bytes)) && store.sync_payload(fd)
	closed := posix.close(fd)
	category := soc.Category.Unsent
	if written && closed == .OK && (probe.at == nil || probe.at(probe.user, .Before_Replace)) {
		if !reader_local_current(file, cap, gate, u64(len(bytes))) {
			category = .Denied
		} else if posix.renameat(dir, leaf, dir, target) == .OK {
			// The name may already be visible. A failure here is uncertain
			// and must never trigger a second provider turn.
			if (probe.at != nil && !probe.at(probe.user, .After_Replace)) || posix.fsync(dir) != .OK {return .Unknown}
			return .Complete
		}
	}
	if posix.unlinkat(dir, leaf, {}) != .OK || posix.fsync(dir) != .OK {return .Unknown}
	return category
}

@(private)
reader_leaf :: proc(name: string, out: []u8) -> cstring {
	if len(name) >= len(out) {return nil}
	n := copy(out, name)
	out[n] = 0
	return cstring(raw_data(out))
}

READER_MEMORY_PARTS :: 100
READER_MEMORY_PART_BYTES :: 80000
READER_MEMORY_BYTES :: 800000
READER_MEMORY_ROWS :: 10000

Reader_Memory :: struct {
	rows: []soc.JSON_Node,
	bytes: int,
}

// Read exact owner-authorized private memory parts. Each input part is a JSON
// array of rows, in source order. No partial result is returned on failure.
// JSON nodes and text belong to a, with no retained descriptors.
reader_memory :: proc(files: []Reader_Local_File, rights: []Local_Capability,
                       gate: Reader_Local_Gate, a: mem.Allocator, refs: []spec.File_Ref = nil) -> (Reader_Memory, soc.Category) {
	if len(files) == 0 || len(files) > READER_MEMORY_PARTS || len(rights) != len(files) || (refs != nil && len(refs) != len(files)) {return {}, .Invalid}
	for file, i in files {
		if file.owner != files[0].owner || rights[i].account != rights[0].account ||
		   rights[i].generation != rights[0].generation || !reader_local_valid(file, rights[i], .Memory_Read) ||
		   rights[i].limits.response_bytes == 0 {return {}, .Denied}
		for prior in files[:i] {
			if prior.root.path == file.root.path && prior.leaf == file.leaf {return {}, .Invalid}
		}
	}
	parts: [READER_MEMORY_PARTS][]soc.JSON_Node
	rows, bytes := 0, 0
	for file, i in files {
		cap := rights[i]
		bound := min(READER_MEMORY_PART_BYTES, READER_MEMORY_BYTES-bytes,
			int(min(cap.limits.response_bytes, READER_MEMORY_PART_BYTES)))
		if !reader_local_current(file, cap, gate, u64(bound)) || !store.private_directory(file.root.root) {
			return {}, .Denied
		}
		leaf: [181]u8
		payload, status := reader_read_file(file.root.root, reader_leaf(file.leaf, leaf[:]), bound, a)
		if status != .Found {return {}, (.Invalid if status == .Limit else .Unsent)}
		if refs != nil && (refs[i].length != u64(len(payload)) || refs[i].sha256 != reader_record_digest(payload)) {
			return {}, .Denied
		}
		b := soc.json_bounds(READER_MEMORY_PART_BYTES)
		b.members = READER_MEMORY_ROWS
		b.nodes = READER_MEMORY_PART_BYTES
		if soc.preflight_json(string(payload), b, a) != .Valid {return {}, .Invalid}
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, a, a)
		work := INPUT_KEY_WORK
		canonical := reader_input_key_check(string(payload), &work, b.members, mem.dynamic_arena_allocator(&arena))
		mem.dynamic_arena_destroy(&arena)
		if canonical != .Valid {return {}, .Invalid}
		doc, parsed := soc.decode_json(string(payload), b, a)
		if parsed != .Valid || doc.kind != .Array || len(doc.items) > READER_MEMORY_ROWS-rows {return {}, .Invalid}
		for row in doc.items {if row.kind != .Object {return {}, .Invalid}}
		parts[i] = doc.items
		bytes += len(payload)
		rows += len(doc.items)
	}
	result, err := make([]soc.JSON_Node, rows, a)
	if err != nil {return {}, .Unsent}
	n := 0
	for part in parts[:len(files)] {n += copy(result[n:], part)}
	for file, i in files {
		if !reader_local_current(file, rights[i], gate, 0) {return {}, .Denied}
	}
	return {result, bytes}, .Complete
}

@(private)
reader_scope_valid :: proc(text: string) -> bool {
	return reader_leaf_valid(text) && len(text) <= 128 && !strings.contains(text, "..")
}
