#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
import "core:testing"

Committed_Check_Fixture :: struct { root: posix.FD, replaced: bool }
committed_reject_check :: proc "contextless" (ctx: rawptr) -> bool {return false}
// Closes every descriptor for real and reports the failures of `fail`, one bit
// per call. `kinds` names what each call closed.
Release_Fixture :: struct { calls: int, fail: u8, kinds: [4]bool }
release_fixture :: proc "contextless" (fd: i32, ctx: rawptr) -> bool {
 fixture := cast(^Release_Fixture)ctx
 info: posix.stat_t
 directory := posix.fstat(posix.FD(fd), &info) == .OK && posix.S_ISDIR(info.st_mode)
 call := fixture.calls
 fixture.calls += 1
 if call < len(fixture.kinds) {fixture.kinds[call] = directory}
 closed := posix.close(posix.FD(fd)) == .OK
 return closed && (call >= 8 || fixture.fail & (1 << u8(call)) == 0)
}
committed_replace_check :: proc "contextless" (ctx: rawptr) -> bool {
 fixture := cast(^Committed_Check_Fixture)ctx
 if posix.renameat(fixture.root, "0000000000000007/journal", fixture.root, "0000000000000007/held") != .OK {return false}
 fd := posix.openat(fixture.root, "0000000000000007/journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if fd < 0 {return false}
 posix.close(fd)
 fixture.replaced = true
 return true
}

@(test)
create_early_failure_clears_only_provisional_output :: proc(t: ^testing.T) {
 out := new(rs.Workspace)
 defer free(out)
 out.revision = 42
 out.header.identity.run_id = 9
 result, stamp := create(nil, 0, {}, {}, out)
 testing.expect(t, result.status.reason != .None && stamp == (Stamp{}))
 testing.expect(t, out.revision == 0 && out.header.identity.run_id == 0)
 owner := Owner{workspace = out}
 out.revision = 42
 result, stamp = create(&owner, 0, {}, {}, out)
 testing.expect(t, result.status.reason != .None && stamp == (Stamp{}) && out.revision == 42)
}

@(test)
create_selects_initial_image_and_fences_reuse :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','c','r','t','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 root := posix.open(cstring(&path[0]), {.DIRECTORY})
 if root < 0 {testing.expect(t, false); return}
 defer posix.close(root)
 defer posix.unlinkat(root, "owner.lock", {})
 meta, ok := fd_metadata(i32(root))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, status := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 defer close(&owner, token)
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 reserved_dir, reserved_status := reserve_directory(&owner, token, 9)
 if !testing.expect(t, reserved_status.reason == .None) {return}
 posix.close(posix.FD(reserved_dir))
 defer posix.unlinkat(root, "0000000000000009", {.REMOVEDIR})
 reserved_identity := h.identity
 reserved_identity.run_id = 9
 unresolved, incomplete := resolve_initial(&owner, token, reserved_identity, {})
 testing.expect(t, unresolved == .Unresolved && incomplete.reason == .Incomplete)
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 // Rejected input must not consume the ID: the following valid create uses it.
 invalid := h
 invalid.deadline_ms = 0
 a.revision = 42
 a.header.identity.run_id = 99
 a.active_n = 1
 a.highest_attempt = 17
 a.text[0] = 0x61
 a.text[len(a.text)-1] = 0x62
 a.items[0][0] = 0x63
 a.items[len(a.items)-1][len(a.items[0])-1] = 0x64
 rejected, rejected_stamp := create(&owner, token, invalid, {plan = plan, identity = h.identity}, a)
 testing.expect(t, rejected.status.reason == .Invalid && rejected_stamp.revision == 0 && a.revision == 0 && a.header.identity.run_id == 0)
 testing.expect(t, rejected.status.phase == .Validate && !owner.poisoned && owner.workspace == nil)
 testing.expect(t, a.active_n == 0 && a.highest_attempt == 0 && a.text[0] == 0 && a.text[len(a.text)-1] == 0)
 testing.expect(t, a.items[0][0] == 0 && a.items[len(a.items)-1][len(a.items[0])-1] == 0)
 info: posix.stat_t
 testing.expect(t, posix.fstatat(root, "0000000000000007", &info, {.SYMLINK_NOFOLLOW}) != .OK)
 watch := h
 watch.monitored, watch.watch, watch.stall_ms = true, .Normal, 1
 rejected, rejected_stamp = create(&owner, token, watch, {plan = plan, identity = h.identity}, a)
 testing.expect(t, rejected.status.reason == .Invalid && rejected.status.phase == .Validate && rejected_stamp == {})
 testing.expect(t, posix.fstatat(root, "0000000000000007", &info, {.SYMLINK_NOFOLLOW}) != .OK)
 watch.identity.run_id = 11
 watch_binding := Binding{plan = plan, identity = watch.identity}
 watch_result, watch_stamp := create_watch(&owner, token, watch, watch_binding, b)
 if !testing.expect(t, watch_result.status.reason == .None && watch_stamp.revision == 1) {return}
 defer posix.unlinkat(root, "000000000000000b", {.REMOVEDIR})
 defer posix.unlinkat(root, "000000000000000b/journal", {})
 opened_watch, status_watch := inspect_watch(&owner, token, watch, refuse_initial_watch_test_record, nil)
 testing.expect(t, status_watch.reason == .None && opened_watch.digest == watch_stamp.digest)
 _, status_watch = inspect(&owner, token, watch.identity, 0, {})
 testing.expect(t, status_watch.reason == .Corrupt)
 request := rs.Command{event = {op = .Reserve}}
 sample := rs.Sample{now_ms = 1}
 proposed := rs.prepare(b, plan, watch.identity, 1, sample, request, a)
 if !testing.expect(t, proposed.status == .Prepared) {return}
 attachment := Digest{0 = 7}
 row := Watch_Append{evidence = attachment, visit = refuse_initial_watch_test_record}
 refused, refused_stamp := append_watch(&owner, token, watch_stamp, b, watch_binding,
                                       sample, request, proposed.record, nil, nil, a, row)
 testing.expect(t, refused.status.reason == .Corrupt && refused_stamp == {} && b.revision == 1)
 row.visit = accept_watch_test_reserve
 row.ctx = &attachment
 appended, appended_stamp := append_watch(&owner, token, watch_stamp, b, watch_binding,
                                         sample, request, proposed.record, nil, nil, a, row)
 if !testing.expect(t, appended.status.reason == .None && appended_stamp.revision == 2) {return}
 opened_watch, status_watch = inspect_watch(&owner, token, watch, row.visit, row.ctx)
 testing.expect(t, status_watch.reason == .None && opened_watch.digest == appended_stamp.digest)
 _, obsolete_stamp := append_watch(&owner, token, watch_stamp, b, watch_binding,
                                  sample, request, proposed.record, nil, nil, a, row)
 testing.expect(t, obsolete_stamp == {} && a.revision == 2)
 replay_buffers, allocated := fixture_workspaces(rs.Workspace, 2)
 if !testing.expect(t, allocated) {return}
 defer fixture_free_workspaces(replay_buffers[:], context.allocator)
 watch_workspace, read_stamp, watch_status := replay_watch(&owner, token, watch, watch_binding,
                   replay_buffers[0], replay_buffers[1], nil, nil, accept_watch_test_replay, &attachment)
 if testing.expect(t, watch_status.reason == .None && watch_workspace != nil) {
  testing.expect(t, watch_workspace^ == a^ && read_stamp.digest == appended_stamp.digest && owner.workspace == a)
 }
 wrong_attachment := Digest{0 = 8}
 watch_workspace, read_stamp, watch_status = replay_watch(&owner, token, watch, watch_binding,
                   replay_buffers[0], replay_buffers[1], nil, nil, accept_watch_test_replay, &wrong_attachment)
 testing.expect(t, watch_status.reason == .Corrupt && watch_workspace == nil && read_stamp == {} && owner.workspace == a)
 {
  // Installing the replayed prefix opens no dispatch right. The same
  // selected reservation must rotate through the recovery-only append.
  reopened, rebuilt, rebuilt_status := rebuild_watch(&owner, token, watch, watch_binding,
                     replay_buffers[0], replay_buffers[1], nil, nil, accept_watch_test_replay, &attachment)
  if !testing.expect(t, rebuilt_status.reason == .None && reopened != nil && owner.recovery_required) {return}
  scratch := replay_buffers[0] if reopened == replay_buffers[1] else replay_buffers[1]
  reserved := reopened.active[0].key
  dispatch := rs.Command{event = {op = .Dispatch, key = reserved}}
  ready := rs.prepare(reopened, plan, watch.identity, rebuilt.revision, sample, dispatch, scratch)
  if !testing.expect(t, ready.status == .Prepared) {return}
  premature, permission := append_watch(&owner, token, rebuilt, reopened, watch_binding,
                                         sample, dispatch, ready.record, nil, nil, scratch, row)
  testing.expect(t, premature.status.reason == .Invalid && permission == {} && owner.recovery_required)
  recovered := rs.prepare(reopened, plan, watch.identity, rebuilt.revision, sample, {event = {op = .Recover}}, scratch)
  if !testing.expect(t, recovered.status == .Prepared) {return}
  rotated_key := recovered.record.issued[0]
  if !testing.expect(t, rotated_key.ticket == reserved.ticket && rotated_key.attempt > reserved.attempt) {return}
  expect_recover := Watch_Append{evidence = attachment, visit = accept_watch_test_recover_chain, ctx = &attachment}
  rotated, rotated_stamp := recover_watch(&owner, token, rebuilt, reopened, watch_binding, sample,
                                          recovered, scratch, expect_recover)
  testing.expect(t, rotated.status.reason == .None && rotated_stamp.revision == 3 && !owner.recovery_required &&
                   scratch.active[0].key == rotated_key && scratch.scheduler.used == reopened.scheduler.used)
 }
 invalidate_cursor(&owner)
 mismatch := h.identity
 mismatch.run_id = 8
 rejected, rejected_stamp = create(&owner, token, h, {plan = plan, identity = mismatch}, a)
 testing.expect(t, rejected.status.reason == .Invalid && rejected_stamp.revision == 0)
 testing.expect(t, posix.fstatat(root, "0000000000000007", &info, {.SYMLINK_NOFOLLOW}) != .OK)
 owner.cursor = max(u64)
 a.revision = 42
 exhausted, exhausted_stamp := create(&owner, token, h, {plan = plan, identity = h.identity}, a)
 testing.expect(t, exhausted.status.reason == .Limit && exhausted_stamp.revision == 0 && !owner.poisoned)
 testing.expect(t, exhausted.status.phase == .Validate && exhausted.revision == 0 && a.revision == 0 && owner.cursor == max(u64))
 testing.expect(t, posix.fstatat(root, "0000000000000007", &info, {.SYMLINK_NOFOLLOW}) != .OK)
 exhausted, exhausted_stamp = create(&owner, token, h, {plan = plan, identity = h.identity}, a)
 testing.expect(t, exhausted.status.reason == .Limit && exhausted_stamp.revision == 0 && a.revision == 0 && owner.cursor == max(u64))
 testing.expect(t, posix.fstatat(root, "0000000000000007", &info, {.SYMLINK_NOFOLLOW}) != .OK)
 a.revision = 0
 owner.cursor = 0
 result, stamp := create(&owner, token, h, {plan = plan, identity = h.identity}, a)
 if !testing.expect(t, result.status.reason == .None) {return}
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 testing.expect(t, result.revision == 1 && stamp.revision == 1 && owner.workspace == a)
 read_header, read_summary, read_status := committed(i32(root), 7)
 testing.expect(t, read_status.reason == .None && read_status.revision == 1 && read_header == h && read_summary.revision == 1 && read_summary.digest == result.digest && read_summary.terminal == (rs.Terminal{}))
 run_policy_dir := posix.openat(root, "0000000000000007", {.DIRECTORY})
 if !testing.expect(t, run_policy_dir >= 0) {return}
 if !testing.expect(t, posix.fchmod(run_policy_dir, transmute(posix.mode_t)u16(0o777)) == .OK) {posix.close(run_policy_dir); return}
 policy_header, policy_summary, policy_status := committed(i32(root), 7)
 restored_mode := posix.fchmod(run_policy_dir, transmute(posix.mode_t)u16(0o700))
 posix.close(run_policy_dir)
 if !testing.expect(t, restored_mode == .OK) {return}
 testing.expect(t, policy_status.reason == .Policy && policy_status.revision == 0 && policy_header == (rs.Header{}) && policy_summary == (Summary{}))
 read_header, read_summary, read_status = committed(i32(root), 7)
 testing.expect(t, read_status.reason == .None && read_status.revision == 1 && read_header == h && read_summary.revision == 1 && read_summary.digest == result.digest && read_summary.terminal == (rs.Terminal{}))
 // A close that fails publishes nothing: the image's, the directory's or both.
 // The image is closed first and each descriptor once.
 for fail in u8(1)..=3 {
  release := Release_Fixture{fail = fail}
  unreleased_header, unreleased_summary, unreleased := committed_releasing(i32(root), 7, nil, nil, nil, nil, false, release_fixture, &release)
  testing.expect(t, unreleased.reason == .IO && unreleased.revision == 0 && unreleased_header == (rs.Header{}) && unreleased_summary == (Summary{}))
  testing.expect(t, release.calls == 2 && !release.kinds[0] && release.kinds[1])
 }
 // An earlier failure stays, and both are still closed.
 both := Release_Fixture{fail = 3}
 _, _, earlier := committed_releasing(i32(root), 7, committed_reject_check, nil, nil, nil, false, release_fixture, &both)
 testing.expect(t, earlier.reason == .Ownership_Lost && earlier.revision == 0 && both.calls == 2)
 clean := Release_Fixture{}
 read_header, read_summary, read_status = committed_releasing(i32(root), 7, nil, nil, nil, nil, false, release_fixture, &clean)
 testing.expect(t, read_status.reason == .None && read_status.revision == 1 && read_header == h && read_summary.digest == result.digest && clean.calls == 2)
 rejected_header, rejected_summary, rejected_status := committed(i32(root), 7, committed_reject_check)
 testing.expect(t, rejected_status.reason == .Ownership_Lost && rejected_status.revision == 0 && rejected_header == (rs.Header{}) && rejected_summary == (Summary{}))
 fixture := Committed_Check_Fixture{root = root}
 replaced_header, replaced_summary, replaced_status := committed(i32(root), 7, committed_replace_check, &fixture)
 if fixture.replaced {posix.unlinkat(root, "0000000000000007/journal", {}); posix.renameat(root, "0000000000000007/held", root, "0000000000000007/journal")}
 testing.expect(t, fixture.replaced && replaced_status.reason == .Ownership_Lost && replaced_status.revision == 0 && replaced_header == (rs.Header{}) && replaced_summary == (Summary{}))
 missing_header, missing_summary, missing_status := committed(i32(root), 8)
 testing.expect(t, missing_status.reason == .Missing && missing_header == (rs.Header{}) && missing_summary == (Summary{}) && missing_status.revision == 0)
 incomplete_header, incomplete_summary, incomplete_status := committed(i32(root), 9)
 testing.expect(t, incomplete_status.reason == .Incomplete && incomplete_status.revision == 0 && incomplete_header == (rs.Header{}) && incomplete_summary == (Summary{}))

 initial_resolution, initial_status := resolve_initial(&owner, token, h.identity, result.digest)
 testing.expect(t, initial_status.reason == .None && initial_resolution == .Selected && initial_status.revision == 1)
 bad_initial := result.digest
 bad_initial[0] ~= 1
 initial_resolution, initial_status = resolve_initial(&owner, token, h.identity, bad_initial)
 testing.expect(t, initial_status.reason == .None && initial_resolution == .Conflict)
 binding := Binding{plan = plan, identity = h.identity}
 owner.cursor = max(u64)
 a.revision, b.revision = 42, 43
 exhausted_head, exhausted_rebuild_stamp, exhausted_rebuild := rebuild(&owner, token, h, binding, 1, result.digest, nil, nil, a, b)
 testing.expect(t, exhausted_rebuild.reason == .Limit && exhausted_head == nil && exhausted_rebuild_stamp == (Stamp{}))
 testing.expect(t, a.revision == 0 && b.revision == 0 && owner.workspace == nil && !owner.poisoned)
 // Validation precedes the exhaustion guard, even when both faults exist.
 wrong_checkpoint := result.digest
 wrong_checkpoint[0] ~= 1
 a.revision, b.revision = 42, 43
 _, _, checkpoint_failure := rebuild(&owner, token, h, binding, 1, wrong_checkpoint, nil, nil, a, b)
 testing.expect(t, checkpoint_failure.reason == .Corrupt && a.revision == 0 && b.revision == 0 && owner.workspace == nil)
 exhausted_file := posix.openat(root, "0000000000000007/journal", {.RDWR})
 if !testing.expect(t, exhausted_file >= 0) {return}
 exhaustion_original: [1]u8
 if !testing.expect(t, io_pread(i32(exhausted_file), &exhaustion_original[0], 1, 0) == 1) {posix.close(exhausted_file); return}
 exhaustion_damaged := exhaustion_original
 exhaustion_damaged[0] ~= 1
 if !testing.expect(t, io_pwrite(i32(exhausted_file), &exhaustion_damaged[0], 1, 0) == 1) {posix.close(exhausted_file); return}
 _, _, corrupt_failure := rebuild(&owner, token, h, binding, 1, result.digest, nil, nil, a, b)
 exhaustion_restored := io_pwrite(i32(exhausted_file), &exhaustion_original[0], 1, 0)
 posix.close(exhausted_file)
 if !testing.expect(t, exhaustion_restored == 1) {return}
 testing.expect(t, corrupt_failure.reason == .Corrupt && owner.workspace == nil && !owner.poisoned)
 owner.cursor = 1
 // Exercise every cancellation sample through the public rebuild operation,
 // including the final sample after replay and binding checks. A failed
 // rebuild must retire the old cursor and publish neither workspace nor stamp.
 probe := Cancel_Fixture{}
 probe_head, _, probe_status := rebuild(&owner, token, h, binding, 1, result.digest, nil, nil, a, b, cancel_fixture, &probe)
 if !testing.expect(t, probe_status.reason == .None && probe_head != nil && probe.calls > 1) {return}
 for stop in 1..=probe.calls {
  cancellation := Cancel_Fixture{stop_at = stop}
  cancelled_head, cancelled_stamp, cancelled_status := rebuild(&owner, token, h, binding, 1, result.digest, nil, nil, a, b, cancel_fixture, &cancellation)
  testing.expect(t, cancelled_status.reason == .Cancelled && cancellation.calls == stop)
  testing.expect(t, cancelled_head == nil && cancelled_stamp == (Stamp{}) && owner.workspace == nil && !owner.poisoned)
  testing.expect(t, a.revision == 0 && b.revision == 0)
 }
 other_plan, other_code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, other_code == .None && other_plan != nil) {return}
 defer fc.plan_release(&other_plan)
 idle_head, idle_stamp, idle_rebuild := rebuild(&owner, token, h, binding, 1, result.digest, nil, nil, a, b)
 if !testing.expect(t, idle_rebuild.reason == .None && idle_head != nil && owner.recovery_required) {return}
 idle_scratch := a
 if idle_head == a {idle_scratch = b}
 substitute := Binding{plan = other_plan, identity = h.identity}
 substituted_recovery, _ := recover(&owner, token, idle_stamp, idle_head, substitute, {now_ms = 1}, idle_scratch)
 testing.expect(t, substituted_recovery.status.reason == .Invalid && owner.recovery_required && owner.workspace == idle_head)
 // A previously valid cursor cannot authorize recovery after the selected
 // name disappears. Restore it before continuing so cleanup is reliable.
 if !testing.expect(t, posix.renameat(root, "0000000000000007/journal", root, "0000000000000007/held") == .OK) {return}
 missing_result, missing_stamp := recover(&owner, token, idle_stamp, idle_head, binding, {now_ms = 1}, idle_scratch)
 restored_name := posix.renameat(root, "0000000000000007/held", root, "0000000000000007/journal")
 if !testing.expect(t, restored_name == .OK) {return}
 testing.expect(t, missing_result.status.reason == .Incomplete && missing_result.outcome == .Unresolved && missing_stamp.revision == 0)
 testing.expect(t, owner.recovery_required && owner.workspace == idle_head && idle_head.revision == idle_stamp.revision)
 // An idle takeover must not release its fence on a damaged selected image.
 idle_file := posix.openat(root, "0000000000000007/journal", {.RDWR})
 if !testing.expect(t, idle_file >= 0) {return}
 idle_byte: [1]u8
 if !testing.expect(t, io_pread(i32(idle_file), &idle_byte[0], 1, 0) == 1) {posix.close(idle_file); return}
 damaged_idle := idle_byte
 damaged_idle[0] ~= 1
 if !testing.expect(t, io_pwrite(i32(idle_file), &damaged_idle[0], 1, 0) == 1) {posix.close(idle_file); return}
 idle_denied, idle_denied_stamp := recover(&owner, token, idle_stamp, idle_head, binding, {now_ms = 1}, idle_scratch)
 testing.expect(t, idle_denied.status.reason == .Corrupt && idle_denied_stamp.revision == 0 && owner.recovery_required)
 if !testing.expect(t, io_pwrite(i32(idle_file), &idle_byte[0], 1, 0) == 1) {posix.close(idle_file); return}
 posix.close(idle_file)
 idle_result, idle_next := recover(&owner, token, idle_stamp, idle_head, binding, {now_ms = 1}, idle_scratch)
 testing.expect(t, idle_result.status.reason == .None && idle_result.outcome == .Idle && idle_next == idle_stamp && !owner.recovery_required)
 a = idle_head
 b = idle_scratch
 stamp = idle_next
 command := rs.Command{event = {op = .Reserve}}
 decision := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, command, b)
 testing.expect(t, decision.status == .Prepared)
 substituted_append, _ := append(&owner, token, stamp, a, substitute, {now_ms = 1}, command, decision.record, nil, nil, b)
 testing.expect(t, substituted_append.status.reason == .Invalid && owner.workspace == a && a.revision == 1)
 testing.expect(t, validate_append_transition(a, binding, {now_ms = 1}, command, decision.record, nil, nil, b) == .None && b.revision == 2 && a.revision == 1)
 altered := decision.record
 altered.now_ms += 1
 testing.expect(t, validate_append_transition(a, binding, {now_ms = 1}, command, altered, nil, nil, b) == .Invalid && b.revision == 0 && a.revision == 1)
 // A damaged selected head takes precedence over a forged transition.
 precedence_file := posix.openat(root, "0000000000000007/journal", {.RDWR})
 if !testing.expect(t, precedence_file >= 0) {return}
 precedence_byte: [1]u8
 if !testing.expect(t, io_pread(i32(precedence_file), &precedence_byte[0], 1, 0) == 1) {posix.close(precedence_file); return}
 precedence_bad := precedence_byte
 precedence_bad[0] ~= 1
 if !testing.expect(t, io_pwrite(i32(precedence_file), &precedence_bad[0], 1, 0) == 1) {posix.close(precedence_file); return}
 precedence_result, precedence_stamp := append(&owner, token, stamp, a, binding, {now_ms = 1}, command, altered, nil, nil, b)
 restored_precedence := io_pwrite(i32(precedence_file), &precedence_byte[0], 1, 0)
 posix.close(precedence_file)
 if !testing.expect(t, restored_precedence == 1) {return}
 testing.expect(t, precedence_result.status.reason == .Corrupt && precedence_stamp == (Stamp{}))
 testing.expect(t, owner.workspace == a && a.revision == 1 && b.revision == 0 && !owner.poisoned)
 summary, inspected := inspect(&owner, token, h.identity, 1, result.digest)
 testing.expect(t, inspected.reason == .None && summary.digest == result.digest)
 // A missing selected head also wins over a forged transition. Seed scratch
 // with a valid provisional result to verify rejection revokes it.
 testing.expect(t, validate_append_transition(a, binding, {now_ms = 1}, command, decision.record, nil, nil, b) == .None && b.revision == 2)
 if !testing.expect(t, posix.renameat(root, "0000000000000007/journal", root, "0000000000000007/held") == .OK) {return}
 missing_append, missing_append_stamp := append(&owner, token, stamp, a, binding, {now_ms = 1}, command, altered, nil, nil, b)
 restored_append := posix.renameat(root, "0000000000000007/held", root, "0000000000000007/journal")
 if !testing.expect(t, restored_append == .OK) {return}
 testing.expect(t, missing_append.status.reason == .Incomplete && missing_append_stamp == (Stamp{}))
 testing.expect(t, owner.workspace == a && a.revision == 1 && b.revision == 0 && !owner.poisoned)
 summary, inspected = inspect(&owner, token, h.identity, 1, result.digest)
 testing.expect(t, inspected.reason == .None && summary.revision == 1 && summary.digest == result.digest)
 // Exercise the public append boundary, not only its transition helper: a
 // forged decision must leave the selected image and live cursor unchanged.
 denied_append, denied_next := append(&owner, token, stamp, a, binding, {now_ms = 1}, command, altered, nil, nil, b)
 testing.expect(t, denied_append.status.reason == .Invalid && denied_next.revision == 0)
 testing.expect(t, !owner.poisoned && owner.workspace == a && a.revision == 1 && b.revision == 0)
 summary, inspected = inspect(&owner, token, h.identity, 1, result.digest)
 testing.expect(t, inspected.reason == .None && summary.revision == 1 && summary.digest == result.digest)
 committed, next := append(&owner, token, stamp, a, binding, {now_ms = 1}, command, decision.record, nil, nil, b)
 testing.expect(t, committed.status.reason == .None && next.revision == 2 && b.revision == 2 && owner.workspace == b)
 alias_result, alias_stamp := create(&owner, token, h, binding, b)
 testing.expect(t, alias_result.status.reason == .Invalid && alias_stamp == (Stamp{}))
 testing.expect(t, owner.workspace == b && owner.active_stamp == next && b.revision == 2)
 // A fresh ID distinguishes alias rejection from the existing-ID fence.
 fresh := h
 fresh.identity.run_id = 10
 fresh_binding := Binding{plan = plan, identity = fresh.identity}
 alias_result, alias_stamp = create(&owner, token, fresh, fresh_binding, b)
 testing.expect(t, alias_result.status.reason == .Invalid && alias_stamp == (Stamp{}))
 testing.expect(t, owner.workspace == b && owner.active_stamp == next && b.revision == 2 && !owner.poisoned)
 testing.expect(t, posix.fstatat(root, "000000000000000a", &info, {.SYMLINK_NOFOLLOW}) != .OK)
 initial_resolution, initial_status = resolve_initial(&owner, token, h.identity, result.digest)
 testing.expect(t, initial_status.reason == .None && initial_resolution == .Selected && initial_status.revision == 2)
 resolution, resolved := resolve(&owner, token, h.identity, 1, result.digest, 2, committed.digest)
 testing.expect(t, resolved.reason == .None && resolution == .Selected)
 wrong_digest := committed.digest
 wrong_digest[0] ~= 1
 resolution, resolved = resolve(&owner, token, h.identity, 1, result.digest, 2, wrong_digest)
 testing.expect(t, resolved.reason == .None && resolution == .Conflict)
 resolution, resolved = resolve(&owner, token, h.identity, 2, committed.digest, 3, wrong_digest)
 testing.expect(t, resolved.reason == .None && resolution == .Not_Selected)

 // A stale caller must be rejected before abandoned-candidate cleanup.
 run_dir := posix.openat(root, "0000000000000007", {.DIRECTORY})
 if !testing.expect(t, run_dir >= 0) {return}
 defer posix.close(run_dir)
 defer posix.unlinkat(run_dir, "pending", {})
 pending, pending_reason := create_pending(i32(run_dir), meta.device, meta.uid)
 if !testing.expect(t, pending_reason == .None) {return}
 posix.close(posix.FD(pending))
 stale, _ := append(&owner, token, stamp, a, binding, {now_ms = 1}, command, decision.record, nil, nil, b)
 testing.expect(t, stale.status.reason == .Stale && b.revision == 2)
 _, pending_exists := named_metadata(i32(run_dir), "pending")
 testing.expect(t, pending_exists && owner.workspace == b && !owner.poisoned)
 summary, inspected = inspect(&owner, token, h.identity, 2, committed.digest)
 testing.expect(t, inspected.reason == .None && summary.revision == 2 && summary.digest == committed.digest)
 if !testing.expect(t, posix.unlinkat(run_dir, "pending", {}) == .OK) {return}
 duplicate, _ := create(&owner, token, h, {plan = plan, identity = h.identity}, a)
 testing.expect(t, duplicate.status.reason == .Stale && a.revision == 0 && b.revision == 2)
 head, rebuilt_stamp, rebuilt := rebuild(&owner, token, h, {plan = plan, identity = h.identity}, 1, result.digest, nil, nil, a, b)
 testing.expect(t, rebuilt.reason == .None && head != nil && rebuilt_stamp.revision == 2 && owner.recovery_required)
 if head == nil {return}
 scratch := a
 if head == a {scratch = b}
 fenced, fenced_stamp := append(&owner, token, rebuilt_stamp, head, binding, {now_ms = 1}, command, decision.record, nil, nil, scratch)
 testing.expect(t, fenced.status.reason == .Invalid && fenced_stamp.revision == 0 && head.revision == 2)
 summary, inspected = inspect(&owner, token, h.identity, 2, committed.digest)
 testing.expect(t, inspected.reason == .None && summary.revision == 2 && summary.digest == committed.digest)
 old_attempt := head.active[0].key.attempt
 // Recovery prepares scratch before append checks cursor exhaustion.
 // The early rejection must wipe that provisional state and keep the fence.
 saved_cursor := owner.cursor
 owner.cursor = max(u64)
 exhausted_recovery, exhausted_recovery_stamp := recover(&owner, token, rebuilt_stamp, head, binding, {now_ms = 2}, scratch)
 testing.expect(t, exhausted_recovery.status.reason == .Limit && exhausted_recovery.outcome == .Unresolved && exhausted_recovery_stamp == (Stamp{}))
 testing.expect(t, scratch.revision == 0 && scratch.header.identity.run_id == 0 && scratch.active_n == 0)
 testing.expect(t, owner.recovery_required && owner.workspace == head && head.revision == 2 && head.active[0].key.attempt == old_attempt)
 owner.cursor = saved_cursor
 summary, inspected = inspect(&owner, token, h.identity, 2, committed.digest)
 testing.expect(t, inspected.reason == .None && summary.revision == 2 && summary.digest == committed.digest)
 bad_binding := binding
 bad_binding.identity.run_id += 1
 denied, denied_stamp := recover(&owner, token, rebuilt_stamp, head, bad_binding, {now_ms = 2}, scratch)
 testing.expect(t, denied.status.reason != .None && denied_stamp.revision == 0)
 testing.expect(t, owner.recovery_required && owner.workspace == head && head.revision == 2 && head.active[0].key.attempt == old_attempt)
 summary, inspected = inspect(&owner, token, h.identity, 2, committed.digest)
 testing.expect(t, inspected.reason == .None && summary.revision == 2 && summary.digest == committed.digest)
 // A prepared takeover is still unresolved if its predecessor disappears
 // before publication; it must not select scratch or release the fence.
 if !testing.expect(t, posix.renameat(root, "0000000000000007/journal", root, "0000000000000007/held") == .OK) {return}
 missing_takeover, missing_takeover_stamp := recover(&owner, token, rebuilt_stamp, head, binding, {now_ms = 2}, scratch)
 restored_takeover := posix.renameat(root, "0000000000000007/held", root, "0000000000000007/journal")
 if !testing.expect(t, restored_takeover == .OK) {return}
 testing.expect(t, missing_takeover.status.reason == .Incomplete && missing_takeover.outcome == .Unresolved && missing_takeover_stamp.revision == 0)
 testing.expect(t, owner.recovery_required && owner.workspace == head && head.revision == 2 && head.active[0].key.attempt == old_attempt && scratch.revision == 0)
 recovered, recovery_stamp := recover(&owner, token, rebuilt_stamp, head, binding, {now_ms = 2}, scratch)
 testing.expect(t, recovered.status.reason == .None && recovered.outcome == .Committed && recovery_stamp.revision == 3 && !owner.recovery_required)
 testing.expect(t, owner.workspace == scratch && scratch.active_n == 1 && scratch.active[0].key.attempt > old_attempt)
 resolution, resolved = resolve(&owner, token, h.identity, 1, result.digest, 2, committed.digest)
 testing.expect(t, resolved.reason == .None && resolution == .Selected && resolved.revision == 3)
 wrong_digest = result.digest
 wrong_digest[0] ~= 1
 resolution, resolved = resolve(&owner, token, h.identity, 1, wrong_digest, 2, committed.digest)
 testing.expect(t, resolved.reason == .None && resolution == .Conflict)
 resolution, resolved = resolve(&owner, token, h.identity, 3, recovered.digest, 5, committed.digest)
 testing.expect(t, resolved.reason == .Invalid && resolution == .Unresolved)

 head, rebuilt_stamp, rebuilt = rebuild(&owner, token, h, binding, 3, recovered.digest, nil, nil, a, b)
 testing.expect(t, rebuilt.reason == .None && head != nil && rebuilt_stamp.revision == 3 && owner.recovery_required)

 // Resolution is metadata only and must fail closed on a damaged selected
 // image, even when the caller presents the formerly valid initial digest.
 wrong_identity := h.identity
 wrong_identity.policy[0] ~= 1
 initial_resolution, initial_status = resolve_initial(&owner, token, wrong_identity, result.digest)
 testing.expect(t, initial_resolution == .Unresolved && initial_status.reason == .Identity_Mismatch)
 initial_resolution, initial_status = resolve_initial(&owner, token + 1, h.identity, result.digest)
 testing.expect(t, initial_resolution == .Unresolved && initial_status.reason == .Ownership_Lost)
 file := posix.openat(root, "0000000000000007/journal", {.RDWR})
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 original: [1]u8
 if !testing.expect(t, io_pread(i32(file), &original[0], 1, HEADER_BYTES) == 1) {return}
 damaged := original
 damaged[0] ~= 1
 if !testing.expect(t, io_pwrite(i32(file), &damaged[0], 1, HEADER_BYTES) == 1) {return}
 initial_resolution, initial_status = resolve_initial(&owner, token, h.identity, result.digest)
 testing.expect(t, initial_resolution == .Unresolved && initial_status.reason == .Corrupt)
 resolution, resolved = resolve(&owner, token, h.identity, 1, result.digest, 2, committed.digest)
 testing.expect(t, resolution == .Unresolved && resolved.reason == .Corrupt)
 if !testing.expect(t, io_pwrite(i32(file), &original[0], 1, HEADER_BYTES) == 1) {return}
 initial_resolution, initial_status = resolve_initial(&owner, token, h.identity, result.digest)
 testing.expect(t, initial_resolution == .Selected && initial_status.reason == .None && initial_status.revision == 3)

 // No verdict, matching or conflicting, survives a close that fails. The image
 // is closed first and each descriptor once.
 unsettled :: proc(t: ^testing.T, outcome: Resolution, status: Status, release: Release_Fixture, name: string) {
  testing.expectf(t, outcome == .Unresolved && status.reason == .IO && status.revision == 0, "%s %d: %v %v", name, release.fail, outcome, status.reason)
  testing.expectf(t, release.calls == 2 && !release.kinds[0] && release.kinds[1], "%s %d: %d releases", name, release.fail, release.calls)
 }
 flipped := result.digest
 flipped[0] ~= 1
 for fail in u8(1)..=3 {
  for proposed in ([2]Digest{result.digest, flipped}) {
   release := Release_Fixture{fail = fail}
   outcome, held := resolve_initial_through(&owner, token, h.identity, proposed, nil, nil, release_fixture, &release)
   unsettled(t, outcome, held, release, "initial")
  }
  // Selected, both conflicts and not selected.
  Query :: struct {previous_revision: u64, previous, proposed: Digest}
  queries := [?]Query{
   {1, result.digest, committed.digest},
   {1, flipped, committed.digest},
   {1, result.digest, flipped},
   {3, recovered.digest, flipped},
  }
  for q in queries {
   release := Release_Fixture{fail = fail}
   outcome, held := resolve_through(&owner, token, h.identity, q.previous_revision, q.previous, q.previous_revision + 1, q.proposed, nil, nil, release_fixture, &release)
   unsettled(t, outcome, held, release, "append")
  }
 }
 testing.expect(t, !owner.poisoned)
 resolution, resolved = resolve(&owner, token, h.identity, 1, result.digest, 2, committed.digest)
 testing.expect(t, resolution == .Selected && resolved.reason == .None && resolved.revision == 3)
 resolution, resolved = resolve(&owner, token, h.identity, 1, result.digest, 2, flipped)
 testing.expect(t, resolution == .Conflict && resolved.reason == .None)
 resolution, resolved = resolve(&owner, token, h.identity, 3, recovered.digest, 4, flipped)
 testing.expect(t, resolution == .Not_Selected && resolved.reason == .None)
}

@(private = "file")
refuse_initial_watch_test_record :: proc(_: rawptr, _, _, _: Digest, _: rs.Record) -> bool {return false}


@(private = "file")
accept_watch_test_reserve :: proc(ctx: rawptr, _, _: Digest, evidence: Digest, record: rs.Record) -> bool {
 return evidence == (^Digest)(ctx)^ && record.event.op == .Reserve && record.issued_count == 1
}


@(private = "file")
accept_watch_test_replay :: proc(ctx: rawptr, before, after: ^rs.Workspace, _, _: Digest, evidence: Digest, record: rs.Record) -> bool {
 return accept_watch_test_reserve(ctx, {}, {}, evidence, record) &&
        before.revision == record.expected && after.revision == record.revision && after.active_n == 1 &&
        after.active[0].key == record.issued[0]
}


@(private)
accept_watch_test_recover_chain :: proc(ctx: rawptr, _, _: Digest, evidence: Digest, record: rs.Record) -> bool {
 return evidence == (^Digest)(ctx)^ &&
        (record.revision == 2 && record.event.op == .Reserve || record.revision == 3 && record.event.op == .Recover)
}
