#+build darwin
package webcli

// Operator locations only. Every component is opened without following links
// and no request value ever reaches these procedures.

import "core:mem"
import "core:sys/posix"
import ins "../instances"

foreign import webcli_libc "system:c"

@(default_calling_convention = "c")
foreign webcli_libc {
	@(private, link_name = "acl_get_fd_np")
	wc_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	wc_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private)
MAX_DEFINITION :: 1024 * 1024
@(private)
MAX_DEPTH :: 64
// Interrupted reads of one definition, over the whole of it. The serving thread
// does this read, so it cannot retry without end.
@(private)
MAX_INTERRUPTS :: 16

@(private)
Id :: struct {
	device, inode: u64,
}

// Identities of every directory from the root to the opened one.
@(private)
Chain :: struct {
	n:   int,
	ids: [MAX_DEPTH]Id,
}

@(private)
Meta :: struct {
	id:          Id,
	mode, uid:   u32,
	links, size: u64,
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
stat_fd :: proc(fd: i32) -> (Meta, bool) {
	s: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return {
		id = {u64(u32(s.st_dev)), u64(s.st_ino)},
		mode = u32(transmute(posix._mode_t)s.st_mode),
		uid = u32(s.st_uid),
		links = u64(s.st_nlink),
		size = u64(s.st_size),
	}, true
}

@(private)
chain_has :: proc(chain: ^Chain, id: Id) -> bool {
	for entry in chain.ids[:chain.n] {
		if entry == id {return true}
	}
	return false
}

@(private)
chain_last :: proc(chain: ^Chain) -> Id {
	return chain.ids[chain.n - 1]
}

// Open an absolute directory component by component.
@(private)
walk :: proc(path: string, chain: ^Chain) -> (fd: i32, ok: bool) {
	chain^ = {}
	if !ins.path_ok(path) {return -1, false}
	fd = i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if !chain_push(chain, fd) {
		close_fd(fd)
		return -1, false
	}
	start := 1
	for i := 1; i <= len(path); i += 1 {
		if i < len(path) && path[i] != '/' {continue}
		name: [256]u8
		copy(name[:255], path[start:i])
		start = i + 1
		next := i32(posix.openat(posix.FD(fd), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		close_fd(fd)
		fd = next
		if !chain_push(chain, fd) {
			close_fd(fd)
			return -1, false
		}
	}
	return fd, true
}

@(private)
chain_push :: proc(chain: ^Chain, fd: i32) -> bool {
	meta, found := stat_fd(fd)
	if !found || chain.n == MAX_DEPTH {return false}
	chain.ids[chain.n] = meta.id
	chain.n += 1
	return true
}

// A directory of the serving user with exactly mode 0700.
@(private)
private_dir :: proc(fd: i32) -> (Id, bool) {
	meta, ok := stat_fd(fd)
	if !ok || meta.mode != 0o040700 || meta.uid != u32(posix.geteuid()) {return {}, false}
	return meta.id, true
}

// Whether neither directory contains the other. An absent grant is disjoint and
// an unreadable one is not.
@(private)
disjoint_dirs :: proc(chain: ^Chain, other: string) -> bool {
	if other == "" {return true}
	walked: Chain
	fd, ok := walk(other, &walked)
	if !ok {return false}
	close_fd(fd)
	return !chain_has(chain, chain_last(&walked)) && !chain_has(&walked, chain_last(chain))
}

// The public session store is a private directory reached without links and
// apart from every other granted location.
@(private)
session_root_ok :: proc(request: Request, writer: ^Writer) -> bool {
	chain: Chain
	fd, ok := walk(request.graphql_runs, &chain)
	if !ok {return false}
	_, owned := private_dir(fd)
	close_fd(fd)
	if !owned {return false}
	others := [4]string{request.store.root, request.console.runs_root, request.editor.root, request.profile_dir}
	for other in others {
		if !disjoint_dirs(&chain, other) {return false}
	}
	if writer == nil {return true}
	// As for the writer runs, the definition lies outside the session store.
	parent, _, split := split_path(writer.at.definition)
	if !split || !disjoint_dirs(&chain, writer.at.runs) {return false}
	definition: Chain
	definition_fd, found := walk(parent, &definition)
	if !found {return false}
	close_fd(definition_fd)
	return !chain_has(&definition, chain_last(&chain))
}

// The catalog store and its configuration are private directories reached
// without links and apart from every other granted location. Both may name one
// directory.
@(private)
catalog_roots_ok :: proc(request: Request, writer: ^Writer) -> bool {
	for path in ([2]string{request.graphql_catalog, request.graphql_catalog_config}) {
		chain: Chain
		fd, ok := walk(path, &chain)
		if !ok {return false}
		_, owned := private_dir(fd)
		close_fd(fd)
		if !owned {return false}
		others := [5]string{request.store.root, request.graphql_runs, request.console.runs_root, request.editor.root, request.profile_dir}
		for other in others {
			if !disjoint_dirs(&chain, other) {return false}
		}
		if writer == nil {continue}
		parent, _, split := split_path(writer.at.definition)
		if !split || !disjoint_dirs(&chain, writer.at.runs) {return false}
		definition: Chain
		definition_fd, found := walk(parent, &definition)
		if !found {return false}
		close_fd(definition_fd)
		if chain_has(&definition, chain_last(&chain)) {return false}
	}
	return true
}

// The parent of an absolute file path and its final component.
@(private)
split_path :: proc(path: string) -> (parent, leaf: string, ok: bool) {
	if !ins.path_ok(path) {return "", "", false}
	at := len(path) - 1
	for at > 0 && path[at] != '/' {at -= 1}
	if at == 0 {return "", "", false}
	return path[:at], path[at + 1:], true
}

// What reading a definition needs of its open descriptor.
@(private)
Definition_Io :: struct {
	user:    rawptr,
	// The metadata, and whether the file carries no extended ACL.
	inspect: proc(user: rawptr, fd: i32) -> (Meta, bool),
	read:    proc(user: rawptr, fd: i32, data: []u8) -> (got: int, err: posix.Errno),
	// Closes a descriptor of this read. False when the close reported an error.
	// The descriptor is gone either way.
	close:   proc(user: rawptr, fd: i32) -> bool,
}

@(private)
disk_definition_io :: proc() -> Definition_Io {
	return {
		inspect = proc(user: rawptr, fd: i32) -> (Meta, bool) {
			meta, ok := stat_fd(fd)
			if !ok {return {}, false}
			acl := wc_acl_get(fd, 0x100)
			if acl != nil {
				wc_acl_free(acl)
				return {}, false
			}
			return meta, posix.errno() == .ENOENT
		},
		read = proc(user: rawptr, fd: i32, data: []u8) -> (got: int, err: posix.Errno) {
			got = int(posix.read(posix.FD(fd), raw_data(data), uint(len(data))))
			if got < 0 {err = posix.errno()}
			return
		},
		close = proc(user: rawptr, fd: i32) -> bool {return posix.close(posix.FD(fd)) == .OK},
	}
}

// A private single-link regular file of the serving user within the cap.
@(private)
definition_meta_ok :: proc(meta: Meta) -> bool {
	return meta.mode & 0o170000 == 0o100000 && meta.mode & 0o7077 == 0 && meta.links == 1 &&
	       meta.uid == u32(posix.geteuid()) && meta.size > 0 && meta.size <= MAX_DEFINITION
}

// Fill buffer and then find the end of the file.
@(private)
read_whole :: proc(io: Definition_Io, fd: i32, buffer: []u8) -> bool {
	total, interrupted := 0, 0
	extra: [1]u8
	for {
		full := total == len(buffer)
		got, err := io.read(io.user, fd, extra[:] if full else buffer[total:])
		if got < 0 && err == .EINTR {
			interrupted += 1
			if interrupted > MAX_INTERRUPTS {return false}
			continue
		}
		// A byte past the announced size means the file grew.
		if full {return got == 0}
		if got <= 0 {return false}
		total += got
	}
}

// The whole of an admissible definition, unchanged in size, identity and
// privacy from before the read to after it. An edit of the same size is not
// detected. On success the caller owns data.
@(private)
read_descriptor :: proc(io: Definition_Io, fd: i32, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	before, seen := io.inspect(io.user, fd)
	if !seen || !definition_meta_ok(before) {return nil, false}
	buffer, err := make([]u8, int(before.size), allocator)
	if err != nil {return nil, false}
	whole := read_whole(io, fd, buffer)
	after, still := io.inspect(io.user, fd)
	if !whole || !still || after != before {
		delete(buffer, allocator)
		return nil, false
	}
	return buffer, true
}

// Read the pinned definition. The parent must still be the pinned directory.
// Both descriptors are settled before any byte is handed out, so a failed close
// refuses the read. On success the caller owns data.
@(private)
read_definition :: proc(path: string, pinned: Id, io: Definition_Io, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	parent, leaf := split_path(path) or_return
	chain: Chain
	dir := walk(parent, &chain) or_return
	held: []u8
	read := false
	if chain_last(&chain) == pinned {held, read = read_leaf(dir, leaf, io, allocator)}
	closed := io.close(io.user, dir)
	if !read {return nil, false}
	if !closed {
		delete(held, allocator)
		return nil, false
	}
	return held, true
}

@(private = "file")
read_leaf :: proc(dir: i32, leaf: string, io: Definition_Io, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	name: [256]u8
	copy(name[:255], leaf)
	fd := i32(posix.openat(posix.FD(dir), cstring(&name[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return nil, false}
	held, read := read_descriptor(io, fd, allocator)
	closed := io.close(io.user, fd)
	if !read {return nil, false}
	if !closed {
		delete(held, allocator)
		return nil, false
	}
	return held, true
}
