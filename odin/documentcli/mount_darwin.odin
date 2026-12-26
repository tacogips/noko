#+build darwin
package documentcli

import "core:c"

foreign import libc "system:c"

when ODIN_ARCH == .arm64 {
	@(default_calling_convention = "c")
	foreign libc {
		@(private = "file", link_name = "getfsstat")
		c_getfsstat :: proc(buf: ^Mount_Record, size, flags: c.int) -> c.int ---
	}
} else {
	@(default_calling_convention = "c")
	foreign libc {
		@(private = "file", link_name = "getfsstat$INODE64")
		c_getfsstat :: proc(buf: ^Mount_Record, size, flags: c.int) -> c.int ---
	}
}

// sys/mount.h's statfs layout with 64-bit inodes.
@(private)
Mount_Record :: struct #align(8) {
	header:  [64]u8,
	flags:   u32,
	fs_type: [20]u8,
	on:      [1024]u8,
	tail:    [1056]u8,
}
#assert(size_of(Mount_Record) == 2168)
#assert(offset_of(Mount_Record, flags) == STATFS_FLAGS_OFFSET)
#assert(offset_of(Mount_Record, on) == 88)

@(private) MNT_NOWAIT :: 2
@(private) MOUNT_CAPACITY :: 128
@(private) Mount_Table :: [MOUNT_CAPACITY]Mount_Record
#assert(size_of(Mount_Table) <= max(c.int))

// The reader borrows the aligned output buffer for this call only.
@(private)
Mount_Reader :: #type proc(user: rawptr, records: ^Mount_Record, size, flags: c.int) -> (count, err: c.int)

@(private = "file")
read_mounts :: proc(user: rawptr, records: ^Mount_Record, size, flags: c.int) -> (c.int, c.int) {
	count := c_getfsstat(records, size, flags)
	return count, errno() if count < 0 else 0
}

@(private)
mount_preflight :: proc(user: rawptr, root: string) -> Root_Failure {
	return screen_mounts(read_mounts, user, root)
}

@(private)
screen_mounts :: proc(read: Mount_Reader, user: rawptr, root: string) -> Root_Failure {
	allocator := context.allocator
	records, alloc_err := make([]Mount_Record, MOUNT_CAPACITY, allocator)
	if alloc_err != nil {return .Indeterminate}
	defer delete(records, allocator)
	for _ in 0 ..= EINTR_RETRIES {
		count, err := read(user, &records[0], c.int(size_of(Mount_Table)), MNT_NOWAIT)
		if count < 0 && err == EINTR {continue}
		if err != 0 || count <= 0 || int(count) >= len(records) {return .Indeterminate}
		return classify_mounts(records[:count], root)
	}
	return .Indeterminate
}

// Borrow the mountpoint only while inspecting this record.
@(private = "file")
mountpoint :: proc(record: ^Mount_Record) -> (path: string, ok: bool) {
	n := 0
	for n < len(record.on) && record.on[n] != 0 {n += 1}
	if n == len(record.on) || n == 0 || record.on[0] != '/' {return "", false}
	path = string(record.on[:n])
	if path == "/" {return path, true}
	start := 1
	for i in 1 ..= len(path) {
		if i == len(path) || path[i] == '/' {
			part := path[start:i]
			if part == "" || part == "." || part == ".." {return "", false}
			start = i + 1
		}
	}
	return path, true
}

@(private = "file")
fold_ascii :: proc(b: u8) -> u8 {
	return b + 32 if b >= 'A' && b <= 'Z' else b
}

@(private = "file")
same_component :: proc(a, b: string) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		if fold_ascii(a[i]) != fold_ascii(b[i]) {return false}
	}
	return true
}

// Both paths are absolute and have no empty components except the leading slash.
@(private = "file")
mount_covers :: proc(mount, root: string) -> bool {
	if mount == "/" {return true}
	if len(mount) > len(root) {return false}
	start := 1
	for i in 1 ..= len(mount) {
		if i == len(mount) || mount[i] == '/' {
			if i < len(root) && root[i] != '/' {return false}
			if !same_component(mount[start:i], root[start:i]) {return false}
			start = i + 1
		}
	}
	return true
}

// A clean screen only permits the descriptor walk to begin.
@(private = "file")
classify_mounts :: proc(records: []Mount_Record, root: string) -> Root_Failure {
	saw_slash, nonlocal := false, false
	for &record in records {
		path, ok := mountpoint(&record)
		if !ok {return .Indeterminate}
		if path == "/" {saw_slash = true}
		if record.flags & MNT_LOCAL == 0 && mount_covers(path, root) {nonlocal = true}
	}
	if !saw_slash {return .Indeterminate}
	return .Not_Local if nonlocal else .None
}
