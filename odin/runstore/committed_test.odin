#+test
package runstore
import "core:testing"
import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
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
 defer close(&owner, token)
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 binding := Binding{plan = plan, identity = h.identity}
 live, a, b := new(rs.Workspace), new(rs.Workspace), new(rs.Workspace)
 defer free(live); defer free(a); defer free(b)
 created, _ := create(&owner, token, h, binding, live)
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
