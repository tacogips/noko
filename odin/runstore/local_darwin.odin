package runstore

// Reports whether a borrowed descriptor is on a local volume, for readers that
// must refuse other volumes before any journal is opened. It grants nothing.
descriptor_is_local :: proc(fd: i32) -> bool {
 local, ok := statfs_local(fd)
 return ok && local
}
