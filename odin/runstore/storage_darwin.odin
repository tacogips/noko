package runstore

// Darwin statfs layout (sys/mount.h, 64-bit inodes): f_flags is the 32-bit field
// at byte offset 64, after bsize, iosize, five 64-bit counts, fsid and owner,
// type. The struct carries 1KiB path fields; never undersize it.
// MNT_LOCAL (0x00001000) marks a local volume; network and pseudo volumes
// without it cannot honor the durability barriers this package requires.
@(private)
Statfs :: struct #align(8) {
 head:  [64]u8,
 flags: u32,
 rest:  [4096-68]u8,
}
#assert(offset_of(Statfs, flags) == 64)

@(private)
MNT_LOCAL :: 0x00001000

// fstatfs, or a test's answer.
@(private)
Statfs_Query :: #type proc "c" (fd: i32, buf: rawptr) -> i32

// The descriptor stays the caller's. ok is false when nothing was learned,
// which is not the same as a volume that is not local.
@(private)
statfs_local :: proc (fd: i32, query: Statfs_Query = io_fstatfs) -> (local: bool, ok: bool) {
 if fd < 0 {return false, false}
 info: Statfs
 if query(fd, &info) != 0 {return false, false}
 return info.flags & MNT_LOCAL != 0, true
}
