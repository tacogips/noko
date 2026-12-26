package runstore

// A name already checked with no-follow stat lost its binding if it vanishes
// or becomes a symlink. A directory open also reports ENOTDIR for a substituted
// non-directory. Other errors do not establish a namespace change.
@(private)
checked_open_error :: proc "contextless" (err: i32, directory: bool) -> Reason {
 if err == 2 || err == 62 || (directory && err == 20) {return .Ownership_Lost}
 return .IO
}

// Positioned transfers are private building blocks; they confer no authority to
// read or publish a journal. The caller owns and validates the descriptor.
@(private)
Transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool)

foreign import libc "system:c"
foreign libc {
 @(link_name="pread") io_pread :: proc "c" (fd: i32, buf: rawptr, count: int, offset: i64) -> int ---
 @(link_name="pwrite") io_pwrite :: proc "c" (fd: i32, buf: rawptr, count: int, offset: i64) -> int ---
 @(link_name="__error") io_errno :: proc "c" () -> ^i32 ---
}

// The statfs of the 64-bit inode layout, which statfs_local decodes. arm64 has
// it under the plain name; elsewhere the plain name fills the legacy layout,
// whose flags lie elsewhere. The same choice as odin/flowrun/host_darwin.odin.
when ODIN_ARCH == .arm64 {
 foreign libc {
  @(link_name="fstatfs") io_fstatfs :: proc "c" (fd: i32, buf: rawptr) -> i32 ---
 }
} else {
 foreign libc {
  @(link_name="fstatfs$INODE64") io_fstatfs :: proc "c" (fd: i32, buf: rawptr) -> i32 ---
 }
}

@(private)
native_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 n: int
 when RUNHOST_DRIVER {
  if !write {probe_note("read", fd, nil)}
 }
 if write {n = io_pwrite(fd, raw_data(data), len(data), offset)} else {n = io_pread(fd, raw_data(data), len(data), offset)}
 // Plain additions: errno of a failed call is still the one read below.
 when ODIN_TEST {
  if n > 0 {
   if write {transfer_write_bytes += n} else {transfer_read_bytes += n}
  }
 }
 return n, n < 0 && io_errno()^ == 4
}

// Reject offset overflow before any operation. EINTR is capped per stretch of
// zero progress; a positive short transfer resets that counter.
@(private)
transfer_all :: proc "contextless" (fd: i32, data: []u8, offset: u64, write: bool, transfer: Transfer) -> (done: int, ok: bool) {
 count, reason := transfer_all_checked(fd, data, offset, write, transfer)
 return count, reason == .None
}

@(private)
transfer_all_checked :: proc "contextless" (fd: i32, data: []u8, offset: u64, write: bool, transfer: Transfer) -> (done: int, reason: Reason) {
 if transfer == nil || offset > u64(max(i64)) || u64(len(data)) > u64(max(i64))-offset {return 0, .IO}
 interrupted := 0
 for done < len(data) {
  n, eintr := transfer(fd, data[done:], i64(offset+u64(done)), write)
  if n < 0 {
   if !eintr || interrupted >= 16 {return done, .IO}
   interrupted += 1
   continue
  }
  // EOF truncates a read, while a write with no progress is an I/O failure.
  if n == 0 {return done, write ? .IO : .Corrupt}
  if n > len(data)-done {return done, .IO}
  done += n
  interrupted = 0
 }
 return done, .None
}
