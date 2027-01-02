#+build darwin
package main

// Preflight of the managed tree. It runs before Soko can walk or hash a file, so a page
// limit alone never bounds Soko's work. Every step is descriptor relative and no-follow,
// through the objectfs bindings. The scan counts every entry, including entries off the
// requested page and staging files, and fails closed on anything it does not recognise.

import "core:c"
import "core:sys/posix"
import objectfs "../../../vendor/soko/odin/objectfs"
import storage "../../storage"

// The fixed relative child below the trusted directory that holds the buckets.
STORE_CHILD :: storage.STORE_CHILD

TREE_MAX_ENTRIES :: 4096
TREE_MAX_BYTES :: u64(64 << 20)
// Store root, bucket and the key components.
TREE_MAX_DEPTH :: storage.MAX_COMPONENTS + 2
TREE_MAX_PATH :: storage.MAX_NAME + objectfs.MAX_BUCKET_BYTES + 1
// Group and other write bits. Nothing in the tree may carry them.
LOOSE_MODE :: u16(0o022)
PRIVATE_MODE :: u16(0o077)

Tree :: struct {
	entries: int,
	bytes:   u64,
	stages:  int,
}

Tree_Error :: enum u8 {
	None,
	Unsafe, // link, special node, shared file, foreign owner, mount crossing or bad spelling
	Limit,
	Io,
}

@(private = "file")
Scan :: struct {
	dev:  u64,
	euid: u32,
	tree: Tree,
}

dev_of :: proc(st: objectfs.Stat) -> u64 {
	return u64(u32(st.dev))
}

owned_by_me :: proc(st: objectfs.Stat) -> bool {
	return st.uid == u32(posix.geteuid())
}

// A staging file is exactly the prefix and sixteen lowercase hex digits.
@(private = "file")
is_stage_name :: proc(name: string) -> bool {
	prefix := objectfs.STAGE_PREFIX
	if len(name) != objectfs.STAGE_NAME_LEN || name[:len(prefix)] != prefix {
		return false
	}
	for ch in transmute([]u8)name[len(prefix):] {
		switch ch {
		case '0' ..= '9', 'a' ..= 'f':
		case:
			return false
		}
	}
	return true
}

@(private = "file")
scan_entry :: proc(s: ^Scan, dir: c.int, name: string, depth: int, rel: int) -> Tree_Error {
	s.tree.entries += 1
	if s.tree.entries > TREE_MAX_ENTRIES {
		return .Limit
	}
	stage := is_stage_name(name)
	if len(name) > storage.MAX_NAME || !(stage || storage.segment_ok(name)) {
		return .Unsafe
	}
	path := rel + 1 + len(name)
	if path > TREE_MAX_PATH {
		return .Limit
	}
	buf: [objectfs.MAX_KEY_BYTES + 8]u8
	copy(buf[:], name)
	buf[len(name)] = 0
	cname := cstring(&buf[0])

	st: objectfs.Stat
	if objectfs.sys_fstatat(dir, cname, &st, objectfs.AT_SYMLINK_NOFOLLOW) != 0 {
		return .Io
	}
	if !owned_by_me(st) || dev_of(st) != s.dev || st.mode & LOOSE_MODE != 0 {
		return .Unsafe
	}
	if objectfs.is_reg(st) {
		if st.nlink != 1 || st.size < 0 {
			return .Unsafe
		}
		if stage {
			s.tree.stages += 1
		}
		size := u64(st.size)
		if size > TREE_MAX_BYTES - s.tree.bytes {
			return .Limit
		}
		s.tree.bytes += size
		return .None
	}
	if stage || !objectfs.is_dir(st) {
		return .Unsafe
	}
	child := objectfs.sys_openat(
		dir,
		cname,
		objectfs.O_RDONLY | objectfs.O_DIRECTORY | objectfs.O_NOFOLLOW | objectfs.O_CLOEXEC,
	)
	if child < 0 {
		return .Io
	}
	defer objectfs.sys_close(child)
	// The entry must still be the directory that was checked.
	after: objectfs.Stat
	if objectfs.sys_fstat(child, &after) != 0 {
		return .Io
	}
	if after.ino != st.ino || dev_of(after) != dev_of(st) {
		return .Unsafe
	}
	return scan_dir(s, child, depth + 1, path)
}

@(private = "file")
scan_dir :: proc(s: ^Scan, dir: c.int, depth: int, rel: int) -> Tree_Error {
	if depth > TREE_MAX_DEPTH {
		return .Limit
	}
	// A fresh descriptor gives the stream its own offset. The stream owns it.
	fd := objectfs.sys_openat(
		dir,
		".",
		objectfs.O_RDONLY | objectfs.O_DIRECTORY | objectfs.O_NOFOLLOW | objectfs.O_CLOEXEC,
	)
	if fd < 0 {
		return .Io
	}
	stream := objectfs.sys_fdopendir(fd)
	if stream == nil {
		objectfs.sys_close(fd)
		return .Io
	}
	defer objectfs.sys_closedir(stream)
	for {
		// readdir reports the end and a failure alike, so errno is cleared first.
		objectfs.clear_errno()
		ent := objectfs.sys_readdir(stream)
		if ent == nil {
			break
		}
		n := int(ent.namlen)
		if n > len(ent.name) {
			return .Io
		}
		name := string(ent.name[:n])
		if name == "." || name == ".." {
			continue
		}
		if e := scan_entry(s, fd, name, depth, rel); e != .None {
			return e
		}
	}
	if objectfs.last_errno() != 0 {
		return .Io
	}
	return .None
}

// Scans the store child of the trusted directory. An absent child is an empty tree.
tree_scan :: proc(base: c.int, base_dev: u64) -> (t: Tree, absent: bool, err: Tree_Error) {
	root := objectfs.sys_openat(
		base,
		STORE_CHILD,
		objectfs.O_RDONLY | objectfs.O_DIRECTORY | objectfs.O_NOFOLLOW | objectfs.O_CLOEXEC,
	)
	if root < 0 {
		if objectfs.last_errno() == objectfs.ENOENT {
			return {}, true, .None
		}
		return {}, false, .Io
	}
	defer objectfs.sys_close(root)
	st: objectfs.Stat
	if objectfs.sys_fstat(root, &st) != 0 {
		return {}, false, .Io
	}
	if !objectfs.is_dir(st) || !owned_by_me(st) || dev_of(st) != base_dev || st.mode & LOOSE_MODE != 0 {
		return {}, false, .Unsafe
	}
	s := Scan {
		dev  = dev_of(st),
		euid = u32(posix.geteuid()),
	}
	e := scan_dir(&s, root, 1, 0)
	return s.tree, false, e
}

// Projected growth of one put. It adds the new leaf, its stage, the missing parents and
// the bucket, and twice the content because the stage and the old bytes coexist.
tree_allows_put :: proc(t: Tree, length: int, name: string) -> bool {
	slashes := 0
	for ch in transmute([]u8)name {
		if ch == '/' {
			slashes += 1
		}
	}
	extra := slashes + 4
	if t.entries > TREE_MAX_ENTRIES - extra || length < 0 {
		return false
	}
	need := u64(length) * 2
	return need <= TREE_MAX_BYTES && t.bytes <= TREE_MAX_BYTES - need
}
