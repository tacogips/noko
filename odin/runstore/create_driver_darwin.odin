package runstore

// Test-only cuts around the create selection, compiled only into the fixture
// driver with -define:RUNHOST_DRIVER=true. Release builds see a nil hook, so
// create keeps using native_select and reads no environment variable.
//
// RH_CRASH_POINT and RH_PAUSE_POINT name one of
//   create_before_select   candidate synced, journal not yet selected
//   create_after_select    native selection done, nothing acknowledged
//   create_unknown_ack     native selection done, then reported as failed
// The first two stop the process (exit 42) or raise SIGSTOP. The third runs
// the real selection and returns an I/O failure, which the create core treats
// as an unknown commit. No cut interrupts the rename itself.
@(private)
RUNSTORE_DRIVER :: #config(RUNHOST_DRIVER, false)

@(private)
create_select_hook :: proc "contextless" () -> Select_Fn {
 when RUNSTORE_DRIVER {
  return driver_select
 } else {
  return nil
 }
}

when RUNSTORE_DRIVER {
 foreign import driver_libc "system:c"
 @(default_calling_convention="c")
 foreign driver_libc {
  @(link_name="getenv") driver_getenv :: proc(name: cstring) -> cstring ---
  @(link_name="_exit") driver_exit :: proc(code: i32) ---
  @(link_name="raise") driver_raise :: proc(signal: i32) -> i32 ---
 }

 // SIGSTOP on Darwin.
 @(private)
 DRIVER_SIGSTOP :: 17

 @(private)
 driver_at :: proc "contextless" (variable: cstring, point: string) -> bool {
  return string(driver_getenv(variable)) == point
 }

 @(private)
 driver_select :: proc "contextless" (dir, pinned: i32) -> Reason {
  if driver_at("RH_CRASH_POINT", "create_before_select") { driver_exit(42) }
  if driver_at("RH_PAUSE_POINT", "create_before_select") { _ = driver_raise(DRIVER_SIGSTOP) }
  if reason := native_select(dir, pinned); reason != .None { return reason }
  if driver_at("RH_CRASH_POINT", "create_after_select") { driver_exit(42) }
  if driver_at("RH_PAUSE_POINT", "create_after_select") { _ = driver_raise(DRIVER_SIGSTOP) }
  if driver_at("RH_CRASH_POINT", "create_unknown_ack") { return .IO }
  return .None
 }
}
