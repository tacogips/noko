package catalog

import "core:sync"
import "core:mem"
import "core:sys/posix"
import fp "../flowplan"
import host "../planhost"

// Slots own resources; handles carry only a token for release. The mutex also
// serializes finish against registration on different catalog coordinators.
@(private)
Selection_Slot :: struct { serial: u64, live: bool, plan: fp.Plan, fd: i32 }
@(private)
selection_slots: [16]Selection_Slot
@(private)
selection_mutex: sync.Mutex

// Transfers plan and descriptor on success only. Serial exhaustion retires a slot.
@(private)
register_selection :: proc(s: ^Selection) -> Error {
 if s == nil || s.pin_fd < 0 || s.slot != 0 || s.serial != 0 { return .Invalid_Input }
 sync.mutex_lock(&selection_mutex)
 defer sync.mutex_unlock(&selection_mutex)
 for &entry, i in selection_slots {
  if !entry.live && entry.serial < max(u64) {
   entry.serial += 1
   entry.live = true
   entry.plan = s.plan
   entry.fd = s.pin_fd
   s.slot = u64(i + 1)
   s.serial = entry.serial
   return .None
  }
 }
 return .Full
}

// Caller must join every borrower before calling finish.
finish :: proc(s: ^Selection) -> Error {
 if s == nil { return .Invalid_Input }
 sync.mutex_lock(&selection_mutex)
 defer sync.mutex_unlock(&selection_mutex)
 if s.slot == 0 || s.slot > u64(len(selection_slots)) { return .Invalid_Input }
 entry := &selection_slots[int(s.slot-1)]
 if !entry.live || entry.serial != s.serial { return .Invalid_Input }
 entry.live = false
 fp.release(&entry.plan)
 err := posix.close(posix.FD(entry.fd))
 entry.fd = -1
 s^ = {}
 if err != {} { return .Write_Failed }
 return .None
}

// The owner retains the writer lock until the caller closes it before dispatch.
select_plan :: proc(o: ^Owner, caller: Caller, expected: Snapshot, revision, instance: Digest, a: mem.Allocator) -> (Selection, Error) {
 return select_internal(o, caller, expected, revision, instance, true, {}, a)
}

select_head_plan :: proc(o: ^Owner, caller: Caller, expected: Snapshot, a: mem.Allocator) -> (Selection, Error) {
 return select_internal(o, caller, expected, {}, {}, false, {}, a)
}

// Run admission with explicit inputs. The plan is compiled with the bindings
// and admitted under the definition profile, so a stale instance or an
// unapproved permission fails before any pin or slot is taken. The caller
// must still re-admit with runtime profile host.runtime_caps(false, inputs)
// before any issue. Selection never retains the inputs.
select_plan_inputs :: proc(o: ^Owner, caller: Caller, expected: Snapshot, revision, instance: Digest, inputs: host.Inputs, a: mem.Allocator) -> (Selection, Error) {
 return select_internal(o, caller, expected, revision, instance, true, inputs, a)
}

select_head_plan_inputs :: proc(o: ^Owner, caller: Caller, expected: Snapshot, inputs: host.Inputs, a: mem.Allocator) -> (Selection, Error) {
 return select_internal(o, caller, expected, {}, {}, false, inputs, a)
}

Head_Check :: #type proc(ctx: rawptr, plan: ^fp.Plan) -> bool
Head_Result :: enum u8 {Invalid, Inspected, Finished, Finish_Failed}

// The caller keeps the live writer-held owner and closes it after return.
// lifetime: check borrows ctx and the read-only plan synchronously under that
// writer. Trusted internal callers must not copy, mutate, release, retain or
// export the plan, reenter catalog, perform I/O, wait or dispatch work.
// False inspects without pinning. True requires a pin and checked finish.
// Only the digests leave this call, and Inspected alone cannot allow reservation.
check_head_inputs :: proc(o: ^Owner, caller: Caller, expected: Snapshot, inputs: host.Inputs, a: mem.Allocator, check: Head_Check, ctx: rawptr) -> (Head_Result, Digest_Pair, Error) {
 if check == nil || ctx == nil { return .Invalid, {}, .Invalid_Input }
 load, err := load_head(o, caller, expected, {}, {}, false, inputs, a)
 if err != .None { return .Invalid, {}, err }
 defer if load.plan != nil { fp.release(&load.plan) }
 pair := Digest_Pair{revision = load.revision, instance = load.instance}
 if !check(ctx, &load.plan) { return .Inspected, pair, .None }
 selection, pe := pin_head(o, expected, &load)
 if pe != .None { return .Invalid, {}, pe }
 if fe := finish(&selection); fe != .None { return .Finish_Failed, {}, fe }
 return .Finished, pair, .None
}

// Runtime re-admission of a selected plan with the same inputs and the
// independent runtime profile. A denial leaves the selection to be finished
// by the caller, who must not dispatch.
admit_selection :: proc(s: ^Selection, inputs: host.Inputs, runtime: fp.Capabilities) -> fp.Diagnostic {
 if s == nil || s.plan == nil { return {code = .Internal} }
 return host.admit_inputs(&s.plan, inputs, runtime)
}

@(private)
select_internal :: proc(o: ^Owner, caller: Caller, expected: Snapshot, revision, instance: Digest, compare: bool, inputs: host.Inputs, a: mem.Allocator) -> (Selection, Error) {
 load, err := load_head(o, caller, expected, revision, instance, compare, inputs, a)
 if err != .None { return {}, err }
 defer if load.plan != nil { fp.release(&load.plan) }
 return pin_head(o, expected, &load)
}

@(private)
Head_Load :: struct { plan: fp.Plan, ordinal: i64, revision, instance: Digest }

// Requires the live writer-held owner. On success the load owns the plan.
@(private)
load_head :: proc(o: ^Owner, caller: Caller, expected: Snapshot, revision, instance: Digest, compare: bool, inputs: host.Inputs, a: mem.Allocator) -> (Head_Load, Error) {
 if o == nil || o.db == nil || o.quarantined || !caller.read { return {}, .Unauthorized }
 if expected.authority != o.root.authority || !valid_id(expected.id) || expected.sequence <= 0 { return {}, .Invalid_Input }
 head, exists, err := query_head(o, expected.id)
 if err != .None { return {}, err }
 admission := launch_admission(head, exists)
 if admission == .Missing { return {}, .Missing }
 if head.key.sequence != expected.sequence { return {}, .Conflict }
 // Refused before compilation, pin acquisition and slot registration.
 if admission == .Inactive { return {}, .Inactive }
 plan: fp.Plan
 snapshot, se := load_snapshot(o, expected, a, &plan, inputs)
 if se != .None { return {}, se }
 defer release_snapshot(&snapshot)
 defer if plan != nil { fp.release(&plan) }
 if compare && (snapshot.revision != revision || snapshot.instance != instance) { return {}, .Conflict }
 if snapshot.tag == 2 { return {}, .Unsupported }
 load := Head_Load{plan = plan, ordinal = head.ordinal, revision = snapshot.revision, instance = snapshot.instance}
 plan = nil
 return load, .None
}

// Uses the same writer-held owner. Registration consumes the load's plan on
// success. On failure the load still owns the plan.
@(private)
pin_head :: proc(o: ^Owner, expected: Snapshot, load: ^Head_Load) -> (Selection, Error) {
 fd, pe := acquire_pin(o.root.store_fd, File_Identity{device = o.root.device, inode = o.root.inode}, load.ordinal, false)
 if pe != .None { return {}, pe }
 selection := Selection{key = expected, revision = load.revision, instance = load.instance, plan = load.plan, pin_fd = fd}
 re := register_selection(&selection)
 if re != .None {
  if posix.close(posix.FD(fd)) != {} { o.quarantined = true }
  return {}, re
 }
 load.plan = nil
 return selection, .None
}
