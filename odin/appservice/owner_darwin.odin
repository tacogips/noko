#+build darwin
package appservice

import "core:crypto"
import "core:mem"
import "core:sync"
import "core:sys/posix"
import "core:time"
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
read_rendezvous :: proc(dir: posix.FD, name: cstring, kind: u8) -> (r: Rendezvous, status: File_State) {
	image: [RECORD_SIZE]u8
	status = read_record(dir, name, image[:])
	if status != .Private {return {}, status}
	parsed, ok := record_decode(&image, kind)
	return parsed, .Private if ok else .Unsafe
}

@(private)
publish_rendezvous :: proc(dir: posix.FD, name: cstring, kind: u8, r: Rendezvous) -> bool {
	image: [RECORD_SIZE]u8
	record_encode(r, kind, &image)
	return publish_record(dir, name, image[:])
}

@(private)
contended :: proc() -> bool {return posix.errno() == .EAGAIN || posix.errno() == .EWOULDBLOCK}

@(private)
Owner_Unobserved :: struct {}

@(private)
attach_owner :: proc(o: ^Desktop_Owner, deadline: time.Tick) -> Desktop_Election {
	client := open_lock(o.dir, OPEN_LOCK)
	if client < 0 {return .Refused}
	defer {if posix.close(client) != .OK {o.fault = true}}
	held := false
	request: Rendezvous
	for {
		done, election, echo := attach_attempt(o, client, deadline, &held, &request, Owner_Unobserved{})
		if echo.nonce != {} {return attach_confirm(o, request, echo, Owner_Unobserved{})}
		if done {return election}
		time.sleep(15 * time.Millisecond)
	}
}

// A continuation is internal to the caller, never a successful election.
@(private)
attach_attempt :: proc(o: ^Desktop_Owner, client: posix.FD, deadline: time.Tick,
	held: ^bool, request: ^Rendezvous, obs: $O) -> (bool, Desktop_Election, Rendezvous) {
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_deadline.entry != 0
		obs.order += 1
		obs.client_deadline.entry = obs.order
		obs.client_deadline.operand = deadline._nsec
	}
	live := open_live(deadline._nsec)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_deadline.completed = obs.order
		obs.client_deadline.value = live
	}
	if !live {return true, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_chain.entry != 0
		obs.order += 1
		obs.client_chain.entry = obs.order
	}
	chain := owner_chain(o)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_chain.completed = obs.order
		obs.client_chain.value = chain
	}
	if !chain {return true, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_app_lock.entry != 0
		obs.order += 1
		obs.client_app_lock.entry = obs.order
	}
	app_lock := log_flock(i32(o.lock), 2 | 4)
	busy := app_lock != 0 && contended()
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_app_lock.completed = obs.order
		obs.client_app_lock.value = app_lock
	}
	when O != Owner_Unobserved {obs.app_contended = busy}
	if app_lock == 0 {return true, .Elected if request.nonce == {} else .Refused, {}}
	if !busy {return true, .Refused, {}}
	if !held^ {
		when O != Owner_Unobserved {
			obs.duplicate |= obs.client_serial_lock.entry != 0
			obs.order += 1
			obs.client_serial_lock.entry = obs.order
		}
		serial_lock := log_flock(i32(client), 2 | 4)
		held^ = serial_lock == 0
		serial_busy := !held^ && contended()
		when O != Owner_Unobserved {
			obs.order += 1
			obs.client_serial_lock.completed = obs.order
			obs.client_serial_lock.value = serial_lock
		}
		when O != Owner_Unobserved {obs.serial_contended = serial_busy}
		if !held^ && !serial_busy {return true, .Refused, {}}
	}
	if !held^ {return false, .Refused, {}}
	st: posix.stat_t
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_pin.entry != 0
		obs.order += 1
		obs.client_pin.entry = obs.order
	}
	pinned := checked_file(o.dir, OPEN_LOCK, client, &st)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_pin.completed = obs.order
		obs.client_pin.value = pinned
	}
	if !pinned {return true, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_ready.entry != 0
		obs.order += 1
		obs.client_ready.entry = obs.order
	}
	ready, status := read_rendezvous(o.dir, READY_FILE, 1)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_ready.completed = obs.order
		obs.client_ready.value = ready
		obs.client_ready.status = status
	}
	if status != .Private || ready.stamp.root != o.pin || ready.lock != o.lock_pin {return false, .Refused, {}}
	if request.nonce == {} {
		request^ = ready
		request.expiry = deadline._nsec
		crypto.rand_bytes(request.nonce[:])
		when O != Owner_Unobserved {obs.submission = request^}
		if request.nonce == {} {return true, .Refused, {}}
		when O != Owner_Unobserved {
			obs.duplicate |= obs.client_submit.entry != 0
			obs.order += 1
			obs.client_submit.entry = obs.order
		}
		published := publish_rendezvous(o.dir, OPEN_FILE, 2, request^)
		when O != Owner_Unobserved {
			obs.order += 1
			obs.client_submit.completed = obs.order
			obs.client_submit.value = published
		}
		if !published {return true, .Refused, {}}
		return false, .Refused, {}
	}
	if request.stamp != ready.stamp || request.incarnation != ready.incarnation {return true, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_reply.entry != 0
		obs.order += 1
		obs.client_reply.entry = obs.order
	}
	reply, got := read_rendezvous(o.dir, REPLY_FILE, 3)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_reply.completed = obs.order
		obs.client_reply.value = reply
		obs.client_reply.status = got
	}
	if got != .Private || reply != request^ {return false, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_echo_live.entry != 0
		obs.order += 1
		obs.client_echo_live.entry = obs.order
		obs.client_echo_live.operand = reply.expiry
	}
	echo_live := open_live(reply.expiry)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_echo_live.completed = obs.order
		obs.client_echo_live.value = echo_live
	}
	if !echo_live {return false, .Refused, {}}
	return true, .Refused, reply
}

@(private)
attach_confirm :: proc(o: ^Desktop_Owner, request, reply: Rendezvous, obs: $O) -> Desktop_Election {
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_confirm_ready.entry != 0
		obs.order += 1
		obs.client_confirm_ready.entry = obs.order
	}
	current, status := read_rendezvous(o.dir, READY_FILE, 1)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_confirm_ready.completed = obs.order
		obs.client_confirm_ready.value = current
		obs.client_confirm_ready.status = status
	}
	if status != .Private || current.stamp != request.stamp || current.incarnation != request.incarnation {return .Refused}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_confirm_chain.entry != 0
		obs.order += 1
		obs.client_confirm_chain.entry = obs.order
	}
	chain := owner_chain(o)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_confirm_chain.completed = obs.order
		obs.client_confirm_chain.value = chain
	}
	if !chain {return .Refused}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_confirm_live.entry != 0
		obs.order += 1
		obs.client_confirm_live.entry = obs.order
		obs.client_confirm_live.operand = reply.expiry
	}
	live := open_live(reply.expiry)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_confirm_live.completed = obs.order
		obs.client_confirm_live.value = live
	}
	return .Attached if live else .Refused
}


// No window, services or logs have been made when this returns Attached or
// Refused. Only Elected transfers the owner. The lock is never unlinked.
desktop_owner_open :: proc(home: string, a: mem.Allocator) -> (^Desktop_Owner, Desktop_Election) {
	o, err := new(Desktop_Owner, a)
	if err != nil {return nil, .Refused}
	o.home, o.allocator = home, a
	o.app, o.dir, o.lock = -1, -1, -1
	state := Desktop_Election.Refused
	defer {if o != nil && state != .Elected {_ = desktop_owner_close(o)}}
	fd, status := approot.open(home, .App, true)
	if status != .Ready {return nil, .Refused}
	o.app = posix.FD(fd)
	st: posix.stat_t
	if !dir_meta(o.app, &st) {return nil, .Refused}
	o.pin = pin_of(&st)
	o.dir = open_run(o.app)
	if o.dir < 0 || !dir_meta(o.dir, &st) {return nil, .Refused}
	o.lock = open_lock(o.dir, APP_LOCK)
	if o.lock < 0 || !checked_file(o.dir, APP_LOCK, o.lock, &st) {return nil, .Refused}
	o.lock_pin = pin_of(&st)
	if !owner_chain(o) {return nil, .Refused}
	if log_flock(i32(o.lock), 2 | 4) != 0 {
		if !contended() {return nil, .Refused}
		out := attach_owner(o, time.tick_add(time.tick_now(), OPEN_LIMIT))
		if out != .Elected {
			closed := desktop_owner_close(o)
			o = nil
			return nil, out if closed else .Refused
		}
		if o.fault {return nil, .Refused}
	}
	if !owner_chain(o) {return nil, .Refused}
	prior, prior_state := read_rendezvous(o.dir, READY_FILE, 1)
	if prior_state == .Private && (prior.stamp.root != o.pin || prior.lock != o.lock_pin) {return nil, .Refused}
	// Only the exclusive owner retires old records. A queued old Open is
	// left for the normal consumer and can only fail the new incarnation.
	for name in ([3]cstring{READY_FILE, PROCESS_FILE, REPLY_FILE}) {
		if !retire_record(o.dir, name) {return nil, .Refused}
	}
	if file_at(o.dir, OPEN_FILE, &st) == .Unsafe || file_at(o.dir, OPEN_LOCK, &st) == .Unsafe {return nil, .Refused}
	crypto.rand_bytes(o.owner_id[:])
	crypto.rand_bytes(o.incarnation[:])
	if o.owner_id == {} || o.incarnation == {} {return nil, .Refused}
	if !update_selection(o) {return nil, .Refused}
	state = .Elected
	return o, state
}

// Call after the activation service and all borrowers have joined.
desktop_owner_close :: proc(o: ^Desktop_Owner) -> bool {
	if o == nil {return true}
	ok := !o.fault
	if o.dir >= 0 {ok = posix.close(o.dir) == .OK && ok}
	if o.app >= 0 {ok = posix.close(o.app) == .OK && ok}
	if o.lock >= 0 {ok = posix.close(o.lock) == .OK && ok}
	free(o, o.allocator)
	return ok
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
				o.fault = true
				set_stamp(o, {})
				signal_stop(stop)
				break
			}
		}
		signal_wait(stop, 25)
	}
	sync.mutex_lock(&o.selection)
	defer sync.mutex_unlock(&o.selection)
	set_stamp(o, {})
	released := owner_chain(o) && retire_record(o.dir, READY_FILE)
	o.fault = o.fault || !released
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
poll_take :: proc(o: ^Desktop_Owner, stamp: ^Desktop_Stamp, ack: ^Rendezvous, obs: $O) -> (bool, bool) {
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
	sync.mutex_lock(&o.state)
	defer sync.mutex_unlock(&o.state)
	when O != Owner_Unobserved {obs.attached = o.attached}
	when O != Owner_Unobserved {obs.accepted_before = o.accepted}
	if o.attached {
		stamp^ = o.stamp
		ack^ = o.accepted
	}
	o.accepted = {}
	when O != Owner_Unobserved {obs.captured_stamp = stamp^}
	when O != Owner_Unobserved {obs.captured_ack = ack^}
	when O != Owner_Unobserved {obs.accepted_after = o.accepted}
	return true, true
}

@(private)
poll_ready :: proc(o: ^Desktop_Owner, stamp: Desktop_Stamp, obs: $O) -> (bool, bool) {
	when O != Owner_Unobserved {obs.ready_before = o.ready}
	if stamp != o.ready.stamp {
		o.ready = {}
		if stamp == {} {
			when O != Owner_Unobserved {
				obs.duplicate |= obs.ready_retire.entry != 0
				obs.order += 1
				obs.ready_retire.entry = obs.order
			}
			retired := retire_record(o.dir, READY_FILE)
			when O != Owner_Unobserved {
				obs.order += 1
				obs.ready_retire.completed = obs.order
				obs.ready_retire.value = retired
			}
			return false, retired
		}
		o.ready.stamp, o.ready.incarnation = stamp, o.incarnation
		o.ready.lock, o.ready.profiles = o.lock_pin, o.profiles
		o.ready.materialized = o.materialized
		crypto.rand_bytes(o.ready.challenge[:])
		when O != Owner_Unobserved {obs.ready_drawn = o.ready}
		if o.ready.challenge == {} {return false, false}
		when O != Owner_Unobserved {
			obs.duplicate |= obs.ready_publish.entry != 0
			obs.order += 1
			obs.ready_publish.entry = obs.order
		}
		published := publish_rendezvous(o.dir, READY_FILE, 1, o.ready)
		when O != Owner_Unobserved {
			obs.order += 1
			obs.ready_publish.completed = obs.order
			obs.ready_publish.value = published
		}
		if !published {return false, false}
	}
	if stamp == {} {return false, true}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.ready_reread.entry != 0
		obs.order += 1
		obs.ready_reread.entry = obs.order
	}
	ready, ready_state := read_rendezvous(o.dir, READY_FILE, 1)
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
	published := publish_rendezvous(o.dir, REPLY_FILE, 3, ack)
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
	retired := retire_record(o.dir, PROCESS_FILE)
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
	renamed := log_renameat(i32(o.dir), OPEN_FILE, i32(o.dir), PROCESS_FILE)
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
	synced := sync_record(o.dir)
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
	request, decoded := read_rendezvous(o.dir, PROCESS_FILE, 2)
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
	retired := retire_record(o.dir, PROCESS_FILE)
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
	when O != Owner_Unobserved {obs.rotation_before = o.ready}
	crypto.rand_bytes(o.ready.challenge[:])
	when O != Owner_Unobserved {obs.rotation_drawn = o.ready}
	if o.ready.challenge == {} || o.ready.challenge == request.challenge {return false}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.rotation_publish.entry != 0
		obs.order += 1
		obs.rotation_publish.entry = obs.order
	}
	published := publish_rendezvous(o.dir, READY_FILE, 1, o.ready)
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
