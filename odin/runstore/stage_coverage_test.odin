#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
import "core:testing"

Blob_Fixture :: struct { mode: int, calls: int }

blob_marker :: "s3cr3t-marker"

blob_fixture :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, Reason) {
 f := cast(^Blob_Fixture)ctx
 f.calls += 1
 switch f.mode {
 case 1: return 0, .Missing_Result
 case 4: copy(dst, transmute([]u8)string("X3cr3t-marker")); return len(blob_marker), .None
 case 5: dst[0] = 0xff; copy(dst[1:], transmute([]u8)string("3cr3t-marker")); return len(blob_marker), .None
 case: copy(dst, transmute([]u8)string(blob_marker)); return len(blob_marker), .None
 }
}

// The steps of the fixture after its directory is open. A test refuses one.
Coverage_Steps :: struct {
 metadata: proc "contextless" (fd: i32) -> (Metadata, bool),
 acquire:  proc(owner: ^Owner, root: i32, device, inode: u64) -> (u64, Status),
 close:    proc(fd: posix.FD) -> posix.result,
}

@(private)
coverage_close :: proc(fd: posix.FD) -> posix.result {return posix.close(fd)}

// Takes over `fd`. It is returned with a published token, or closed once with
// nothing published. The owner opens descriptors of its own.
@(private)
coverage_hold :: proc(fd: posix.FD, owner: ^Owner, token: ^u64, steps := Coverage_Steps{fd_metadata, acquire, coverage_close}) -> (root: posix.FD, meta: Metadata, ok: bool) {
 held, found := steps.metadata(i32(fd))
 if !found {
  _ = steps.close(fd)
  return -1, {}, false
 }
 got, status := steps.acquire(owner, i32(fd), held.device, held.inode)
 if got == 0 || status.reason != .None {
  _ = steps.close(fd)
  return -1, {}, false
 }
 token^ = got
 return fd, held, true
}

@(private)
coverage_root :: proc(t: ^testing.T, owner: ^Owner, token: ^u64, prefix: string, saved_path: ^[18]u8 = nil, audit: ^Fixture_Root_Audit = nil) -> (root: posix.FD, meta: Metadata, ok: bool) {
 directory :: ".raven/"
 suffix :: "XXXXXX"
 overhead :: len(directory) + len(suffix) + 1 // Include the terminator.
 path: [19]u8
 if len(prefix) > len(path) - overhead {return -1, {}, false}
 if saved_path != nil && len(prefix) > len(saved_path^) - overhead {return -1, {}, false}
 if audit != nil && len(prefix) > len(audit.path) - overhead {return -1, {}, false}
 suffix_start := len(directory) + len(prefix)
 path_end := suffix_start + len(suffix)
 copy(path[:len(directory)], directory)
 copy(path[len(directory):suffix_start], prefix)
 copy(path[suffix_start:path_end], suffix)
 path[path_end] = 0
 if !fixture_stage(audit, .Directory) {return -1, {}, false}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return -1, {}, false}
 if audit != nil {copy(audit.path[:], path[:len(audit.path)])}
 if !fixture_stage(audit, .Open) {
  audit.removed = posix.rmdir(cstring(&path[0])) == .OK
  return -1, {}, false
 }
 opened := posix.open(cstring(&path[0]), {.DIRECTORY})
 if opened < 0 {
  if saved_path != nil {posix.rmdir(cstring(&path[0]))}
  testing.expect(t, false)
  return -1, {}, false
 }
 steps := Coverage_Steps{fd_metadata, acquire, coverage_close}
 if audit != nil {
  audit.fd = opened
  steps.close = counted_coverage_close
  coverage_closes = 0
 }
 expected_refusal := true
 if !fixture_stage(audit, .Metadata) {
  steps.metadata = refused_metadata
 } else if !fixture_stage(audit, .Acquire) {
  steps.acquire = refused_acquire
 } else {
  expected_refusal = false
 }
 root, meta, ok = coverage_hold(opened, owner, token, steps)
 if audit != nil && !ok {
  audit.closes = coverage_closes
  audit.closed = posix.fcntl(opened, .GETFL) < 0 && posix.errno() == .EBADF
 }
 if saved_path != nil {
  if ok {
   copy(saved_path^[:], path[:len(saved_path^)])
  } else {
   removed := posix.rmdir(cstring(&path[0]))
   if audit != nil {audit.removed = removed == .OK}
  }
 }
 if !expected_refusal {testing.expect(t, ok, "the fixture owner")}
 return
}

@(private = "file", thread_local)
coverage_closes: int

@(private = "file")
counted_coverage_close :: proc(fd: posix.FD) -> posix.result {
 coverage_closes += 1
 return posix.close(fd)
}

@(private = "file")
refused_metadata :: proc "contextless" (fd: i32) -> (Metadata, bool) {return {}, false}

@(private = "file")
refused_acquire :: proc(owner: ^Owner, root: i32, device, inode: u64) -> (u64, Status) {return 0, {reason = .IO, phase = .Acquire}}

@(test)
a_refused_coverage_root_closes_its_directory :: proc(t: ^testing.T) {
 {
  owner: Owner
  token: u64
  root, _, ok := coverage_root(t, &owner, &token, "multix")
  testing.expect(t, !ok && root == -1 && token == 0 && !owner.live, "six bytes exceed the local path capacity")

  saved_path: [18]u8
  audit := Fixture_Root_Audit{fd = -1, refuse = .Open}
  root, _, ok = coverage_root(t, &owner, &token, "multi", &saved_path, &audit)
  testing.expect(t, !ok && root == -1 && token == 0 && !owner.live, "five bytes exceed the saved path capacity")
  testing.expect(t, audit.last == .None && audit.path == ([18]u8{}) && saved_path == ([18]u8{}))

  root, _, ok = coverage_root(t, &owner, &token, "four", &saved_path, &audit)
  testing.expect(t, !ok && root == -1 && audit.last == .Open && audit.path[17] == 0 && audit.removed,
   "four bytes fit the audited path with its terminator")
 }
 Row :: struct {steps: Coverage_Steps, ok: bool}
 for row, index in ([?]Row{
  {{refused_metadata, acquire, counted_coverage_close}, false},
  {{fd_metadata, refused_acquire, counted_coverage_close}, false},
  {{fd_metadata, acquire, counted_coverage_close}, true},
 }) {
  path := [18]u8{'.','r','a','v','e','n','/','c','v','h','X','X','X','X','X','X',0,0}
  if !testing.expect(t, posix.mkdtemp(&path[0]) != nil) {return}
  defer posix.rmdir(cstring(&path[0]))
  opened := posix.open(cstring(&path[0]), {.DIRECTORY})
  if !testing.expect(t, opened >= 0) {return}
  owner: Owner
  token: u64
  coverage_closes = 0
  root, _, ok := coverage_hold(opened, &owner, &token, row.steps)
  testing.expectf(t, ok == row.ok, "row %d: %v", index, ok)
  if !row.ok {
   testing.expectf(t, root == -1 && token == 0 && !owner.live, "row %d: something was published", index)
   testing.expectf(t, coverage_closes == 1, "row %d: %d closes", index, coverage_closes)
   continue
  }
  testing.expect(t, root == opened && token != 0 && coverage_closes == 0)
  // The two ownerships end independently.
  testing.expect(t, close(&owner, token).reason == .None)
  _, still := fd_metadata(i32(root))
  testing.expect(t, still, "the fixture descriptor outlives the owner")
  testing.expect_value(t, posix.close(root), posix.result.OK)
  owner_root := posix.open(cstring(&path[0]), {.DIRECTORY})
  if !testing.expect(t, owner_root >= 0) {return}
  posix.unlinkat(owner_root, "owner.lock", {})
  posix.close(owner_root)
 }
}

@(test)
public_rebuild_distinguishes_blob_failures_and_inspect_keeps_terminal :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "blb")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left"],"concurrency":1}}}]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 8, deadline_ms = 100}
 binding := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect(t, created.status.reason == .None && stamp.revision == 1) {return}
 current, scratch := a, b
 good := Blob_Fixture{}
 for i in 0..<12 {
  cmd := rs.Command{event = {op = .Reserve}}
  if i % 3 != 0 {
   cmd.key = current.active[0].key
   if i % 3 == 1 {cmd.op = .Dispatch} else {
    cmd.op, cmd.outcome = .Complete, .Success
    if i == 5 {cmd.payload = transmute([]u8)string(blob_marker)}
   }
  }
  d := rs.prepare(current, plan, h.identity, current.revision, {now_ms = 1}, cmd, scratch)
  if !testing.expect(t, d.status == .Prepared) {return}
  saved, next := append(&owner, token, stamp, current, binding, {now_ms = 1}, cmd, d.record, blob_fixture, &good, scratch)
  if !testing.expect(t, saved.status.reason == .None) {return}
  stamp = next
  current, scratch = scratch, current
  if current.terminal.cause != .None {break}
 }
 final_rev := current.revision
 testing.expect_value(t, current.terminal.cause, rs.Cause.Succeeded)
 testing.expect_value(t, final_rev, u64(10))
 // Terminal metadata stays inspectable without any result reader.
 summary, inspected := inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == final_rev && summary.terminal.cause == .Succeeded)
 // A tampered or invalid-UTF-8 blob blocks executable rebuild distinctly.
 for mode in ([]int{4, 5}) {
  fixture := Blob_Fixture{mode = mode}
  head, _, rebuilt := rebuild(&owner, token, h, binding, 0, {}, blob_fixture, &fixture, a, b)
  testing.expect(t, rebuilt.reason == .Bad_Result && head == nil)
 }
 head, _, rebuilt := rebuild(&owner, token, h, binding, 0, {}, nil, nil, a, b)
 testing.expect(t, rebuilt.reason == .Missing_Result && head == nil)
 missing := Blob_Fixture{mode = 1}
 head, _, rebuilt = rebuild(&owner, token, h, binding, 0, {}, blob_fixture, &missing, a, b)
 testing.expect(t, rebuilt.reason == .Missing_Result && head == nil)
 // The protected payload never enters the journal image.
 journal := posix.openat(root, "0000000000000007/journal", {.NOFOLLOW})
 if !testing.expect(t, journal >= 0) {return}
 defer posix.close(journal)
 image := make([]u8, MAX_IMAGE_BYTES)
 defer delete(image)
 n := posix.pread(journal, &image[0], len(image), 0)
 testing.expect(t, n > 0 && n < len(image))
 found := false
 for i in 0..=int(n)-len(blob_marker) {if string(image[i:i+len(blob_marker)]) == blob_marker {found = true}}
 testing.expect(t, !found)
 // A correctly staged blob still rebuilds to the same terminal head.
 fixture := Blob_Fixture{}
 final_head, stamp2, rebuilt2 := rebuild(&owner, token, h, binding, 0, {}, blob_fixture, &fixture, a, b)
 testing.expect(t, rebuilt2.reason == .None && final_head != nil && final_head.revision == final_rev && final_head.terminal.cause == .Succeeded && stamp2.revision == final_rev)
}

@(test)
append_rejects_fifo_pending_without_poisoning_owner :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "fif")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 binding := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect(t, created.status.reason == .None) {return}
 dir := posix.openat(root, "0000000000000007", {.DIRECTORY, .NOFOLLOW})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 if !testing.expect(t, posix.mkfifoat(dir, "pending", transmute(posix.mode_t)u16(0o600)) == .OK) {return}
 cmd := rs.Command{event = {op = .Reserve}}
 d := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, cmd, b)
 if !testing.expect(t, d.status == .Prepared) {return}
 denied, _ := append(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b)
 testing.expect(t, denied.status.reason == .Policy && !owner.poisoned && owner.workspace == a)
 summary, inspected := inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == 1)
 testing.expect(t, posix.unlinkat(dir, "pending", {}) == .OK)
 saved, next := append(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b)
 testing.expect(t, saved.status.reason == .None && next.revision == 2)
}

@(test)
append_cancellation_before_selection_preserves_head :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "can")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 binding := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect(t, created.status.reason == .None) {return}
 cmd := rs.Command{event = {op = .Reserve}}
 d := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, cmd, b)
 if !testing.expect(t, d.status == .Prepared) {return}
 probe := Cancel_Fixture{stop_at = 1}
 cancelled, next := append(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b, cancel_fixture, &probe)
 testing.expect(t, cancelled.status.reason == .Cancelled && next == (Stamp{}) && !owner.poisoned && owner.workspace == a)
 summary, inspected := inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == 1 && summary.digest == stamp.digest)
 saved, next2 := append(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b)
 testing.expect(t, saved.status.reason == .None && next2.revision == 2)
}

@(test)
fullsync_errno_and_local_storage_classification :: proc(t: ^testing.T) {
 testing.expect_value(t, fullsync_reason(45), Reason.Unsupported)
 testing.expect_value(t, fullsync_reason(102), Reason.Unsupported)
 testing.expect_value(t, fullsync_reason(22), Reason.Unsupported)
 testing.expect_value(t, fullsync_reason(5), Reason.IO)
 testing.expect_value(t, fullsync_reason(9), Reason.IO)
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "loc")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.close(root)
 local, statfs_ok := statfs_local(i32(root))
 testing.expect(t, statfs_ok && local)
}

@(private, thread_local) stage_source_reads: int
@(private)
counting_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 n, eintr := append_transfer(fd, data, offset, write)
 if fd == 0 && !write && n > 0 {stage_source_reads += n}
 return n, eintr
}

@(test)
stage_append_reads_source_prefix_exactly_once :: proc(t: ^testing.T) {
 append_buffers = {}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 first, reason := stage_initial(0, h, append_transfer)
 if !testing.expect(t, reason == .None) {return}
 record := rs.Record{identity = h.identity, expected = 1, revision = 2}
 stage_source_reads = 0
 second, staged := stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, counting_transfer)
 testing.expect(t, staged == .None && second.revision == 2)
 // One copy pass over header+frames; no separate validation re-reads.
 testing.expect_value(t, stage_source_reads, HEADER_BYTES)
}

@(test)
append_discards_abandoned_pending_and_publishes_selected_successor :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "abp")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 binding := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect(t, created.status.reason == .None) {return}
 // Simulate a writer killed after staging an abandoned candidate: the
 // selected image remains revision 1 and the garbage is never promoted.
 dir := posix.openat(root, "0000000000000007", {.DIRECTORY, .NOFOLLOW})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 garbage := posix.openat(dir, "pending", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, garbage >= 0) {return}
 junk := transmute([]u8)string("abandoned-candidate-bytes")
 testing.expect(t, posix.pwrite(garbage, &junk[0], len(junk), 0) == len(junk))
 posix.close(garbage)
 summary, inspected := inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == 1)
 cmd := rs.Command{event = {op = .Reserve}}
 d := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, cmd, b)
 if !testing.expect(t, d.status == .Prepared) {return}
 saved, next := append(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b)
 testing.expect(t, saved.status.reason == .None && next.revision == 2)
 summary, inspected = inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == 2 && summary.digest == next.digest)
}
