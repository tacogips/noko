#+test
package specialistcatalog

// Native cases over real private catalogs below TMPDIR. The gate directory is
// private and owned by the task, so fixtures are left for it to clean.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../catalog"

@(private = "file")
open_private_directory :: proc(path: string) -> i32 {
 name := strings.clone_to_cstring(path, context.allocator)
 defer delete(name, context.allocator)
 fd := i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
 if fd < 0 { return -1 }
 st: posix.stat_t
 if posix.fstat(posix.FD(fd), &st) != .OK || transmute(u16)st.st_mode & 0o7777 != 0o700 {
  _ = posix.close(posix.FD(fd))
  return -1
 }
 return fd
}

@(private = "file")
make_directory :: proc(path: string) -> bool {
 name := strings.clone_to_cstring(path, context.allocator)
 defer delete(name, context.allocator)
 mode := transmute(posix.mode_t)u16(0o700)
 return posix.mkdir(name, mode) == .OK && posix.chmod(name, mode) == .OK
}

// Returns an owned absolute working directory with private subdirectories.
@(private = "file")
make_working :: proc(initialized: bool) -> (string, bool) {
 base := posix.getenv("TMPDIR")
 if base == nil { return "", false }
 random: u64
 arc4random_buf(&random, size_of(random))
 trimmed := strings.trim_right(string(base), "/")
 working := fmt.aprintf("%s/specialist-%016x", trimmed, random)
 if !make_directory(working) { delete(working); return "", false }
 if !initialized { return working, true }
 for suffix in ([3]string{"/.noko", "/.noko/config", "/state"}) {
  path := strings.concatenate({working, suffix})
  made := make_directory(path)
  delete(path)
  if !made { delete(working); return "", false }
 }
 return working, true
}

@(private = "file")
with_catalog :: proc(working: string, mode: catalog.Open_Mode, id: string, serial: u8) -> bool {
 config_path := strings.concatenate({working, "/.noko/config"})
 defer delete(config_path)
 store_path := strings.concatenate({working, "/state"})
 defer delete(store_path)
 config := open_private_directory(config_path)
 store := open_private_directory(store_path)
 defer _ = posix.close(posix.FD(config))
 defer _ = posix.close(posix.FD(store))
 c, s: posix.stat_t
 if posix.fstat(posix.FD(config), &c) != .OK || posix.fstat(posix.FD(store), &s) != .OK { return false }
 root := catalog.Verified_Root{store_fd = store, config_fd = config, device = u64(s.st_dev), inode = u64(s.st_ino), config_device = u64(c.st_dev), config_inode = u64(c.st_ino)}
 owner, err := catalog.open(root, mode, context.allocator)
 if err != .None { return false }
 defer _ = catalog.close(&owner)
 if id == "" { return true }
 source := fmt.aprintf(`{{"format":"noko-local-v1","id":"%s","entryStepId":"s","nodes":[{{"id":"n","kind":"literal","text":"a"}}],"steps":[{{"id":"s","nodeId":"n"}}],"transitions":[]}}`, id)
 defer delete(source)
 items := [1]catalog.Change_Item{{id = id, bytes = transmute([]u8)source}}
 request: catalog.Request_ID
 request[15] = serial
 receipt, apply_error := catalog.apply(&owner, catalog.Caller{principal = "local", author = true}, request, catalog.Change{intent = .Import, items = items[:], reason = "test"}, context.allocator)
 for item in receipt.items { delete(transmute([]u8)item.key.id, receipt.allocator) }
 if receipt.items != nil { delete(receipt.items, receipt.allocator) }
 return apply_error == .None
}

@(private = "file")
request_for :: proc(working: string) -> Request {
 return Request{working_dir = working, open_directory = open_private_directory}
}

// The published bytes, owned by the caller. Empty when absent.
@(private = "file")
published_bytes :: proc(working: string) -> string {
 path := strings.concatenate({working, "/.noko/", SNAPSHOT_NAME})
 defer delete(path)
 name := strings.clone_to_cstring(path)
 defer delete(name)
 fd := i32(posix.open(name, {.NOFOLLOW}, {}))
 if fd < 0 { return strings.clone("") }
 defer _ = posix.close(posix.FD(fd))
 buf: [8192]u8
 n := posix.read(posix.FD(fd), raw_data(buf[:]), len(buf))
 return strings.clone(string(buf[:max(int(n), 0)]))
}

// Count directory entries that look like staging files.
@(private = "file")
staging_left :: proc(working: string) -> int {
 path := strings.concatenate({working, "/.noko"})
 defer delete(path)
 name := strings.clone_to_cstring(path)
 defer delete(name)
 dir := posix.opendir(name)
 if dir == nil { return -1 }
 defer _ = posix.closedir(dir)
 count := 0
 for {
  entry := posix.readdir(dir)
  if entry == nil { break }
  if strings.has_prefix(string(cstring(&entry.d_name[0])), ".specialist-catalog.") { count += 1 }
 }
 return count
}

@(private = "file")
Probe :: struct {
 stop: Stage,
 replace_leaf: bool,
 working: string,
}

@(private = "file")
probe_checkpoint :: proc(data: rawptr, at: Stage) -> bool {
 probe := (^Probe)(data)
 if at != probe.stop { return true }
 if !probe.replace_leaf { return false }
 // Replace the destination with a different valid private leaf.
 path := strings.concatenate({probe.working, "/.noko/", SNAPSHOT_NAME})
 defer delete(path)
 name := strings.clone_to_cstring(path)
 defer delete(name)
 _ = posix.unlink(name)
 fd := i32(posix.open(name, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
 if fd < 0 { return false }
 _ = posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600))
 foreign_text := "other writer\n"
 _ = posix.write(posix.FD(fd), raw_data(foreign_text), c.size_t(len(foreign_text)))
 _ = posix.close(posix.FD(fd))
 return true
}

@(test)
test_wholly_absent_default_is_empty_and_refresh_refuses :: proc(t: ^testing.T) {
 working, ok := make_working(false)
 if !testing.expect(t, ok) { return }
 defer delete(working)
 response, status := list(request_for(working), context.allocator)
 testing.expect_value(t, status, Status.Ok)
 testing.expect_value(t, string(response.bytes), "{\"cards\":[]}\n")
 release(&response)
 release(&response)
 refused, refused_status := refresh(request_for(working), context.allocator)
 testing.expect_value(t, refused_status, Status.Uninitialized)
 testing.expect_value(t, len(refused.bytes), 0)
 request := request_for(working)
 missing := strings.concatenate({working, "/elsewhere"})
 defer delete(missing)
 request.state_root = missing
 _, explicit_status := list(request, context.allocator)
 testing.expect(t, explicit_status != .Ok, "an absent explicit root must refuse")
}

@(test)
test_refresh_publishes_sorted_cards :: proc(t: ^testing.T) {
 working, ok := make_working(true)
 if !testing.expect(t, ok) { return }
 defer delete(working)
 testing.expect(t, with_catalog(working, .Init, "", 0))
 testing.expect(t, with_catalog(working, .Existing, "b", 1))
 testing.expect(t, with_catalog(working, .Existing, "a.b", 2))
 testing.expect(t, with_catalog(working, .Existing, "a", 3))
 response, status := refresh(request_for(working), context.allocator)
 defer release(&response)
 if !testing.expect_value(t, status, Status.Ok) { return }
 text := string(response.bytes)
 first := strings.index(text, `"workflowName":"a"`)
 second := strings.index(text, `"workflowName":"a.b"`)
 third := strings.index(text, `"workflowName":"b"`)
 testing.expect(t, first >= 0 && first < second && second < third)
 disk := published_bytes(working)
 defer delete(disk)
 testing.expect_value(t, disk, text)
 listed, list_status := list(request_for(working), context.allocator)
 defer release(&listed)
 testing.expect_value(t, list_status, Status.Ok)
 testing.expect_value(t, string(listed.bytes), text)
}

@(test)
test_cancel_keeps_previous_snapshot :: proc(t: ^testing.T) {
 working, ok := make_working(true)
 if !testing.expect(t, ok) { return }
 defer delete(working)
 testing.expect(t, with_catalog(working, .Init, "", 0))
 first, status := refresh(request_for(working), context.allocator)
 release(&first)
 testing.expect_value(t, status, Status.Ok)
 previous := published_bytes(working)
 defer delete(previous)
 testing.expect(t, with_catalog(working, .Existing, "a", 1))
 for stage in ([4]Stage{.Fenced, .Staging, .Staged, .Rename}) {
  probe := Probe{stop = stage, working = working}
  request := request_for(working)
  request.checkpoint = probe_checkpoint
  request.checkpoint_data = &probe
  response, refused := refresh(request, context.allocator)
  testing.expect_value(t, refused, Status.Cancelled)
  testing.expect_value(t, len(response.bytes), 0)
  now := published_bytes(working)
  testing.expect_value(t, now, previous)
  delete(now)
  testing.expect_value(t, staging_left(working), 0)
 }
 probe := Probe{stop = .Parent_Sync, working = working}
 request := request_for(working)
 request.checkpoint = probe_checkpoint
 request.checkpoint_data = &probe
 response, unsynced := refresh(request, context.allocator)
 testing.expect_value(t, unsynced, Status.Replaced_Unsynced)
 testing.expect_value(t, len(response.bytes), 0)
 now := published_bytes(working)
 defer delete(now)
 testing.expect(t, strings.contains(now, `"workflowId":"a"`))
}

@(test)
test_replaced_destination_is_stale :: proc(t: ^testing.T) {
 working, ok := make_working(true)
 if !testing.expect(t, ok) { return }
 defer delete(working)
 testing.expect(t, with_catalog(working, .Init, "", 0))
 first, status := refresh(request_for(working), context.allocator)
 release(&first)
 testing.expect_value(t, status, Status.Ok)
 probe := Probe{stop = .Staged, replace_leaf = true, working = working}
 request := request_for(working)
 request.checkpoint = probe_checkpoint
 request.checkpoint_data = &probe
 _, stale := refresh(request, context.allocator)
 testing.expect_value(t, stale, Status.Stale)
 now := published_bytes(working)
 defer delete(now)
 testing.expect_value(t, now, "other writer\n")
 testing.expect_value(t, staging_left(working), 0)
}

@(test)
test_held_fence_is_busy :: proc(t: ^testing.T) {
 working, ok := make_working(true)
 if !testing.expect(t, ok) { return }
 defer delete(working)
 testing.expect(t, with_catalog(working, .Init, "", 0))
 path := strings.concatenate({working, "/.noko"})
 defer delete(path)
 held := open_private_directory(path)
 testing.expect_value(t, host_flock(held, LOCK_EXCLUSIVE_NONBLOCK), 0)
 _, busy := refresh(request_for(working), context.allocator)
 testing.expect_value(t, busy, Status.Busy)
 _ = posix.close(posix.FD(held))
 response, status := refresh(request_for(working), context.allocator)
 defer release(&response)
 testing.expect_value(t, status, Status.Ok)
}

@(private = "file")
failing_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
 if mode == .Free || mode == .Free_All { return nil, nil }
 return nil, .Out_Of_Memory
}

@(test)
test_allocation_failure_publishes_nothing :: proc(t: ^testing.T) {
 working, ok := make_working(true)
 if !testing.expect(t, ok) { return }
 defer delete(working)
 testing.expect(t, with_catalog(working, .Init, "", 0))
 testing.expect(t, with_catalog(working, .Existing, "a", 1))
 failing := mem.Allocator{procedure = failing_allocation}
 response, status := refresh(request_for(working), failing)
 testing.expect_value(t, status, Status.Out_Of_Memory)
 testing.expect_value(t, len(response.bytes), 0)
 disk := published_bytes(working)
 defer delete(disk)
 testing.expect_value(t, disk, "")
 testing.expect_value(t, staging_left(working), 0)
}

// Fails one allocation, counted from one, over a tracking allocator.
// lifetime: the loop iteration that declares it owns it.
@(private = "file")
Nth_Refusal :: struct {
 tracking: mem.Tracking_Allocator,
 calls, fail_at: int,
}

@(private = "file")
nth_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
 refusal := (^Nth_Refusal)(data)
 if mode == .Alloc || mode == .Alloc_Non_Zeroed {
  refusal.calls += 1
  if refusal.calls == refusal.fail_at { return nil, .Out_Of_Memory }
 }
 inner := mem.tracking_allocator(&refusal.tracking)
 return inner.procedure(inner.data, mode, size, alignment, old_memory, old_size, location)
}

// A relative path takes a join, a work buffer and the result; an absolute one
// only the last two. Every refusal is told apart from a refused path and keeps
// nothing.
@(private = "file")
expect_resolution_refusals :: proc(t: ^testing.T, path, expected: string, allocations: int) {
 for fail_at in 1 ..= allocations + 1 {
  refusal := Nth_Refusal{fail_at = fail_at}
  mem.tracking_allocator_init(&refusal.tracking, context.allocator)
  defer mem.tracking_allocator_destroy(&refusal.tracking)
  a := mem.Allocator{nth_allocation, &refusal}
  resolved, result := resolve_path_checked("/work", path, a)
  if fail_at <= allocations {
   testing.expect_value(t, result, Path_Result.Out_Of_Memory)
   testing.expect_value(t, resolved, "")
  } else {
   testing.expect_value(t, result, Path_Result.Ok)
   testing.expect_value(t, resolved, expected)
   testing.expect_value(t, refusal.calls, allocations)
   delete(resolved, a)
  }
  testing.expect_value(t, len(refusal.tracking.allocation_map), 0)
 }
}

@(test)
test_pure_order_decision_and_paths :: proc(t: ^testing.T) {
 expect_resolution_refusals(t, "./state//x/", "/work/state/x", 3)
 expect_resolution_refusals(t, "/abs//y", "/abs/y", 2)
 nothing, refused := resolve_path_checked("/work", "../x", context.allocator)
 testing.expect_value(t, refused, Path_Result.Refused)
 testing.expect_value(t, nothing, "")
 testing.expect(t, compare_identity({"user", "db:a", "a"}, {"user", "db:a.b", "a.b"}) < 0)
 testing.expect(t, compare_identity({"user", "db:a", "a"}, {"user", "db:a", "a"}) == 0)
 testing.expect(t, compare_identity({"user", "db:a", "b"}, {"user", "db:a", "a"}) > 0)
 good := Publish_Facts{true, true, true, true, true, true, true, true}
 testing.expect_value(t, decide_publish(good), Publish_Decision.Replace)
 unfenced := good
 unfenced.fence_held = false
 testing.expect_value(t, decide_publish(unfenced), Publish_Decision.Busy)
 drifted := good
 drifted.heads_same = false
 testing.expect_value(t, decide_publish(drifted), Publish_Decision.Stale)
 partial := good
 partial.staged_complete = false
 testing.expect_value(t, decide_publish(partial), Publish_Decision.Refuse)
 joined, ok := resolve_path("/work", "./state//x/", context.allocator)
 testing.expect(t, ok)
 testing.expect_value(t, joined, "/work/state/x")
 delete(joined)
 _, escaped := resolve_path("/work", "../x", context.allocator)
 testing.expect(t, !escaped)
}
