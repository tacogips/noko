package runstore

// Locking alone confers no ownership: callers must first validate the pinned
// directory and lock inode and revalidate their name binding after locking.
foreign import lock_libc "system:c"
foreign lock_libc {
 @(link_name="flock") lock_flock :: proc "c" (fd: i32, operation: i32) -> i32 ---
}

@(private)
Lock_Attempt :: proc "contextless" (fd: i32) -> (result: i32, error: i32)

@(private)
native_lock_attempt :: proc "contextless" (fd: i32) -> (i32, i32) {
 result := lock_flock(fd, 2 | 4) // LOCK_EX | LOCK_NB
 if result == 0 {return 0, 0}
 return result, io_errno()^
}

// Darwin EWOULDBLOCK is 35. Do not retry contention. EINTR is bounded;
// other errors fail closed. The descriptor is never unlocked here.
@(private)
try_lock :: proc "contextless" (fd: i32, attempt: Lock_Attempt) -> Reason {
 if fd < 0 || attempt == nil {return .Invalid}
 for interrupted in 0..=16 {
  result, err := attempt(fd)
  if result == 0 {return .None}
  if err == 35 {return .Busy}
  if err != 4 || interrupted == 16 {return .IO}
 }
 return .IO
}
