#+build darwin
package desktopjobs

import "core:bytes"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import app "../appmodel"
import as "../appservice"
import fs "../darwinfs"
import x "../instanceexecution"
import local "../instanceexecution/local"
import host "../instancehost"
import ins "../instances"
import rh "../runhost"
import wh "../workerhost"

#assert(wh.DESKTOP_SLOTS == 3)
#assert(MAX_LIFETIME_MS == 86401000)
#assert(STOP_TERM_MS == 1000 && STOP_KILL_MS == 1900)

@(private = "file")
Identity :: "handoff"
@(private = "file")
Plan_A :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"private A"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private = "file")
Plan_B :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"private B"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Cut :: enum {
	round_trip_run, prepared_loss_run, start_loss_run, stopped_buffer_run, expiry_run,
	broken_prepare_run, broken_reserved_run, prepared_rename_cut_run, confirmed_rename_cut_run,
	stale_receipt_run, owner_loss_run, intent_only_run, busy_lifetime_run, wrong_birth_run,
	wrong_pin_run, damaged_run, uncertain_run, generation_run, serial_run, peer_ack_run,
	spawn_peer_mode_run, spawn_peer_before_generation_run, full_run, untargeted_block_run,
	competing_reserve_run, offer_run, reload_run, catalog_run, timer, duration, workerhost,
}

@(private = "file")
Sync_Event :: struct {
	slot: u8,
	phase: wh.Desktop_Slot_Phase,
	stage: wh.Desktop_Sync_Stage,
	read: wh.Desktop_Slot_Read,
	disk, saved: wh.Desktop_Slot_Phase,
}
@(private = "file")
Ack_Event :: struct {
	slot: u8,
	phase: wh.Desktop_Phase,
	sent: bool,
	disk, saved: wh.Desktop_Slot_Phase,
}

@(private = "file")
Witness :: struct {
	t: ^testing.T,
	cut: Cut,
	step: int,
	home: string,
	path, root_path, plan_a, plan_b: [posix.PATH_MAX]u8,
	owner: ^as.Desktop_Owner,
	activation: ^thread.Thread,
	activation_result: string,
	resources: as.Desktop_Launch_Owner,
	stamp: app.Desktop_Stamp,
	table: ^Jobs,
	target: local.Target,
	key: app.Desktop_Key,
	pin: ins.Root_Pin,
	duration: u64,
	replacement: app.Desktop_Digests,
	verifies, starts: int,
	break_write: wh.Desktop_Slot_Phase,
	moved, fsync_cut, fsync_restored: bool,
	pipe: [2]posix.FD,
	events: [64]Sync_Event,
	events_n: int,
	acks: [16]Ack_Event,
	acks_n: int,
	physical: ^Physical_Write,
	cleanup_ok: bool,
}

@(private = "file")
eq :: proc(f: ^Witness, field: string, want, got: $T, loc := #caller_location) -> bool {
	buf: [128]u8
	path := fmt.bprintf(buf[:], ".riela/evidence/traces/named/%v.itf.json", f.cut)
	if f.cut == .timer || f.cut == .workerhost || f.cut == .duration {path = #file}
	return testing.expectf(f.t, want == got, "%s case %v step %d field %s expected %v actual %v",
		path, f.cut, f.step, field, want, got, loc = loc)
}

@(private = "file")
flag :: proc(f: ^Witness, name: string) -> bool {
	buf: [posix.PATH_MAX]u8
	return os.exists(fmt.bprintf(buf[:], "%s/%s", f.home, name))
}

@(private = "file")
arm :: proc(f: ^Witness, name: string) -> bool {
	buf: [posix.PATH_MAX]u8
	return eq(f, name, os.Error(nil), os.write_entire_file(
		fmt.bprintf(buf[:], "%s/hold-%s", f.home, name), "", {.Read_User, .Write_User}))
}

@(private = "file")
release :: proc(f: ^Witness, name: string) -> bool {
	buf: [posix.PATH_MAX]u8
	return eq(f, name, os.Error(nil), os.remove(fmt.bprintf(buf[:], "%s/hold-%s", f.home, name)))
}

@(private = "file")
wait_flag :: proc(f: ^Witness, name: string) -> bool {
	f.step += 1
	start := wh.now_ms()
	for !flag(f, name) && wh.now_ms() - start < 3000 {wh.desktop_sleep()}
	return eq(f, name, true, flag(f, name))
}

@(private = "file")
activate :: proc(f: ^Witness) {
	service := as.desktop_owner_service(f.owner)
	f.activation_result = service.run(service.data, service.signal)
}

@(private = "file")
observe_authority :: proc(user: rawptr) -> app.Desktop_Stamp {
	return as.desktop_owner_observe((^Witness)(user).owner)
}

@(private = "file")
verify_admission :: proc(user: rawptr, ad: app.Desktop_Admission) -> (Reviewed, bool) {
	f := (^Witness)(user)
	f.verifies += 1
	return {deadline_ms = f.duration, replacement = f.replacement}, ad.key.stamp == f.stamp
}

@(private = "file")
record_path :: proc(f: ^Witness, i: u8, buf: []u8) -> string {
	return fmt.bprintf(buf, "%s/.noko/nokoapp/run/desktop-%d.record", f.home, i)
}

@(private = "file")
slot_sync :: proc(user: rawptr, i: u8, phase: wh.Desktop_Slot_Phase, stage: wh.Desktop_Sync_Stage) {
	f := (^Witness)(user)
	p := f.physical
	if p != nil && stage == .After_File_Sync {p.file_errno = physical_errno()^}
	restore_first := p != nil && (stage == .After_File_Sync && p.fault != .Later || stage == .After_Directory_Sync)
	if restore_first {physical_sync(f, i, phase, stage)}
	dir := p.run if p != nil else f.resources.run_fd
	disk, status := wh.desktop_slot_read(dir, i)
	if f.events_n < len(f.events) {
		f.events[f.events_n] = {i, phase, stage, status, disk.phase, f.table.slots[i].saved.phase}
	}
	f.events_n += 1
	if p != nil {
		if !restore_first {physical_sync(f, i, phase, stage)}
		return
	}
	if phase == f.break_write && phase == .Confirmed {
		// Keep an independent directory descriptor for observation. Redirect
		// only the service descriptor for the single real fsync call.
		if stage == .Before_Directory_Sync {
			f.fsync_cut = posix.dup2(f.pipe[0], posix.FD(f.table.dir)) == posix.FD(f.table.dir)
		}
		if stage == .After_Directory_Sync {
			f.fsync_restored = posix.dup2(posix.FD(f.resources.run_fd), posix.FD(f.table.dir)) == posix.FD(f.table.dir) &&
				posix.fcntl(posix.FD(f.table.dir), .SETFD, i32(1)) == 0
		}
	} else if phase == f.break_write && stage == .After_File_Sync {
		buf, hold: [posix.PATH_MAX]u8
		f.moved = os.rename(record_path(f, i, buf[:]), fmt.bprintf(hold[:], "%s/predecessor", f.home)) == nil
	}
}

@(private = "file")
slot_ack :: proc(user: rawptr, i: u8, phase: wh.Desktop_Phase, sent: bool) {
	f := (^Witness)(user)
	dir := f.physical.run if f.physical != nil else f.resources.run_fd
	disk, _ := wh.desktop_slot_read(dir, i)
	if f.acks_n < len(f.acks) {
		f.acks[f.acks_n] = {i, phase, sent, disk.phase, f.table.slots[i].saved.phase}
	}
	f.acks_n += 1
}

@(private = "file")
read_instance :: proc(user: rawptr, view: ^ins.Key_View) -> ins.Change {
	b := (^app.Desktop_Instance)(user)
	if view.live {
		b.revision = view.row.revision
		b.birth = {view.row.binding.revision, view.row.binding.instance}
		b.digests = {view.selection.digests.revision, view.selection.digests.instance}
		b.selected, b.selection_revision = view.selection.present, view.selection.revision
	}
	return {}
}

@(private = "file")
refresh :: proc(f: ^Witness) -> bool {
	err := ins.execution_transact(local.target_of(&f.target), Identity, false, &f.pin, &f.target.binding, read_instance)
	f.target.binding.root = {f.pin.device, f.pin.inode}
	return eq(f, "store.read", ins.Error.None, err) && eq(f, "store.revision", u64(1), f.target.binding.revision)
}

@(private = "file")
initialize :: proc(f: ^Witness) -> bool {
	base := posix.getenv("TMPDIR")
	resolved: [posix.PATH_MAX]u8
	if !eq(f, "scratch.realpath", true, base != nil && posix.realpath(base, raw_data(resolved[:])) != nil) {return false}
	parent := string(cstring(raw_data(resolved[:])))
	suffix :: "/deskproof-handoff.XXXXXX"
	if !eq(f, "scratch.length", true, len(parent) > 0 && len(parent) + 100 < len(f.path)) {return false}
	path := fmt.bprintf(f.path[:], "%s%s", parent, suffix)
	if !eq(f, "scratch.create", true, posix.mkdtemp(raw_data(f.path[:])) != nil) {return false}
	f.home = path
	election: as.Desktop_Election
	f.owner, election = as.desktop_owner_open(f.home, context.allocator)
	if !eq(f, "owner.election", as.Desktop_Election.Elected, election) {return false}
	f.stamp = as.desktop_owner_observe(f.owner)
	var_ok: bool
	f.resources, var_ok = as.desktop_owner_resources(f.owner)
	if !eq(f, "owner.resources", true, var_ok) {return false}

	// lifetime: the activation worker only reads the elected owner and writes
	// its result. The case owner stops and joins it before either can expire.
	as.desktop_owner_attached(f.owner, true)
	f.activation = thread.create_and_start_with_poly_data(f, activate)
	if !eq(f, "owner.activation", true, f.activation != nil) {return false}
	at := wh.now_ms()
	for !as.desktop_child_owner_live(f.home, f.stamp, f.resources.incarnation) && wh.now_ms() - at < 3000 {
		wh.desktop_sleep()
	}
	if !eq(f, "owner.ready", true, as.desktop_child_owner_live(f.home, f.stamp, f.resources.incarnation)) {return false}
	f.table, var_ok = open(f.home, f.resources.run_fd, f.resources.lock_fd,
		{user = f, observe = observe_authority, verify = verify_admission, incarnation = f.resources.incarnation},
		context.allocator, {user = f, sync = slot_sync, ack = slot_ack})
	if !eq(f, "jobs.open.pinned_companion", true, var_ok) {return false}
	if !eq(f, "jobs.init.snapshot", [3]Observation{}, snapshot(f.table, f.stamp)) {return false}
	for i in 0 ..< wh.DESKTOP_SLOTS {
		slot_recover(f.table, i, true)
		if !check_disk(f, i, .Idle, 0) || !check_sync(f, i*4, i, .Idle, .Invalid, .Missing) {return false}
	}
	f.table.ready = true // Synchronous service turns own the same slots and mutex.
	f.target.home = f.home
	f.target.root = instance_root(f.home, f.root_path[:])
	f.target.binding.profile, _ = app.desktop_text(string(f.stamp.profile[:f.stamp.profile_n]))
	f.target.binding.identity, _ = app.desktop_text(Identity)
	f.target.binding.scope = .User
	a := fmt.bprintf(f.plan_a[:], "%s/a.json", f.home)
	b := fmt.bprintf(f.plan_b[:], "%s/b.json", f.home)
	if !eq(f, "store.mkdir", os.Error(nil), os.make_directory(f.target.root, {.Read_User, .Write_User, .Execute_User})) ||
	   !eq(f, "store.plan_a", os.Error(nil), os.write_entire_file(a, Plan_A, {.Read_User, .Write_User})) ||
	   !eq(f, "store.plan_b", os.Error(nil), os.write_entire_file(b, Plan_B, {.Read_User, .Write_User})) {return false}
	r := ins.execute(local.target_of(&f.target), {verb = .Create, identity = Identity, workflow = "report",
		display_name = "Handoff witness", definition = a})
	defer ins.result_release(&r)
	if !eq(f, "store.create", ins.Error.None, r.error) || !refresh(f) {return false}
	tail: [40]string
	digits: [24]u8
	args := local.command_tail(&f.target, .Instance_Reload, {a}, &tail, &digits)
	review: local.Review
	if !eq(f, "store.select.preview", "", local.preview(f.target, .Instance_Reload, {a}, args, &review)) ||
	   !eq(f, "store.select.write", "", local.reload_desktop(f.target, args, a, &review.choice, f, always)) ||
	   !refresh(f) {return false}
	f.duration = 1000 if f.cut == .expiry_run else 15000
	f.key = {stamp = f.stamp, section_generation = 1, target = 1, expected_revision = 1}
	return check_store(f, 1, 0) &&
		eq(f, "init.last_ticket", u64(0), f.table.last_ticket) && eq(f, "init.ack_count", 0, f.acks_n) &&
		eq(f, "init.offer", Offer_View{}, offer_snapshot(f.table, f.stamp)) &&
		eq(f, "init.offer_serial", u64(0), f.table.offer_serial) &&
		eq(f, "init.snapshot", [3]Observation{}, snapshot(f.table, f.stamp))
}

@(private = "file")
always :: proc(_: rawptr) -> bool {return true}

@(private = "file")
cleanup :: proc(f: ^Witness) {
	f.cleanup_ok = true
	if f.table != nil {
		for &slot in f.table.slots {
			f.cleanup_ok = eq(f, "cleanup.channel", true, wh.desktop_channel_close(&slot.channel)) && f.cleanup_ok
			if slot.pid > 1 && !slot.uncertain {
				// Only signal a child for which wait still proves ownership.
				state, _ := wh.desktop_wait(slot.pid)
				if state == .Running {
					f.cleanup_ok = eq(f, "cleanup.signal", true, wh.desktop_signal(slot.pid, true)) && f.cleanup_ok
					status: i32
					for {
						got := posix.waitpid(posix.pid_t(slot.pid), &status, {})
						if got < 0 && posix.errno() == .EINTR {continue}
						f.cleanup_ok = eq(f, "cleanup.wait", slot.pid, i32(got)) && f.cleanup_ok
						break
					}
				}
			}
		}
		for &pending in f.table.pending {
			f.cleanup_ok = eq(f, "cleanup.pending", true, pending_clear(&pending, context.allocator)) && f.cleanup_ok
		}
		f.cleanup_ok = eq(f, "cleanup.jobs", true, destroy(f.table)) && f.cleanup_ok
	}
	if f.owner != nil {
		as.desktop_owner_stop(f.owner)
		if f.activation != nil {
			thread.destroy(f.activation)
			f.cleanup_ok = eq(f, "cleanup.activation", "", f.activation_result) && f.cleanup_ok
		}
		f.cleanup_ok = eq(f, "cleanup.owner", true, as.desktop_owner_close(f.owner)) && f.cleanup_ok
	}
	if f.home != "" {f.cleanup_ok = eq(f, "cleanup.home", os.Error(nil), os.remove_all(f.home)) && f.cleanup_ok}
}

@(private = "file")
Store_View :: struct {
	next: u64,
	count: int,
	row: x.Record,
	retired: bool,
	selection: x.Selection,
}

@(private = "file")
read_store :: proc(user: rawptr, view: ^ins.Key_View) -> ins.Change {
	a := (^Store_View)(user)
	a.next, a.count, a.selection = view.next, len(view.history), view.selection
	if a.count > 0 {a.row, a.retired = view.history[a.count-1].record, view.history[a.count-1].retired}
	return {}
}

@(private = "file")
check_store :: proc(f: ^Witness, next: u64, count: int, phase: x.Phase = .Starting, retired := false,
	selection: app.Desktop_Digests = {}) -> bool {
	a: Store_View
	err := ins.execution_transact(local.target_of(&f.target), Identity, false, &f.pin, &a, read_store)
	b := &f.target.binding
	digests := b.digests if selection == {} else selection
	row := x.Record{session = next - 1, revision = b.revision, phase = phase,
		selected = {b.digests.revision, b.digests.instance}} if count > 0 else {}
	return eq(f, "store.read", ins.Error.None, err) &&
		eq(f, "store.next", next, a.next) && eq(f, "store.count", count, a.count) &&
		eq(f, "store.retired", retired, a.retired) && eq(f, "store.last_row", row, a.row) &&
		eq(f, "store.selection", x.Selection{true, b.revision, {digests.revision, digests.instance}}, a.selection)
}

@(private = "file")
seal :: proc(record: ^wh.Desktop_Slot_Record) {
	raw := (cast(^[size_of(wh.Desktop_Slot_Record)]u8)record)[:offset_of(wh.Desktop_Slot_Record, checksum)]
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, raw)
	sha2.final(&h, record.checksum[:])
}

@(private = "file")
check_disk :: proc(f: ^Witness, i: int, phase: wh.Desktop_Slot_Phase, generation: u64,
	check_saved := true) -> bool {
	s := &f.table.slots[i]
	buf: [40]u8
	fd, _ := wh.desktop_slot_open(f.table.dir, u8(i), false)
	if !eq(f, "slot.lifetime.open", true, fd >= 0) {return false}
	pin, pinned := wh.desktop_file_at(f.table.dir, wh.desktop_slot_name(u8(i), "lock", &buf), fd)
	closed := posix.close(posix.FD(fd))
	if !eq(f, "slot.lifetime.pin", true, pinned) || !eq(f, "slot.lifetime.close", posix.result.OK, closed) {return false}
	want := wh.Desktop_Slot_Record{
		magic = {'N','O','K','O','D','E','S','K'}, version = 1, slot = u8(i),
		phase = phase, generation = generation, lifetime = pin,
	}
	if phase != .Idle {
		want.child, want.child_birth, want.ticket = s.record.child, s.record.child_birth, s.record.ticket
		want.binding = s.record.binding
	}
	seal(&want)
	got, read := wh.desktop_slot_read(f.table.dir, u8(i))
	if !eq(f, "disk.status", wh.Desktop_Slot_Read.Valid, read) ||
	   !eq(f, "disk.image", want, got) {return false}
	if check_saved && !eq(f, "slot.saved", want, s.saved) {return false}
	path: [posix.PATH_MAX]u8
	raw, err := os.read_entire_file(record_path(f, u8(i), path[:]), context.allocator)
	defer delete(raw)
	image := (cast(^[size_of(wh.Desktop_Slot_Record)]u8)&want)[:]
	return eq(f, "disk.bytes.read", os.Error(nil), err) && eq(f, "disk.bytes.length", len(image), len(raw)) &&
		eq(f, "disk.bytes.equal", true, bytes.equal(raw, image))
}

@(private = "file")
check_sync :: proc(f: ^Witness, at, i: int, phase, prior: wh.Desktop_Slot_Phase,
	prior_read: wh.Desktop_Slot_Read = .Valid) -> bool {
	if !eq(f, "sync.event_count_at_cut", at+4, f.events_n) {return false}
	for stage in wh.Desktop_Sync_Stage.Before_File_Sync ..= .After_Directory_Sync {
		renamed := stage >= .Before_Directory_Sync
		want := Sync_Event{u8(i), phase, stage, .Valid if renamed else prior_read, phase if renamed else prior, prior}
		if !eq(f, "sync.observed", want, f.events[at+int(stage)]) {return false}
	}
	return true
}

@(private = "file")
offer_start :: proc(user: rawptr, ticket: u64, key: app.Desktop_Key, signal: ^as.Signal) -> app.Desktop_Outcome {
	f := (^Witness)(user)
	f.starts += 1
	return {key = key, state = .Refused}
}

@(private = "file")
serial_cut :: proc(f: ^Witness) -> bool {
	ceiling :: (u64(1)<<56)-1
	f.table.offer_serial = ceiling - 2
	view := Offer_View{key = f.key, target = f.target.binding.identity, mode = .Instance_Run, source = "fixture"}
	candidate := Offer{view, f, offer_start}
	f.step += 1
	first, published := offer_publish(f.table, candidate)
	if !eq(f, "offer.first", true, published) || !eq(f, "offer.first.serial", ceiling-1, first) {return false}
	f.step += 1
	last, replaced := offer_publish(f.table, candidate)
	offer_invalidate(f.table, first, f.key)
	view.serial = ceiling
	if !eq(f, "offer.last", true, replaced) || !eq(f, "offer.last.serial", ceiling, last) ||
	   !eq(f, "offer.stale_invalidate", view, offer_snapshot(f.table, f.stamp)) {return false}
	f.step += 1
	got, accepted := offer_publish(f.table, candidate)
	if !eq(f, "offer.exhausted", false, accepted) || !eq(f, "offer.exhausted.return", u64(0), got) ||
	   !eq(f, "offer.counter", ceiling, f.table.offer_serial) {return false}
	taken, took := offer_take(f.table, last, f.key)
	_, repeated := offer_take(f.table, last, f.key)
	return eq(f, "offer.taken", true, took) && eq(f, "offer.taken.view", view, taken.view) &&
		eq(f, "offer.duplicate", false, repeated) && eq(f, "offer.cleared", Offer_View{}, offer_snapshot(f.table, f.stamp)) &&
		eq(f, "offer.start_count", 0, f.starts)
}

@(private = "file")
enqueue :: proc(f: ^Witness, ticket: u64, mode: app.Desktop_Mode, proposed: u64,
	expect: app.Desktop_State = .Pending, reload := false) -> bool {
	f.step += 1
	tail: [40]string
	digits: [24]u8
	operands: []string
	if reload {operands = {string(cstring(raw_data(f.plan_b[:])))}}
	args := local.command_tail(&f.target, mode, operands, &tail, &digits)
	review: local.Review
	if !eq(f, "review.preview", "", local.preview(f.target, mode, operands, args, &review)) {return false}
	if reload {
		f.replacement = {review.selected.revision, review.selected.instance}
	} else if !eq(f, "review.proposed", proposed, review.choice.next_session) {return false}
	ad := app.Desktop_Admission{key = f.key, ticket = ticket, choice = review.choice, args = args}
	out := launch(f.table, ad, nil)
	if !eq(f, "launch.outcome", app.Desktop_Outcome{key = f.key, state = expect}, out) ||
	   !eq(f, "launch.ticket", ticket, f.table.last_ticket) {return false}
	stale := launch(f.table, ad, nil)
	return eq(f, "launch.duplicate", app.Desktop_Outcome{key = f.key, state = .Refused}, stale)
}

@(private = "file")
spawn_turn :: proc(f: ^Witness, i: int, mode: app.Desktop_Mode, expect: app.Desktop_State,
	generation: u64 = 1) -> bool {
	f.step += 1
	j := f.table
	s := &j.slots[i]
	ticket := j.pending[i].admission.ticket
	choice := j.pending[i].admission.choice
	if !eq(f, "enqueue.pending", true, j.pending[i].present) ||
	   !eq(f, "enqueue.pid", i32(0), s.pid) ||
	   !eq(f, "enqueue.snapshot", Observation{outcome = {key = f.key, state = .Pending},
		ticket = ticket, mode = mode, target = f.target.binding.identity, profile = f.target.binding.profile, busy = true},
		snapshot(j, f.stamp)[i]) ||
	   !check_disk(f, i, .Idle, s.saved.generation) {return false}
	begin := wh.now_ms()
	verified_before := f.verifies
	writes_before := f.events_n
	slot_turn(j, i)
	end := wh.now_ms()
	if !eq(f, "spawn.verify_count", verified_before+1, f.verifies) || !eq(f, "spawn.consumed", false, j.pending[i].present) ||
	   !eq(f, "spawn.state", expect, snapshot(j, f.stamp)[i].outcome.state) {return false}
	if expect != .Pending {
		return eq(f, "spawn.no_child", i32(0), s.pid) && eq(f, "spawn.no_write", writes_before, f.events_n) &&
			eq(f, "spawn.blocked", expect == .Indeterminate, snapshot(j, f.stamp)[i].blocked) &&
			check_disk(f, i, .Idle, generation)
	}
	r := s.record
	// Only value fields from the enqueued admission are used here. The
	// service freed its argv after the turn.
	b := &f.target.binding
	budget := 2000 if mode == .Instance_Reload else f.duration
	return eq(f, "spawn.pid", true, s.pid > 1) &&
		eq(f, "intent.parent", wh.desktop_pid(), r.parent) &&
		eq(f, "intent.parent_birth", wh.desktop_birth(r.parent), r.parent_birth) &&
		eq(f, "intent.child", s.pid, r.child) &&
		eq(f, "intent.child_birth", wh.desktop_birth(s.pid), r.child_birth) &&
		eq(f, "intent.generation", generation, r.generation) &&
		eq(f, "intent.ticket", ticket, r.ticket) &&
		eq(f, "intent.deadline_ms", true, begin+budget+2000 <= r.deadline && r.deadline <= end+budget+2000) &&
		eq(f, "intent.nonce", true, r.nonce != {}) &&
		eq(f, "intent.owner", f.stamp.owner, r.owner) &&
		eq(f, "intent.incarnation", f.resources.incarnation, r.incarnation) &&
		eq(f, "intent.image", j.image.sha, r.image) &&
		eq(f, "intent.preview", choice.preview, r.preview) &&
		eq(f, "intent.grant", choice.grant, r.grant) &&
		eq(f, "binding.app", j.app_pin, r.binding.app) &&
		eq(f, "binding.store", wh.Desktop_File{f.pin.device, f.pin.inode}, r.binding.store) &&
		eq(f, "binding.id", Identity, wire_text(r.binding.id[:])) &&
		eq(f, "binding.profile", app.desktop_string(&b.profile), wire_text(r.binding.profile[:])) &&
		eq(f, "binding.revision", b.revision, r.binding.revision) &&
		eq(f, "binding.birth", b.birth, app.Desktop_Digests{r.binding.birth_revision, r.binding.birth_instance}) &&
		eq(f, "binding.plan", b.digests, app.Desktop_Digests{r.binding.plan_revision, r.binding.plan_instance}) &&
		eq(f, "binding.session", choice.next_session, r.binding.number) &&
		eq(f, "binding.operation", choice.operation, r.binding.operation) &&
		eq(f, "binding.cohort", choice.active_sessions, r.binding.active) &&
		eq(f, "binding.cohort.count", choice.active_count, r.binding.active_count) &&
		eq(f, "binding.mode", u8(mode), r.binding.mode) &&
		eq(f, "binding.scope", u8(b.scope), r.binding.scope) &&
		eq(f, "binding.selected", u8(b.selected), r.binding.selected) &&
		eq(f, "binding.selection_revision", b.selection_revision, r.binding.selection) &&
		eq(f, "binding.selection_generation", f.stamp.selection_generation, r.binding.selection_generation) &&
		eq(f, "binding.catalog_revision", f.stamp.catalog_revision, r.binding.catalog_revision) &&
		eq(f, "binding.member_generation", f.stamp.member_generation, r.binding.member_generation) &&
		eq(f, "binding.replacement", f.replacement, app.Desktop_Digests{r.binding.replacement_revision, r.binding.replacement_instance}) &&
		eq(f, "intent.wire_header", true, r.magic == wh.DESKTOP_MAGIC && r.version == wh.DESKTOP_WIRE_VERSION && r.slot == u8(i)) &&
		eq(f, "intent.queued", wh.Desktop_Frame{r, .Intent}, s.channel.outgoing) &&
		eq(f, "intent.sending", true, s.channel.sending) &&
		check_disk(f, i, .Intent, generation) && check_sync(f, writes_before, i, .Intent, .Idle)
}

@(private = "file")
frame_ready :: proc(f: ^Witness, i: int) -> bool {
	ch := &f.table.slots[i].channel
	wait := posix.pollfd{fd = posix.FD(ch.fd), events = {.IN}}
	begin := wh.now_ms()
	got: i32
	for {
		got = posix.poll(&wait, 1, 100)
		if got > 0 || (got < 0 && posix.errno() != .EINTR) || wh.now_ms() - begin >= 3000 {break}
	}
	return eq(f, "socket.readable", true, got == 1 && .IN in wait.revents)
}

@(private = "file")
flush_intent :: proc(f: ^Witness) -> bool {
	f.step += 1
	count := f.acks_n
	slot_messages(f.table, 0, false)
	return eq(f, "intent.flush", false, f.table.slots[0].channel.sending) &&
		eq(f, "intent.ack_callbacks", count, f.acks_n)
}

@(private = "file")
receive_barrier :: proc(f: ^Witness, phase: wh.Desktop_Slot_Phase, stopping := false) -> bool {
	f.step += 1
	if !frame_ready(f, 0) {return false}
	s := &f.table.slots[0]
	prev := s.saved.phase
	n, a := f.events_n, f.acks_n
	slot_messages(f.table, 0, stopping)
	if f.break_write == .Confirmed {
		return eq(f, "sync.directory_fault.installed", true, f.fsync_cut) &&
			eq(f, "sync.directory_fault.restored", true, f.fsync_restored) &&
			check_sync(f, n, 0, phase, prev) && check_disk(f, 0, phase, s.record.generation, check_saved = false) &&
			eq(f, "sync.directory_fault.saved", prev, s.saved.phase) &&
			eq(f, "sync.directory_fault.failed", true, s.failed) &&
			eq(f, "sync.directory_fault.no_ack", a, f.acks_n) &&
			eq(f, "sync.directory_fault.closed", i32(-1), s.channel.fd)
	}
	if f.break_write == .Prepared {
		path, hold: [posix.PATH_MAX]u8
		if !eq(f, "sync.broken.move", true, f.moved) ||
		   !eq(f, "sync.broken.restore", os.Error(nil), os.rename(
			fmt.bprintf(hold[:], "%s/predecessor", f.home), record_path(f, 0, path[:]))) {return false}
		return eq(f, "sync.broken.no_ack", a, f.acks_n) && eq(f, "sync.broken.saved", prev, s.saved.phase) &&
			eq(f, "sync.broken.failed", true, s.failed) && eq(f, "sync.broken.closed", i32(-1), s.channel.fd) &&
			check_disk(f, 0, prev, s.record.generation)
	}
	ack := wh.Desktop_Phase.Prepared_Ack if phase == .Prepared else .Start_Ack
	attempt := Ack_Event{0, ack, false, phase, phase}
	if !check_sync(f, n, 0, phase, prev) || !check_disk(f, 0, phase, s.record.generation) ||
	   !eq(f, "ack.attempt.count", a+1, f.acks_n) || !eq(f, "ack.attempt", attempt, f.acks[a]) {return false}
	if stopping {
		return eq(f, "ack.stop.no_queue", wh.Desktop_Phase.Empty, s.ack) &&
			eq(f, "ack.stop.channel", i32(-1), s.channel.fd) &&
			eq(f, "ack.stop.state", app.Desktop_State.Requested, s.last.outcome.state)
	}
	return eq(f, "ack.queued", ack, s.ack) && eq(f, "ack.sending", true, s.channel.sending) &&
		eq(f, "ack.frame", wh.Desktop_Frame{s.record, ack}, s.channel.outgoing)
}

@(private = "file")
flush_ack :: proc(f: ^Witness, ack: wh.Desktop_Phase) -> bool {
	f.step += 1
	s := &f.table.slots[0]
	n, phase := f.acks_n, s.saved.phase
	slot_messages(f.table, 0, false)
	show(f.table, 0)
	return eq(f, "ack.flush.count", n+1, f.acks_n) &&
		eq(f, "ack.flush.effect", Ack_Event{0, ack, true, phase, phase}, f.acks[n]) &&
		eq(f, "ack.flush.empty", wh.Desktop_Phase.Empty, s.ack) &&
		eq(f, "ack.flush.snapshot", app.Desktop_State.Committed if ack == .Start_Ack else .Pending,
			snapshot(f.table, f.stamp)[0].outcome.state)
}

@(private = "file")
pause_child :: proc(f: ^Witness) -> bool {
	pid := f.table.slots[0].pid
	if !eq(f, "pause.owned_pid", true, pid > 1) ||
	   !eq(f, "pause.kill", posix.result.OK, posix.kill(posix.pid_t(pid), .SIGSTOP)) {return false}
	status: i32
	begin := wh.now_ms()
	for wh.now_ms() - begin < 3000 {
		got := posix.waitpid(posix.pid_t(pid), &status, {.NOHANG, .UNTRACED})
		if i32(got) == pid {
			if !posix.WIFSTOPPED(status) {f.table.slots[0].pid = 0}
			return eq(f, "pause.wait.stop", true, posix.WIFSTOPPED(status))
		}
		if got < 0 && posix.errno() != .EINTR {break}
		wh.desktop_sleep()
	}
	return eq(f, "pause.wait.stop", true, false)
}

@(private = "file")
reap :: proc(f: ^Witness, expected_status: i32, kill := false) -> bool {
	f.step += 1
	s := &f.table.slots[0]
	pid, birth := s.pid, s.record.child_birth
	if kill && !eq(f, "exit.kill", true, wh.desktop_signal(pid, true)) {return false}
	begin := wh.now_ms()
	for s.pid != 0 && !s.uncertain && wh.now_ms() - begin < 4000 {
		slot_wait(f.table, 0)
		if s.pid != 0 {wh.desktop_sleep()}
	}
	out := snapshot(f.table, f.stamp)[0]
	return eq(f, "reap.pid", i32(0), s.pid) && eq(f, "reap.snapshot.pid", i32(0), out.pid) &&
		eq(f, "reap.exact", true, out.reaped) && eq(f, "reap.orphan", false, out.orphan_exited) &&
		eq(f, "reap.wait_status", expected_status, out.wait_status) &&
		eq(f, "reap.gone", true, wh.desktop_gone(pid, birth))
}

@(private = "file")
directory :: proc(f: ^Witness, session: u64, buf: []u8) -> string {
	return fmt.bprintf(buf, "%s/run-%d", f.target.root, session)
}

@(private = "file")
terminal :: proc(f: ^Witness, session: u64) -> rh.Pinned_Terminal {
	buf: [posix.PATH_MAX]u8
	d := f.target.binding.digests
	return rh.pinned_terminal(directory(f, session, buf[:]), session, d.revision, d.instance, {f.pin.device, f.pin.inode})
}

@(private = "file")
no_dispatch :: proc(f: ^Witness) -> bool {
	buf: [posix.PATH_MAX]u8
	return eq(f, "child.start_ack_received", false, flag(f, "start-received")) &&
		eq(f, "child.mkdir", false, os.exists(directory(f, 1, buf[:]))) &&
		eq(f, "child.issue", false, flag(f, "issued"))
}

@(private = "file")
outcome :: proc(f: ^Witness, state: app.Desktop_State, blocked, reaped, orphan: bool) -> bool {
	view := snapshot(f.table, f.stamp)[0]
	return eq(f, "snapshot.outcome", state, view.outcome.state) && eq(f, "snapshot.blocked", blocked, view.blocked) &&
		eq(f, "snapshot.reaped", reaped, view.reaped) && eq(f, "snapshot.orphan", orphan, view.orphan_exited) &&
		eq(f, "snapshot.busy", false, view.busy)
}

@(private = "file")
write_image :: proc(f: ^Witness, i: int, record: wh.Desktop_Slot_Record, malformed := false) -> bool {
	path: [posix.PATH_MAX]u8
	image := record
	seal(&image)
	if malformed {image.checksum[0] ~= 1}
	raw := (cast(^[size_of(wh.Desktop_Slot_Record)]u8)&image)[:]
	return eq(f, "fault.image.write", os.Error(nil), os.write_entire_file(record_path(f, u8(i), path[:]), raw,
		{.Read_User, .Write_User}))
}

@(private = "file")
freeze_peer :: proc(f: ^Witness) -> bool {
	// Seed an already-persisted peer in physical slot 1. No peer transition
	// is simulated by this seed and no running PID is borrowed for wait.
	s := &f.table.slots[1]
	pid := wh.desktop_pid()
	b := &f.target.binding
	r := wh.Desktop_Record{
		slot = 1, child = pid, child_birth = wh.desktop_birth(pid), ticket = 99, generation = 1,
		binding = {mode = u8(app.Desktop_Mode.Instance_Run), app = f.table.app_pin, lifetime = s.saved.lifetime,
			store = {f.pin.device, f.pin.inode}, scope = u8(b.scope), number = 1, operation = {0 = 1}},
	}
	copy(r.binding.id[:], app.desktop_string(&b.identity))
	copy(r.binding.profile[:], app.desktop_string(&b.profile))
	if f.cut == .spawn_peer_before_generation_run {
		tail: [40]string
		digits: [24]u8
		args := local.command_tail(&f.target, .Instance_Run, {}, &tail, &digits)
		review: local.Review
		if !eq(f, "peer.preview", "", local.preview(f.target, .Instance_Run, {}, args, &review)) {return false}
		ad := app.Desktop_Admission{key = f.key, ticket = r.ticket, choice = review.choice, args = args}
		binding, _, valid := binding_of(&ad, f.home, {deadline_ms = f.duration})
		if !eq(f, "peer.binding.valid", true, valid) {return false}
		binding.lifetime = s.saved.lifetime
		r.binding = binding
	}
	s.record = r
	for phase in ([3]wh.Desktop_Slot_Phase{.Intent, .Prepared, .Confirmed}) {
		n, prior := f.events_n, s.saved.phase
		if !eq(f, "peer.persist", true, slot_write(f.table, 1, wh.desktop_slot_record(r, phase))) ||
		   !check_sync(f, n, 1, phase, prior) || !check_disk(f, 1, phase, 1) {return false}
	}
	if f.cut == .peer_ack_run {s.ack = .Start_Ack}
	return true
}

@(private = "file")
blocked_peer_cut :: proc(f: ^Witness) -> bool {
	j := f.table
	peer := &j.slots[1]
	durable := peer.saved
	// Recovery opens its own description and must find this exact lifetime held.
	fd, _ := wh.desktop_slot_open(j.dir, 1, false)
	if !eq(f, "peer.lifetime.open", true, fd >= 0) {return false}
	defer eq(f, "peer.lifetime.close", posix.result.OK, posix.close(posix.FD(fd)))
	name: [40]u8
	pin, pinned := wh.desktop_file_at(j.dir, wh.desktop_slot_name(1, "lock", &name), fd)
	if !eq(f, "peer.lifetime.pinned", true, pinned) || !eq(f, "peer.lifetime.pin", durable.lifetime, pin) ||
	   !eq(f, "peer.lifetime.acquire", true, wh.desktop_lock(fd)) {return false}
	probe, _ := wh.desktop_slot_open(j.dir, 1, false)
	if !eq(f, "peer.lifetime.probe_open", true, probe >= 0) {return false}
	contended := wh.desktop_lock_held(probe)
	closed := posix.close(posix.FD(probe))
	if !eq(f, "peer.lifetime.probe_close", posix.result.OK, closed) ||
	   !eq(f, "peer.lifetime.contended", true, contended) {return false}
	writes := f.events_n
	slot_recover(j, 1, false)
	view := snapshot(j, f.stamp)[1]
	expected := Observation{outcome = {key = {stamp = f.stamp}, state = .Indeterminate},
		recovered_key = (u64(1)<<55)|5, member_generation = f.stamp.member_generation,
		mode = .Instance_Run, target = f.target.binding.identity, profile = f.target.binding.profile, blocked = true}
	if !eq(f, "peer.recovered.target_nonempty", true, view.target.n > 0) ||
	   !eq(f, "peer.recovered.view", expected, view) || !eq(f, "peer.recovered.binding", durable.binding, j.visible_binding[1]) ||
	   !eq(f, "peer.recovered.no_failure", false, peer.failed) || !eq(f, "peer.recovered.no_write", writes, f.events_n) ||
	   !check_disk(f, 1, .Confirmed, 1) || !enqueue(f, 1, .Instance_Concurrent, 1) {return false}
	ad := &j.pending[0].admission
	binding, _, valid := binding_of(ad, f.home, {deadline_ms = f.duration})
	if !eq(f, "peer.candidate.valid", true, valid) ||
	   !eq(f, "peer.candidate.same_target", true, same_target(binding, durable.binding)) ||
	   !spawn_turn(f, 0, .Instance_Concurrent, .Busy, max(u64)) {return false}
	after := snapshot(j, f.stamp)
	return eq(f, "peer.rejection.busy", false, after[0].busy) &&
		eq(f, "peer.after.view", expected, after[1]) &&
		eq(f, "peer.after.binding", durable.binding, j.visible_binding[1]) && check_disk(f, 1, .Confirmed, 1) &&
		check_store(f, 1, 0)
}

@(private = "file")
admission_cut :: proc(f: ^Witness) -> bool {
	if f.cut == .full_run {
		for i in 0 ..< wh.DESKTOP_SLOTS {
			if !enqueue(f, u64(i+1), .Instance_Concurrent, 1) {return false}
		}
		return enqueue(f, 4, .Instance_Concurrent, 1, .Busy) &&
			eq(f, "full.spawn_count", 0, f.verifies) && check_store(f, 1, 0)
	}
	if f.cut == .untargeted_block_run {
		slot_block(f.table, 1)
		return enqueue(f, 1, .Instance_Concurrent, 1, .Indeterminate) &&
			eq(f, "untargeted.spawn_count", 0, f.verifies) && check_store(f, 1, 0)
	}
	generation: u64
	if f.cut == .generation_run || f.cut == .spawn_peer_before_generation_run {
		generation = max(u64)
		disk := f.table.slots[0].saved
		disk.generation = generation
		if !write_image(f, 0, disk) {return false}
		slot_recover(f.table, 0, false)
		if !check_disk(f, 0, .Idle, generation) {return false}
	}
	if f.cut != .generation_run && !freeze_peer(f) {return false}
	if f.cut == .spawn_peer_before_generation_run {return blocked_peer_cut(f)}
	mode := app.Desktop_Mode.Instance_Concurrent
	if f.cut == .generation_run || f.cut == .spawn_peer_mode_run {mode = .Instance_Run}
	expect := app.Desktop_State.Indeterminate if f.cut == .generation_run else .Busy
	return enqueue(f, 1, mode, 1) && spawn_turn(f, 0, mode, expect, generation) && check_store(f, 1, 0)
}

@(private = "file")
child_result :: proc(f: ^Witness, result: string) -> bool {
	path: [posix.PATH_MAX]u8
	raw, err := os.read_entire_file(fmt.bprintf(path[:], "%s/result", f.home), context.allocator)
	defer delete(raw)
	return eq(f, "child.result.read", os.Error(nil), err) && eq(f, "child.result", result, string(raw))
}

@(private = "file")
mark_stop :: proc(f: ^Witness) -> bool {
	f.step += 1
	wrong := f.key
	wrong.target += 1
	return eq(f, "stop.wrong_key", app.Desktop_Outcome{key = wrong, state = .Stale}, stop(f.table, 1, wrong)) &&
		eq(f, "stop.wrong_ticket", app.Desktop_Outcome{key = f.key, state = .Stale}, stop(f.table, 2, f.key)) &&
		eq(f, "stop.exact", app.Desktop_State.Requested, stop(f.table, 1, f.key).state)
}

@(private = "file")
orphan_cut :: proc(f: ^Witness, phase: wh.Desktop_Slot_Phase) -> bool {
	f.step += 1
	j := f.table
	s := &j.slots[0]
	pid, birth := s.pid, s.record.child_birth
	if !eq(f, "exit.kill", true, wh.desktop_signal(pid, true)) {return false}
	begin := wh.now_ms()
	wait: i32
	state := wh.Desktop_Wait.Running
	for state == .Running && wh.now_ms() - begin < 3000 {
		state, wait = wh.desktop_wait(pid)
		if state == .Running {wh.desktop_sleep()}
	}
	if !eq(f, "external.wait", wh.Desktop_Wait.Exited, state) ||
	   !eq(f, "external.signal", i32(posix.Signal.SIGKILL), wait) ||
	   !eq(f, "external.birth_gone", true, wh.desktop_gone(pid, birth)) {return false}
	if f.cut == .uncertain_run {
		slot_wait(j, 0)
		timer_observe(f, "lost-wait", pid, birth)
		if !eq(f, "wait.uncertain", true, s.uncertain) ||
		   !outcome(f, .Indeterminate, true, false, false) ||
		   !eq(f, "wait.stop_started", true, s.stop_at > 0) {return false}
		for wh.now_ms() - s.stop_at < STOP_KILL_MS {wh.desktop_sleep()}
		slot_turn(j, 0)
		timer_observe(f, "lost-wait-after-kill-threshold", pid, birth)
		return eq(f, "wait.no_TERM", false, s.term_sent) && eq(f, "wait.no_KILL", false, s.kill_sent) &&
			check_disk(f, 0, phase, 1) && check_store(f, 2, 1) && no_dispatch(f)
	}
	if !eq(f, "orphan.channel.close", true, wh.desktop_channel_close(&s.channel)) {return false}
	// A replacement service starts with only disk and lock evidence. The
	// supervisor's external reap never supplies the service with wait status.
	r := s.record
	s^ = {channel = {fd = -1}, record = r}
	j.visible[0] = {}
	if f.cut == .wrong_birth_run || f.cut == .wrong_pin_run {
		want := wh.desktop_slot_record(r, phase)
		if f.cut == .wrong_birth_run {want.binding.birth_revision[0] ~= 1}
		if f.cut == .wrong_pin_run {want.binding.store.inode ~= 1}
		if !write_image(f, 0, want) {return false}
		s.record.binding = want.binding
	} else if f.cut == .damaged_run {
		buf, leaf: [posix.PATH_MAX]u8
		if !eq(f, "damaged.mkdir", os.Error(nil), os.make_directory(directory(f, 1, buf[:]), {.Read_User, .Write_User, .Execute_User})) ||
		   !eq(f, "damaged.journal_dir", os.Error(nil), os.make_directory(
			fmt.bprintf(leaf[:], "%s/0000000000000001", directory(f, 1, buf[:])),
			{.Read_User, .Write_User, .Execute_User})) ||
		   !eq(f, "damaged.journal_file", os.Error(nil), os.write_entire_file(
			fmt.bprintf(leaf[:], "%s/0000000000000001/journal", directory(f, 1, buf[:])),
			"damaged", {.Read_User, .Write_User})) {return false}
	}
	if f.cut == .busy_lifetime_run {
		fd, _ := wh.desktop_slot_open(j.dir, 0, false)
		if !eq(f, "lifetime.open", true, fd >= 0) {return false}
		can_retry := false
		{
			defer {can_retry = eq(f, "lifetime.release", posix.result.OK, posix.close(posix.FD(fd))) && can_retry}
			if !eq(f, "lifetime.acquired", true, wh.desktop_lock(fd)) {return false}
			slot_recover(j, 0, false)
			can_retry = outcome(f, .Indeterminate, true, false, false) && check_disk(f, 0, phase, 1) && check_store(f, 2, 1)
		}
		if !can_retry {return false}
	}
	n := f.events_n
	slot_recover(j, 0, false)
	if !eq(f, "orphan.recovered_key", (u64(1)<<55)|4, snapshot(j, f.stamp)[0].recovered_key) {return false}
	if f.cut == .wrong_birth_run || f.cut == .wrong_pin_run || f.cut == .damaged_run {
		return outcome(f, .Indeterminate, true, false, true) && check_disk(f, 0, phase, 1) &&
			check_store(f, 2, 1)
	}
	return outcome(f, .Refused, false, false, true) && check_sync(f, n, 0, .Idle, phase) &&
		check_disk(f, 0, .Idle, 1) && check_store(f, 1 if phase == .Intent else 2, 0) && no_dispatch(f)
}

@(private = "file")
store_digest :: proc(f: ^Witness) -> ([32]u8, bool) {
	path: [posix.PATH_MAX]u8
	raw, err := os.read_entire_file(fmt.bprintf(path[:], "%s/instances.img", f.target.root), context.allocator)
	defer delete(raw)
	if !eq(f, "store.bytes.read", os.Error(nil), err) {return {}, false}
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, raw)
	digest: [32]u8
	sha2.final(&h, digest[:])
	return digest, true
}

@(private = "file")
completed :: proc(f: ^Witness, baseline, reservation: [32]u8) -> bool {
	buf: [posix.PATH_MAX]u8
	if !flush_ack(f, .Start_Ack) || !wait_flag(f, "start-received") ||
	   !eq(f, "start_ack.mkdir", false, os.exists(directory(f, 1, buf[:]))) ||
	   !check_store(f, 2, 1) || !release(f, "start-received") || !wait_flag(f, "before-start") ||
	   !eq(f, "mkdir.exists", true, os.exists(directory(f, 1, buf[:]))) || !check_store(f, 2, 1) ||
	   !release(f, "before-start") || !wait_flag(f, "issued") || !check_store(f, 2, 1, .Running) {return false}
	started := store_digest(f) or_return
	if !eq(f, "store.start.bytes_changed", true, started != reservation && started != baseline) ||
	   !eq(f, "issue.before_terminal", rh.Pinned_End.Unstarted, terminal(f, 1).end) ||
	   !release(f, "issued") || !wait_flag(f, "before-settle") || !check_store(f, 2, 1, .Running) {return false}
	winner := terminal(f, 1)
	if !eq(f, "terminal.winner", rh.Pinned_End.Completed, winner.end) ||
	   !eq(f, "terminal.chain", true, winner.chain != {}) ||
	   !mark_stop(f) || !release(f, "before-settle") || !reap(f, 0) || !child_result(f, "true/Completed/1/") {return false}
	settled := store_digest(f) or_return
	return eq(f, "store.settle.bytes_changed", true, settled != started) &&
		eq(f, "terminal.winner_retained", winner, terminal(f, 1)) &&
		outcome(f, .Completed, false, true, false) && check_store(f, 2, 1, .Completed) &&
		check_disk(f, 0, .Idle, 1) &&
		eq(f, "terminal.run_reference", app.Run_Reference(app.Instance_Run{binding = f.target.binding, session = 1}),
			snapshot(f.table, f.stamp)[0].outcome.run)
}

@(private = "file")
reload_cut :: proc(f: ^Witness) -> bool {
	if !freeze_peer(f) || !arm(f, "before-reload") || !arm(f, "reload-admitted") || !enqueue(f, 1, .Instance_Reload, 0, reload = true) ||
	   !spawn_turn(f, 0, .Instance_Reload, .Pending) || !flush_intent(f) || !release(f, "before-reload") ||
	   !wait_flag(f, "reload-admitted") ||
	   !check_store(f, 1, 0, selection = f.replacement) || !frame_ready(f, 0) {return false}
	n := f.events_n
	slot_messages(f.table, 0, false)
	if !check_sync(f, n, 0, .Acknowledged, .Intent) || !check_disk(f, 0, .Acknowledged, 1) ||
	   !eq(f, "reload.no_barrier_ack", 0, f.acks_n) ||
	   !eq(f, "reload.committed", app.Desktop_State.Committed, f.table.slots[0].last.outcome.state) ||
	   !release(f, "reload-admitted") || !reap(f, 0) {return false}
	return outcome(f, .Completed, false, true, false) && check_disk(f, 0, .Idle, 1) &&
		check_store(f, 1, 0, selection = f.replacement) && no_dispatch(f)
}

@(private = "file")
run_barriers :: proc(f: ^Witness) -> bool {
	s := &f.table.slots[0]
	mode := app.Desktop_Mode.Instance_Run
	if f.cut == .prepared_loss_run {
		if !freeze_peer(f) {return false}
		mode = .Instance_Concurrent
	}
	if f.cut == .round_trip_run {
		for gate in ([4]string{"start-received", "before-start", "issued", "before-settle"}) {
			if !arm(f, gate) {return false}
		}
	}
	if !arm(f, "before-prepare") || !arm(f, "reserved") {return false}
	base := store_digest(f) or_return
	if !enqueue(f, 1, mode, 1) || !spawn_turn(f, 0, mode, .Pending) ||
	   !eq(f, "spawn.no_ack", 0, f.acks_n) {return false}
	if f.cut == .intent_only_run {return orphan_cut(f, .Intent)}
	if f.cut == .broken_prepare_run {f.break_write = .Prepared}
	// Prepare is called inside visit_reserve while it owns the store writer.
	// Compare the persisted image at this cut without opening a transaction.
	if !check_store(f, 1, 0) || !flush_intent(f) || !release(f, "before-prepare") || !receive_barrier(f, .Prepared) {return false}
	prepared := store_digest(f) or_return
	if !eq(f, "prepared.store_bytes", base, prepared) || !no_dispatch(f) {return false}
	if f.cut == .broken_prepare_run {
		return reap(f, 256) && child_result(f, "false/Starting/0/AdmissionInterrupted") &&
			outcome(f, .Indeterminate, true, true, false)
	}
	if f.cut == .prepared_loss_run || f.cut == .prepared_rename_cut_run {
		if !pause_child(f) {return false}
		if f.cut == .prepared_loss_run && !flush_ack(f, .Prepared_Ack) {return false}
		if !reap(f, i32(posix.Signal.SIGKILL), kill = true) ||
		   !outcome(f, .Indeterminate, true, true, false) || !check_disk(f, 0, .Prepared, 1) ||
		   !eq(f, "child.prepared_ack_received", false, flag(f, "prepared-received")) ||
		   !check_store(f, 1, 0) || !no_dispatch(f) {return false}
		if f.cut == .prepared_loss_run {
			// An independent writer may complete session 1 but still cannot
			// resolve the lost authority acknowledgement for this slot.
			peer := host.run_fresh(local.target_of(&f.target), Identity, f.target.binding.revision, nil, nil, nil, {})
			winner := terminal(f, 1)
			snapshot_before := snapshot(f.table, f.stamp)[0]
			image := store_digest(f) or_return
			slot_recover(f.table, 0, false)
			image_after := store_digest(f) or_return
			return eq(f, "prepared_loss.peer_owned", true, peer.owned) &&
				eq(f, "prepared_loss.peer_completed", x.Phase.Completed, peer.record.phase) &&
				eq(f, "prepared_loss.retained_slot", snapshot_before, snapshot(f.table, f.stamp)[0]) &&
				eq(f, "prepared_loss.peer_bytes", image, image_after) &&
				eq(f, "prepared_loss.peer_terminal", winner, terminal(f, 1)) &&
				check_disk(f, 0, .Prepared, 1) && check_store(f, 2, 1, .Completed)
		}
		return true
	}
		if !flush_ack(f, .Prepared_Ack) || !wait_flag(f, "prepared-received") ||
	   !wait_flag(f, "reserved") || !check_store(f, 2, 1) {return false}
	reservation := store_digest(f) or_return
	if !eq(f, "reserve.store_bytes_changed", true, reservation != base) || !no_dispatch(f) || !release(f, "reserved") {return false}
	stopping := f.cut == .stopped_buffer_run
	if stopping && (!frame_ready(f, 0) || !mark_stop(f)) {return false}
	if f.cut == .broken_reserved_run {
		f.break_write = .Confirmed
		if !eq(f, "directory_fault.pipe", posix.result.OK, posix.pipe(&f.pipe)) {return false}
	}
	defer if f.cut == .broken_reserved_run {
		for fd in f.pipe {_ = eq(f, "directory_fault.pipe.close", posix.result.OK, posix.close(fd))}
	}
	if !receive_barrier(f, .Confirmed, stopping) {return false}
	confirmed := store_digest(f) or_return
	if !eq(f, "confirmed.store_bytes", reservation, confirmed) {return false}
	#partial switch f.cut {
	case .round_trip_run: return completed(f, base, reservation)
	case .busy_lifetime_run, .wrong_pin_run, .wrong_birth_run, .damaged_run, .uncertain_run:
		return orphan_cut(f, .Confirmed)
	case .broken_reserved_run:
		return reap(f, 256) && child_result(f, "true/Starting/1/Indeterminate") &&
			outcome(f, .Indeterminate, true, true, false) && check_store(f, 2, 1) && no_dispatch(f)
	case .stopped_buffer_run:
		return reap(f, 256) && child_result(f, "true/Starting/1/Indeterminate") &&
			outcome(f, .Refused, false, true, false) && check_store(f, 2, 0) && no_dispatch(f)
	}
	if !pause_child(f) {return false}
	if f.cut == .stale_receipt_run {s.channel.outgoing.record.ticket += 1}
	if f.cut == .expiry_run || f.cut == .owner_loss_run || f.cut == .stale_receipt_run {
		if !flush_ack(f, .Start_Ack) {return false}
		if f.cut == .owner_loss_run {
			as.desktop_owner_attached(f.owner, false)
			begin := wh.now_ms()
			for as.desktop_child_owner_live(f.home, f.stamp, f.resources.incarnation) && wh.now_ms() - begin < 3000 {
				wh.desktop_sleep()
			}
			if !eq(f, "ready.retired", false, as.desktop_child_owner_live(f.home, f.stamp, f.resources.incarnation)) {return false}
		}
		if f.cut == .expiry_run {
			// Keep the child suspended until its original wire deadline.
			for wh.now_ms() < s.record.deadline {wh.desktop_sleep()}
		}
		if !eq(f, "child.resume", posix.result.OK, posix.kill(posix.pid_t(s.pid), .SIGCONT)) ||
		   !reap(f, 256) || !child_result(f, "true/Starting/1/Indeterminate") {return false}
	} else {
		if f.cut == .start_loss_run && !flush_ack(f, .Start_Ack) {return false}
		if !reap(f, i32(posix.Signal.SIGKILL), kill = true) {return false}
	}
	if !outcome(f, .Refused, false, true, false) || !check_disk(f, 0, .Idle, 1) ||
	   !check_store(f, 2, 0) || !no_dispatch(f) {return false}
	after := store_digest(f) or_return
	if !eq(f, "store.abandon.bytes_changed", true, after != reservation) {return false}
	if f.cut == .start_loss_run {return reuse_after_loss(f)}
	return true
}

@(private = "file")
competing_cut :: proc(f: ^Witness) -> bool {
	// Production holds its writer from the frozen-next check through Prepare
	// and publication. The competitor must win before this transaction starts.
	if !freeze_peer(f) || !arm(f, "before-reserve") ||
	   !enqueue(f, 1, .Instance_Concurrent, 1) ||
	   !spawn_turn(f, 0, .Instance_Concurrent, .Pending) || !flush_intent(f) ||
	   !wait_flag(f, "before-reserve") || !check_store(f, 1, 0) {return false}
	win := host.run_fresh(local.target_of(&f.target), Identity, f.target.binding.revision, nil, nil, nil, {})
	if !eq(f, "competitor.result", host.Result{owned = true, record = {
		session = 1, revision = f.target.binding.revision, phase = .Completed,
		selected = {f.target.binding.digests.revision, f.target.binding.digests.instance}}}, win) {return false}
	winner := terminal(f, 1)
	image := store_digest(f) or_return
	if !eq(f, "competitor.winner", rh.Pinned_End.Completed, winner.end) ||
	   !release(f, "before-reserve") || !reap(f, 256) || !child_result(f, "false/Starting/0/Stale") {return false}
	after := store_digest(f) or_return
	return eq(f, "competitor.no_prepare_ack", 0, f.acks_n) &&
		eq(f, "competitor.no_dispatch", false, flag(f, "issued")) &&
		eq(f, "competitor.image_retained", image, after) &&
		eq(f, "competitor.terminal_retained", winner, terminal(f, 1)) &&
		outcome(f, .Refused, false, true, false) && check_disk(f, 0, .Idle, 1) && check_store(f, 2, 1, .Completed)
}

@(private = "file")
timer_peek :: proc(pid: i32, until: u64 = 0) -> (wh.Desktop_Wait, posix.siginfo_t, posix.Errno) {
	// WNOWAIT leaves the only reap to the production slot wait.
	for {
		info: posix.siginfo_t
		if posix.waitid(.P_PID, posix.id_t(pid), &info, {.EXITED, .NOHANG, .NOWAIT}) == 0 {
			return (.Running if info.si_pid == 0 else .Exited), info, .NONE
		}
		err := posix.errno()
		if err != .EINTR || (until != 0 && wh.now_ms() >= until) {return .Uncertain, {}, err}
	}
}

@(private = "file")
timer_observe :: proc(f: ^Witness, cut: string, pid: i32, birth: u64) -> (wh.Desktop_Wait, posix.siginfo_t) {
	s := &f.table.slots[0]
	state, info, err := timer_peek(pid)
	elapsed := wh.now_ms() - s.stop_at if s.stop_at > 0 else 0
	fmt.printfln("deskproof jobs wait case=%v step=%d cut=%s pid=%d birth=%d slot_pid=%d elapsed_ms=%d wait=%v wait_pid=%d wait_code=%v wait_status=%d errno=%v term=%v kill=%v reaped=%v reap_status=%d uncertain=%v",
		f.cut, f.step, cut, pid, birth, s.pid, elapsed, state, info.si_pid, info.si_code.chld, info.si_status,
		err, s.term_sent, s.kill_sent, s.last.reaped, s.last.wait_status, s.uncertain)
	return state, info
}

@(private = "file")
timer_poll :: proc(f: ^Witness, cut: string, min_ms, max_ms: u64, term, kill_signal: bool) -> bool {
	f.step += 1
	s := &f.table.slots[0]
	pid, birth := s.record.child, s.record.child_birth
	for wh.now_ms() - s.stop_at < min_ms {wh.desktop_sleep()}
	state, _ := timer_observe(f, cut, pid, birth)
	if !eq(f, "timer.before_poll.wait", wh.Desktop_Wait.Running, state) ||
	   !eq(f, "timer.before_poll.pid", pid, s.pid) ||
	   !eq(f, "timer.before_poll.birth", birth, wh.desktop_birth(pid)) {return false}
	begin := wh.now_ms() - s.stop_at
	if !testing.expectf(f.t, begin >= min_ms && begin < max_ms,
		"timer cut %s missed before poll: elapsed_ms=%d required_ms=[%d,%d)", cut, begin, min_ms, max_ms) {return false}
	slot_wait(f.table, 0)
	end := wh.now_ms() - s.stop_at
	fmt.printfln("deskproof jobs timer cut=%s sample_ms=%d..%d required_ms=[%d,%d) term=%v kill=%v reaped=%v uncertain=%v",
		cut, begin, end, min_ms, max_ms, s.term_sent, s.kill_sent, s.last.reaped, s.uncertain)
	return eq(f, "timer.cut.after_ms_in_window", true, end >= begin && end < max_ms) &&
		eq(f, "timer.poll.term", term, s.term_sent) && eq(f, "timer.poll.kill", kill_signal, s.kill_sent) &&
		eq(f, "timer.poll.reaped", false, s.last.reaped) && eq(f, "timer.poll.uncertain", false, s.uncertain)
}

@(private = "file")
timer_cut :: proc(f: ^Witness, ignore_term: bool) -> bool {
	mode := "timer-ignore-term" if ignore_term else "timer-default-term"
	if !arm(f, mode) || !enqueue(f, 1, .Instance_Run, 1) || !spawn_turn(f, 0, .Instance_Run, .Pending) ||
	   !flush_intent(f) {return false}
	s := &f.table.slots[0]
	pid, birth := s.pid, s.record.child_birth
	ready := wait_flag(f, "timer-ready")
	state, _ := timer_observe(f, mode, pid, birth)
	if !ready || !eq(f, "timer.ready.wait", wh.Desktop_Wait.Running, state) || !mark_stop(f) {return false}
	slot_turn(f.table, 0)
	if !eq(f, "timer.stop_at", true, s.stop_at > 0) || !eq(f, "timer.socket_closed", i32(-1), s.channel.fd) {return false}
	// Bracket the clock read inside slot_wait. A scheduling overrun fails the
	// witness instead of allowing a late poll to stand for the earlier cut.
	window :: 50
	if !timer_poll(f, "initial", 0, window, false, false) ||
	   !timer_poll(f, "before-term", STOP_TERM_MS-window, STOP_TERM_MS, false, false) ||
	   !timer_poll(f, "term", STOP_TERM_MS, STOP_TERM_MS+window, true, false) {return false}
	signal := posix.Signal.SIGTERM
	exit_limit := STOP_KILL_MS
	if ignore_term {
		if !timer_poll(f, "before-kill", STOP_KILL_MS-window, STOP_KILL_MS, true, false) ||
		   !timer_poll(f, "kill", STOP_KILL_MS, STOP_KILL_MS+window, true, true) {return false}
		signal = .SIGKILL
		exit_limit = STOP_KILL_MS + 2000
	}
	for wh.now_ms() - s.stop_at < exit_limit {
		state, _, _ = timer_peek(pid)
		if state != .Running {break}
		wh.desktop_sleep()
	}
	info: posix.siginfo_t
	state, info = timer_observe(f, "before-reap", pid, birth)
	if !eq(f, "timer.exit.within_window", true, wh.now_ms() - s.stop_at < exit_limit) ||
	   !eq(f, "timer.exit.wait", wh.Desktop_Wait.Exited, state) || !eq(f, "timer.exit.pid", pid, i32(info.si_pid)) ||
	   !eq(f, "timer.exit.code", posix.CLD_Code.KILLED, info.si_code.chld) ||
	   !eq(f, "timer.exit.signal", i32(signal), info.si_status) || !reap(f, i32(signal)) {return false}
	timer_observe(f, "after-reap", pid, birth)
	return eq(f, "timer.final.term", true, s.term_sent) && eq(f, "timer.final.kill", ignore_term, s.kill_sent) &&
		eq(f, "timer.final.uncertain", false, s.uncertain) && outcome(f, .Refused, false, true, false) &&
		check_disk(f, 0, .Idle, 1) && check_store(f, 1, 0) && no_dispatch(f)
}

@(private = "file")
socket_send :: proc(f: ^Witness, ch: ^wh.Desktop_Channel, frame: wh.Desktop_Frame) -> bool {
	return eq(f, "socket.queue", true, wh.desktop_queue(ch, frame)) &&
		eq(f, "socket.flush", wh.Desktop_IO.Ready, wh.desktop_flush(ch))
}

@(private = "file")
wire_seed :: proc(f: ^Witness, mode: app.Desktop_Mode, generation: u64 = 1) -> bool {
	s := &f.table.slots[0]
	r := wh.Desktop_Record{
		magic = wh.DESKTOP_MAGIC, version = wh.DESKTOP_WIRE_VERSION, parent = wh.desktop_pid(),
		child = wh.desktop_pid(), child_birth = wh.desktop_birth(wh.desktop_pid()), generation = generation,
		ticket = 1, deadline = wh.now_ms() + 10000,
		binding = {app = f.table.app_pin, store = {f.pin.device, f.pin.inode}, lifetime = s.saved.lifetime,
			mode = u8(mode), number = 1, operation = {0 = 1}, member_generation = f.stamp.member_generation},
	}
	r.parent_birth = r.child_birth
	copy(r.binding.id[:], Identity)
	copy(r.binding.profile[:], app.desktop_string(&f.target.binding.profile))
	s.record, s.key = r, f.key
	s.last = {mode = mode, ticket = 1, target = f.target.binding.identity, profile = f.target.binding.profile,
		outcome = {key = f.key, state = .Pending}, busy = true}
	if generation != 1 {
		if !write_image(f, 0, wh.desktop_slot_record(r, .Intent)) {return false}
		s.last = {}
		slot_recover(f.table, 0, false)
		return true
	}
	return eq(f, "wire.intent.write", true, slot_write(f.table, 0, wh.desktop_slot_record(r, .Intent)))
}

@(private = "file")
catalog_cut :: proc(f: ^Witness) -> bool {
	if !wire_seed(f, .Catalog_Run) {return false}
	s := &f.table.slots[0]
	fds, present := wh.desktop_socket_pair()
	if !eq(f, "catalog.socket", true, present) {return false}
	s.channel.fd = fds[0]
	peer := wh.Desktop_Channel{fd = fds[1]}
	defer eq(f, "catalog.close", true, wh.desktop_channel_close(&peer))
	n := f.events_n
	if !socket_send(f, &peer, {s.record, .Admitted}) {return false}
	slot_messages(f.table, 0, false)
	if !eq(f, "catalog.committed", app.Desktop_State.Committed, s.last.outcome.state) ||
	   !eq(f, "catalog.no_ack", 0, f.acks_n) ||
	   !check_sync(f, n, 0, .Acknowledged, .Intent) || !check_disk(f, 0, .Acknowledged, 1) ||
	   !socket_send(f, &peer, {s.record, .Finished}) {return false}
	slot_messages(f.table, 0, false)
	if !eq(f, "catalog.finished", true, s.finished) {return false}
	// A second notice cannot replace the terminal winner. A missing catalog
	// receipt cannot reconcile the acknowledged slot.
	if !socket_send(f, &peer, {s.record, .Refused}) {return false}
	slot_messages(f.table, 0, false)
	_, retired := recover_record(f.home, &s.saved, s.refused)
	return eq(f, "catalog.late_notice", false, s.refused) && eq(f, "catalog.no_receipt", false, retired) &&
		eq(f, "catalog.no_ack", 0, f.acks_n) && check_disk(f, 0, .Acknowledged, 1) && check_store(f, 1, 0)
}

@(private = "file")
workerhost_cut :: proc(f: ^Witness) -> bool {
	s := &f.table.slots[0]
	if !wire_seed(f, .Instance_Run) {return false}
	intent := s.saved
	_, skipped := wh.desktop_slot_write(f.table.dir, intent, wh.desktop_slot_record(s.record, .Confirmed))
	different := s.record
	different.ticket += 1
	_, stale := wh.desktop_slot_write(f.table.dir, intent, wh.desktop_slot_record(different, .Prepared))
	if !eq(f, "predecessor.skipped", false, skipped) || !eq(f, "predecessor.substituted", false, stale) ||
	   !check_disk(f, 0, .Intent, 1) {return false}
	fds, present := wh.desktop_socket_pair()
	if !eq(f, "wire.socket", true, present) {return false}
	peer := wh.Desktop_Channel{fd = fds[1]}
	defer eq(f, "wire.close", true, wh.desktop_channel_close(&peer))
	s.channel.fd = fds[0]
	frame := wh.Desktop_Frame{different, .Prepare}
	raw := (cast(^[size_of(wh.Desktop_Frame)]u8)&frame)[:]
	if !eq(f, "wire.short.write", 1, posix.write(posix.FD(peer.fd), raw_data(raw), 1)) {return false}
	slot_messages(f.table, 0, false)
	if !eq(f, "wire.short.read", 1, s.channel.read_at) || !check_disk(f, 0, .Intent, 1) ||
	   !eq(f, "wire.rest.write", len(raw)-1, posix.write(posix.FD(peer.fd), raw_data(raw[1:]), uint(len(raw)-1))) {return false}
	slot_messages(f.table, 0, false)
	if !eq(f, "wire.stale.close", i32(-1), s.channel.fd) || !eq(f, "wire.stale.ack", 0, f.acks_n) ||
	   !check_disk(f, 0, .Intent, 1) {return false}
	cutoff :: u64(1)<<53
	for generation in ([2]u64{cutoff-1, cutoff}) {
		f.step += 1
		s.last = {}
		if !wire_seed(f, .Instance_Run, generation) {return false}
		want := (u64(1)<<55)|(generation<<2) if generation < cutoff else 0
		if !eq(f, "display.recovered_key", want, snapshot(f.table, f.stamp)[0].recovered_key) ||
		   !outcome(f, .Indeterminate, true, false, false) {return false}
	}
	if !write_image(f, 0, s.saved, malformed = true) {return false}
	slot_recover(f.table, 0, false)
	_, got := wh.desktop_slot_read(f.table.dir, 0)
	if !lifetime_substitution(f) {return false}
	return eq(f, "wire.damaged_checksum", wh.Desktop_Slot_Read.Damaged, got) &&
		eq(f, "wire.damaged_quarantine", true, s.failed) && check_store(f, 1, 0)
}

@(private = "file")
run_cut :: proc(t: ^testing.T, cut: Cut, timer_ignore_term := true) -> bool {
	arena: virtual.Arena
	f := Witness{t = t, cut = cut}
	if !eq(&f, "workspace.arena", true, virtual.arena_init_growing(&arena) == nil) {return false}
	defer virtual.arena_destroy(&arena)
	context.temp_allocator = virtual.arena_allocator(&arena)
	defer cleanup(&f)
	if !initialize(&f) {return false}
	#partial switch cut {
	case .serial_run: return serial_cut(&f)
	case .offer_run: return offer_cut(&f)
	case .full_run, .untargeted_block_run, .generation_run, .peer_ack_run,
		.spawn_peer_mode_run, .spawn_peer_before_generation_run: return admission_cut(&f)
	case .workerhost: return workerhost_cut(&f)
	case .catalog_run: return catalog_cut(&f)
	case .timer: return timer_cut(&f, timer_ignore_term)
	case .duration: return duration_cut(&f)
	case .reload_run: return reload_cut(&f)
	case .competing_reserve_run: return competing_cut(&f)
	case:
		return run_barriers(&f)
	}
}

@(test)
deskproof_private_desktopjobs_handoff :: proc(t: ^testing.T) {
	for cut in Cut.round_trip_run ..= .workerhost {
		ok := run_cut(t, cut)
		if cut == .timer {ok = run_cut(t, cut, timer_ignore_term = false) && ok}
		ok = physical_cases(t, cut) && ok
		if ok {fmt.printfln("deskproof desktopjobs %v", cut)}
	}
}

@(private = "file")
reuse_after_loss :: proc(f: ^Witness) -> bool {
	for name in ([4]string{"before-reserve", "before-prepare", "prepared-received", "reserved"}) {
		buf: [posix.PATH_MAX]u8
		if !eq(f, name, os.Error(nil), os.remove(fmt.bprintf(buf[:], "%s/%s", f.home, name))) {return false}
	}
	if !arm(f, "before-prepare") || !arm(f, "reserved") ||
	   !enqueue(f, 2, .Instance_Run, 2) || !spawn_turn(f, 0, .Instance_Run, .Pending, 2) ||
	   !flush_intent(f) || !release(f, "before-prepare") || !receive_barrier(f, .Prepared) || !flush_ack(f, .Prepared_Ack) ||
	   !wait_flag(f, "reserved") || !check_store(f, 3, 1) || !release(f, "reserved") || !receive_barrier(f, .Confirmed) ||
	   !flush_ack(f, .Start_Ack) || !reap(f, 0) {return false}
	buf: [posix.PATH_MAX]u8
	return eq(f, "reuse.old_directory", false, os.exists(directory(f, 1, buf[:]))) &&
		eq(f, "reuse.new_terminal", rh.Pinned_End.Completed, terminal(f, 2).end) &&
		outcome(f, .Completed, false, true, false) && check_disk(f, 0, .Idle, 2) && check_store(f, 3, 1, .Completed)
}

@(private = "file")
offer_cut :: proc(f: ^Witness) -> bool {
	view := Offer_View{key = f.key, mode = .Instance_Run, source = "fixture", target = f.target.binding.identity}
	first, initial := offer_publish(f.table, {view, f, offer_start})
	f.step += 1
	last, replaced := offer_publish(f.table, {view, f, offer_start})
	offer_invalidate(f.table, first, f.key)
	_, stale := offer_take(f.table, first, f.key)
	taken, take := offer_take(f.table, last, f.key)
	_, repeat := offer_take(f.table, last, f.key)
	view.serial = 2
	return eq(f, "offer.first", true, initial && first == 1) &&
		eq(f, "offer.replacement", true, replaced && last == 2) &&
		eq(f, "offer.take_stale", false, stale) && eq(f, "offer.take_exact", true, take) &&
		eq(f, "offer.take_duplicate", false, repeat) && eq(f, "offer.view", view, taken.view) &&
		eq(f, "offer.start_count", 0, f.starts) && enqueue(f, 2, .Instance_Run, 1) &&
		spawn_turn(f, 0, .Instance_Run, .Pending) &&
		eq(f, "offer.stop_other_ticket", app.Desktop_State.Stale, stop(f.table, 1, f.key).state) &&
		eq(f, "offer.stop_exact", app.Desktop_State.Requested, stop(f.table, 2, f.key).state)
}

@(private = "file")
duration_cut :: proc(f: ^Witness) -> bool {
	for budget, i in ([4]u64{0, 86399001, 1, 86399000}) {
		f.duration = budget
		if !enqueue(f, u64(i+1), .Instance_Run, 1) {return false}
		if i < 2 {
			if !spawn_turn(f, 0, .Instance_Run, .Refused, 0) {return false}
			continue
		}
		generation := u64(i-1)
		if !spawn_turn(f, 0, .Instance_Run, .Pending, generation) ||
		   !reap(f, i32(posix.Signal.SIGKILL), kill = true) ||
		   !check_disk(f, 0, .Idle, generation) || !check_store(f, 1, 0) {return false}
	}
	return true
}

@(private = "file")
lifetime_substitution :: proc(f: ^Witness) -> bool {
	f.step += 1
	i :: 2
	j := f.table
	original := j.slots[i].saved
	path, moved: [posix.PATH_MAX]u8
	lock := fmt.bprintf(path[:], "%s/.noko/nokoapp/run/desktop-%d.lock", f.home, i)
	hidden := fmt.bprintf(moved[:], "%s/old-lifetime", f.home)
	if !eq(f, "lifetime.substitute.move", os.Error(nil), os.rename(lock, hidden)) {return false}
	fd, created := wh.desktop_slot_open(j.dir, i, true)
	if !eq(f, "lifetime.substitute.new", true, fd >= 0 && created) {return false}
	if !eq(f, "lifetime.substitute.close", posix.result.OK, posix.close(posix.FD(fd))) {return false}
	f.events_n = 0
	slot_recover(j, i, false)
	got, read := wh.desktop_slot_read(j.dir, i)
	return eq(f, "lifetime.substitute.quarantine", true, j.slots[i].failed) &&
		eq(f, "lifetime.substitute.blocked", true, snapshot(j, f.stamp)[i].blocked) &&
		eq(f, "lifetime.substitute.no_writes", 0, f.events_n) &&
		eq(f, "lifetime.substitute.read", wh.Desktop_Slot_Read.Valid, read) &&
		eq(f, "lifetime.substitute.image_retained", original, got)
}

@(private = "file")
Physical_Fault :: enum {None, Pipe, Duplicate, Wrong_Candidate, Later, Directory}

@(private = "file")
Physical_Observation :: struct {
	result_pin, completion_pin: wh.Desktop_File,
	callback: [11]u64,
}

@(private = "file")
Run_Names :: struct {
	names: [32][256]u8,
	count: int,
}

@(private = "file")
Physical_Write :: struct {
	fault: Physical_Fault,
	owner_loss, reserved: bool,
	run, store, home, candidate, backup, decoy: i32,
	ends: [2]posix.FD,
	pipe_error, file_errno, directory_errno: i32,
	flags: i32,
	names: Run_Names,
	temporary: [256]u8,
	temp_pin, intent_pin, owner_pin, directory_pin, store_pin: wh.Desktop_File,
	intent, next: wh.Desktop_Slot_Record,
	observed: Physical_Observation,
	hook_at, lost_at: u64,
	installed, restored, rejected, owner_moved, predecessor_moved: bool,
	error: string,
}

foreign import physical_libc "system:c"

@(default_calling_convention = "c")
foreign physical_libc {
	@(private, link_name = "fsync")
	physical_fsync :: proc(fd: i32) -> i32 ---
	@(private, link_name = "__error")
	physical_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	physical_flock :: proc(fd, op: i32) -> i32 ---
}

@(private = "file")
dir_names :: proc(parent: i32, out: ^Run_Names) -> bool {
	out^ = {}
	fd := posix.openat(posix.FD(parent), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	dir := posix.fdopendir(fd)
	if dir == nil {
		_ = posix.close(fd)
		return false
	}
	ok := true
	for {
		physical_errno()^ = 0
		entry := posix.readdir(dir)
		if entry == nil {ok = physical_errno()^ == 0; break}
		name := string(cstring(&entry.d_name[0]))
		if name == "." || name == ".." {continue}
		if out.count == len(out.names) || len(name) >= len(out.names[0]) {ok = false; break}
		copy(out.names[out.count][:], name)
		out.count += 1
	}
	return posix.closedir(dir) == .OK && ok
}

@(private = "file")
find_temporary :: proc(p: ^Physical_Write) -> bool {
	now: Run_Names
	if !dir_names(p.run, &now) || now.count != p.names.count + 1 {return false}
	for entry in p.names.names[:p.names.count] {
		if !has_name(&now, entry) {return false}
	}
	for &entry in now.names[:now.count] {
		if has_name(&p.names, entry) {continue}
		name := string(cstring(&entry[0]))
		if len(name) != 33 || name[:9] != ".desktop-" {return false}
		for c in name[9:] {
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
		}
		p.temporary = entry
		return true
	}
	return false
}

@(private = "file")
has_name :: proc(set: ^Run_Names, name: [256]u8) -> bool {
	for entry in set.names[:set.count] {
		if entry == name {return true}
	}
	return false
}

@(private = "file")
read_exact :: proc(dir: i32, name: cstring, output: []u8) -> (wh.Desktop_File, bool) {
	fd := posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, false}
	pin, bound := wh.desktop_file_at(dir, name, i32(fd))
	at := 0
	for bound && at < len(output) {
		n := posix.read(fd, raw_data(output[at:]), uint(len(output[at:])))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {break}
		at += int(n)
	}
	extra: u8
	end := false
	if at == len(output) {
		for {
			n := posix.read(fd, &extra, 1)
			if n < 0 && posix.errno() == .EINTR {continue}
			end = n == 0
			break
		}
	}
	after, still_bound := wh.desktop_file_at(dir, name, i32(fd))
	closed := posix.close(fd) == .OK
	return pin, bound && still_bound && pin == after && end && closed
}

@(private = "file")
check_image :: proc(dir: i32, name: cstring, expected: ^wh.Desktop_Slot_Record) -> (wh.Desktop_File, bool) {
	raw: [size_of(wh.Desktop_Slot_Record)]u8
	pin, ok := read_exact(dir, name, raw[:])
	return pin, ok && bytes.equal(raw[:], (cast(^[size_of(wh.Desktop_Slot_Record)]u8)expected)[:])
}

@(private = "file")
named_absent :: proc(dir: i32, name: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

@(private = "file")
finished_report :: proc(p: ^Physical_Write, r: ^wh.Desktop_Record) -> (Physical_Observation, bool) {
	report := "true/Starting/1/Indeterminate" if p.reserved else "false/Starting/0/AdmissionInterrupted"
	bytes_read: [64]u8
	got: Physical_Observation
	result_ok, completion_ok: bool
	got.result_pin, result_ok = read_exact(p.home, "result", bytes_read[:len(report)])
	got.completion_pin, completion_ok = read_exact(p.home, "completion", (cast(^[size_of(got.callback)]u8)&got.callback)[:])
	c := &got.callback
	// Fixed record published by the sealed offline child after run_desktop.
	phase := wh.Desktop_Phase.Reserved if p.reserved else .Prepare
	return got, result_ok && completion_ok && string(bytes_read[:len(report)]) == report &&
		c[0] == u64(phase) && c[1] == 1 && c[2] != 0 && c[2] <= p.hook_at &&
		c[3] >= p.lost_at && (c[3] < r.deadline) == p.owner_loss &&
		c[4] == 0 && c[5] == u64(r.child) && c[6] == r.child_birth &&
		c[7] == r.ticket && c[8] == r.generation && c[9] == r.deadline &&
		c[10] == u64(wh.Desktop_Phase.Prepared_Ack if p.reserved else wh.Desktop_Phase.Intent)
}

@(private = "file")
observe_finished :: proc(f: ^Witness, p: ^Physical_Write) -> bool {
	r := &f.table.slots[0].record
	if p.owner_loss {
		pin, bound := wh.desktop_file_at(p.run, "app.lock", f.table.owner)
		if !bound || pin != p.owner_pin ||
		   !fs.rename_exclusive(p.run, "app.lock", p.run, ".held-app.lock") {return false}
		p.owner_moved = true
		moved, intact := wh.desktop_file_at(p.run, ".held-app.lock", f.table.owner)
		if !intact || moved != pin || owner_bound(f.table) || !named_absent(p.run, "app.lock") {return false}
		lock := posix.openat(posix.FD(p.run), ".held-app.lock", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if lock < 0 {return false}
		held := wh.desktop_lock_held(i32(lock))
		closed := posix.close(lock) == .OK
		if !held || !closed {return false}
		// Sample before the rename so the child's first failing check may race
		// the return from rename without being classified as an early failure.
		p.lost_at = p.hook_at
	} else {
		p.lost_at = r.deadline
	}
	if p.hook_at > max(u64)-8000 {return false}
	until := p.hook_at + 8000
	for wh.now_ms() < until {
		state, info, err := timer_peek(r.child, until)
		switch state {
		case .Uncertain: return false
		case .Running: wh.desktop_sleep()
		case .Exited:
			if err != .NONE || i32(info.si_pid) != r.child || info.si_code.chld != .EXITED || info.si_status != 1 ||
			   (wh.now_ms() < r.deadline) != p.owner_loss {return false}
			ok: bool
			p.observed, ok = finished_report(p, r)
			return ok
		}
	}
	return false
}

@(private = "file")
writer_matches :: proc(f: ^Witness, p: ^Physical_Write, fd: i32) -> bool {
	if fd <= 2 {return false}
	for retained in ([10]i32{p.run, p.store, p.home, f.table.dir, f.table.owner, f.resources.run_fd,
		f.resources.lock_fd, f.table.slots[0].channel.fd, i32(p.ends[0]), i32(p.ends[1])}) {
		if fd == retained {return false}
	}
	name := cstring(&p.temporary[0])
	pin, pinned := wh.desktop_file_at(p.run, name, fd)
	st: posix.stat_t
	return pinned && pin == p.temp_pin && posix.fstat(posix.FD(fd), &st) == .OK &&
		st.st_size == posix.off_t(size_of(p.next)) &&
		posix.fcntl(posix.FD(fd), .GETFL) & 3 == 1 && // Darwin O_ACCMODE and O_WRONLY.
		posix.fcntl(posix.FD(fd), .GETFD) == 1 &&
		posix.lseek(posix.FD(fd), 0, .CUR) == posix.off_t(size_of(p.next))
}

@(private = "file")
physical_backup :: proc(p: ^Physical_Write, fd: i32) -> bool {
	p.flags = posix.fcntl(posix.FD(fd), .GETFD)
	if p.flags != 1 {return false}
	p.backup = wh.desktop_dup(fd)
	return p.backup >= 0
}

@(private = "file")
same_pipe :: proc(a, b: i32) -> bool {
	left, right: posix.stat_t
	return posix.fstat(posix.FD(a), &left) == .OK && posix.fstat(posix.FD(b), &right) == .OK &&
		posix.S_ISFIFO(left.st_mode) && left.st_mode == right.st_mode &&
		left.st_dev == right.st_dev && left.st_ino == right.st_ino
}

@(private = "file")
restore_description :: proc(p: ^Physical_Write, fd: i32) {
	// The After callback is synchronous, before workerhost's next use or
	// close of this descriptor. There can be no descriptor reuse here.
	if posix.dup2(posix.FD(p.backup), posix.FD(fd)) != posix.FD(fd) ||
	   posix.fcntl(posix.FD(fd), .SETFD, p.flags) != 0 {
		fmt.eprintln("deskproof desktopjobs could not restore its isolated sync descriptor")
		os.exit(1)
	}
	p.restored = true
}

@(private = "file")
substitute_description :: proc(p: ^Physical_Write, fd, substitute: i32) -> bool {
	if p.backup < 0 || posix.dup2(posix.FD(substitute), posix.FD(fd)) != posix.FD(fd) {return false}
	p.installed = true
	return true
}

@(private = "file")
physical_sync :: proc(f: ^Witness, slot: u8, phase: wh.Desktop_Slot_Phase, stage: wh.Desktop_Sync_Stage) {
	p := f.physical
	if stage == .After_File_Sync && p.installed && !p.restored && p.fault != .Directory {
		restore_description(p, p.candidate)
		pin, complete := check_image(p.run, cstring(&p.temporary[0]), &p.next)
		if !complete || pin != p.temp_pin || !writer_matches(f, p, p.candidate) {p.error = "restored writer"}
	}
	if stage == .After_Directory_Sync && p.installed && !p.restored && p.fault == .Directory {
		p.directory_errno = physical_errno()^
		restore_description(p, f.table.dir)
		pin, bound := wh.desktop_dir_pin(f.table.dir)
		if !bound || pin != p.directory_pin || posix.fcntl(posix.FD(f.table.dir), .GETFD) != p.flags {
			p.error = "restored directory"
		}
	}
	if p.error != "" {return}
	if slot != 0 || phase != p.next.phase {p.error = "unexpected slot sync"; return}
	switch stage {
	case .Before_File_Sync:
		p.hook_at = wh.now_ms()
		if p.hook_at == 0 || p.hook_at >= f.table.slots[0].record.deadline ||
		   !find_temporary(p) {
			p.error = "live hook or unique temporary"
			return
		}
		pin, complete := check_image(p.run, cstring(&p.temporary[0]), &p.next)
		p.temp_pin = pin
		if !complete || !writer_matches(f, p, p.candidate) {
			p.error = "writer identity before child observation"
			return
		}
		if (p.fault == .Pipe || p.fault == .Duplicate) && !physical_backup(p, p.candidate) {
			p.error = "save writer"
			return
		}
		if !observe_finished(f, p) {p.error = "child completion before persistence"; return}
		after, unchanged := check_image(p.run, cstring(&p.temporary[0]), &p.next)
		if !unchanged || after != pin || !writer_matches(f, p, p.candidate) {
			p.error = "writer identity after child observation"
			return
		}
		if p.fault == .Wrong_Candidate {
			p.rejected = !writer_matches(f, p, p.decoy)
			physical_errno()^ = 0
			return
		}
		if p.fault == .Pipe || p.fault == .Duplicate {
			if !writer_matches(f, p, p.backup) ||
			   !substitute_description(p, p.candidate, i32(p.ends[0]) if p.fault == .Pipe else p.backup) {
				p.error = "install writer substitution"
				return
			}
			valid := same_pipe(p.candidate, i32(p.ends[0])) if p.fault == .Pipe else
				posix.lseek(posix.FD(p.candidate), 0, .CUR) == posix.off_t(size_of(p.next))
			if !valid {
				restore_description(p, p.candidate)
				p.installed = false
				p.error = "substituted writer identity"
				return
			}
		}
		physical_errno()^ = 0
	case .After_File_Sync:
		if p.fault == .Later {
			name: [40]u8
			leaf := wh.desktop_slot_name(0, "record", &name)
			p.predecessor_moved = fs.rename_exclusive(p.run, leaf, p.run, ".held-predecessor")
			moved, exact := check_image(p.run, ".held-predecessor", &p.intent)
			if !p.predecessor_moved || !exact || moved != p.intent_pin || !named_absent(p.run, leaf) {
				p.error = "move exact predecessor"
			}
		}
	case .Before_Directory_Sync:
		if p.fault == .Directory {
			pin, bound := wh.desktop_dir_pin(f.table.dir)
			if !bound || pin != p.directory_pin || !physical_backup(p, f.table.dir) ||
			   !substitute_description(p, f.table.dir, i32(p.ends[0])) {
				p.error = "install directory substitution"
				return
			}
			if !same_pipe(f.table.dir, i32(p.ends[0])) {
				restore_description(p, f.table.dir)
				p.installed = false
				p.error = "substituted directory identity"
				return
			}
			physical_errno()^ = 0
		}
	case .After_Directory_Sync:
	}
}

@(private = "file")
reload_physical_selection :: proc(f: ^Witness) -> bool {
	b := string(cstring(raw_data(f.plan_b[:])))
	before := f.target.binding
	tail: [40]string
	digits: [24]u8
	args := local.command_tail(&f.target, .Instance_Reload, {b}, &tail, &digits)
	review: local.Review
	if !eq(f, "physical.B.preview", "", local.preview(f.target, .Instance_Reload, {b}, args, &review)) ||
	   !eq(f, "physical.B.reload", "", local.reload_desktop(f.target, args, b, &review.choice, f, always)) ||
	   !refresh(f) {return false}
	selected := app.Desktop_Digests{review.selected.revision, review.selected.instance}
	return eq(f, "physical.B.birth", before.birth, f.target.binding.birth) &&
		eq(f, "physical.B.selected", selected, f.target.binding.digests) &&
		eq(f, "physical.B.changed", true, before.digests != selected) &&
		eq(f, "physical.B.stamp", f.stamp, observe_authority(f)) && check_store(f, 1, 0)
}

@(private = "file")
physical_launch :: proc(f: ^Witness, mode: app.Desktop_Mode, serial_seed, ticket_seed: u64) -> bool {
	f.table.offer_serial = serial_seed
	if ticket_seed != 0 {
		f.key.target = 2
	}
	view := Offer_View{key = f.key, mode = mode, target = f.target.binding.identity, source = "private job fault"}
	serial, published := offer_publish(f.table, {view, f, offer_start})
	if !eq(f, "physical.offer.published", true, published) ||
	   !eq(f, "physical.offer.serial", serial_seed+1, serial) {return false}
	if ticket_seed != 0 {
		wrong := f.key
		wrong.target = 1
		_, took := offer_take(f.table, serial, wrong)
		if !eq(f, "physical.offer.wrong_key", false, took) {return false}
	}
	taken, took := offer_take(f.table, serial, f.key)
	view.serial = serial
	if !eq(f, "physical.offer.taken", true, took) ||
	   !eq(f, "physical.offer.view", view, taken.view) ||
	   !eq(f, "physical.offer.consumed", Offer_View{}, offer_snapshot(f.table, f.stamp)) {return false}

	runtime := app.Desktop_Runtime{owner = f, observe = observe_authority}
	source := app.Source{
		id = "private-job-fault",
		open = proc(_: app.Env, _: mem.Allocator) -> (rawptr, bool) {return nil, true},
		read = proc(_: rawptr, _: bool, _: ^as.Signal, _: ^app.Draft, _: ^app.Problem) -> app.Read_Status {return .Unchanged},
		close = proc(_: rawptr) {},
		desktop_act = proc(_: rawptr, _: app.Action, _: ^as.Signal) -> app.Desktop_Outcome {return {}},
		visible_ms = app.MIN_PERIOD_MS,
		hidden_ms = app.MIN_PERIOD_MS,
	}
	hub, created := app.hub_create({desktop = &runtime}, {source}, context.allocator)
	if !eq(f, "physical.hub.created", true, created) {return false}
	defer app.hub_destroy(hub)
	hub.next_ticket = ticket_seed
	ticket, posted := app.hub_post_desktop(hub, 0, taken.view.key)
	action, begun := app.hub_begin_action(hub)
	if !eq(f, "physical.hub.post", true, posted) || !eq(f, "physical.hub.begin", true, begun) ||
	   !eq(f, "physical.hub.ticket", ticket_seed+1, ticket) ||
	   !eq(f, "physical.action.ticket", ticket, action.ticket) ||
	   !eq(f, "physical.action.key", f.key, action.desktop) {return false}

	tail: [40]string
	digits: [24]u8
	args := local.command_tail(&f.target, mode, nil, &tail, &digits)
	review: local.Review
	if !eq(f, "physical.review.preview", "", local.preview(f.target, mode, nil, args, &review)) {return false}
	operation, valid := wh.desktop_arg_digest(args)
	if !eq(f, "physical.review.argv", true, valid) ||
	   !eq(f, "physical.review.operation", operation, review.choice.operation) ||
	   !eq(f, "physical.review.choice", f.target.binding, review.choice.instance) ||
	   !eq(f, "physical.review.digests", f.target.binding.digests, app.Desktop_Digests{review.selected.revision, review.selected.instance}) ||
	   !eq(f, "physical.review.commitments", true, review.choice.preview != {} && review.choice.grant != {}) ||
	   !eq(f, "physical.review.next", u64(1), review.choice.next_session) ||
	   !eq(f, "physical.review.cohort", u8(0), review.choice.active_count) ||
	   !eq(f, "physical.review.active", [3]u64{}, review.choice.active_sessions) {return false}
	out := launch(f.table, {key = action.desktop, ticket = action.ticket, choice = review.choice, args = args}, nil)
	app.hub_finish_action(hub, action, 0, out)
	if !eq(f, "physical.launch.once", app.Desktop_Outcome{key = f.key, state = .Pending}, out) ||
	   !eq(f, "physical.launch.ticket", ticket, f.table.last_ticket) {return false}
	pending := &f.table.pending[0]
	if !eq(f, "physical.launch.argv_copy", true, len(pending.admission.args) == len(args) &&
	   raw_data(pending.admission.args) != raw_data(args)) {return false}
	for arg, i in args {
		if !eq(f, "physical.launch.argv_element", arg, pending.admission.args[i]) ||
		   !eq(f, "physical.launch.argv_storage", true, raw_data(arg) != raw_data(pending.admission.args[i])) {return false}
	}
	return eq(f, "physical.hub.drained", true, hub.queued == 0 && hub.running == 0 && hub.outcome_count == 1)
}

@(private = "file")
probe_store_lock :: proc(f: ^Witness, p: ^Physical_Write, expect_held: bool) -> bool {
	probe := posix.openat(posix.FD(p.store), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !eq(f, "physical.store.probe", true, probe >= 0) {return false}
	pin, bound := wh.desktop_dir_pin(i32(probe))
	rc := physical_flock(i32(probe), 2 | 4)
	err := posix.errno()
	unlocked := rc != 0 || physical_flock(i32(probe), 8) == 0
	closed := posix.close(probe)
	return eq(f, "physical.store.probe_pin", true, bound && pin == p.store_pin) &&
		eq(f, "physical.store.probe_flock", true, (rc == -1 && err == .EWOULDBLOCK) if expect_held else rc == 0) &&
		eq(f, "physical.store.probe_unlock", true, unlocked) &&
		eq(f, "physical.store.probe_close", posix.result.OK, closed)
}

@(private = "file")
open_physical :: proc(f: ^Witness, p: ^Physical_Write) -> bool {
	path: [posix.PATH_MAX]u8
	p.run = wh.open_root(fmt.bprintf(path[:], "%s/.noko/nokoapp/run", f.home))
	p.store = wh.open_root(f.target.root)
	p.home = wh.open_root(f.home)
	run, run_ok := wh.desktop_dir_pin(p.run)
	given, given_ok := wh.desktop_dir_pin(f.resources.run_fd)
	store, store_ok := wh.desktop_dir_pin(p.store)
	owner, owner_ok := wh.desktop_file_at(p.run, "app.lock", f.table.owner)
	p.directory_pin, p.store_pin, p.owner_pin = run, store, owner
	return eq(f, "physical.private.run", true, run_ok && given_ok && run == given) &&
		eq(f, "physical.private.store", true, store_ok && store == (wh.Desktop_File{f.pin.device, f.pin.inode})) &&
		eq(f, "physical.private.owner", true, owner_ok && owner_bound(f.table)) &&
		eq(f, "physical.private.home", true, p.home >= 0)
}

@(private = "file")
receive_physical :: proc(f: ^Witness, p: ^Physical_Write) -> bool {
	sync.mutex_lock(&f.owner.selection)
	defer sync.mutex_unlock(&f.owner.selection)
	s := &f.table.slots[0]
	p.intent = s.saved
	phase := wh.Desktop_Slot_Phase.Confirmed if p.reserved else .Prepared
	p.next = wh.desktop_slot_record(s.record, phase)
	seal(&p.next)
	name: [40]u8
	leaf := wh.desktop_slot_name(0, "record", &name)
	intact: bool
	p.intent_pin, intact = check_image(p.run, leaf, &p.intent)
	if !eq(f, "physical.predecessor.bytes", true, intact) ||
	   !eq(f, "physical.run.inventory", true, dir_names(p.run, &p.names)) ||
	   !eq(f, "physical.pipe", posix.result.OK, posix.pipe(&p.ends)) {return false}
	for fd in p.ends {
		if !eq(f, "physical.pipe.cloexec", i32(0), posix.fcntl(fd, .SETFD, i32(1))) {return false}
	}
	regular := posix.openat(posix.FD(p.run), leaf, {.WRONLY, .NOFOLLOW, .CLOEXEC})
	if !eq(f, "physical.regular.open", true, regular >= 0) {return false}
	p.decoy = i32(regular)
	regular_pin, regular_bound := wh.desktop_file_at(p.run, leaf, p.decoy)
	if !eq(f, "physical.regular.pin", true, regular_bound && regular_pin == p.intent_pin) ||
	   !eq(f, "physical.regular.fsync", i32(0), physical_fsync(p.decoy)) {return false}
	rc := physical_fsync(i32(p.ends[0]))
	p.pipe_error = physical_errno()^
	if !eq(f, "physical.pipe.fsync", i32(-1), rc) ||
	   !eq(f, "physical.pipe.unsupported", i32(posix.Errno.EINVAL), p.pipe_error) {return false}

	n, a := f.events_n, f.acks_n
	if !eq(f, "physical.event_capacity", true, n <= len(f.events)-4 && a < len(f.acks)) {return false}
	visible := snapshot(f.table, f.stamp)[0]
	candidate := posix.openat(posix.FD(p.run), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if candidate < 0 {return eq(f, "physical.candidate.reserve", true, false)}
	p.candidate = i32(candidate)
	closed := posix.close(candidate)
	if closed != .OK || candidate <= 2 {
		_ = eq(f, "physical.candidate.release", posix.result.OK, closed)
		_ = eq(f, "physical.candidate.disjoint_from_streams", true, candidate > 2)
		return false
	}
	f.physical = p
	slot_messages(f.table, 0, false)
	f.physical = nil

	// Restore names before test reporting and before letting owner_run poll.
	owner_restored := !p.owner_moved || fs.rename_exclusive(p.run, ".held-app.lock", p.run, "app.lock")
	predecessor_restored := !p.predecessor_moved || fs.rename_exclusive(p.run, ".held-predecessor", p.run, leaf)
	owner_pin, owner_bound_again := wh.desktop_file_at(p.run, "app.lock", f.table.owner)
	if !eq(f, "physical.owner.restored", true, owner_restored && owner_bound_again && owner_pin == p.owner_pin) ||
	   !eq(f, "physical.predecessor.restored", true, predecessor_restored) ||
	   !eq(f, "physical.hook.error", "", p.error) ||
	   !eq(f, "physical.hook.finished", true, p.observed.completion_pin != {}) {return false}
	again, complete := finished_report(p, &s.record)
	if !eq(f, "physical.report.after_write", true, complete && again == p.observed) ||
	   !eq(f, "physical.channel.closed", i32(-1), s.channel.fd) ||
	   !eq(f, "physical.ack.empty", wh.Desktop_Phase.Empty, s.ack) ||
	   !eq(f, "physical.no_queue", false, s.channel.sending) ||
	   !eq(f, "physical.stop_at", true, s.stop_at >= p.lost_at && s.stop_at != 0) ||
	   !eq(f, "physical.internal.requested", app.Desktop_State.Requested, s.last.outcome.state) ||
	   !eq(f, "physical.visible.before_reap", visible, snapshot(f.table, f.stamp)[0]) {return false}
	broken := p.fault == .Pipe || p.fault == .Later || p.fault == .Directory
	if !eq(f, "physical.failed", broken, s.failed) ||
	   !eq(f, "physical.ack.count", a + (0 if broken else 1), f.acks_n) {return false}
	if p.fault == .Pipe || p.fault == .Later {
		pin, valid := check_image(p.run, cstring(&p.temporary[0]), &p.next)
		predecessor, prior_valid := check_image(p.run, leaf, &p.intent)
		return eq(f, "physical.file_callbacks", n+2, f.events_n) &&
			eq(f, "physical.before_file", Sync_Event{0, phase, .Before_File_Sync, .Valid, p.intent.phase, p.intent.phase}, f.events[n]) &&
			eq(f, "physical.after_file", Sync_Event{0, phase, .After_File_Sync, .Valid, p.intent.phase, p.intent.phase}, f.events[n+1]) &&
			eq(f, "physical.file_failure", p.fault == .Pipe, p.installed && p.restored && p.file_errno == p.pipe_error) &&
			eq(f, "physical.file_errno", p.pipe_error if p.fault == .Pipe else i32(0), p.file_errno) &&
			eq(f, "physical.later_failure", p.fault == .Later, p.predecessor_moved) &&
			eq(f, "physical.temporary.retained", true, valid && pin == p.temp_pin) &&
			eq(f, "physical.predecessor.retained", true, prior_valid && predecessor == p.intent_pin) &&
			eq(f, "physical.saved.retained", p.intent, s.saved)
	}
	if !check_sync(f, n, 0, phase, p.intent.phase) ||
	   !eq(f, "physical.no_file_error", i32(0), p.file_errno) ||
	   !eq(f, "physical.temporary.renamed", true, named_absent(p.run, cstring(&p.temporary[0]))) {return false}
	visible_pin, renamed := check_image(p.run, leaf, &p.next)
	if !eq(f, "physical.named.visible", true, renamed && visible_pin == p.temp_pin) ||
	   !eq(f, "physical.saved", p.intent if broken else p.next, s.saved) {return false}
	if p.fault == .Directory {
		return eq(f, "physical.directory_failure", true, p.installed && p.restored && p.directory_errno == p.pipe_error)
	}
	if !eq(f, "physical.duplicate", p.fault == .Duplicate, p.installed && p.restored) ||
	   !eq(f, "physical.mismatch", p.fault == .Wrong_Candidate, p.rejected) {return false}
	decoy, decoy_intact := wh.desktop_file_at(p.run, leaf, p.decoy)
	// The control's retained descriptor still points to the old inode, even
	// after the real writer replaced the name.
	st: posix.stat_t
	return eq(f, "physical.control.decoy_retained", true, !decoy_intact && decoy == {} &&
		posix.fstat(posix.FD(p.decoy), &st) == .OK &&
		u64(st.st_dev) == p.intent_pin.device && u64(st.st_ino) == p.intent_pin.inode &&
		posix.fcntl(posix.FD(p.decoy), .GETFD) == 1 &&
		posix.lseek(posix.FD(p.decoy), 0, .CUR) == 0) &&
		eq(f, "physical.ack.presend", Ack_Event{0, .Prepared_Ack, false, .Prepared, .Prepared}, f.acks[a])
}

@(private = "file")
physical_body :: proc(f: ^Witness, p: ^Physical_Write, mode: app.Desktop_Mode, serial_seed, ticket_seed: u64) -> bool {
	f.duration = 15000 if p.owner_loss else 1000
	if !reload_physical_selection(f) || !open_physical(f, p) ||
	   !arm(f, "physical-report") || !arm(f, "before-prepare") ||
	   !physical_launch(f, mode, serial_seed, ticket_seed) {return false}
	if p.reserved && !arm(f, "reserved") {return false}
	start := wh.now_ms()
	if !spawn_turn(f, 0, mode, .Pending) {return false}
	end := wh.now_ms()
	s := &f.table.slots[0]
	if !eq(f, "physical.spawn.clock", true, start > 0 && end >= start && end <= max(u64)-f.duration-2000) ||
	   !eq(f, "physical.spawn.deadline", true, start+f.duration+2000 <= s.record.deadline &&
		s.record.deadline <= end+f.duration+2000) ||
	   !eq(f, "physical.spawn.no_ack", 0, f.acks_n) ||
	   !flush_intent(f) || !wait_flag(f, "before-prepare") ||
	   !probe_store_lock(f, p, true) {return false}

	// The image may be read while visit_reserve holds its directory flock.
	// An execution transaction here would compete with the callback.
	path: [posix.PATH_MAX]u8
	image_path := fmt.bprintf(path[:], "%s/instances.img", f.target.root)
	original, err := os.read_entire_file(image_path, context.allocator)
	defer delete(original)
	if !eq(f, "physical.store.original", os.Error(nil), err) || !release(f, "before-prepare") {return false}
	if p.reserved {
		if !receive_barrier(f, .Prepared) || !flush_ack(f, .Prepared_Ack) ||
		   !wait_flag(f, "prepared-received") || !wait_flag(f, "reserved") ||
		   !check_store(f, 2, 1) || !probe_store_lock(f, p, false) {return false}
	}
	reservation, reserved_err := os.read_entire_file(image_path, context.allocator)
	defer delete(reservation)
	if !eq(f, "physical.store.predecessor", os.Error(nil), reserved_err) ||
	   !eq(f, "physical.store.reservation_effect", p.reserved, !bytes.equal(original, reservation)) {return false}
	confirmed_bytes, alloc_err := make([]u8, len(reservation))
	if !eq(f, "physical.store.readback_storage", true, alloc_err == nil) {return false}
	defer delete(confirmed_bytes)
	store_image, store_exact := read_exact(p.store, "instances.img", confirmed_bytes)
	if !eq(f, "physical.store.pinned_predecessor", true, store_exact && bytes.equal(reservation, confirmed_bytes)) ||
	   (p.reserved && !release(f, "reserved")) || !frame_ready(f, 0) ||
	   !receive_physical(f, p) || !probe_store_lock(f, p, false) {return false}
	no_effects := proc(f: ^Witness, p: ^Physical_Write, image: []u8, pin: wh.Desktop_File, readback: []u8) -> bool {
		actual, stable := read_exact(p.store, "instances.img", readback)
		return eq(f, "physical.store.bytes_retained", true, stable && actual == pin && bytes.equal(image, readback)) &&
			check_store(f, 2 if p.reserved else 1, 1 if p.reserved else 0) &&
			eq(f, "physical.no_run_directory", true, named_absent(p.store, "run-1")) &&
			eq(f, "physical.no_prepare_receipt", p.reserved, flag(f, "prepared-received")) &&
			eq(f, "physical.no_create", false, flag(f, "before-mkdir")) &&
			eq(f, "physical.no_start", false, flag(f, "before-start")) &&
			no_dispatch(f)
	}
	if !no_effects(f, p, reservation, store_image, confirmed_bytes) ||
	   !reap(f, 256) || !outcome(f, .Indeterminate, true, true, false) {return false}
	view := snapshot(f.table, f.stamp)
	saved := s.saved
	sync_count, ack_count := f.events_n, f.acks_n
	slot_recover(f.table, 0, false)
	reopened, complete := finished_report(p, &s.record)
	return eq(f, "physical.report.after_reap", true, complete && reopened == p.observed) &&
		eq(f, "physical.recovery.snapshot", view, snapshot(f.table, f.stamp)) &&
		eq(f, "physical.recovery.saved", saved, s.saved) &&
		eq(f, "physical.recovery.no_sync", sync_count, f.events_n) &&
		eq(f, "physical.recovery.no_ack", ack_count, f.acks_n) &&
		eq(f, "physical.sync.capacity", true, f.events_n <= len(f.events)) &&
		eq(f, "physical.ack.capacity", true, f.acks_n <= len(f.acks)) &&
		check_disk(f, 0, p.next.phase if p.fault == .Directory else saved.phase, 1, check_saved = p.fault != .Directory) &&
		check_disk(f, 1, .Idle, 0) && check_disk(f, 2, .Idle, 0) &&
		no_effects(f, p, reservation, store_image, confirmed_bytes)
}

@(private = "file")
run_physical :: proc(t: ^testing.T, cut: Cut, mode: app.Desktop_Mode, fault: Physical_Fault,
	loss_owner := false, reserved := false, serial_seed: u64 = 0, ticket_seed: u64 = 0) -> bool {
	arena: virtual.Arena
	f := Witness{t = t, cut = cut}
	if !eq(&f, "physical.arena", true, virtual.arena_init_growing(&arena) == nil) {return false}
	defer virtual.arena_destroy(&arena)
	context.temp_allocator = virtual.arena_allocator(&arena)
	p := Physical_Write{fault = fault, owner_loss = loss_owner, reserved = reserved,
		run = -1, store = -1, home = -1, backup = -1, decoy = -1, ends = {-1, -1}}
	ok := initialize(&f) && physical_body(&f, &p, mode, serial_seed, ticket_seed)
	if p.installed && !p.restored {
		fmt.eprintln("deskproof desktopjobs lost its synchronous descriptor restoration callback")
		os.exit(1)
	}
	for fd in ([7]i32{p.backup, p.decoy, i32(p.ends[0]), i32(p.ends[1]), p.run, p.store, p.home}) {
		if fd >= 0 {ok = eq(&f, "physical.close", posix.result.OK, posix.close(posix.FD(fd))) && ok}
	}
	if ok {
		s := &f.table.slots[0]
		fmt.printfln("deskproof jobs physical case=%v fault=%v owner_loss=%v phase=%v mode=%v serial=%d ticket=%d generation=%d pid=%d birth=%d hook=%d deadline=%d callback_enter=%d callback_return=%d callback_ok=%v file_errno=%d directory_errno=%d wait=%d recovered=%v",
			cut, fault, loss_owner, p.next.phase, mode, f.table.offer_serial, s.record.ticket, s.record.generation,
			s.record.child, s.record.child_birth, p.hook_at, s.record.deadline, p.observed.callback[2],
			p.observed.callback[3], p.observed.callback[4] != 0, p.file_errno, p.directory_errno,
			s.last.wait_status, s.last.outcome.state)
	}
	cleanup(&f)
	return ok && f.cleanup_ok
}

@(private = "file")
composed_prepare_control :: proc(t: ^testing.T) -> bool {
	arena: virtual.Arena
	f := Witness{t = t, cut = .expiry_run}
	if !eq(&f, "composed.arena", true, virtual.arena_init_growing(&arena) == nil) {return false}
	defer virtual.arena_destroy(&arena)
	context.temp_allocator = virtual.arena_allocator(&arena)
	body := proc(f: ^Witness) -> bool {
		if !initialize(f) || !reload_physical_selection(f) {return false}
		f.duration = 15000
		for name in ([5]string{"before-prepare", "start-received", "before-start", "issued", "before-settle"}) {
			if !arm(f, name) {return false}
		}
		base := store_digest(f) or_return
		mode := app.Desktop_Mode.Instance_Concurrent
		if !physical_launch(f, mode, 0, 0) || !spawn_turn(f, 0, mode, .Pending) ||
		   !flush_intent(f) || !wait_flag(f, "before-prepare") || !release(f, "before-prepare") ||
		   !frame_ready(f, 0) {return false}
		n := f.events_n
		slot_turn(f.table, 0)
		s := &f.table.slots[0]
		if !check_sync(f, n, 0, .Prepared, .Intent) || !check_disk(f, 0, .Prepared, 1) ||
		   !eq(f, "composed.prepare.ack_attempt", 1, f.acks_n) ||
		   !eq(f, "composed.prepare.ack_event", Ack_Event{0, .Prepared_Ack, false, .Prepared, .Prepared}, f.acks[0]) ||
		   !eq(f, "composed.prepare.ack_queue", wh.Desktop_Phase.Prepared_Ack, s.ack) ||
		   !eq(f, "composed.prepare.ack_frame", wh.Desktop_Frame{s.record, .Prepared_Ack}, s.channel.outgoing) ||
		   !eq(f, "composed.prepare.sending", true, s.channel.sending) ||
		   !flush_ack(f, .Prepared_Ack) || !wait_flag(f, "prepared-received") ||
		   !receive_barrier(f, .Confirmed) {return false}
		reservation := store_digest(f) or_return
		return eq(f, "composed.reserved.store_changed", true, reservation != base) && completed(f, base, reservation)
	}
	ok := body(&f)
	cleanup(&f)
	return ok && f.cleanup_ok
}

@(private = "file")
physical_cases :: proc(t: ^testing.T, cut: Cut) -> bool {
	ceiling :: (u64(1)<<56)-1
	ok := true
	#partial switch cut {
	case .broken_prepare_run:
		ok = run_physical(t, cut, .Instance_Concurrent, .Pipe) && ok
		ok = run_physical(t, cut, .Instance_Concurrent, .Pipe, serial_seed = ceiling-1) && ok
		ok = run_physical(t, cut, .Instance_Run, .Pipe) && ok
		ok = run_physical(t, cut, .Instance_Concurrent, .Later) && ok
		ok = run_physical(t, cut, .Instance_Concurrent, .Duplicate) && ok
		ok = run_physical(t, cut, .Instance_Concurrent, .Wrong_Candidate) && ok
	case .broken_reserved_run:
		ok = run_physical(t, cut, .Instance_Run, .Directory, reserved = true) && ok
		ok = run_physical(t, cut, .Instance_Concurrent, .Directory, reserved = true) && ok
	case .expiry_run:
		ok = run_physical(t, cut, .Instance_Concurrent, .None) && ok
		ok = composed_prepare_control(t) && ok
	case .owner_loss_run:
		ok = run_physical(t, cut, .Instance_Concurrent, .Pipe, loss_owner = true) && ok
		ok = run_physical(t, cut, .Instance_Concurrent, .None, loss_owner = true, ticket_seed = 6) && ok
	}
	return ok
}
