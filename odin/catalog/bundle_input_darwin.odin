package catalog

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

// A regular file owns only bytes. An explicit directory owns the exact root
// bytes and a separate canonical body. Release with the original allocator.
Change_Source :: struct {
 bytes, bundle_body: []u8,
 allocator: mem.Allocator,
 file: Source_File,
}

// Identity of the selected filesystem entry, taken from the stat checked
// against both the opened descriptor and the named entry.
Source_File :: struct {
 device, inode, links: u64,
 size: i64,
 uid, mode: u32,
 modified_s, modified_ns, changed_s, changed_ns: i64,
}

release_change_source :: proc(source: ^Change_Source) {
 if source == nil { return }
 wipe_bundle_bytes(source.bytes,source.allocator)
 wipe_bundle_bytes(source.bundle_body,source.allocator)
 source^ = {}
}

@(private)
Capture_Row :: struct {
 entry: Bundle_Entry,
 stat: posix.stat_t,
 parent: int,
}

@(private)
Bundle_Capture :: struct {
 rows: [BUNDLE_MAX_ENTRIES]Capture_Row,
 count, remaining, item_limit, body_limit: int,
 device: posix.dev_t,
 root_inode: posix.ino_t,
 user: posix.uid_t,
 guard: Operation_Guard,
 allocator: mem.Allocator,
}

@(private)
capture_release :: proc(c: ^Bundle_Capture) {
 for row in c.rows[:c.count] {
  delete(row.entry.path,c.allocator)
  wipe_bundle_bytes(row.entry.bytes,c.allocator)
 }
}

@(private)
capture_stat :: proc(g: ^Operation_Guard, fd: posix.FD, name: cstring, st: ^posix.stat_t) -> Error {
 for {
  if e := guard_check(g); e != .None { return e }
  rc := posix.fstat(fd,st) if name == nil else posix.fstatat(fd,name,st,{.SYMLINK_NOFOLLOW})
  if rc == {} { return .None }
  if input_errno()^ != EINTR { return .Invalid_Input_File }
 }
}

@(private)
capture_same :: proc(a,b: posix.stat_t) -> bool {
 return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode &&
        a.st_size == b.st_size && a.st_uid == b.st_uid && a.st_nlink == b.st_nlink &&
        a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private)
capture_open :: proc(g: ^Operation_Guard, fd: posix.FD, name: cstring, directory: bool) -> (posix.FD, Error) {
 flags: posix.O_Flags = {.NOFOLLOW,.CLOEXEC,.NONBLOCK,.NOCTTY}
 if directory { flags += {.DIRECTORY} }
 for {
  if e := guard_check(g); e != .None { return -1,e }
  child := posix.openat(fd,name,flags,{})
  if child >= 0 { return child,.None }
  if input_errno()^ != EINTR { return -1,.Invalid_Input_File }
 }
}

@(private)
capture_local :: proc(g: ^Operation_Guard, fd: posix.FD) -> Error {
 fs: [272]u64
 for {
  if e := guard_check(g); e != .None { return e }
  if input_statfs(i32(fd),raw_data(fs[:])) == 0 { break }
  if input_errno()^ != EINTR { return .Invalid_Input_File }
 }
 return .None if u32(fs[8]) & MNT_LOCAL != 0 else .Invalid_Input_File
}

@(private)
capture_file :: proc(c: ^Bundle_Capture, fd: posix.FD, size: int) -> ([]u8, Error) {
 bytes, ae := make([]u8,size,c.allocator)
 if ae != nil { return nil,.Out_Of_Memory }
 published := false
 defer if !published { wipe_bundle_bytes(bytes,c.allocator) }
 offset := 0
 for offset < size {
  if e := guard_check(&c.guard); e != .None { return nil,e }
  n := input_read(i32(fd),&bytes[offset],uint(size-offset))
  if n > 0 { offset += n; continue }
  if n == 0 || input_errno()^ != EINTR { return nil,.Invalid_Input_File }
 }
 extra: u8
 for {
  if e := guard_check(&c.guard); e != .None { return nil,e }
  n := input_read(i32(fd),&extra,1)
  if n == 0 { break }
  if n > 0 || input_errno()^ != EINTR { return nil,.Invalid_Input_File }
 }
 published = true
 return bytes,.None
}

@(private)
capture_verify :: proc(c: ^Bundle_Capture, fd: posix.FD, name: cstring, before: posix.stat_t) -> Error {
 after: posix.stat_t
 if e := capture_stat(&c.guard,fd,name,&after); e != .None { return e }
 return .None if capture_same(before,after) else .Invalid_Input_File
}

@(private)
capture_child_opened :: proc(c: ^Bundle_Capture, fd: posix.FD, row: int, directory: bool) -> Error {
 before := c.rows[row].stat
 if e := capture_verify(c,fd,nil,before); e != .None { return e }
 if directory {
  if e := capture_directory(c,fd,row); e != .None { return e }
 } else {
  bytes, err := capture_file(c,fd,int(before.st_size))
  if err != .None { return err }
  c.rows[row].entry.bytes = bytes
 }
 return capture_verify(c,fd,nil,before)
}

@(private)
capture_child :: proc(c: ^Bundle_Capture, fd: posix.FD, parent: int, component: string, inode: posix.ino_t) -> Error {
 if c.count == len(c.rows) || !bundle_component(component) { return .Invalid_Input_File }
 path_buffer: [4096]u8
 used := 0
 if parent >= 0 {
  parent_path := c.rows[parent].entry.path
  if len(parent_path)+1+len(component) > len(path_buffer) { return .Invalid_Input_File }
  used = copy(path_buffer[:],parent_path)
  path_buffer[used] = '/'
  used += 1
 }
 used += copy(path_buffer[used:],component)
 path := string(path_buffer[:used])
 if !bundle_path(path) { return .Invalid_Input_File }
 name: [256]u8
 copy(name[:],component)
 before: posix.stat_t
 if e := capture_stat(&c.guard,fd,cstring(&name[0]),&before); e != .None { return e }
 directory := posix.S_ISDIR(before.st_mode)
 mode := transmute(u16)before.st_mode
 if before.st_dev != c.device || before.st_ino != inode || before.st_uid != c.user || mode & 0o022 != 0 ||
    (!directory && (!posix.S_ISREG(before.st_mode) || before.st_nlink != 1 || before.st_size < 0)) {
  return .Invalid_Input_File
 }
 if directory && before.st_ino == c.root_inode { return .Invalid_Input_File }
 for previous in c.rows[:c.count] {
  if strings.equal_fold(previous.entry.path,path) || (directory && previous.stat.st_ino == before.st_ino) { return .Invalid_Input_File }
 }
 charge := 10+used
 if !directory {
  charge += 32
  if i64(before.st_size) > i64(c.remaining-charge) { return .Invalid_Input_File }
  charge += int(before.st_size)
 }
 if charge > c.remaining { return .Invalid_Input_File }
 c.remaining -= charge
 stored_path, ae := strings.clone(path,c.allocator)
 if ae != nil { return .Out_Of_Memory }
 row := c.count
 c.rows[row] = {
  entry = {path = stored_path, kind = .Directory if directory else .File, executable = !directory && mode & 0o100 != 0},
  stat = before, parent = parent,
 }
 c.count += 1
 child, err := capture_open(&c.guard,fd,cstring(&name[0]),directory)
 if err != .None { return err }
 err = capture_child_opened(c,child,row,directory)
 if posix.close(child) != {} { return .Invalid_Input_File }
 if err != .None { return err }
 return capture_verify(c,fd,cstring(&name[0]),before)
}

@(private)
capture_enumerate :: proc(c: ^Bundle_Capture, directory: posix.DIR, fd: posix.FD, parent: int) -> Error {
 for {
  if e := guard_check(&c.guard); e != .None { return e }
  input_errno()^ = 0
  entry := posix.readdir(directory)
  if entry == nil {
   if input_errno()^ == EINTR { continue }
   if input_errno()^ != 0 { return .Invalid_Input_File }
   break
  }
  length := int(entry.d_namelen)
  if length > 255 { return .Invalid_Input_File }
  name := string(entry.d_name[:length])
  if name == "." || name == ".." { continue }
  if e := capture_child(c,fd,parent,name,entry.d_ino); e != .None { return e }
 }
 for row in c.rows[:c.count] {
  if row.parent != parent { continue }
  part := row.entry.path[strings.last_index_byte(row.entry.path,'/')+1:]
  name: [256]u8
  copy(name[:],part)
  if e := capture_verify(c,fd,cstring(&name[0]),row.stat); e != .None { return e }
 }
 return .None
}

@(private)
capture_directory :: proc(c: ^Bundle_Capture, fd: posix.FD, parent: int) -> Error {
 fresh, err := capture_open(&c.guard,fd,".",true)
 if err != .None { return err }
 directory := posix.fdopendir(fresh)
 if directory == nil {
  _ = posix.close(fresh)
  return .Invalid_Input_File
 }
 err = capture_enumerate(c,directory,fd,parent)
 if posix.closedir(directory) != {} { return .Invalid_Input_File }
 return err
}

@(private)
capture_selected :: proc(c: ^Bundle_Capture, fd: posix.FD, before: posix.stat_t, directory: bool) -> (Change_Source, Error) {
 if e := capture_verify(c,fd,nil,before); e != .None { return {},e }
 if e := capture_local(&c.guard,fd); e != .None { return {},e }
 source := Change_Source{allocator = c.allocator, file = {
  device = u64(before.st_dev), inode = u64(before.st_ino), links = u64(before.st_nlink), size = i64(before.st_size),
  uid = u32(before.st_uid), mode = u32(transmute(posix._mode_t)before.st_mode),
  modified_s = i64(before.st_mtim.tv_sec), modified_ns = i64(before.st_mtim.tv_nsec),
  changed_s = i64(before.st_ctim.tv_sec), changed_ns = i64(before.st_ctim.tv_nsec),
 }}
 published := false
 defer if !published { release_change_source(&source) }
 if directory {
  if before.st_dev != c.device || before.st_uid != c.user || transmute(u16)before.st_mode & 0o022 != 0 { return {},.Invalid_Input_File }
  c.root_inode = before.st_ino
  _ = durability_fault("bundle-root-open-v1")
  if e := capture_directory(c,fd,-1); e != .None { return {},e }
  entries: [BUNDLE_MAX_ENTRIES]Bundle_Entry
  root_found := false
  for row,i in c.rows[:c.count] {
   at := i
   for at > 0 && entries[at-1].path > row.entry.path { entries[at] = entries[at-1]; at -= 1 }
   entries[at] = row.entry
   if row.entry.path == BUNDLE_ROOT && row.entry.kind == .File {
    source.bytes = row.entry.bytes
    c.rows[i].entry.bytes = nil
    root_found = true
   }
  }
  if !root_found { return {},.Invalid_Input_File }
  body, err := encode_bundle(entries[:c.count],c.body_limit,c.allocator)
  if err != .None { return {},err }
  source.bundle_body = body
 } else {
  if before.st_size < 0 || i64(before.st_size) > i64(c.item_limit) { return {},.Invalid_Input_File }
  bytes, err := capture_file(c,fd,int(before.st_size))
  if err != .None { return {},err }
  source.bytes = bytes
 }
 if e := capture_verify(c,fd,nil,before); e != .None { return {},e }
 published = true
 return source,.None
}

@(private)
capture_path :: proc(c: ^Bundle_Capture, fd: posix.FD, path: string, bundle_path_allowed: bool) -> (Change_Source, Error) {
 slash := strings.index_byte(path,'/')
 leaf := slash < 0
 part := path if leaf else path[:slash]
 name: [256]u8
 copy(name[:],part)
 before: posix.stat_t
 if e := capture_stat(&c.guard,fd,cstring(&name[0]),&before); e != .None { return {},e }
 directory := posix.S_ISDIR(before.st_mode)
 if (!directory && (!leaf || !posix.S_ISREG(before.st_mode))) || (leaf && directory && !bundle_path_allowed) { return {},.Invalid_Input_File }
 child, oe := capture_open(&c.guard,fd,cstring(&name[0]),directory)
 if oe != .None { return {},oe }
 source: Change_Source
 err := capture_verify(c,child,nil,before)
 if err == .None {
  if leaf { source, err = capture_selected(c,child,before,directory) }
  else { source, err = capture_path(c,child,path[slash+1:],bundle_path_allowed) }
 }
 if posix.close(child) != {} { err = .Invalid_Input_File }
 if err == .None { err = capture_verify(c,fd,cstring(&name[0]),before) }
 if err != .None { release_change_source(&source); return {},err }
 return source,.None
}

// The authorized caller lends its project descriptor. Selection and every
// subsequent read stay descriptor-relative even if a pathname is replaced.
read_change_source :: proc(root: i32, path: string, cancelled: ^u32, a: mem.Allocator, item_id := "", remaining := MAX_ITEM_BYTES) -> (Change_Source, Error) {
 if root < 0 || len(path) > 4096 || remaining < 0 || (item_id != "" && !valid_id(item_id)) { return {},.Invalid_Input_File }
 // Preserve the established relative-file grammar. The stricter bundle
 // grammar applies to the selected directory and everything inside it.
 start := 0
 for i in 0..=len(path) {
  if i < len(path) && path[i] != '/' {
   if path[i] == 0 { return {},.Invalid_Input_File }
   continue
  }
  part := path[start:i]
  if len(part) == 0 || len(part) > 255 || part == "." || part == ".." { return {},.Invalid_Input_File }
  start = i+1
 }
 item_limit := min(MAX_ITEM_BYTES,remaining)
 body_limit := item_limit-bundle_header_size(item_id)
 now := time.tick_now()
 capture := Bundle_Capture{
  remaining = body_limit-len(BUNDLE_MAGIC)-4, item_limit = item_limit, body_limit = body_limit,
  user = posix.geteuid(), guard = {started = now, last = now, cancelled = cancelled}, allocator = a,
 }
 defer capture_release(&capture)
 st: posix.stat_t
 if e := capture_stat(&capture.guard,posix.FD(root),nil,&st); e != .None { return {},e }
 if !posix.S_ISDIR(st.st_mode) { return {},.Invalid_Input_File }
 capture.device = st.st_dev
 return capture_path(&capture,posix.FD(root),path,bundle_path(path))
}
