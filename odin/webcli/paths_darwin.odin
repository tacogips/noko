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

// Read the pinned definition. The parent must still be the pinned directory and
// the file a private single-link regular file of the serving user.
@(private)
read_definition :: proc(path: string, pinned: Id, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	parent, leaf := split_path(path) or_return
	chain: Chain
	dir := walk(parent, &chain) or_return
	defer close_fd(dir)
	if chain_last(&chain) != pinned {return nil, false}
	name: [256]u8
	copy(name[:255], leaf)
	fd := i32(posix.openat(posix.FD(dir), cstring(&name[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return nil, false}
	defer close_fd(fd)
	meta := stat_fd(fd) or_return
	if meta.mode & 0o170000 != 0o100000 || meta.mode & 0o7077 != 0 || meta.links != 1 ||
	   meta.uid != u32(posix.geteuid()) || meta.size == 0 || meta.size > MAX_DEFINITION {
		return nil, false
	}
	acl := wc_acl_get(fd, 0x100)
	if acl != nil {
		wc_acl_free(acl)
		return nil, false
	}
	if posix.errno() != .ENOENT {return nil, false}
	buffer, err := make([]u8, int(meta.size), allocator)
	if err != nil {return nil, false}
	total := 0
	for total < len(buffer) {
		room: int = len(buffer) - total
		got := posix.read(posix.FD(fd), raw_data(buffer[total:]), uint(room))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got <= 0 {
			delete(buffer, allocator)
			return nil, false
		}
		total += int(got)
	}
	return buffer, true
}
