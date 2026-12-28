package catalog

@require import "core:c"
@require import "core:os"
@require import "core:sys/posix"

when #config(NOKO_CATALOG_DURABILITY_PROBE, false) {
 Durability_Poll :: struct { fd: c.int, events, revents: c.short }
 foreign import durability_libc "system:c"
 @(default_calling_convention="c") foreign durability_libc {
  @(link_name="poll") durability_poll :: proc(^Durability_Poll, c.uint, c.int) -> c.int ---
  @(link_name="_exit") durability_exit :: proc(c.int) ---
 }
}

@(private)
durability_fault :: proc(point: string) -> bool {
 when #config(NOKO_CATALOG_DURABILITY_PROBE, false) {
  setting := os.get_env_alloc("NOKO_CATALOG_DURABILITY_TEST", context.allocator)
  defer delete(setting)
  if setting != point { return false }
  signal, control: posix.stat_t
  if posix.fstat(posix.FD(3), &signal) != {} || posix.fstat(posix.FD(4), &control) != {} { return false }
  if transmute(u16)signal.st_mode & 0o170000 != 0o010000 || transmute(u16)control.st_mode & 0o170000 != 0o010000 { return false }
  if signal.st_dev == control.st_dev && signal.st_ino == control.st_ino { return false }
  grant_fd := Durability_Poll{fd = 4, events = 1}
  if durability_poll(&grant_fd, 1, 1000) <= 0 || grant_fd.revents & 1 == 0 { return false }
  grant: [8]u8
  if posix.read(posix.FD(4), &grant[0], 8) != 8 || string(grant[:]) != "NOKODUR1" { return false }
  if point == "reservation-write-v1" || point == "reservation-sync-v1" { return true }
  msg := "D\n"
  if posix.write(posix.FD(3), raw_data(msg), c.size_t(len(msg))) != len(msg) { durability_exit(191) }
  fd := Durability_Poll{fd = 4, events = 1}
  ready := durability_poll(&fd, 1, 10000)
  if point == "bundle-root-open-v1" && ready > 0 && fd.revents & 1 != 0 {
   resume: [8]u8
   if posix.read(posix.FD(4), &resume[0], 8) == 8 && string(resume[:]) == "NOKORSM1" { return true }
  }
  durability_exit(192)
 }
 return false
}
