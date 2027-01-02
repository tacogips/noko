#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
import "core:testing"

foreign import cuts_libc "system:c"
foreign cuts_libc {
 @(link_name="opendir") cuts_opendir :: proc "c" (path: cstring) -> rawptr ---
 @(link_name="readdir") cuts_readdir :: proc "c" (dir: rawptr) -> rawptr ---
 @(link_name="closedir") cuts_closedir :: proc "c" (dir: rawptr) -> i32 ---
 @(link_name="readlink") cuts_readlink :: proc "c" (path: cstring, buf: rawptr, len: int) -> int ---
}

literal_json :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

fault_sync_io :: proc "contextless" (fd: i32) -> Reason {return .IO}
fault_sync_unsupported :: proc "contextless" (fd: i32) -> Reason {return .Unsupported}

@(test)
prepare_pending_sync_faults_leave_candidate_intact :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','s','y','n','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 fd, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 defer posix.close(posix.FD(fd))
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 summary, staged := stage_initial(fd, h, native_transfer)
 if !testing.expect(t, staged == .None) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary, nil, nil, fault_sync_io), Reason.IO)
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary, nil, nil, fault_sync_unsupported), Reason.Unsupported)
 // The candidate bytes are untouched by the injected failures and the real
 // barrier still admits the same staged image afterwards.
 _, actual, valid := validate_stream_prefixes_checked(fd, HEADER_BYTES+SEAL_BYTES, 0, {}, 0, nil, 0, nil, native_transfer)
 testing.expect(t, valid == .None && actual == summary)
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.None)
}

fault_select :: proc "contextless" (dir, pinned: i32) -> Reason {return .IO}

@(test)
append_rename_failure_is_unknown_then_resolves_not_selected :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, meta, ok := coverage_root(t, &owner, &token, "ren")
 if !ok {return}
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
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
 // Injected selection failure at the rename/barrier boundary: the outcome
 // is indeterminate, the owner is poisoned, and nothing is acked.
 failed, unpublished := append_internal(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b, false, nil, nil, fault_select)
 testing.expect(t, unpublished == (Stamp{}))
 testing.expect(t, failed.status.reason == .Unknown_Commit && failed.revision == 2 && owner.poisoned)
 testing.expect(t, owner.workspace == nil)
 testing.expect(t, close(&owner, token).reason == .None)
 owner = {}
 token2, acquired := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, acquired.reason == .None && token2 != 0) {return}
 defer close(&owner, token2)
 outcome, resolved := resolve(&owner, token2, h.identity, 1, stamp.digest, 2, failed.digest)
 testing.expect(t, resolved.reason == .None && outcome == .Not_Selected)
 head, stamp2, rebuilt := rebuild(&owner, token2, h, binding, 0, {}, nil, nil, a, b)
 testing.expect(t, rebuilt.reason == .None && head != nil && head.revision == 1 && stamp2.digest == stamp.digest)
}

@(private)
meta_of :: proc(t: ^testing.T, fd: posix.FD) -> Metadata {
 meta, ok := fd_metadata(i32(fd))
 testing.expect(t, ok)
 return meta
}

@(test)
dispatch_takeover_recover_is_ambiguous_and_frozen :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, meta, ok := coverage_root(t, &owner, &token, "amb")
 if !ok {return}
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 binding := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect(t, created.status.reason == .None) {return}
 current, scratch := a, b
 for step in 0..<2 {
  cmd := rs.Command{event = {op = .Reserve}}
  if step == 1 {cmd.op = .Dispatch; cmd.key = current.active[0].key}
  d := rs.prepare(current, plan, h.identity, current.revision, {now_ms = 1}, cmd, scratch)
  if !testing.expect(t, d.status == .Prepared) {return}
  saved, next := append(&owner, token, stamp, current, binding, {now_ms = 1}, cmd, d.record, nil, nil, scratch)
  if !testing.expect(t, saved.status.reason == .None) {return}
  stamp = next
  current, scratch = scratch, current
 }
 testing.expect(t, close(&owner, token).reason == .None)
 owner = {}
 token2, acquired := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, acquired.reason == .None) {return}
 defer close(&owner, token2)
 head, stamp2, rebuilt := rebuild(&owner, token2, h, binding, 0, {}, nil, nil, a, b)
 if !testing.expect(t, rebuilt.reason == .None && head != nil && owner.recovery_required) {return}
 if head == b {current, scratch = b, a} else {current, scratch = a, b}
 result, recovered_stamp := recover(&owner, token2, stamp2, head, binding, {now_ms = 2}, scratch)
 testing.expect(t, result.status.reason == .None && result.outcome == .Committed && recovered_stamp.revision == stamp2.revision + 1)
 summary, inspected := inspect(&owner, token2, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == recovered_stamp.revision && summary.terminal.cause == .Ambiguous && summary.terminal.uncertain_count == 1)
 // Terminal heads are read-only: ordinary work against the exact recovered
 // stamp and workspace is Frozen (not Stale/Invalid), never relaunched, and
 // the rejection neither poisons the owner nor moves the head.
 forged := rs.Record{identity = h.identity, expected = recovered_stamp.revision, revision = recovered_stamp.revision + 1, now_ms = 3, event = {op = .Poll}}
 denied, denied_stamp := append(&owner, token2, recovered_stamp, scratch, binding, {now_ms = 3}, rs.Command{event = {op = .Poll}}, forged, nil, nil, head)
 testing.expect(t, denied.status.reason == .Frozen && denied_stamp == (Stamp{}) && !owner.poisoned && !owner.recovery_required)
 summary, inspected = inspect(&owner, token2, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == recovered_stamp.revision && summary.terminal.cause == .Ambiguous && summary.terminal.uncertain_count == 1)
}

@(test)
deadline_equality_times_out_and_clock_regression_rejected :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "dlk")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 10}
 binding := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect(t, created.status.reason == .None) {return}
 cmd := rs.Command{event = {op = .Reserve}}
 d := rs.prepare(a, plan, h.identity, 1, {now_ms = 5}, cmd, b)
 if !testing.expect(t, d.status == .Prepared) {return}
 saved, stamp2 := append(&owner, token, stamp, a, binding, {now_ms = 5}, cmd, d.record, nil, nil, b)
 if !testing.expect(t, saved.status.reason == .None && stamp2.revision == 2) {return}
 // Clock regression below the last committed record is rejected.
 dispatch := rs.Command{event = {op = .Dispatch, key = b.active[0].key}}
 forged := d.record
 forged.expected = 2
 forged.revision = 3
 forged.now_ms = 3
 forged.event = dispatch.event
 denied, _ := append(&owner, token, stamp2, b, binding, {now_ms = 3}, dispatch, forged, nil, nil, a)
 testing.expect(t, denied.status.reason == .Invalid)
 summary, inspected := inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == 2)
 // Deadline equality (now == start + deadline) freezes with Timeout.
 poll := rs.Command{event = {op = .Poll}}
 timed := rs.prepare(b, plan, h.identity, 2, {now_ms = 10}, poll, a)
 if !testing.expect(t, timed.status == .Prepared) {return}
 saved2, stamp3 := append(&owner, token, stamp2, b, binding, {now_ms = 10}, poll, timed.record, nil, nil, a)
 testing.expect(t, saved2.status.reason == .None && stamp3.revision == 3)
 summary, inspected = inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == 3 && summary.terminal.cause == .Timeout)
}

@(test)
copied_owner_handle_is_rejected_without_harming_live_owner :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "cpy")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 binding := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect(t, created.status.reason == .None) {return}
 copied := owner
 cmd := rs.Command{event = {op = .Reserve}}
 d := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, cmd, b)
 if !testing.expect(t, d.status == .Prepared) {return}
 denied, _ := append(&copied, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b)
 testing.expect(t, denied.status.reason == .Ownership_Lost && !owner.poisoned)
 // A stale stamp and a scratch that aliases the live head publish nothing,
 // and the live head is not wiped.
 stale := stamp
 stale.cursor += 1
 refused, unpublished := append(&owner, token, stale, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b)
 testing.expect(t, refused.status.reason == .Stale && unpublished == (Stamp{}))
 aliased, none := append(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, a)
 testing.expect(t, aliased.status.reason != .None && none == (Stamp{}) && a.revision == 1 && !owner.poisoned)
 saved, next := append(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b)
 testing.expect(t, saved.status.reason == .None && next.revision == 2)
}

@(test)
failed_appends_do_not_leak_descriptors :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, root_meta, ok := coverage_root(t, &owner, &token, "leak")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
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
 defer posix.unlinkat(dir, "pending", {})
 cmd := rs.Command{event = {op = .Reserve}}
 d := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, cmd, b)
 if !testing.expect(t, d.status == .Prepared) {return}
 // Count only descriptors aimed at this fixture's own entries (root, run
 // dir, journal, pending) by device/inode via fstat, so parallel neighbor
 // fixtures cannot perturb the baseline. A leaked descriptor from a
 // failed append would raise exactly this count. (macOS readlink on
 // /dev/fd/<n> returns EINVAL, so inode comparison is the mechanism.)
 dir_meta, dir_ok := fd_metadata(i32(dir))
 journal_meta, journal_ok := named_metadata(i32(dir), "journal")
 pending_meta, pending_ok := named_metadata(i32(dir), "pending")
 if !testing.expect(t, dir_ok && journal_ok && pending_ok) {return}
 targets := [4]Metadata{root_meta, dir_meta, journal_meta, pending_meta}
 own_fd_count :: proc(targets: [4]Metadata) -> int {
  n := 0
  for fdno in 0..<1024 {
   m, open := fd_metadata(i32(fdno))
   if !open {continue}
   for target in targets {if m.device == target.device && m.inode == target.inode {n += 1; break}}
  }
  return n
 }
 before := own_fd_count(targets)
 testing.expect(t, before > 0)
 for _ in 0..<3 {
  denied, _ := append(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b)
  testing.expect(t, denied.status.reason == .Policy)
 }
 after := own_fd_count(targets)
 testing.expect_value(t, after, before)
}

@(test)
multi_run_isolation_with_corrupt_neighbor_and_abandoned_reservation :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "multi")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 make_run :: proc(t: ^testing.T, owner: ^Owner, token: u64, plan: ^fc.Plan, id: u64, a, b: ^rs.Workspace) -> bool {
  h := rs.Header{identity = {run_id = id, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
  created, stamp := create(owner, token, h, {plan = plan, identity = h.identity}, a)
  return created.status.reason == .None && stamp.revision == 1
 }
 if !testing.expect(t, make_run(t, &owner, token, plan, 7, a, b)) {return}
 if !testing.expect(t, make_run(t, &owner, token, plan, 8, b, a)) {return}
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.unlinkat(root, "0000000000000008/journal", {})
 defer posix.unlinkat(root, "0000000000000008", {.REMOVEDIR})
 defer posix.unlinkat(root, "000000000000000a/journal", {})
 defer posix.unlinkat(root, "000000000000000a", {.REMOVEDIR})
 defer posix.unlinkat(root, "0000000000000009", {.REMOVEDIR})
 // An abandoned reservation fences reuse and never resolves to a run.
 reserved9, reserved_status := reserve_directory(&owner, token, 9)
 if !testing.expect(t, reserved_status.reason == .None) {return}
 posix.close(posix.FD(reserved9))
 identity9 := rs.Identity{run_id = 9, definition = {0 = 1}, policy = {0 = 2}}
 outcome9, status9 := resolve_initial(&owner, token, identity9, {})
 testing.expect(t, outcome9 == .Unresolved && status9.reason == .Incomplete)
 // Corrupt run 7; run 8 and a freshly created run 10 remain fully usable.
 journal7 := posix.openat(root, "0000000000000007/journal", {.RDWR})
 if !testing.expect(t, journal7 >= 0) {return}
 damaged: [1]u8
 testing.expect(t, io_pread(i32(journal7), &damaged[0], 1, 0) == 1)
 damaged[0] ~= 1
 testing.expect(t, io_pwrite(i32(journal7), &damaged[0], 1, 0) == 1)
 posix.close(journal7)
 if !testing.expect(t, make_run(t, &owner, token, plan, 10, a, b)) {return}
 identity8 := rs.Identity{run_id = 8, definition = {0 = 1}, policy = {0 = 2}}
 summary8, inspected8 := inspect(&owner, token, identity8, 0, {})
 testing.expect(t, inspected8.reason == .None && summary8.revision == 1 && summary8.identity == identity8)
 identity7 := rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
 _, inspected7 := inspect(&owner, token, identity7, 0, {})
 testing.expect(t, inspected7.reason == .Corrupt && !owner.poisoned)
 identity10 := rs.Identity{run_id = 10, definition = {0 = 1}, policy = {0 = 2}}
 summary10, inspected10 := inspect(&owner, token, identity10, 0, {})
 testing.expect(t, inspected10.reason == .None && summary10.revision == 1)
 // Re-inspection by ID is idempotent for the catalog projection.
 summary8b, inspected8b := inspect(&owner, token, identity8, summary8.revision, summary8.digest)
 testing.expect(t, inspected8b.reason == .None && summary8b == summary8)
}

@(test)
inspect_enforces_revision_4096_terminal_boundary :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "max")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.close(root)
 dir, reserved := reserve_directory(&owner, token, 7)
 if !testing.expect(t, reserved.reason == .None && dir >= 0) {return}
 defer posix.close(posix.FD(dir))
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.unlinkat(posix.FD(dir), "journal", {})
 file := posix.openat(posix.FD(dir), "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 100000}
 identity := h.identity
 write_image :: proc(t: ^testing.T, fd: i32, h: rs.Header, terminal_at_max: bool) {
  header_bytes, valid := encode_header(h)
  testing.expect(t, valid)
  digest: Digest
  copy(digest[:], header_bytes[112:])
  _, ok := transfer_all(fd, header_bytes[:], 0, true, native_transfer)
  testing.expect(t, ok)
  for rev in u64(2)..=rs.MAX_REVISION {
   record := rs.Record{identity = h.identity, expected = rev-1, revision = rev, now_ms = rev, event = {op = .Poll}}
   if terminal_at_max && rev == rs.MAX_REVISION {
    record.terminal = {identity = h.identity, revision = rev, cause = .Failed}
   }
   body := write_record_body(record)
   frame, next, encoded := encode_frame_envelope(body[:], digest)
   testing.expect(t, encoded)
   _, ok = transfer_all(fd, frame[:], HEADER_BYTES+(rev-2)*FRAME_BYTES, true, native_transfer)
   testing.expect(t, ok)
   digest = next
  }
  seal, seal_ok := encode_seal(rs.MAX_REVISION, digest)
  testing.expect(t, seal_ok)
  max_size, bounded := image_size(rs.MAX_REVISION)
  testing.expect(t, bounded)
  _, ok = transfer_all(fd, seal[:], max_size-SEAL_BYTES, true, native_transfer)
  testing.expect(t, ok)
 }
 write_image(t, i32(file), h, true)
 forged: u8
 testing.expect(t, io_pread(i32(file), &forged, 1, 0) == 1)
 summary, inspected := inspect(&owner, token, identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.revision == rs.MAX_REVISION && summary.terminal.cause == .Failed && summary.terminal.revision == rs.MAX_REVISION)
 // The same chain without the terminal record at 4096 is corrupt: a
 // nonterminal maximum revision can never be selected.
 write_image(t, i32(file), h, false)
 summary, inspected = inspect(&owner, token, identity, 0, {})
 testing.expect(t, inspected.reason == .Corrupt && summary == (Summary{}))
}

fault_select_after_rename :: proc "contextless" (dir, pinned: i32) -> Reason {
	// Selection (rename plus barriers) completes, then the reply is lost:
	// the caller sees an indeterminate outcome for a selected successor.
	_ = native_select(dir, pinned)
	return .IO
}

@(test)
selection_barrier_failure_after_rename_resolves_selected :: proc(t: ^testing.T) {
	owner: Owner
	token: u64
	root, meta, ok := coverage_root(t, &owner, &token, "sel")
	if !ok {return}
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007/journal", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.close(root)
	plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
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
	failed, unpublished := append_internal(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b, false, nil, nil, fault_select_after_rename)
	testing.expect(t, unpublished == (Stamp{}))
	testing.expect(t, failed.status.reason == .Unknown_Commit && failed.revision == 2 && owner.poisoned && owner.workspace == nil)
	testing.expect(t, close(&owner, token).reason == .None)
	owner = {}
	token2, acquired := acquire(&owner, i32(root), meta.device, meta.inode)
	if !testing.expect(t, acquired.reason == .None && token2 != 0) {return}
	defer close(&owner, token2)
	outcome, resolved := resolve(&owner, token2, h.identity, 1, stamp.digest, 2, failed.digest)
	testing.expect(t, resolved.reason == .None && outcome == .Selected)
	head, stamp2, rebuilt := rebuild(&owner, token2, h, binding, 0, {}, nil, nil, a, b)
	testing.expect(t, rebuilt.reason == .None && head != nil && head.revision == 2 && stamp2.digest == failed.digest && stamp2.revision == 2)
	summary, inspected := inspect(&owner, token, h.identity, 0, {})
	_ = summary
	testing.expect(t, inspected.reason == .Ownership_Lost)
	summary, inspected = inspect(&owner, token2, h.identity, 0, {})
	testing.expect(t, inspected.reason == .None && summary.revision == 2 && summary.digest == failed.digest)
}

// A real rs.prepare clock-regression record (not a forged record rejected
// by append) commits a Timeout terminal through the public append path and
// replays through rebuild.
@(test)
clock_regression_prepare_commits_timeout_and_replays :: proc(t: ^testing.T) {
	owner: Owner
	token: u64
	root, _, ok := coverage_root(t, &owner, &token, "clk")
	if !ok {return}
	defer close(&owner, token)
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007/journal", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.close(root)
	plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 1000000}
	binding := Binding{plan = plan, identity = h.identity}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a); defer free(b)
	created, stamp := create(&owner, token, h, binding, a)
	if !testing.expect(t, created.status.reason == .None) {return}
	cmd := rs.Command{event = {op = .Reserve}}
	d := rs.prepare(a, plan, h.identity, 1, {now_ms = 5}, cmd, b)
	if !testing.expect(t, d.status == .Prepared) {return}
	saved, stamp2 := append(&owner, token, stamp, a, binding, {now_ms = 5}, cmd, d.record, nil, nil, b)
	if !testing.expect(t, saved.status.reason == .None && stamp2.revision == 2) {return}
	// Sample time regresses below the last committed record (now=5): the
	// pure prepare decision itself yields the Timeout freeze record.
	poll := rs.Command{event = {op = .Poll}}
	timed := rs.prepare(b, plan, h.identity, 2, {now_ms = 3}, poll, a)
	if !testing.expect(t, timed.status == .Prepared) {return}
	testing.expect(t, timed.record.terminal.cause == .Timeout)
	saved2, stamp3 := append(&owner, token, stamp2, b, binding, {now_ms = 3}, poll, timed.record, nil, nil, a)
	if !testing.expect(t, saved2.status.reason == .None && stamp3.revision == 3) {return}
	summary, inspected := inspect(&owner, token, h.identity, 0, {})
	testing.expect(t, inspected.reason == .None && summary.revision == 3 && summary.terminal.cause == .Timeout)
	head, rstamp, rebuilt := rebuild(&owner, token, h, binding, 0, {}, nil, nil, a, b)
	testing.expect(t, rebuilt.reason == .None && head != nil && head.terminal.cause == .Timeout && rstamp.revision == 3 && rstamp.digest == stamp3.digest)
	if head != nil {
		term, output, term_ok := rs.terminal_result(head)
		testing.expect(t, term_ok && term.cause == .Timeout && output == "")
	}
}

// Injected candidate-sync failure on create (package-private seam): the
// reservation remains, nothing is selected, and resolve_initial/rebuild
// report Incomplete without poisoning the owner.
@(test)
create_sync_failure_leaves_reservation_unresolved :: proc(t: ^testing.T) {
	owner: Owner
	token: u64
	root, _, ok := coverage_root(t, &owner, &token, "csf")
	if !ok {return}
	defer close(&owner, token)
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.close(root)
	plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
	binding := Binding{plan = plan, identity = h.identity}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a); defer free(b)
	failed, failed_stamp := create_internal(&owner, token, h, binding, a, nil, nil, nil, fault_sync_io)
	testing.expect(t, failed.status.reason == .IO && failed.revision == 1 && failed_stamp == (Stamp{}) && !owner.poisoned)
	outcome, status := resolve_initial(&owner, token, h.identity, failed.digest)
	testing.expect(t, outcome == .Unresolved && status.reason == .Incomplete && !owner.poisoned)
	head, _, rebuilt := rebuild(&owner, token, h, binding, 0, {}, nil, nil, a, b)
	testing.expect(t, rebuilt.reason == .Incomplete && head == nil && !owner.poisoned)
}

// Injected selection failures on create (package-private seam): a failure
// before renameat selects nothing (resolve_initial Incomplete, ID fenced);
// a failure after renameat with a lost reply resolves Selected from the
// exact genuine digest and replays to revision 1.
@(test)
create_selection_failure_before_rename_resolves_initial_incomplete :: proc(t: ^testing.T) {
	owner: Owner
	token: u64
	root, _, ok := coverage_root(t, &owner, &token, "csb")
	if !ok {return}
	defer close(&owner, token)
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007/pending", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.close(root)
	plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
	binding := Binding{plan = plan, identity = h.identity}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a); defer free(b)
	failed, failed_stamp := create_internal(&owner, token, h, binding, a, nil, nil, fault_select)
	testing.expect(t, failed.status.reason == .Unknown_Commit && failed.revision == 1 && failed.digest != {} && failed_stamp == (Stamp{}) && owner.poisoned)
	testing.expect(t, close(&owner, token).reason == .None)
	owner = {}
	root_meta, meta_ok := fd_metadata(i32(root))
	testing.expect(t, meta_ok)
	token2, acquired := acquire(&owner, i32(root), root_meta.device, root_meta.inode)
	if !testing.expect(t, acquired.reason == .None) {return}
	defer close(&owner, token2)
	outcome, status := resolve_initial(&owner, token2, h.identity, failed.digest)
	testing.expect(t, outcome == .Unresolved && status.reason == .Incomplete)
	head, _, rebuilt := rebuild(&owner, token2, h, binding, 0, {}, nil, nil, a, b)
	testing.expect(t, rebuilt.reason == .Incomplete && head == nil)
	// The reserved ID stays fenced: a fresh create of the same ID fails.
	again, again_stamp := create(&owner, token2, h, binding, a)
	testing.expect(t, again.status.reason != .None && again_stamp == (Stamp{}))
}

@(test)
create_selection_failure_after_rename_resolves_initial_selected :: proc(t: ^testing.T) {
	owner: Owner
	token: u64
	root, _, ok := coverage_root(t, &owner, &token, "csa")
	if !ok {return}
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007/journal", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.close(root)
	plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
	binding := Binding{plan = plan, identity = h.identity}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a); defer free(b)
	failed, failed_stamp := create_internal(&owner, token, h, binding, a, nil, nil, fault_select_after_rename)
	testing.expect(t, failed.status.reason == .Unknown_Commit && failed.revision == 1 && failed.digest != {} && failed_stamp == (Stamp{}) && owner.poisoned && owner.workspace == nil)
	testing.expect(t, close(&owner, token).reason == .None)
	owner = {}
	root_meta, meta_ok := fd_metadata(i32(root))
	testing.expect(t, meta_ok)
	token2, acquired := acquire(&owner, i32(root), root_meta.device, root_meta.inode)
	if !testing.expect(t, acquired.reason == .None) {return}
	defer close(&owner, token2)
	outcome, status := resolve_initial(&owner, token2, h.identity, failed.digest)
	testing.expect(t, outcome == .Selected && status.reason == .None && status.revision == 1)
	head, rstamp, rebuilt := rebuild(&owner, token2, h, binding, 0, {}, nil, nil, a, b)
	testing.expect(t, rebuilt.reason == .None && head != nil && head.revision == 1 && rstamp.revision == 1 && rstamp.digest == failed.digest)
	summary, inspected := inspect(&owner, token2, h.identity, 0, {})
	testing.expect(t, inspected.reason == .None && summary.revision == 1 && summary.digest == failed.digest)
}
