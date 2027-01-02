package catalog

import "core:sys/posix"

@(private)
root_binding :: proc(root: Verified_Root) -> (Authority_Record, bool) {
 r: Authority_Record
 if root.store_fd < 0 || root.config_fd < 0 || root.device == 0 || root.inode == 0 || root.config_device == 0 || root.config_inode == 0 { return r, false }
 store, project: posix.stat_t
 if posix.fstat(posix.FD(root.store_fd), &store) != {} || posix.fstat(posix.FD(root.config_fd), &project) != {} { return r, false }
 dirs := [2]posix.stat_t{store, project}
 for st in dirs {
  if !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.geteuid() || transmute(u16)st.st_mode & 0o7777 != 0o700 { return r, false }
 }
 if u64(store.st_dev) != root.device || u64(store.st_ino) != root.inode || u64(project.st_dev) != root.config_device || u64(project.st_ino) != root.config_inode { return r, false }
 r.project_len = 16; r.store_len = 16
 for i in 0..<8 {
  shift := uint(56-8*i)
  r.project[i] = u8((u64(project.st_dev) >> shift) & 255); r.project[8+i] = u8((u64(project.st_ino) >> shift) & 255)
  r.store[i] = u8((u64(store.st_dev) >> shift) & 255); r.store[8+i] = u8((u64(store.st_ino) >> shift) & 255)
 }
 return r, true
}
