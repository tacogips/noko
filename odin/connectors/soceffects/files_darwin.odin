package soc_effects

import "core:crypto"
import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import store "../intentstore"
import http "../../../vendor/odin-http-client/odin/http"

@(private)
safe_path_open :: proc(root: posix.FD, path: string) -> posix.FD {
	if !store.private_directory(root) || len(path) == 0 || len(path) > 4096 {return -1}
	dir := root
	remaining := path
	for {
		end := strings.index_byte(remaining, '/')
		last := end < 0
		if last {end = len(remaining)}
		name := remaining[:end]
		if len(name) == 0 || len(name) > 255 || name == "." || name == ".." ||
		   strings.index_byte(name, 0) >= 0 {
			if dir != root {posix.close(dir)}
			return -1
		}
		leaf: [256]u8
		copy(leaf[:], name)
		flags: posix.O_Flags = {.NOFOLLOW, .NONBLOCK, .CLOEXEC}
		if !last {flags += {.DIRECTORY}}
		next := posix.openat(dir, cstring(&leaf[0]), flags)
		closed := dir == root || posix.close(dir) == .OK
		if next < 0 {return -1}
		if !closed || (!last && !store.private_directory(next)) {
			posix.close(next)
			return -1
		}
		if last {return next}
		dir = next
		remaining = remaining[end+1:]
	}
}

@(private)
measure :: proc(fd: posix.FD) -> (Digest, u64, bool) {
	info: posix.stat_t
	if !store.private_input_stat(fd, &info) {return {}, 0, false}
	h: hash.Context
	hash.init(&h, .SHA256)
	text_frame(&h, "noko.social.file.v1")
	number_frame(&h, u64(info.st_dev))
	number_frame(&h, u64(info.st_ino))
	number_frame(&h, u64(info.st_size))
	number_frame(&h, u64(info.st_mtim.tv_sec))
	number_frame(&h, u64(info.st_mtim.tv_nsec))
	number_frame(&h, u64(info.st_ctim.tv_sec))
	number_frame(&h, u64(info.st_ctim.tv_nsec))
	return finish(&h), u64(info.st_size), true
}

// Host must authorize the exact path before this preview inspection.
file_identity :: proc(root: posix.FD, path: string) -> (Digest, bool) {
	fd := safe_path_open(root, path)
	if fd < 0 {return {}, false}
	id, _, valid := measure(fd)
	closed := posix.close(fd) == .OK
	if !closed || !valid {return {}, false}
	return id, true
}

@(private)
file_current :: proc(f: ^Checked_File) -> bool {
	if !f.open {return false}
	id, ok := file_identity(f.root, f.path)
	return ok && id == f.identity
}

// The snapshot has no directory entry before any data is written. It
// preserves immutable sent bytes even if the input changes after admission.
file_pin :: proc(ctx: ^Context, access: Access, root: posix.FD, ref: File_Ref,
                 limit: u64, out: ^Checked_File, allocator: mem.Allocator) -> Category {
	if out == nil || out.open || ref.digest == {} || ref.identity == {} ||
	   ref.length == 0 || ref.length > limit || ref.length > u64(max(i64)) {return .Invalid}
	auth := Authorization{point = .Read, access = access, file_path = ref.path}
	if !allowed(ctx, auth) || !store.private_directory(ctx.dir) {return .Denied}
	source := safe_path_open(root, ref.path)
	if source < 0 {return .Unsent}
	id, length, valid := measure(source)
	snapshot: posix.FD = -1
	ok := valid && id == ref.identity && length == ref.length
	if ok {
		snapshot = anonymous_snapshot(ctx.dir)
		if snapshot < 0 {
			ok = false
		} else {
			digest, copied := snapshot_digest(ctx, source, snapshot, length, allocator)
			ok = copied && digest == ref.digest && allowed(ctx, auth)
		}
	}
	after, _, stable := measure(source)
	closed := posix.close(source) == .OK
	if !ok || !closed || !stable || after != id {
		if snapshot >= 0 {posix.close(snapshot)}
		return .Unsent
	}
	file := Checked_File{fd = snapshot, length = length, digest = ref.digest, identity = id,
		open = true, root = root, path = ref.path}
	if !file_current(&file) || !allowed(ctx, auth) {
		file_close(&file)
		return .Unsent
	}
	out^ = file
	return .Complete
}

@(private)
anonymous_snapshot :: proc(dir: posix.FD) -> posix.FD {
	nonce: Intent_ID
	crypto.rand_bytes(nonce[:])
	name: [64]u8
	used := copy(name[:], ".social-input-")
	hex_write(name[used:], nonce[:])
	fd := posix.openat(dir, cstring(&name[0]), {.RDWR, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
	if fd < 0 {return -1}
	if posix.unlinkat(dir, cstring(&name[0]), {}) != .OK {
		posix.close(fd)
		return -1
	}
	return fd
}

@(private)
snapshot_digest :: proc(ctx: ^Context, from, to: posix.FD, length: u64,
                        allocator: mem.Allocator) -> (Digest, bool) {
	buf, err := make([]u8, 64 * 1024, allocator)
	if err != nil {return {}, false}
	defer delete(buf, allocator)
	defer mem.zero_explicit(raw_data(buf), len(buf))
	h: hash.Context
	hash.init(&h, .SHA256)
	read: u64
	for read < length {
		if !live(ctx) {return {}, false}
		n := posix.read(from, raw_data(buf), uint(min(length - read, u64(len(buf)))))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return {}, false}
		hash.update(&h, buf[:n])
		if to >= 0 && !store.write_all(to, buf[:n]) {return {}, false}
		read += u64(n)
	}
	return finish(&h), true
}

file_close :: proc(file: ^Checked_File) -> bool {
	if file == nil || !file.open {return true}
	ok := posix.close(file.fd) == .OK
	file^ = {}
	return ok
}

// Preview computes the exact digest under a path-specific grant. Apply pins
// that same file with file_pin before consuming the approval.
file_preview :: proc(ctx: ^Context, access: Access, root: posix.FD, path: string,
                     limit: u64, allocator: mem.Allocator) -> (File_Ref, Category) {
	auth := Authorization{point = .Read, purpose = .Preview, access = access, file_path = path}
	if !allowed(ctx, auth) {return {}, .Denied}
	fd := safe_path_open(root, path)
	if fd < 0 {return {}, .Unsent}
	before, length, valid := measure(fd)
	ref := File_Ref{path = path, length = length, identity = before}
	ok := valid && length > 0 && length <= limit
	if ok {ref.digest, ok = snapshot_digest(ctx, fd, -1, length, allocator)}
	after, _, stable := measure(fd)
	closed := posix.close(fd) == .OK
	at_path, present := file_identity(root, path)
	if !ok || !closed || !stable || !present || after != before || at_path != before ||
	   !allowed(ctx, auth) {return {}, .Unsent}
	return ref, .Complete
}

@(private)
multipart_source :: proc(ctx: ^Context, wire: ^Wire, allocator: mem.Allocator) -> (posix.FD, http.Source) {
	if !wire.file.open || !store.private_directory(ctx.dir) ||
	   wire.region.length > u64(max(i64)) - u64(len(wire.prefix)) - u64(len(wire.suffix)) {
		return -1, nil
	}
	fd := anonymous_snapshot(ctx.dir)
	if fd < 0 {return -1, nil}
	total := u64(len(wire.prefix)) + wire.region.length + u64(len(wire.suffix))
	ok := store.write_all(fd, wire.prefix) && copy_region(ctx, wire, fd, allocator) &&
		store.write_all(fd, wire.suffix)
	if !ok {
		posix.close(fd)
		return -1, nil
	}
	return fd, http.File_Region{i32(fd), 0, total}
}

@(private)
copy_region :: proc(ctx: ^Context, wire: ^Wire, fd: posix.FD, allocator: mem.Allocator) -> bool {
	buf, err := make([]u8, 64 * 1024, allocator)
	if err != nil {return false}
	defer delete(buf, allocator)
	defer mem.zero_explicit(raw_data(buf), len(buf))
	copied: u64
	for copied < wire.region.length {
		if !live(ctx) {return false}
		want := min(u64(len(buf)), wire.region.length - copied)
		got := posix.pread(wire.file.fd, raw_data(buf), uint(want), posix.off_t(wire.region.offset + copied))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got <= 0 || !store.write_all(fd, buf[:got]) {return false}
		copied += u64(got)
	}
	return true
}

@(private)
Output_Gate :: struct {
	ctx: ^Context,
	auth: Authorization,
	parent: posix.FD,
}

@(private)
output_allowed :: proc(user: rawptr) -> bool {
	gate := cast(^Output_Gate)user
	return store.private_directory(gate.parent) && allowed(gate.ctx, gate.auth)
}

// Publishes selected bytes to an exact, unused leaf of an already anchored
// private directory. The host authorizes the leaf relative to that directory.
// Unknown deliberately retains any final file whose publication is ambiguous.
publish_selected :: proc(ctx: ^Context, access: Access, parent: posix.FD, leaf: string,
                          data: []u8, limit: u64) -> Category {
	if leaf == "" || len(leaf) > 255 || leaf == "." || leaf == ".." ||
	   strings.index_byte(leaf, '/') >= 0 || strings.index_byte(leaf, 0) >= 0 ||
	   u64(len(data)) > limit {return .Invalid}
	gate := Output_Gate{ctx = ctx, parent = parent,
		auth = {point = .Publish, purpose = .Read, access = access, file_path = leaf}}
	if !output_allowed(&gate) {return .Denied}
	name: [256]u8
	copy(name[:], leaf)
	if !store.publish_guarded(parent, cstring(&name[0]), data, {&gate, output_allowed}) {return .Unknown}
	return .Complete if output_allowed(&gate) else .Denied
}
