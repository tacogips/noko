#+build darwin
package appservice

import "core:crypto"
import "core:mem"
import "core:sync"
import "core:sys/posix"
import approot "../approot"
import lc "../localconfig"

Desktop_Election :: enum {Refused, Elected, Attached}
Desktop_Commit :: proc(user: rawptr) -> bool

// Stable storage owned by the host until after all services join. The
// selection mutex serializes catalog reads and local writes. The state mutex
// protects only the in-memory shell mailbox; it is never held across I/O.
Desktop_Owner :: struct {
	home: string,
	allocator: mem.Allocator,
	app, dir, lock: posix.FD,
	pin, lock_pin: Desktop_Pin,
	signal: Signal,
	selection, state: sync.Mutex,
	owner_id, incarnation: [32]u8,
	// selection
	generation: u64,
	profiles: Desktop_Pin,
	materialized: bool,
	ready: Rendezvous,
	fault: bool,
	// state
	stamp: Desktop_Stamp,
	attached, stopping: bool,
	pending, accepted: Rendezvous,
}

@(private)
dir_meta :: proc(fd: posix.FD, st: ^posix.stat_t) -> bool {
	return posix.fstat(fd, st) == .OK && approot.component_private({
		u32(transmute(posix._mode_t)st.st_mode), u32(st.st_uid), u32(posix.geteuid()),
	})
}

@(private)
pin_of :: proc(st: ^posix.stat_t) -> Desktop_Pin {
	return {u64(st.st_dev), u64(st.st_ino)}
}

@(private)
owner_chain :: proc(o: ^Desktop_Owner) -> bool {
	app, status := approot.open(o.home, .App, false)
	if status != .Ready {return false}
	live, pinned, run, named, lock: posix.stat_t
	ok := dir_meta(posix.FD(app), &live) && dir_meta(o.app, &pinned) && same_inode(&live, &pinned) &&
		pin_of(&live) == o.pin && dir_meta(o.dir, &run) &&
		posix.fstatat(o.app, "run", &named, {.SYMLINK_NOFOLLOW}) == .OK && same_inode(&run, &named) &&
		run.st_mode == named.st_mode && run.st_uid == named.st_uid && checked_file(o.dir, APP_LOCK, o.lock, &lock) &&
		pin_of(&lock) == o.lock_pin
	return posix.close(posix.FD(app)) == .OK && ok
}

@(private)
open_run :: proc(app: posix.FD) -> posix.FD {
	mode := transmute(posix.mode_t)u16(0o700)
	made := posix.mkdirat(app, "run", mode) == .OK
	if !made && posix.errno() != .EEXIST {return -1}
	if made && posix.fchmodat(app, "run", mode, {.SYMLINK_NOFOLLOW}) != .OK {return -1}
	return posix.openat(app, "run", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
}

@(private)
read_rendezvous :: proc(dir: posix.FD, name: cstring, kind: u8) -> (Rendezvous, File_State) {
	return read_rendezvous_sample(dir, name, kind, Owner_Unobserved{}, Owner_Unobserved{})
}

@(private)
read_rendezvous_sample :: proc(dir: posix.FD, name: cstring, kind: u8, obs: $O, slot: $S) -> (Rendezvous, File_State) {
	when O != Owner_Unobserved {
		owner_note_entry(obs, slot)
		slot.kind = kind
	}
	image: [RECORD_SIZE]u8
	status := read_record_sample(dir, name, image[:], obs, slot)
	when O != Owner_Unobserved {slot.raw_status = status}
	parsed: Rendezvous
	if status == .Private {
		when O != Owner_Unobserved {owner_note_entry(obs, &slot.decoded)}
		ok: bool
		parsed, ok = record_decode(&image, kind)
		when O != Owner_Unobserved {
			slot.decoded.value = ok
			owner_note_done(obs, &slot.decoded)
		}
		if !ok {status = .Unsafe}
	}
	when O != Owner_Unobserved {
		slot.value, slot.result = parsed, status
		owner_note_done(obs, slot)
	}
	return parsed, status
}

@(private)
publish_rendezvous :: proc(dir: posix.FD, name: cstring, kind: u8, r: Rendezvous) -> bool {
	return publish_rendezvous_sample(dir, name, kind, r, Owner_Unobserved{}, Owner_Unobserved{})
}

@(private)
publish_rendezvous_sample :: proc(dir: posix.FD, name: cstring, kind: u8, r: Rendezvous, obs: $O, slot: $S) -> bool {
	when O != Owner_Unobserved {
		owner_note_entry(obs, slot)
		slot.kind, slot.value = kind, r
	}
	image: [RECORD_SIZE]u8
	record_encode(r, kind, &image)
	published := publish_record_sample(dir, name, image[:], obs, slot)
	when O != Owner_Unobserved {
		slot.result = published
		owner_note_done(obs, slot)
	}
	return published
}

@(private)
contended :: proc() -> bool {return posix.errno() == .EAGAIN || posix.errno() == .EWOULDBLOCK}

@(private)
Owner_Unobserved :: struct {}

// No window, services or logs have been made when this returns Attached or
// Refused. Only Elected transfers the owner. The lock is never unlinked.
desktop_owner_open :: proc(home: string, a: mem.Allocator) -> (^Desktop_Owner, Desktop_Election) {
	return owner_open(home, a, Owner_Unobserved{}, Owner_Unobserved{})
}

// Call after the activation service and all borrowers have joined.
desktop_owner_close :: proc(o: ^Desktop_Owner) -> bool {
	return owner_close(o, Owner_Unobserved{}, Owner_Unobserved{})
}

desktop_owner_observe :: proc(data: rawptr) -> Desktop_Stamp {
	o := (^Desktop_Owner)(data)
	if o == nil {return {}}
	sync.mutex_lock(&o.state)
	defer sync.mutex_unlock(&o.state)
	return o.stamp if !o.stopping else Desktop_Stamp{}
}

@(private)
read_selection :: proc(o: ^Desktop_Owner) -> (stamp: Desktop_Stamp, profiles: Desktop_Pin, materialized, ok: bool) {
	if !owner_chain(o) {return {}, {}, false, false}
	fd, status := approot.open(o.home, .Profiles, false)
	catalog: lc.Catalog
	if status == .Absent {
		lc.catalog_initial(&catalog)
	} else {
		if status != .Ready {return {}, {}, false, false}
		st: posix.stat_t
		pinned := dir_meta(posix.FD(fd), &st)
		buf: [approot.MAX_PATH]u8
		path, located := approot.locate(o.home, .Profiles, buf[:])
		loaded := located && lc.catalog_observe(path, &catalog) == .None
		materialized = loaded
		if !loaded && located && !lc.root_adopted(path) {
			// An empty private profiles directory still selects the implicit
			// default. A missing or damaged member in a published index is
			// a refusal. An existing default store also requires a valid read.
			index, member: posix.stat_t
			missing_index := posix.fstatat(posix.FD(fd), lc.CATALOG_NAME, &index, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
			missing_default := posix.fstatat(posix.FD(fd), lc.CATALOG_DEFAULT_PROFILE, &member, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
			if missing_index && missing_default {
				lc.catalog_initial(&catalog)
				loaded = true
			}
		}
		after, after_status := approot.open(o.home, .Profiles, false)
		named: posix.stat_t
		stable := after_status == .Ready && dir_meta(posix.FD(after), &named) && same_inode(&st, &named)
		if after >= 0 {stable = posix.close(posix.FD(after)) == .OK && stable}
		closed := posix.close(posix.FD(fd)) == .OK
		if !pinned || !stable || !closed || !loaded {return {}, {}, false, false}
		profiles = pin_of(&st)
	}
	if !owner_chain(o) {return {}, {}, false, false}
	i, found := lc.catalog_find(&catalog, lc.name_string(&catalog.active))
	if !found {return {}, {}, false, false}
	return {
		owner = o.owner_id, root = o.pin, profile = catalog.active.buf, profile_n = catalog.active.n,
		catalog_revision = catalog.revision, member_generation = catalog.members[i].generation,
	}, profiles, materialized, true
}

@(private)
set_stamp :: proc(o: ^Desktop_Owner, stamp: Desktop_Stamp) {
	sync.mutex_lock(&o.state)
	defer sync.mutex_unlock(&o.state)
	if o.stamp == stamp {return}
	o.stamp = stamp
	o.pending, o.accepted = {}, {}
}

// Called with selection held, or before sharing the owner.
@(private)
update_selection :: proc(o: ^Desktop_Owner) -> bool {
	next, profiles, materialized, ok := read_selection(o)
	before := desktop_owner_observe(o)
	next.selection_generation = before.selection_generation
	if ok && before == next && profiles == o.profiles && materialized == o.materialized {return true}
	if !ok || o.generation == max(u64) {
		set_stamp(o, {})
		return false
	}
	o.generation += 1
	o.profiles, o.materialized = profiles, materialized
	next.selection_generation = o.generation
	set_stamp(o, next)
	return true
}

// Profile mutations carry their own catalog expectation. Reobserve before
// releasing the local admission fence, including after uncertain publication.
desktop_owner_change :: proc(o: ^Desktop_Owner, user: rawptr, change: Desktop_Commit) -> bool {
	if o == nil || change == nil {return false}
	sync.mutex_lock(&o.selection)
	defer sync.mutex_unlock(&o.selection)
	if owner_stopping(o) || o.fault || !update_selection(o) {return false}
	done := change(user)
	_ = update_selection(o)
	signal_notify(&o.signal)
	return done
}

desktop_owner_select :: proc(data: rawptr, stamp: Desktop_Stamp, user: rawptr, commit: Desktop_Commit) -> bool {
	stamp := stamp
	o := (^Desktop_Owner)(data)
	if o == nil || commit == nil || !desktop_stamp_valid(stamp) {return false}
	sync.mutex_lock(&o.selection)
	defer sync.mutex_unlock(&o.selection)
	if owner_stopping(o) || o.fault || !update_selection(o) || desktop_owner_observe(o) != stamp {return false}
	if !o.materialized {return !owner_stopping(o) && commit(user)}
	buf: [approot.MAX_PATH]u8
	path, located := approot.locate(o.home, .Profiles, buf[:])
	guard: lc.Selection_Guard
	if !located || !lc.selection_guard_open(&guard, path, stamp.catalog_revision,
		string(stamp.profile[:stamp.profile_n]), stamp.member_generation) {return false}
	defer lc.selection_guard_close(&guard)
	return owner_chain(o) && !owner_stopping(o) && commit(user)
}

@(private)
owner_stopping :: proc(o: ^Desktop_Owner) -> bool {
	sync.mutex_lock(&o.state)
	defer sync.mutex_unlock(&o.state)
	return o.stopping
}

desktop_owner_attached :: proc(o: ^Desktop_Owner, attached: bool) {
	if o == nil {return}
	{
		sync.mutex_lock(&o.state)
		defer sync.mutex_unlock(&o.state)
		o.attached = attached
		if !attached {o.pending, o.accepted = {}, {}}
	}
	signal_notify(&o.signal)
}

desktop_owner_stop :: proc(o: ^Desktop_Owner) {
	if o == nil {return}
	{
		sync.mutex_lock(&o.state)
		defer sync.mutex_unlock(&o.state)
		o.stopping = true
		o.pending, o.accepted = {}, {}
	}
	signal_stop(&o.signal)
}

// Main thread only. An accepted Open has already entered the ordinary menu
// intent before the off-thread service can publish its acknowledgement.
desktop_owner_deliver :: proc(o: ^Desktop_Owner, user: rawptr, accept: Desktop_Commit) {
	if o == nil || accept == nil {return}
	{
		sync.mutex_lock(&o.state)
		defer sync.mutex_unlock(&o.state)
		if o.stopping || !o.attached || o.pending.nonce == {} || o.pending.stamp != o.stamp {return}
		pending := o.pending
		o.pending = {}
		if !open_live(pending.expiry) || !accept(user) {return}
		o.accepted = pending
	}
	signal_notify(&o.signal)
}

desktop_owner_service :: proc(o: ^Desktop_Owner) -> Service {
	return {name = "desktop-owner", policy = .Never, run = owner_run, data = o, signal = &o.signal}
}

@(private)
owner_run :: proc(data: rawptr, stop: ^Signal) -> string {
	o := (^Desktop_Owner)(data)
	for !signal_stopped(stop) {
		{
			sync.mutex_lock(&o.selection)
			defer sync.mutex_unlock(&o.selection)
			if !poll_owner(o) {
				owner_poll_failed(o, stop, Owner_Unobserved{})
				break
			}
		}
		signal_wait(stop, 25)
	}
	sync.mutex_lock(&o.selection)
	defer sync.mutex_unlock(&o.selection)
	return owner_exit(o, Owner_Unobserved{})
}

@(private)
owner_poll_failed :: proc(o: ^Desktop_Owner, stop: ^Signal, obs: $O) {
	when O != Owner_Unobserved {
		obs.poll_failed = true
		obs.failure_signal_before = signal_stopped(stop)
	}
	o.fault = true
	set_stamp(o, {})
	signal_stop(stop)
	when O != Owner_Unobserved {obs.failure_signal_after = signal_stopped(stop)}
}

@(private)
owner_exit :: proc(o: ^Desktop_Owner, obs: $O) -> string {
	set_stamp(o, {})
	when O != Owner_Unobserved {
		obs.exit_fault_before = o.fault
		owner_note_entry(obs, &obs.exit_chain)
	}
	chain := owner_chain(o)
	when O != Owner_Unobserved {
		obs.exit_chain.value = chain
		owner_note_done(obs, &obs.exit_chain)
	}
	released := false
	if chain {
		when O == Owner_Unobserved {released = retire_record(o.dir, READY_FILE)}
		else {released = retire_record_observed(o.dir, READY_FILE, obs, &obs.exit_removal)}
	}
	o.fault = o.fault || !released
	when O != Owner_Unobserved {
		obs.exit_retired, obs.exit_fault_after = released, o.fault
	}
	return "desktop-owner" if o.fault else ""
}

@(private)
poll_owner :: proc(o: ^Desktop_Owner) -> bool {
	obs := Owner_Unobserved{}
	ack: Rendezvous
	selected: Desktop_Stamp
	more, ok := poll_take(o, &selected, &ack, obs)
	if !more {return ok}
	more, ok = poll_ready(o, selected, obs)
	if !more {return ok}
	if !poll_drain(o, selected, ack, obs) {return false}
	more, ok = poll_rename(o, obs)
	if !more {return ok}
	request, decoded := poll_read(o, obs)
	more, ok = poll_consume(o, selected, request, decoded, obs)
	if !more {return ok}
	return poll_rotate(o, request, obs)
}

@(private)
poll_prefix :: proc(o: ^Desktop_Owner, obs: $O) -> (bool, bool) {
	when O != Owner_Unobserved {
		obs.duplicate |= obs.poll_chain.entry != 0
		obs.order += 1
		obs.poll_chain.entry = obs.order
	}
	chain := owner_chain(o)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.poll_chain.completed = obs.order
		obs.poll_chain.value = chain
	}
	if !chain {return false, false}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.poll_stopping.entry != 0
		obs.order += 1
		obs.poll_stopping.entry = obs.order
	}
	stopping := owner_stopping(o)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.poll_stopping.completed = obs.order
		obs.poll_stopping.value = stopping
	}
	if stopping {return false, true}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.poll_selection.entry != 0
		obs.order += 1
		obs.poll_selection.entry = obs.order
	}
	updated := update_selection(o)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.poll_selection.completed = obs.order
		obs.poll_selection.value = updated
	}
	_ = updated
	return true, true
}

// Caller holds state continuously through all mailbox observations.
@(private)
poll_attached_stamp :: proc(o: ^Desktop_Owner, stamp: ^Desktop_Stamp) -> bool {
	if !o.attached {return false}
	stamp^ = o.stamp
	return true
}

@(private)
poll_take :: proc(o: ^Desktop_Owner, stamp: ^Desktop_Stamp, ack: ^Rendezvous, obs: $O) -> (bool, bool) {
	more, ok := poll_prefix(o, obs)
	if !more {return more, ok}
	sync.mutex_lock(&o.state)
	defer sync.mutex_unlock(&o.state)
	when O != Owner_Unobserved {obs.attached = o.attached}
	when O != Owner_Unobserved {obs.accepted_before = o.accepted}
	if poll_attached_stamp(o, stamp) {ack^ = o.accepted}
	o.accepted = {}
	when O != Owner_Unobserved {obs.captured_stamp = stamp^}
	when O != Owner_Unobserved {obs.captured_ack = ack^}
	when O != Owner_Unobserved {obs.accepted_after = o.accepted}
	return true, true
}

@(private)
owner_rename :: proc(from_dir: posix.FD, from: cstring, to_dir: posix.FD, to: cstring, obs: $O) -> i32 {
	when O != Owner_Unobserved {
		obs.rename_source.dir, obs.rename_source.name = from_dir, owner_name_bytes(from)
		obs.rename_target.dir, obs.rename_target.name = to_dir, owner_name_bytes(to)
	}
	return log_renameat(i32(from_dir), from, i32(to_dir), to)
}

@(private)
poll_ready :: proc(o: ^Desktop_Owner, stamp: Desktop_Stamp, obs: $O) -> (bool, bool) {
	publish, more, ok := poll_ready_prepare(o, stamp, obs)
	if !more {return more, ok}
	return poll_ready_finish(o, publish, obs)
}

// A true publish marks the reached publication opportunity after the real draw.
@(private)
poll_ready_prepare :: proc(o: ^Desktop_Owner, stamp: Desktop_Stamp, obs: $O) -> (publish, more, ok: bool) {
	when O != Owner_Unobserved {obs.ready_before = o.ready}
	if stamp != o.ready.stamp {
		o.ready = {}
		if stamp == {} {
			when O != Owner_Unobserved {
				obs.duplicate |= obs.ready_retire.entry != 0
				obs.order += 1
				obs.ready_retire.entry = obs.order
			}
			retired: bool
			when O == Owner_Unobserved {retired = retire_record(o.dir, READY_FILE)}
			else {retired = retire_record_observed(o.dir, READY_FILE, obs, &obs.ready_removal)}
			when O != Owner_Unobserved {
				obs.order += 1
				obs.ready_retire.completed = obs.order
				obs.ready_retire.value = retired
			}
			return false, false, retired
		}
		o.ready.stamp, o.ready.incarnation = stamp, o.incarnation
		o.ready.lock, o.ready.profiles = o.lock_pin, o.profiles
		o.ready.materialized = o.materialized
		crypto.rand_bytes(o.ready.challenge[:])
		when O != Owner_Unobserved {obs.ready_drawn = o.ready}
		if o.ready.challenge == {} {return false, false, false}
		return true, true, true
	}
	return false, stamp != {}, true
}

@(private)
poll_ready_finish :: proc(o: ^Desktop_Owner, publish: bool, obs: $O) -> (bool, bool) {
	if publish {
		when O != Owner_Unobserved {owner_note_entry(obs, &obs.ready_publish)}
		published: bool
		when O == Owner_Unobserved {published = publish_rendezvous(o.dir, READY_FILE, 1, o.ready)}
		else {published = publish_rendezvous_sample(o.dir, READY_FILE, 1, o.ready, obs, &obs.ready_write)}
		when O != Owner_Unobserved {
			obs.ready_publish.value = published
			owner_note_done(obs, &obs.ready_publish)
		}
		if !published {return false, false}
	}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.ready_reread.entry != 0
		obs.order += 1
		obs.ready_reread.entry = obs.order
	}
	ready: Rendezvous
	ready_state: File_State
	when O == Owner_Unobserved {ready, ready_state = read_rendezvous(o.dir, READY_FILE, 1)}
	else {ready, ready_state = read_rendezvous_sample(o.dir, READY_FILE, 1, obs, &obs.ready_read)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.ready_reread.completed = obs.order
		obs.ready_reread.value = ready
		obs.ready_reread.status = ready_state
	}
	if ready_state != .Private || ready != o.ready {return false, false}
	return true, true
}

@(private)
poll_drain :: proc(o: ^Desktop_Owner, stamp: Desktop_Stamp, ack: Rendezvous, obs: $O) -> bool {
	if !poll_ack_eligible(o, stamp, ack, obs) {return true}
	return poll_ack_publish(o, ack, obs)
}

@(private)
poll_ack_eligible :: proc(o: ^Desktop_Owner, stamp: Desktop_Stamp, ack: Rendezvous, obs: $O) -> bool {
	when O != Owner_Unobserved {obs.draining = ack}
	if ack.nonce == {} || ack.stamp != stamp {return false}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.ack_live.entry != 0
		obs.order += 1
		obs.ack_live.entry = obs.order
		obs.ack_live.operand = ack.expiry
	}
	live := open_live(ack.expiry)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.ack_live.completed = obs.order
		obs.ack_live.value = live
	}
	if !live {return false}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.ack_stopping.entry != 0
		obs.order += 1
		obs.ack_stopping.entry = obs.order
	}
	stopping := owner_stopping(o)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.ack_stopping.completed = obs.order
		obs.ack_stopping.value = stopping
	}
	return !stopping
}

@(private)
poll_ack_publish :: proc(o: ^Desktop_Owner, ack: Rendezvous, obs: $O) -> bool {
	when O != Owner_Unobserved {
		obs.duplicate |= obs.ack_publish.entry != 0
		obs.order += 1
		obs.ack_publish.entry = obs.order
	}
	published: bool
	when O == Owner_Unobserved {published = publish_rendezvous(o.dir, REPLY_FILE, 3, ack)}
	else {published = publish_rendezvous_sample(o.dir, REPLY_FILE, 3, ack, obs, &obs.ack_write)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.ack_publish.completed = obs.order
		obs.ack_publish.value = published
	}
	return published
}

@(private)
poll_rename :: proc(o: ^Desktop_Owner, obs: $O) -> (bool, bool) {
	st: posix.stat_t
	when O != Owner_Unobserved {
		obs.duplicate |= obs.open_stat.entry != 0
		obs.order += 1
		obs.open_stat.entry = obs.order
	}
	status := file_at(o.dir, OPEN_FILE, &st)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.open_stat.completed = obs.order
		obs.open_stat.value = status
	}
	if status == .Missing {return false, true}
	if status != .Private {return false, false}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.process_pre_retire.entry != 0
		obs.order += 1
		obs.process_pre_retire.entry = obs.order
	}
	retired: bool
	when O == Owner_Unobserved {retired = retire_record(o.dir, PROCESS_FILE)}
	else {retired = retire_record_observed(o.dir, PROCESS_FILE, obs, &obs.process_pre_removal)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.process_pre_retire.completed = obs.order
		obs.process_pre_retire.value = retired
	}
	if !retired {return false, false}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.process_rename.entry != 0
		obs.order += 1
		obs.process_rename.entry = obs.order
	}
	renamed := owner_rename(o.dir, OPEN_FILE, o.dir, PROCESS_FILE, obs)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.process_rename.completed = obs.order
		obs.process_rename.value = renamed
	}
	if renamed != 0 {return false, false}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.process_sync.entry != 0
		obs.order += 1
		obs.process_sync.entry = obs.order
	}
	synced: bool
	when O == Owner_Unobserved {synced = sync_record(o.dir)}
	else {synced = sync_record_sample(o.dir, obs, &obs.rename_sync)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.process_sync.completed = obs.order
		obs.process_sync.value = synced
	}
	return synced, synced
}

@(private)
poll_read :: proc(o: ^Desktop_Owner, obs: $O) -> (Rendezvous, File_State) {
	when O != Owner_Unobserved {
		obs.duplicate |= obs.process_read.entry != 0
		obs.order += 1
		obs.process_read.entry = obs.order
	}
	request: Rendezvous
	decoded: File_State
	when O == Owner_Unobserved {request, decoded = read_rendezvous(o.dir, PROCESS_FILE, 2)}
	else {request, decoded = read_rendezvous_sample(o.dir, PROCESS_FILE, 2, obs, &obs.process_image)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.process_read.completed = obs.order
		obs.process_read.value = request
		obs.process_read.status = decoded
	}
	return request, decoded
}

@(private)
poll_consume :: proc(o: ^Desktop_Owner, stamp: Desktop_Stamp, request: Rendezvous, decoded: File_State, obs: $O) -> (bool, bool) {
	when O != Owner_Unobserved {
		obs.duplicate |= obs.process_retire.entry != 0
		obs.order += 1
		obs.process_retire.entry = obs.order
	}
	retired: bool
	when O == Owner_Unobserved {retired = retire_record(o.dir, PROCESS_FILE)}
	else {retired = retire_record_observed(o.dir, PROCESS_FILE, obs, &obs.process_removal)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.process_retire.completed = obs.order
		obs.process_retire.value = retired
	}
	if !retired {return false, false}
	if decoded != .Private || request.stamp != stamp || request.incarnation != o.incarnation ||
	   request.challenge != o.ready.challenge || request.lock != o.ready.lock ||
	   request.profiles != o.ready.profiles || request.materialized != o.ready.materialized {return false, true}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.claim_live.entry != 0
		obs.order += 1
		obs.claim_live.entry = obs.order
		obs.claim_live.operand = request.expiry
	}
	live := open_live(request.expiry)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.claim_live.completed = obs.order
		obs.claim_live.value = live
	}
	return live, true
}

@(private)
poll_rotate :: proc(o: ^Desktop_Owner, request: Rendezvous, obs: $O) -> bool {
	if !poll_rotate_prepare(o, request, obs) {return false}
	return poll_rotate_finish(o, request, obs)
}

@(private)
poll_rotate_prepare :: proc(o: ^Desktop_Owner, request: Rendezvous, obs: $O) -> bool {
	when O != Owner_Unobserved {obs.rotation_before = o.ready}
	crypto.rand_bytes(o.ready.challenge[:])
	when O != Owner_Unobserved {obs.rotation_drawn = o.ready}
	return o.ready.challenge != {} && o.ready.challenge != request.challenge
}

@(private)
poll_rotate_finish :: proc(o: ^Desktop_Owner, request: Rendezvous, obs: $O) -> bool {
	when O != Owner_Unobserved {
		obs.duplicate |= obs.rotation_publish.entry != 0
		obs.order += 1
		obs.rotation_publish.entry = obs.order
	}
	published: bool
	when O == Owner_Unobserved {published = publish_rendezvous(o.dir, READY_FILE, 1, o.ready)}
	else {published = publish_rendezvous_sample(o.dir, READY_FILE, 1, o.ready, obs, &obs.rotation_write)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.rotation_publish.completed = obs.order
		obs.rotation_publish.value = published
	}
	if !published {return false}
	sync.mutex_lock(&o.state)
	defer sync.mutex_unlock(&o.state)
	when O != Owner_Unobserved {obs.rotation_attached = o.attached}
	when O != Owner_Unobserved {obs.rotation_stopping = o.stopping}
	when O != Owner_Unobserved {obs.rotation_stamp = o.stamp}
	when O != Owner_Unobserved {obs.pending_before = o.pending}
	if o.attached && !o.stopping && o.stamp == request.stamp {
		when O != Owner_Unobserved {
			obs.duplicate |= obs.rotation_live.entry != 0
			obs.order += 1
			obs.rotation_live.entry = obs.order
			obs.rotation_live.operand = request.expiry
		}
		live := open_live(request.expiry)
		when O != Owner_Unobserved {
			obs.order += 1
			obs.rotation_live.completed = obs.order
			obs.rotation_live.value = live
		}
		if live {o.pending = request}
	}
	when O != Owner_Unobserved {obs.pending_after = o.pending}
	return true
}


desktop_owner_change_raw :: proc(owner, user: rawptr, change: Desktop_Commit) -> bool {
	return desktop_owner_change((^Desktop_Owner)(owner), user, change)
}

// Only the foreground process owner needs these private launch facts. run_fd
// remains owned by Desktop_Owner. Never give it to the child.
Desktop_Launch_Owner :: struct {
	run_fd, lock_fd: i32,
	incarnation: [32]u8,
}

desktop_owner_launch :: proc(o: ^Desktop_Owner, stamp: Desktop_Stamp) -> (Desktop_Launch_Owner, bool) {
	if o == nil || !desktop_stamp_valid(stamp) {return {}, false}
	// This is a read of the already-published record, so it can also be used
	// inside desktop_owner_select without reacquiring its selection mutex.
	ready, state := read_rendezvous(o.dir, READY_FILE, 1)
	if state != .Private || ready.stamp != stamp || ready.incarnation != o.incarnation ||
	   desktop_owner_observe(o) != stamp || !owner_chain(o) {return {}, false}
	return {i32(o.dir), i32(o.lock), o.incarnation}, true
}

// The composition opens the recovery service before publishing readiness.
desktop_owner_resources :: proc(o: ^Desktop_Owner) -> (Desktop_Launch_Owner, bool) {
	if o == nil || owner_stopping(o) || !owner_chain(o) {return {}, false}
	return {i32(o.dir), i32(o.lock), o.incarnation}, true
}

// Child calls this at each checked admission boundary. The private incarnation
// is supplied by Process from its launch record, never from the public stamp.
desktop_child_owner_live :: proc(home: string, stamp: Desktop_Stamp, incarnation: [32]u8) -> bool {
	return current_owner(home, stamp, incarnation, true)
}

// Metadata reads need the exact selected profile, but do not need the Open or
// child capability. This is a read-only observation and conveys no right.
desktop_profile_current :: proc(home: string, stamp: Desktop_Stamp) -> bool {
	return current_owner(home, stamp, {}, false)
}

@(private)
current_owner :: proc(home: string, stamp: Desktop_Stamp, incarnation: [32]u8, private_check: bool) -> bool {
	if !desktop_stamp_valid(stamp) || (private_check && incarnation == {}) {return false}
	fd, status := approot.open(home, .App, false)
	if status != .Ready {return false}
	o := Desktop_Owner{home = home, app = posix.FD(fd), pin = stamp.root, owner_id = stamp.owner}
	dir := posix.openat(o.app, "run", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if dir < 0 {
		_ = posix.close(o.app)
		return false
	}
	o.dir = dir
	o.lock = posix.openat(o.dir, APP_LOCK, {.CLOEXEC, .NOFOLLOW, .NONBLOCK})
	ok := false
	if o.lock >= 0 {
		st: posix.stat_t
		if checked_file(o.dir, APP_LOCK, o.lock, &st) {
			o.lock_pin = pin_of(&st)
			ready, seen := read_rendezvous(o.dir, READY_FILE, 1)
			if seen == .Private && ready.lock == o.lock_pin && ready.stamp == stamp &&
			   (!private_check || ready.incarnation == incarnation) &&
			   log_flock(i32(o.lock), 2 | 4) != 0 && contended() {
				current, profiles, materialized, read := read_selection(&o)
				current.selection_generation = stamp.selection_generation
				after, after_state := read_rendezvous(o.dir, READY_FILE, 1)
				ok = read && current == stamp && ready.profiles == profiles && ready.materialized == materialized && after_state == .Private &&
					after.stamp == ready.stamp && after.incarnation == ready.incarnation &&
					after.profiles == ready.profiles && after.materialized == ready.materialized && after.lock == ready.lock && owner_chain(&o)
			}
		}
		ok = posix.close(o.lock) == .OK && ok
	}
	ok = posix.close(o.dir) == .OK && ok
	return posix.close(o.app) == .OK && ok
}
