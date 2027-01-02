#+test
package runstore
import "core:testing"
import "core:mem"
import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
// Refuse one acquisition through the test tracking allocator and record the
// exact blocks that the partially constructed fixture owns.
@(private)
Fixture_Alloc :: struct {
 backing: mem.Allocator,
 fail_at, calls, live, bad: int,
 blocks: [16]struct {ptr: rawptr, size: int},
}

@(private)
fixture_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
 old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := (^Fixture_Alloc)(data)
 allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed
 resizing := mode == .Resize || mode == .Resize_Non_Zeroed
 if allocating || (resizing && size > old_size) {
  f.calls += 1
  if f.calls == f.fail_at {return nil, .Out_Of_Memory}
 }
 slot := -1
 if old_memory != nil && (mode == .Free || resizing) {
  for block, i in f.blocks {
   if block.ptr == old_memory && (block.size == old_size || (mode == .Free && old_size == 0)) {slot = i; break}
  }
  if slot < 0 {
   f.bad += 1
   return nil, .Invalid_Argument
  }
 }
 // Odin free(ptr) uses zero for an unsized free. Forward the recorded
 // size for that identity; a supplied size must have matched above.
 released_size := old_size
 if slot >= 0 && mode == .Free {released_size = f.blocks[slot].size}
 bytes, err := f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, released_size, loc)
 if err != nil {return bytes, err}
 if slot >= 0 {
  f.blocks[slot] = {}
  f.live -= 1
 }
 if (allocating || resizing) && raw_data(bytes) != nil {
  for &block in f.blocks {
   if block.ptr == nil {
    block = {raw_data(bytes), size}
    f.live += 1
    return bytes, err
   }
  }
  f.bad += 1
 }
 return bytes, err
}

@(private)
fixture_free_workspaces :: proc(items: []^$T, a: mem.Allocator) {
 for i := len(items); i > 0; i -= 1 {
  if items[i-1] != nil {free(items[i-1], a)}
  items[i-1] = nil
 }
}

@(private)
fixture_workspaces :: proc($T: typeid, $N: int, a := context.allocator) -> ([N]^T, bool) {
 items: [N]^T
 for i in 0..<N {
  ptr, err := new(T, a)
  if err != nil || ptr == nil {
   fixture_free_workspaces(items[:i], a)
   return {}, false
  }
  items[i] = ptr
 }
 return items, true
}

// The create boundary needs the complete set even when create itself uses
// only the first workspace. A complete set belongs to the caller.
@(private)
fixture_create :: proc($N: int, owner: ^Owner, token: u64, h: rs.Header, binding: Binding,
 a := context.allocator, calls: ^int = nil) -> ([N]^rs.Workspace, Commit_Result, bool) {
 work, ready := fixture_workspaces(rs.Workspace, N, a)
 if !ready {return {}, {}, false}
 if calls != nil {calls^ += 1}
 created, _ := create(owner, token, h, binding, work[0])
 return work, created, true
}

@(private)
fixture_create_refusals :: proc(t: ^testing.T, $N: int, owner: ^Owner, token: u64, root: posix.FD,
 name: cstring, h: rs.Header, binding: Binding) {
 cursor, old_head := owner.cursor, owner.workspace
 for at in 1..=N {
  f := Fixture_Alloc{backing = context.allocator, fail_at = at}
  a := mem.Allocator{fixture_allocate, &f}
  calls := 0
  work, result, ready := fixture_create(N, owner, token, h, binding, a, &calls)
  testing.expect(t, !ready && result == (Commit_Result{}) && work == ([N]^rs.Workspace{}))
  testing.expect(t, calls == 0 && owner.cursor == cursor && owner.workspace == old_head)
  fd := posix.openat(root, name, {.DIRECTORY})
  testing.expect(t, fd < 0 && posix.errno() == .ENOENT)
  if fd >= 0 {posix.close(fd)}
  // Even an unexpected publication must close before the test frees storage.
  if ready && owner.live {close(owner, token)}
  fixture_free_workspaces(work[:], a)
  testing.expect_value(t, f.calls, at)
  testing.expect(t, f.live == 0 && f.bad == 0)
 }
}

@(test)
committed_rejects_invalid_capability :: proc(t: ^testing.T) {
 header, summary, status := committed(-1, 1)
 testing.expect(t, status.reason == .Invalid && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
}

@(test)
committed_rejects_non_directory_run_names :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','c','m','t','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 root := posix.open(cstring(&path[0]), {.DIRECTORY})
 if root < 0 {testing.expect(t, false); return}
 defer posix.close(root)
 name: cstring = "000000000000002a"
 if !testing.expect(t, posix.symlinkat("missing", root, name) == .OK) {return}
 header, summary, status := committed(i32(root), 42)
 testing.expect(t, status.reason == .Policy && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
 posix.unlinkat(root, name, {})
 file := posix.openat(root, name, {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.unlinkat(root, name, {})
 posix.close(file)
 header, summary, status = committed(i32(root), 42)
 testing.expect(t, status.reason == .Policy && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
 posix.unlinkat(root, name, {})
 if !testing.expect(t, posix.mkfifoat(root, name, transmute(posix.mode_t)u16(0o600)) == .OK) {return}
 header, summary, status = committed(i32(root), 42)
 testing.expect(t, status.reason == .Policy && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
 posix.unlinkat(root, name, {})
 if !testing.expect(t, posix.mkdirat(root, name, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
 defer posix.unlinkat(root, name, {.REMOVEDIR})
 dir := posix.openat(root, name, {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 if !testing.expect(t, posix.fchmod(dir, transmute(posix.mode_t)u16(0o777)) == .OK) {return}
 header, summary, status = committed(i32(root), 42)
 testing.expect(t, status.reason == .Policy && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
}

// Neither replay publishes a head, a summary, a stamp or a cursor when the image,
// the directory or both do not close.
@(test)
a_replay_publishes_nothing_when_a_descriptor_does_not_close :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','r','c','l','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 root := posix.open(cstring(&path[0]), {.DIRECTORY})
 if root < 0 {testing.expect(t, false); return}
 defer posix.close(root)
 defer posix.unlinkat(root, "owner.lock", {})
 meta, ok := fd_metadata(i32(root))
 if !testing.expect(t, ok) {return}
 owner: Owner
 token, acquired := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, acquired.reason == .None) {return}
 defer if owner.live {close(&owner, token)}
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 binding := Binding{plan = plan, identity = h.identity}
 fixture_create_refusals(t, 3, &owner, token, root, "0000000000000007", h, binding)
 work, created, ready := fixture_create(3, &owner, token, h, binding)
 if !testing.expect(t, ready) {return}
 defer fixture_free_workspaces(work[:], context.allocator)
 defer if owner.live {testing.expect_value(t, close(&owner, token).reason, Reason.None)}
 a, b := work[1], work[2]
 if !testing.expect(t, created.status.reason == .None) {return}
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 digest := created.digest

 for fail in u8(1)..=3 {
  release := Release_Fixture{fail = fail}
  head, summary, status := committed_replay_core(i32(root), h, plan, 1, digest, nil, nil, a, b, nil, nil, nil, nil, nil, release_fixture, &release)
  testing.expectf(t, status.reason == .IO && status.revision == 0 && head == nil && summary == (Summary{}), "replay %d: %v", fail, status.reason)
  testing.expectf(t, release.calls == 2 && !release.kinds[0] && release.kinds[1], "replay %d: %d releases", fail, release.calls)
  testing.expect(t, a.revision == 0 && b.revision == 0)

  release = {fail = fail}
  cursor := owner.cursor
  rebuilt, stamp, reopened := rebuild_core(&owner, token, h, binding, 1, digest, nil, nil, a, b, nil, nil, nil, nil, nil, release_fixture, &release)
  testing.expectf(t, reopened.reason == .IO && reopened.revision == 0 && rebuilt == nil && stamp == (Stamp{}), "rebuild %d: %v", fail, reopened.reason)
  testing.expectf(t, release.calls == 2 && !release.kinds[0] && release.kinds[1], "rebuild %d: %d releases", fail, release.calls)
  testing.expect(t, owner.cursor == cursor && owner.workspace == nil && !owner.poisoned && a.revision == 0 && b.revision == 0)
 }

 // An earlier failure keeps its reason and still closes both.
 release := Release_Fixture{fail = 3}
 _, _, rejected := committed_replay_core(i32(root), h, plan, 1, digest, nil, nil, a, b, committed_reject_check, nil, nil, nil, nil, release_fixture, &release)
 testing.expect(t, rejected.reason == .Ownership_Lost && release.calls == 2)
 release = {fail = 3}
 stop := Cancel_Fixture{stop_at = 1}
 _, _, cancelled := rebuild_core(&owner, token, h, binding, 1, digest, nil, nil, a, b, cancel_fixture, &stop, nil, nil, nil, release_fixture, &release)
 testing.expect(t, cancelled.reason == .Cancelled && release.calls == 2)

 release = {}
 head, summary, status := committed_replay_core(i32(root), h, plan, 1, digest, nil, nil, a, b, nil, nil, nil, nil, nil, release_fixture, &release)
 testing.expect(t, status.reason == .None && head != nil && summary.revision == 1 && release.calls == 2)
 release = {}
 rebuilt, stamp, reopened := rebuild_core(&owner, token, h, binding, 1, digest, nil, nil, a, b, nil, nil, nil, nil, nil, release_fixture, &release)
 testing.expect(t, reopened.reason == .None && rebuilt != nil && stamp.revision == 1 && release.calls == 2)
 if rebuilt == nil {return}
 // A wrong generation closes nothing and leaves the live head alone.
 release = {fail = 3}
 other := a
 if rebuilt == a {other = b}
 _, _, stale := rebuild_core(&owner, token + 1, h, binding, 1, digest, nil, nil, rebuilt, other, nil, nil, nil, nil, nil, release_fixture, &release)
 testing.expect(t, stale.reason == .Ownership_Lost && release.calls == 0 && rebuilt.revision == 1 && owner.workspace == rebuilt)
}
