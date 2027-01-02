package main

import "core:os"
import "core:sys/posix"

// Test-only evidence and failure probes for the durable catalog start adapter.
// They exist only in the fixture driver built with -define:RUNHOST_DRIVER=true.
// Release builds compile every body to nothing and read no environment.
//
// RH_COUNT_FD names an inherited descriptor (3 or higher). Each event writes
// one line to it and never a path or a byte of user data. The events are
//   owner_open     the adapter opened a catalog owner
//   snapshot_read  the adapter selected and loaded a snapshot
//   release        the adapter ran its single release
// RH_FAIL_PROBE names one probe. Both probes run the real operation first,
// then report the injected result, so cleanup and policy checks still happen.
//   release_fail     the release did its cleanup and then reports failure
//   revalidate_fail  the real recheck ran and then reports a conflict
// RH_PAUSE_POINT selects a stop before the named grant reopen, after named
// preflight, or after durable selection.
CATALOG_RUN_DRIVER :: #config(RUNHOST_DRIVER, false)

// Integer ids keep the probe names out of binaries built without the driver.
CATALOG_RUN_BEGIN_SELECTED :: 1
CATALOG_RUN_REVALIDATE_FAIL :: 2
CATALOG_RUN_RELEASE_FAIL :: 3
CATALOG_RUN_NAMED_PREFLIGHT :: 4
CATALOG_RUN_NAMED_GRANT_REOPEN :: 5

// Keeps the imports used when the driver code is compiled out.
catalog_run_driver_anchor :: proc() {
 _ = os.get_env_alloc
 _ = posix.write
}

// Writes one counter line. A missing or invalid descriptor is ignored.
catalog_run_count :: proc(event: string) {
 _ = event
 when CATALOG_RUN_DRIVER {
  text := os.get_env_alloc("RH_COUNT_FD", context.allocator)
  defer delete(text)
  fd := 0
  for ch in transmute([]u8)text {
   if ch < '0' || ch > '9' || fd > 1000 { return }
   fd = fd * 10 + int(ch - '0')
  }
  if len(text) == 0 || fd < 3 { return }
  line: [32]u8
  if len(event) + 1 > len(line) { return }
  copy(line[:], event)
  line[len(event)] = '\n'
  _ = posix.write(posix.FD(fd), raw_data(line[:]), uint(len(event) + 1))
 }
}

// True when the named failure probe is armed.
catalog_run_probe :: proc(id: int) -> bool {
 _ = id
 when CATALOG_RUN_DRIVER {
  name := "release_fail"
  if id == CATALOG_RUN_REVALIDATE_FAIL { name = "revalidate_fail" }
  armed := os.get_env_alloc("RH_FAIL_PROBE", context.allocator)
  defer delete(armed)
  return armed == name
 }
 return false
}

// Stops at the armed boundary so the parent can change a fixture.
catalog_run_pause :: proc(id: int) {
 _ = id
 when CATALOG_RUN_DRIVER {
  name: string
  switch id {
  case CATALOG_RUN_BEGIN_SELECTED: name = "catalog_begin_selected"
  case CATALOG_RUN_NAMED_PREFLIGHT: name = "named_preflight_selected"
  case CATALOG_RUN_NAMED_GRANT_REOPEN: name = "named_grant_reopen"
  case: return
  }
  point := os.get_env_alloc("RH_PAUSE_POINT", context.allocator)
  defer delete(point)
  if point == name { _ = posix.raise(posix.Signal(posix.SIGSTOP)) }
 }
}
