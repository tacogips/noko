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

@(private)
native_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 n: int
 if write {n = io_pwrite(fd, raw_data(data), len(data), offset)} else {n = io_pread(fd, raw_data(data), len(data), offset)}
 return n, n < 0 && io_errno()^ == 4
}

// Reject offset overflow before any operation. EINTR is capped per stretch of
// zero progress; a positive short transfer resets that counter.
@(private)
transfer_all :: proc "contextless" (fd: i32, data: []u8, offset: u64, write: bool, transfer: Transfer) -> (done: int, ok: bool) {
 if transfer == nil || offset > u64(max(i64)) || u64(len(data)) > u64(max(i64))-offset {return 0, false}
 interrupted := 0
 for done < len(data) {
  n, eintr := transfer(fd, data[done:], i64(offset+u64(done)), write)
  if n < 0 {
   if !eintr || interrupted >= 16 {return done, false}
   interrupted += 1
   continue
  }
  if n == 0 || n > len(data)-done {return done, false}
  done += n
  interrupted = 0
 }
 return done, true
}
