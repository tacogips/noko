package runstore

// Darwin statfs layout (sys/mount.h): f_flags is the 64-bit field at byte offset 64
// (after the legacy shorts, six longs, fsid_t, uid and spare/type shorts).
// MNT_LOCAL (0x00001000) marks a local volume; network and pseudo volumes
// without it cannot honor the durability barriers this package requires.
@(private)
statfs_local :: proc (fd: i32) -> (local: bool, ok: bool) {
 if fd < 0 {return false, false}
 buf: [4096]u8 // struct statfs carries 1KiB path fields; never undersize it
 if io_fstatfs(fd, &buf[0]) != 0 {return false, false}
 flags := u32(buf[64]) | u32(buf[65])<<8 | u32(buf[66])<<16 | u32(buf[67])<<24
 return flags & 0x1000 != 0, true
}
